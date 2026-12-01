"""Koi's in-memory Parakeet decode plus the maintained streaming context API."""

import numpy as np

from chirp_server.audio import silent

from .base import Partial, Transcript
from .models import discover
from .words import shift, tokens_to_words

RATE = 16000


def transcribe_timed(engine, pcm) -> Transcript:
    """The engine's final decode with word timings when it has them (MLX), else text only."""
    timed = getattr(engine, "transcribe_timed", None)
    return timed(pcm) if timed else Transcript(engine.transcribe(pcm))


def tdt_tokens(model, features, length, array, tries=3):
    """The library's greedy TDT decode, started at the first word so it cannot skip it.

    Until it emits a token, the prediction network sits in its start state, and from there the
    joint predicts a token only where speech begins (usually one frame). On a blank the greedy
    loop jumps ahead by the predicted duration (up to 4 frames, 320 ms), so it can step over
    that frame; every later frame then decodes as blank and the window comes back empty. A
    30.0 s LibriSpeech window did, losing 55 words (31.6 s of the same clip too). Before the
    first token the decoder state never changes, so one batched joint call finds the frames the
    library could emit on, and decoding from the first of them gives exactly the library's
    tokens whenever it would not have skipped it.
    """
    blank = len(model.vocabulary)
    start, _ = model.decoder(None, None)
    logits = model.joint(features[:, :length], start.astype(features.dtype))
    onsets = np.flatnonzero(np.asarray(logits[0, :, 0, : blank + 1].argmax(axis=-1)) != blank)
    for onset in (int(frame) for frame in onsets[:tries]):
        tokens = model.decode(features[:, onset:length], array([length - onset]))[0][0]
        if tokens:
            for token in tokens:
                token.start += onset * model.time_ratio
                token.end = token.start + token.duration
            return tokens
    return []


class ParakeetMLX:
    name = "parakeet-mlx:tdt-0.6b-v2"

    def __init__(
        self, model_dir=None, precision="float16", streaming="rolling", finalization="full"
    ):
        self.model_dir = model_dir
        self.precision = precision
        self.streaming = streaming
        self.finalization = finalization
        self.model = None

    def load(self):
        import mlx.core as mx
        from parakeet_mlx import from_pretrained

        self.mx = mx
        self.dtype = getattr(mx, self.precision)
        self.model = from_pretrained(str(discover(self.model_dir)))
        if self.precision != "float32":
            self.model.set_dtype(self.dtype)
        mx.eval(self.model.parameters())
        mx.clear_cache()  # the fp32 weights set_dtype replaced

    def warm(self):
        from parakeet_mlx.audio import get_logmel

        # Bypass the input silence guard to actually compile/run the model at startup.
        audio = self.mx.zeros(8000, dtype=self.mx.float32)
        mel = get_logmel(audio, self.model.preprocessor_config).astype(self.dtype)
        self.model.generate(mel)
        self.mx.clear_cache()

    def decode(self, pcm):
        from parakeet_mlx.alignment import sentences_to_result, tokens_to_sentences
        from parakeet_mlx.audio import get_logmel

        if len(pcm) < 1600 or silent(pcm):
            return None
        mel = get_logmel(self.mx.array(pcm, dtype=self.mx.float32), self.model.preprocessor_config)
        mel = mel.astype(self.dtype)
        if not hasattr(self.model, "durations"):  # not TDT: the library's own decode
            return self.model.generate(mel)[0]
        features, lengths = self.model.encoder(mel if mel.ndim == 3 else mel[None])
        tokens = tdt_tokens(self.model, features, int(lengths[0]), self.mx.array)
        return sentences_to_result(tokens_to_sentences(tokens))

    def transcribe(self, pcm):
        return self.transcribe_timed(pcm).text

    def transcribe_timed(self, pcm):
        """Full decode with the aligned pieces grouped into words (times from the first sample).

        MLX keeps freed Metal buffers for reuse, without a limit: previews and finals left the
        live server holding ~7 GB (6.8 GB of it GPU buffers) against 1.2 GB of fp16 weights.
        Dropping them once the final is out returns the process to ~1.9 GB; previews inside a
        dictation still reuse the buffers, and a fixed cache limit measured slower (bench.md).
        """
        try:
            return self._transcribe_timed(pcm)
        finally:
            self.mx.clear_cache()

    def _transcribe_timed(self, pcm):
        if len(pcm) <= 30 * 16000:
            result = self.decode(pcm)
            if result is None:
                return Transcript("", ())
            return Transcript(result.text.strip(), tuple(tokens_to_words(result.tokens)))
        tokens = self.chunked_tokens(pcm)
        if not tokens:
            return Transcript("", ())
        from parakeet_mlx.alignment import sentences_to_result, tokens_to_sentences

        text = sentences_to_result(tokens_to_sentences(tokens)).text.strip()
        return Transcript(text, tuple(tokens_to_words(tokens)))

    def chunked_tokens(self, pcm):
        """Overlapping 30 s windows, merged with the library's timestamp-aware merge (no WAV)."""
        from parakeet_mlx.alignment import (
            merge_longest_common_subsequence,
            merge_longest_contiguous,
        )

        tokens = []
        for start in range(0, len(pcm), 25 * 16000):
            result = self.decode(pcm[start : start + 30 * 16000])
            if result is None:
                continue
            for token in result.tokens:
                token.start += start / 16000
                token.end = token.start + token.duration
            if tokens:
                try:
                    tokens = merge_longest_contiguous(tokens, result.tokens, overlap_duration=5.0)
                except RuntimeError:
                    tokens = merge_longest_common_subsequence(
                        tokens, result.tokens, overlap_duration=5.0
                    )
            else:
                tokens = result.tokens
            if start + 30 * 16000 >= len(pcm):
                break
        return tokens

    def open_stream(self):
        if self.streaming == "incremental":
            try:
                return MLXStream(self)
            except (AttributeError, NotImplementedError):
                pass
        return MLXRollingStream(self)

    def close(self):
        self.model = None
        self.mx.clear_cache()


