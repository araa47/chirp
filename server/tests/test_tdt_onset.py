"""The greedy TDT decode cannot skip the first word (an exactly-30 s window came back empty).

A numpy stand-in for parakeet-mlx's TDT model runs without MLX, so this guards the logic on
every CI host. `FakeTDT.decode` copies the library's greedy rule (advance by the predicted
duration, on a blank too), which is what skipped the onset frame.
"""

from dataclasses import dataclass, field

import numpy as np

from chirp_server.engine.mlx import tdt_tokens

BLANK = 2  # vocabulary ["▁a", "▁b"], then blank, then the five durations
DURATIONS = [0, 1, 2, 3, 4]


@dataclass
class Token:
    id: int
    start: float
    duration: float
    end: float = field(init=False)

    def __post_init__(self):
        self.end = self.start + self.duration


class FakeTDT:
    """Per frame: (token, duration) from the start state, and once a token was emitted."""

    vocabulary = ["▁a", "▁b"]
    durations = DURATIONS
    time_ratio = 0.08

    def __init__(self, start, after):
        self.start, self.after = start, after

    def features(self):
        return np.arange(len(self.start), dtype=np.float32).reshape(1, -1, 1)

    def decoder(self, last, state):
        return np.array([[[0.0 if last is None else 1.0]]], dtype=np.float32), (None, None)

    def joint(self, features, decoder_out):
        table = self.after if decoder_out[0, 0, 0] else self.start
        out = np.zeros((1, features.shape[1], 1, BLANK + 1 + len(DURATIONS)), dtype=np.float32)
        for i, frame in enumerate(features[0, :, 0].astype(int)):
            token, duration = table[frame]
            out[0, i, 0, token] = 1.0
            out[0, i, 0, BLANK + 1 + DURATIONS.index(duration)] = 1.0
        return out

    def decode(self, features, lengths):
        """parakeet-mlx 0.5.3's decode_greedy, reduced to what these tests reach."""
        tokens, last, step, length = [], None, 0, int(lengths[0])
        while step < length:
            joint = self.joint(features[:, step : step + 1], self.decoder(last, None)[0])
            token = int(np.argmax(joint[0, 0, 0, : BLANK + 1]))
            duration = DURATIONS[int(np.argmax(joint[0, 0, 0, BLANK + 1 :]))]
            if token != BLANK:
                tokens.append(Token(token, step * self.time_ratio, duration * self.time_ratio))
                last = token
            step += duration or 1
        return [tokens], [None]


def run(model):
    features = model.features()
    return tdt_tokens(model, features, features.shape[1], np.array)


def ids_and_frames(tokens):
    return [(t.id, round(t.start / FakeTDT.time_ratio)) for t in tokens]


SILENCE = (BLANK, 4)
# After the first word the decoder is in a different state and keeps transcribing.
AFTER = [(BLANK, 1)] * 5 + [(1, 1)] + [(BLANK, 4)] * 6


def test_a_blank_skip_over_the_only_onset_frame_no_longer_empties_the_window():
    # Frame 0 predicts blank for 4 frames, jumping over frame 2, the one frame where the
    # start state would emit; every later frame is mid-speech and decodes as blank.
    start = [SILENCE, (BLANK, 1), (0, 1)] + [SILENCE] * 9
    model = FakeTDT(start, AFTER)
    features = model.features()
    assert model.decode(features, [12])[0][0] == []  # the library's own decode loses it all

    tokens = run(model)
    assert ids_and_frames(tokens) == [(0, 2), (1, 5)]
    assert tokens[0].end == tokens[0].start + tokens[0].duration


def test_same_tokens_as_the_library_when_it_reaches_the_onset():
    start = [(BLANK, 1), (BLANK, 1), (0, 1)] + [SILENCE] * 9
    model = FakeTDT(start, AFTER)
    expected = model.decode(model.features(), [12])[0][0]
    assert ids_and_frames(run(model)) == ids_and_frames(expected) == [(0, 2), (1, 5)]


def test_no_onset_is_silence():
    model = FakeTDT([SILENCE] * 12, AFTER)
    assert run(model) == []


def test_a_later_onset_is_tried_when_the_first_one_yields_nothing():
    # A frame that looks like an onset in the batched pass but decodes blank on its own
    # (numerics) must not empty the window either.
    class Flaky(FakeTDT):
        def decode(self, features, lengths):
            if features[0, 0, 0] == 1:
                return [[]], [None]
            return super().decode(features, lengths)

    start = [SILENCE, (0, 1), (BLANK, 1), (0, 1)] + [SILENCE] * 8
    assert ids_and_frames(run(Flaky(start, AFTER)))[0] == (0, 3)
