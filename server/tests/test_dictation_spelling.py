"""Synthetic spelling cases for the ordered Transcribe guard."""

from pathlib import Path

import httpx
import pytest
from conftest import HEADERS, PCM, START, TOKEN
from starlette.testclient import TestClient
from test_protocol import final

from chirp_server.app import create_app
from chirp_server.cleanup_eval import load_cases, score
from chirp_server.cleanup_models import DEFAULT_MODEL, discover
from chirp_server.config import CorrectionConfig
from chirp_server.correction import Corrector, rejected
from chirp_server.dictation_spelling import SPELLING_RULE
from chirp_server.engine import FakeEngine
from chirp_server.profiles import BUILTINS, LIVE_NOTES, MAX_PROMPT_CHARS, system_prompt


@pytest.mark.parametrize(
    "raw,clean",
    [
        ("send it to Smith S M I T H", "Send it to Smith."),
        ("Send it to Smith, S M I T H, before lunch.", "Send it to Smith before lunch."),
        ("my name is Z A R A", "My name is Zara."),
        ("my name is Z A R A, and I'm early", "My name is Zara, and I'm early."),
        ("The surname is É L I S E.", "The surname is Élise."),
        ("The word is O R C H I D.", "The word is orchid."),
        ("Um, choose velvet V E L V E T this time.", "Choose velvet this time."),
        (
            "My name is Z A R A, and the word is V E L V E T.",
            "My name is Zara, and the word is velvet.",
        ),
        (
            "My name is Z A R A, and the word is V E L V E T.",
            "My name is Z A R A, and the word is velvet.",
        ),
        (
            "My name is Z A R A, and the word is V E L V E T.",
            "My name is Zara, and the word is V E L V E T.",
        ),
        (
            "I didn't write a note but my name is Z A R A.",
            "I didn't write a note, but my name is Zara.",
        ),
        (
            '"Read that first." My name is Z A R A.',
            '"Read that first." My name is Zara.',
        ),
    ],
)
def test_spelling_is_one_exact_optional_edit(raw, clean):
    assert not rejected(raw, clean, "stop", BUILTINS["default"])
    assert not rejected(raw, raw, "stop", BUILTINS["default"])


@pytest.mark.parametrize(
    "raw,clean",
    [
        ("Send it to Smith S M I T H.", "Send it to Smyth."),
        ("Send it to Smith S M Y T H.", "Send it to Smith."),
        ("My name is S M I T H.", "My name is Smyth."),
        ("The surname is É L I S E.", "The surname is Elise."),
        ("I wrote S M I T H.", "I wrote Smith."),
        ("My name is B O.", "My name is Bo."),
        ("My name is I.", "My name is Yi."),
        ("I went, I went to the store.", "I went to the store."),
        ("I do not know. The word is P E A R.", "The word is pear."),
        ("It is blue and the word is O R C H I D.", "The word is orchid and it is blue."),
        ("My name is Z A R A.", "My name is Zara Reeve."),
        ("My name is Z A R A I teach.", "My name is Zarai teach."),
        ("My name is Z A R A I teach.", "My name is Zara. I teach."),
        ("The word is T A G a thousand times.", "The word is taga thousand times."),
        ("The word is C, A, T.", "The word is cat."),
        ("The word is C\nA\nT.", "The word is cat."),
        ("Read the literal list cat C A T.", "Read the literal list cat."),
        ('My name is "Z A R A".', 'My name is "Zara".'),
        ("My name is ‘Z A R A’.", "My name is ‘Zara’."),
        ("My name is 'Z A R A'.", "My name is 'Zara'."),
        ("The example says `My name is Z A R A`.", "The example says `My name is Zara`."),
        ("Quote. My name is Z A R A. Unquote.", "Quote. My name is Zara. Unquote."),
        ("Check the A P I docs.", "Check the API docs."),
        ("I called it api A P I.", "I called it api."),
        ("I said ABC A B C.", "I said ABC."),
        ("The word is U R L.", "The word is URL."),
        ("The word is Q X Z.", "The word is Qxz."),
        ("The username is Z A R A.", "The username is Zara."),
        ("The branch name is Z A R A.", "The branch name is Zara."),
        ("The case name is Z A R A.", "The case name is Zara."),
        ("The filename is report R E P O R T.", "The filename is report."),
        ("Create file alpha A L P H A.", "Create file alpha."),
        ("It's @Smith S M I T H.", "It's @Smith."),
        ("The word is O R C H I D.txt.", "The word is orchid.txt."),
        ("My name is Z A R A dot org.", "My name is Zara dot org."),
        ("Send it to Smith. S M I T H.", "Send it to Smith."),
        ("Send it to Smith S M I T H.", "Send it to Smith Smith."),
    ],
)
def test_ambiguous_or_changed_spelling_is_rejected(raw, clean):
    assert rejected(raw, clean, "stop", BUILTINS["default"])