class RollingStream:
    """Bounded preview windows; optional pause segments finalized during capture."""

    def __init__(self, engine):
        self.engine = engine
        self.parts = []
        self.committed = ""
        self.preview = ""
        self.segments = 0
        # Word timings: committed (frozen) words, the live preview's words, and the samples
        # cut off the front by pause segmentation, so times stay relative to the first sample.
        self.committed_words = []
        self.preview_words = None
        self.base = 0

    def buffer(self, pcm):
        """Append stop-time audio without spending inference on a discarded partial."""
        self.parts.append(pcm)

    @staticmethod
    def pause_cut(audio):
        # 20 ms frames, >=400 ms contiguous low signal, after some spoken audio.
        length = len(audio) // 320 * 320
        if length < 6400:
            return 0
        frames = audio[:length].reshape(-1, 320)
        quiet = (np.max(np.abs(frames), axis=1) < 0.001) & (
            np.sqrt(np.mean(frames * frames, axis=1)) < 0.0002
        )
        edges = np.diff(np.r_[False, quiet, False].astype(np.int8))
        starts, ends = np.flatnonzero(edges == 1), np.flatnonzero(edges == -1)
        cuts = [
            end * 320
            for start, end in zip(starts, ends, strict=True)
            if end - start >= 20 and start >= 5
        ]
        return cuts[-1] if cuts else 0

    def feed(self, pcm):
        self.parts.append(pcm)
        audio = np.concatenate(self.parts)
        if getattr(self.engine, "finalization", "full") == "segments":
            cut = self.pause_cut(audio)
            if cut:
                segment = transcribe_timed(self.engine, audio[:cut])
                self.committed = " ".join(p for p in (self.committed, segment.text) if p)
                self.segments += bool(segment.text)
                self.commit_words(segment.words)
                self.base += cut
                audio = audio[cut:]
                self.parts = [audio] if audio.size else []
                self.preview = ""
                self.preview_tokens = []
                self.preview_words = []
        self.preview = self.render_preview(audio) if audio.size else ""
        return Partial(
            " ".join(p for p in (self.committed, self.preview) if p),
            self.committed,
            self.words(self.preview_words if audio.size else ()),
        )

    def commit_words(self, words):
        if words is None or self.committed_words is None:
            self.committed_words = None
            return
        self.committed_words.extend(shift(words, self.base / RATE, stable=True))

    def words(self, tail):
        """The utterance's words so far, or None once any part came without timings."""
        if tail is None or self.committed_words is None:
            return None
        return tuple(self.committed_words) + tuple(tail)

    def render_preview(self, audio):
        from .stitch import stitch_transcript

        self.preview_words = None  # text-only previews (ONNX): no timings
        tail = self.engine.transcribe(audio[-8 * 16000 :])
        if len(audio) > 8 * 16000 and self.preview:
            return stitch_transcript(self.preview, tail) or tail
        return tail

    def finish(self):
        audio = np.concatenate(self.parts) if self.parts else np.zeros(0, dtype=np.float32)
        self.parts.clear()
        tail = transcribe_timed(self.engine, audio)
        text = " ".join(p for p in (self.committed, tail.text) if p)
        words = None if tail.words is None else shift(tail.words, self.base / RATE, stable=True)
        return Transcript(text, self.words(words))

    def cancel(self):
        self.parts.clear()
        self.committed = self.preview = ""
        self.committed_words, self.preview_words, self.base = [], None, 0


