"""Granite TurboCTC through transcribe.cpp with a Silero speech-presence gate."""

import numpy as np

from chirp_server.audio import MAX_SECONDS, RATE

from .granite_models import FILENAME, VAD_FILENAME, discover
from .mlx import RollingStream

RUNTIME_HINT = "install chirp-server[granite] (uv sync --locked --extra granite)"


def runtime():
    try:
        import sherpa_onnx
        import transcribe_cpp
    except (ImportError, OSError):
        raise ValueError(f"Granite runtime unavailable. Please {RUNTIME_HINT}") from None
    return sherpa_onnx, transcribe_cpp


class Granite:
    name = "granite-turboctc:transcribe.cpp-q8_0-silero-100ms"

    def __init__(self, model_dir=None):
        self.model_dir = model_dir
        self.model = self.session = self.vad = None

    def load(self):
        directory = discover(self.model_dir)
        sherpa, transcribe_cpp = runtime()
        config = sherpa.VadModelConfig()
        config.silero_vad.model = str(directory / VAD_FILENAME)
        # Short commands benefit from a shorter minimum. Keep all other Silero defaults.
        config.silero_vad.min_speech_duration = 0.10
        config.sample_rate = RATE
        self.window_size = config.silero_vad.window_size
        self.vad = sherpa.VoiceActivityDetector(config, buffer_size_in_seconds=MAX_SECONDS + 5)
        transcribe_cpp.set_log_callback(None)
        self.model = transcribe_cpp.Model(str(directory / FILENAME))
        self.session = self.model.session()

    def transcribe(self, pcm):
        if not pcm.size:
            return ""
        # Complete the detector's last window. Granite gets the original PCM,
        # including pauses, in a single run whenever Silero finds speech.
        detector_pcm = pcm
        if extra := len(pcm) % self.window_size:
            detector_pcm = np.pad(pcm, (0, self.window_size - extra))
        self.vad.reset()
        try:
            self.vad.accept_waveform(detector_pcm)
            self.vad.flush()
            present = not self.vad.empty()
        finally:
            self.vad.reset()
        return self.session.run(pcm).text.strip() if present else ""

    def open_stream(self):
        return RollingStream(self)

    def close(self):
        if self.model is not None:
            self.model.close()  # Also closes its native session on the engine worker.
        self.session = self.model = self.vad = None