@pytest.mark.parametrize("profile", [BUILTINS["code"], BUILTINS["custom"], LIVE_NOTES])
def test_non_transcribe_guards_do_not_license_spelling(profile):
    assert rejected("My name is Z A R A.", "My name is Zara.", "stop", profile)


@pytest.mark.parametrize(
    "profile,raw,spell",
    [
        ("default", "My name is Z A R A.", True),
        ("chat", "Send it to Smith S M I T H.", True),
        ("email", "The word is O R C H I D.", True),
        ("default", "Send it to Smith.", False),
        ("default", "Check the A P I docs.", False),
        ("code", "My name is Z A R A.", False),
        ("custom", "My name is Z A R A.", False),
    ],
)
async def test_spelling_prompt_is_added_only_on_eligible_dictation(
    profile, raw, spell, monkeypatch
):
    corrector = Corrector(CorrectionConfig(mode="endpoint"))
    prompts = []

    async def complete(system, *args, **kwargs):
        prompts.append(system)
        return raw, "stop"

    monkeypatch.setattr(corrector, "complete", complete)
    await corrector.process(raw, profile)
    style = BUILTINS[profile]
    baseline = system_prompt(style)
    assert prompts == [baseline + "\n\n" + SPELLING_RULE if spell else baseline]
    assert len(style.prompt) + len(SPELLING_RULE) <= MAX_PROMPT_CHARS


def test_stream_only_collapses_clean_text_and_keeps_raw(settings, speakers):
    raw = "send it to Smith S M I T H"

    def handle(_):
        return httpx.Response(
            200,
            json={
                "choices": [{"message": {"content": "Send it to Smith."}, "finish_reason": "stop"}]
            },
        )

    settings.correction = CorrectionConfig(mode="endpoint")
    corrector = Corrector(settings.correction, httpx.MockTransport(handle))
    app = create_app(settings, FakeEngine(raw), TOKEN, corrector, speakers)
    with TestClient(app) as client, client.websocket_connect("/v1/stream", headers=HEADERS) as ws:
        ws.send_json({**START, "correction": True})
        assert ws.receive_json()["type"] == "ready"
        ws.send_bytes(PCM)
        ws.send_json({"type": "stop"})
        payload = final(ws)
    assert payload["raw"] == raw and payload["text"] == "Send it to Smith."
    assert payload["corrected"] and payload["correction_error"] is None


@pytest.mark.model
async def test_cached_qwen_spelling_cases():
    try:
        discover(DEFAULT_MODEL)
    except ValueError:
        pytest.skip("cached default cleanup weights missing")
    cases = load_cases(Path(__file__).with_name("cleanup_eval.jsonl"))
    corrector = Corrector(CorrectionConfig(mode="managed", model=DEFAULT_MODEL, timeout=120))
    try:
        for case in cases:
            if case["id"].startswith("spelled-"):
                result = await corrector.process(case["raw"], case.get("profile", "default"))
                assert score(case, result.text).passed, (case["id"], result.error)
    finally:
        await corrector.close()
