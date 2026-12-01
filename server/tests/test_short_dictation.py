"""Short dictations, wrapped clean-up answers and long transcripts.

A one- or two-word dictation loses the recogniser's full stop (never `?`, `!` or Live Notes
segments); clean-up answers wrapped in quotes the transcript did not have are unwrapped; the
dictation clean-up's output cap grows with the transcript. Transcripts are synthetic.
"""

import json

import pytest
from conftest import HEADERS, PCM, START, TOKEN
from starlette.testclient import TestClient
from test_correction_server import corrector, fake_lm  # noqa: F401 - the fixture

from chirp_server.app import create_app, short_dictation
from chirp_server.config import CorrectionConfig
from chirp_server.correction import (
    DICTATION_MAX_TOKENS,
    dictation_max_tokens,
    drop_short_period,
    unwrap_quotes,
)
from chirp_server.engine import FakeEngine
from chirp_server.engine.words import Word


@pytest.mark.parametrize(
    ("text", "expected"),
    [
        ("Hello.", "Hello"),
        ("Yes.", "Yes"),
        ("Thank you.", "Thank you"),
        ("Thank you. ", "Thank you "),
        ("Mr. Smith.", "Mr. Smith"),
        # Questions, exclamations, ellipses and abbreviations keep their marks.
        ("Really?", "Really?"),
        ("Thank you!", "Thank you!"),
        ("Well...", "Well..."),
        ("Wait…", "Wait…"),
        ("U.S.", "U.S."),
        ("e.g.", "e.g."),
        # Three words or more are a sentence: the full stop stays.
        ("Send it now.", "Send it now."),
        ("", ""),
        (".", "."),
        ("Hello", "Hello"),
    ],
)
def test_drop_short_period(text, expected):
    assert drop_short_period(text) == expected


def test_short_dictation_trims_the_last_word_timing_too():
    words = [Word("Thank", 0.0, 0.2, True), Word("you.", 0.2, 0.5, True)]
    text, trimmed = short_dictation("Thank you.", words)
    assert text == "Thank you"
    assert " ".join(word.text for word in trimmed) == text
    assert trimmed[-1].start == 0.2 and trimmed[-1].end == 0.5
    assert short_dictation("Send it now.", words) == ("Send it now.", words)
    assert short_dictation("Yes.", None) == ("Yes", None)


@pytest.mark.parametrize(
    ("raw", "answer", "expected"),
    [
        ("Thank you.", '"Thank you."', "Thank you."),
        ("thank you", "“Thank you.”", "Thank you."),
        ("thank you", "'Thank you.'", "Thank you."),
        # An echoed JSON string is decoded.
        ("first line new line second", '"First line\\nsecond"', "First line\nsecond"),
        # The speaker's own quotes stay.
        ('"quote" unquote', '"Quote" unquote', '"Quote" unquote'),
        ('he said "go"', '"He said "go""', '"He said "go""'),
        ("he said go", '"Hi," he said, "go"', '"Hi," he said, "go"'),
        ("plain", "Plain.", "Plain."),
        ("x", '"', '"'),
    ],
)
def test_unwrap_quotes(raw, answer, expected):
    assert unwrap_quotes(raw, answer) == expected


def test_dictation_max_tokens_grows_with_the_transcript():
    assert dictation_max_tokens("Thank you.") == DICTATION_MAX_TOKENS == 512
    # A minute or so of speech keeps the old cap.
    assert dictation_max_tokens("word " * 160) == 512
    # A longer transcript gets room for all of it, up to the helper's own 1024 limit.
    assert 512 < dictation_max_tokens("word " * 300) <= 1024
    assert dictation_max_tokens("word " * 5000) == 1024


async def test_clean_up_answer_in_quotes_is_unwrapped(fake_lm):  # noqa: F811
    fake_lm.reply = '"Thank you."'
    result = await corrector(fake_lm).process("Thank you.")
    assert result.text == "Thank you." and not result.corrected and result.error is None


async def test_long_dictation_asks_for_room(fake_lm):  # noqa: F811
    raw = "we should ship the new onboarding flow next week and tell the team " * 25
    fake_lm.reply = raw.strip().capitalize() + "."
    result = await corrector(fake_lm).process(raw)
    assert result.error is None and result.corrected
    assert fake_lm.requests[0]["body"]["max_tokens"] == dictation_max_tokens(raw) > 512
    short = await corrector(fake_lm).process("um send it")
    assert short.error in {None, "rejected"}
    assert fake_lm.requests[-1]["body"]["max_tokens"] == 512


def stream(client, start, pcm=PCM):
    with client.websocket_connect("/v1/stream", headers=HEADERS) as ws:
        ws.send_json(start)
        assert ws.receive_json()["type"] == "ready"
        ws.send_bytes(pcm)
        ws.send_json({"type": "stop"})
        messages = []
        while True:
            message = ws.receive_json()
            messages.append(message)
            if message["type"] in {"final", "error"}:
                return messages


@pytest.mark.parametrize("spoken", ["Hello.", "Yes.", "Thank you."])
def test_single_word_dictation_final_has_no_full_stop(settings, spoken):
    with TestClient(create_app(settings, FakeEngine(spoken), TOKEN)) as client:
        result = stream(client, {**START, "word_timings": True})[-1]
    expected = spoken[:-1]
    assert result["text"] == result["raw"] == expected
    assert " ".join(word["text"] for word in result["words"]) == expected


def test_questions_and_sentences_keep_their_marks(settings):
    for spoken in ["Really?", "Send it to the team now."]:
        with TestClient(create_app(settings, FakeEngine(spoken), TOKEN)) as client:
            assert stream(client, START)[-1]["text"] == spoken


def test_live_notes_segments_keep_their_full_stop(settings):
    with TestClient(create_app(settings, FakeEngine("Okay."), TOKEN)) as client:
        result = stream(client, {**START, "correction_profile": "live_notes"})[-1]
    assert result["text"] == result["raw"] == "Okay."


def test_clean_up_cannot_put_the_full_stop_back(settings, fake_lm):  # noqa: F811
    settings.correction = CorrectionConfig(
        enabled=True, base_url=fake_lm.url, model="test-7b-instruct", timeout=5.0
    )
    fake_lm.reply = '"Thank you."'
    with TestClient(create_app(settings, FakeEngine("Thank you."), TOKEN)) as client:
        messages = stream(client, {**START, "correction": True})
    correcting, result = messages[-2], messages[-1]
    assert correcting["type"] == "correcting" and correcting["raw"] == "Thank you"
    # The model saw the raw text without its full stop.
    sent = fake_lm.requests[0]["body"]["messages"][1]["content"]
    assert json.loads(sent.split("Transcript JSON: ", 1)[1]) == "Thank you"
    assert result["text"] == result["raw"] == "Thank you"
    assert result["corrected"] is False and result["correction_error"] is None


def test_long_audio_final_is_complete(settings):
    """A long utterance (a 90 s rolling segment's worth of text) comes back whole."""
    spoken = "We should ship the new onboarding flow next week and tell the team. " * 30
    pcm = PCM * 20
    with TestClient(create_app(settings, FakeEngine(spoken.strip()), TOKEN)) as client:
        result = stream(client, {**START, "word_timings": True}, pcm)[-1]
    assert result["text"] == spoken.strip()
    assert len(result["words"]) == len(spoken.split())