class MLXRollingStream(RollingStream):
    """Use upstream timestamped token merging so an 8s preview retains older text."""

    def __init__(self, engine):
        super().__init__(engine)
        self.preview_tokens = []

    def render_preview(self, audio):
        from parakeet_mlx.alignment import (
            merge_longest_common_subsequence,
            merge_longest_contiguous,
            sentences_to_result,
            tokens_to_sentences,
        )

        start = max(0, len(audio) - 8 * 16000)
        result = self.engine.decode(audio[start:])
        if result is None:
            return self.preview  # silence: the text and its words stand
        for token in result.tokens:
            token.start += start / 16000
            token.end = token.start + token.duration
        if start and self.preview_tokens:
            try:
                self.preview_tokens = merge_longest_contiguous(
                    self.preview_tokens, result.tokens, overlap_duration=1.0
                )
            except RuntimeError:
                self.preview_tokens = merge_longest_common_subsequence(
                    self.preview_tokens, result.tokens, overlap_duration=1.0
                )
        else:
            self.preview_tokens = result.tokens
        # Pieces that end a second before the window are outside the merge's reach: later
        # previews leave them alone.
        self.preview_words = tokens_to_words(
            self.preview_tokens,
            offset=self.base / RATE,
            stable_before=(self.base + start) / RATE - 1.0 if start else None,
        )
        return sentences_to_result(tokens_to_sentences(self.preview_tokens)).text.strip()

    def cancel(self):
        self.preview_tokens.clear()
        super().cancel()
        self.preview_words = []


class MLXStream(RollingStream):
    def __init__(self, engine):
        super().__init__(engine)
        # Upstream's documented window. Smaller right context failed our WER sanity check.
        self.context = engine.model.transcribe_stream(context_size=(256, 256)).__enter__()
        self.pending = []

    def feed(self, pcm):
        self.parts.append(pcm)
        if self.context is None:
            return Partial(self.engine.transcribe(np.concatenate(self.parts)[-8 * 16000 :]))
        self.pending.append(pcm)
        if sum(len(part) for part in self.pending) < 16000:
            return None
        chunk = np.concatenate(self.pending)
        self.pending.clear()
        try:
            self.context.add_audio(self.engine.mx.array(chunk, dtype=self.engine.mx.float32))
            result = self.context.result
            finalized = self.context.finalized_tokens
            words = tokens_to_words(
                result.tokens, stable_before=finalized[-1].end if finalized else None
            )
            return Partial(result.text.strip(), words=tuple(words))
        except Exception:
            # Some model/library variants cannot incrementally decode; use bounded windows.
            self._close_context()
            return Partial(self.engine.transcribe(np.concatenate(self.parts)[-8 * 16000 :]))

    def snapshot(self):
        """Candidate final for benchmark comparison; does not promise final-quality output."""
        if self.context and self.pending:
            self.context.add_audio(
                self.engine.mx.array(np.concatenate(self.pending), dtype=self.engine.mx.float32)
            )
            self.pending.clear()
        return self.context.result.text.strip() if self.context else None

    def _close_context(self):
        if self.context is not None:
            self.context.__exit__(None, None, None)
            self.context = None
        self.pending.clear()

    def finish(self):
        # Restore full attention before the authoritative full-utterance decode.
        self._close_context()
        return super().finish()

    def cancel(self):
        self._close_context()
        super().cancel()
