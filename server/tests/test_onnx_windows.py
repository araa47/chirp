"""ONNX finals above 30 s join their windows on word times, not on matching text."""

from types import SimpleNamespace

import numpy as np

from chirp_server.engine.onnx import ParakeetONNX
from chirp_server.engine.stitch import merge_windows, timed_words


def test_pieces_group_into_timed_words():
    tokens = [" hel", "lo", ",", " ", "wor", "ld", "."]
    assert timed_words(tokens, [0.0, 0.08, 0.16, 0.4, 0.48, 0.56, 0.64], 10.0) == [
        (10.0, "hello,"),
        (10.48, "world."),
    ]
    assert timed_words(["a", " b"], [0.0, 0.5]) == [(0.0, "a"), (0.5, "b")]
    assert timed_words([], []) == []


def test_windows_meet_at_the_widest_gap_in_the_overlap():
    # Words every 0.4 s, with a pause before "eight" at 27.2 s; both windows saw 25-30 s.
    kept = [(t, f"k{t}") for t in (24.0, 25.6, 26.0, 26.4, 26.8, 27.9, 28.3, 29.5)]
    window = [(t + 0.08, f"w{t}") for t in (25.6, 26.0, 26.4, 26.8, 27.9, 28.3, 29.5, 31.0)]
    merged = merge_windows(kept, window, 25.0, 30.0)
    expected = "k24.0 k25.6 k26.0 k26.4 k26.8 w27.9 w28.3 w29.5 w31.0"
    assert " ".join(w for _, w in merged) == expected


def test_an_empty_side_keeps_the_other():
    words = [(1.0, "a")]
    assert merge_windows([], words, 25.0, 30.0) == words
    assert merge_windows(words, [], 25.0, 30.0) == words


class Timed:
    """Each 30 s window says the same overlap differently, which text stitching cannot seam."""

    def __init__(self):
        self.calls = []

    def recognize(self, pcm, sample_rate):
        start = len(self.calls) * 25.0
        self.calls.append(len(pcm))
        times = np.arange(0.0, len(pcm) / 16000, 0.5)
        tokens = [f" w{start + t:g}" + ("x" if len(self.calls) > 1 else "") for t in times]
        return SimpleNamespace(tokens=tokens, timestamps=list(times))


def test_long_final_keeps_each_word_once():
    engine = ParakeetONNX()
    timed = Timed()
    engine.model = SimpleNamespace(with_timestamps=lambda: timed)
    pcm = np.full(62 * 16000, 0.1, np.float32)
    words = engine.transcribe(pcm).split()
    starts = [float(w[1:].rstrip("x")) for w in words]
    assert starts == sorted(starts) and len(starts) == len(set(starts))
    assert starts[0] == 0.0 and starts[-1] == 61.5
    assert len(starts) == 124  # every half second of 62 s, none twice, none lost
    assert timed.calls == [30 * 16000, 30 * 16000, 12 * 16000]
