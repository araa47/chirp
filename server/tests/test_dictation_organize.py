"""Synthetic tests for the explicit dictation mode and whole-recording endpoint."""

import asyncio
import json
import time

import httpx
import pytest
from conftest import HEADERS, PCM, START, TOKEN
from starlette.testclient import TestClient

from chirp_server.app import MAX_DICTATION_ORGANIZE_CHARS, create_app
from chirp_server.audio import MAX_PCM
from chirp_server.cleanup_models import DEFAULT_MODEL, discover
from chirp_server.config import CorrectionConfig
from chirp_server.correction import WORD, Corrector, rewrite_source
from chirp_server.engine import FakeEngine
from chirp_server.profiles import (
    DICTATION_FIDELITY_PROMPT,
    DICTATION_REWRITE,
    DICTATION_REWRITE_ID,
    MAX_PROMPT_CHARS,
)

RAW = (
    "Um, I checked the intake log. Uh, I bought twelve blue folders in June. "
    "I did not open Maya's backup. Um, I started the sync in order to check the queue. "
    "I checked the intake log. I checked the intake log."
)
REWRITTEN = (
    "I purchased twelve blue folders in June. I verified the intake log. "
    "I did not open Maya's backup. I began the sync to verify the queue. I verified the intake log."
)
TRANSCRIBED = RAW.replace("Um, ", "").replace("Uh, ", "")
TEST_AUDIO_BYTES = len(PCM)
VERIFIED = '{"facts":true,"roles":true,"intent":true,"coverage":true}'
UNFAITHFUL = '{"facts":false,"roles":false,"intent":false,"coverage":false}'
NATURAL_DICTATIONS = [
    (
        "Um, about the staging rollout, I was going to say we should go today, but actually "
        "what I mean is I think it's better to hold off. The backup hasn't finished, and I "
        "don't want to touch production until it does. Oh, and Maya already checked staging. "
        "That's done, Maya checked it.",
        ("maya", "staging", "backup", "production"),
    ),
    (
        "Hey, about the library shelves, um, I'm thinking, so maybe we could move the tall "
        "shelves away from the front window. People have to squint at the labels in that "
        "corner after lunch, when the light drops. Oh, and as for the bench by the door, "
        "that should stay where it is. Can we try a new layout before we order anything?",
        ("window", "after lunch", "labels", "bench", "door", "order", "?"),
    ),
]


def completion(text, finish="stop"):
    return httpx.Response(
        200, json={"choices": [{"message": {"content": text}, "finish_reason": finish}]}
    )


def connect(
    settings,
    speakers,
    raw=RAW,
    rewrite=REWRITTEN,
    transcribe=TRANSCRIBED,
    *,
    verdict=VERIFIED,
    **options,
):
    requests = []
    settings.correction = config = CorrectionConfig(mode="endpoint", **options)

    def handle(request):
        data = json.loads(request.content)
        requests.append(data)
        system = data["messages"][0]["content"]
        if system == DICTATION_FIDELITY_PROMPT:
            return completion(verdict)
        return completion(rewrite if "Rewrite the whole dictation" in system else transcribe)

    corrector = Corrector(config, httpx.MockTransport(handle))
    return create_app(settings, FakeEngine(raw), TOKEN, corrector, speakers), requests


def stop_stream(client, start, stop, *, audio_bytes=TEST_AUDIO_BYTES):
    with client.websocket_connect("/v1/stream", headers=HEADERS) as ws:
        ws.send_json(START | {"correction": True} | start)
        first = ws.receive_json()
        if first["type"] != "ready":
            return None, first
        for offset in range(0, audio_bytes, len(PCM)):
            ws.send_bytes(PCM[: min(len(PCM), audio_bytes - offset)])
        ws.send_json({"type": "stop"} | stop)
        correcting = None
        while True:
            message = ws.receive_json()
            if message["type"] == "correcting":
                correcting = message
            elif message["type"] in {"final", "error"}:
                return correcting, message


@pytest.mark.parametrize(
    "start,stop,expected,profile,mode",
    [
        ({}, {}, TRANSCRIBED, "default", None),
        ({"cleanup_mode": "auto"}, {}, TRANSCRIBED, "default", "literal"),
        ({"cleanup_mode": "literal"}, {}, TRANSCRIBED, "default", "literal"),
        ({"cleanup_mode": "organize"}, {}, REWRITTEN, DICTATION_REWRITE_ID, "organize"),
        (
            {"cleanup_mode": "literal"},
            {"cleanup_mode": "organize"},
            REWRITTEN,
            DICTATION_REWRITE_ID,
            "organize",
        ),
        (
            {"cleanup_mode": "organize"},
            {"cleanup_mode": "literal"},
            TRANSCRIBED,
            "default",
            "literal",
        ),
        ({"cleanup_mode": "organize"}, {"cleanup_mode": "auto"}, TRANSCRIBED, "default", "literal"),
        (
            {"correction": False},
            {"cleanup_mode": "organize", "correction": True},
            REWRITTEN,
            DICTATION_REWRITE_ID,
            "organize",
        ),
        ({"correction": False}, {"cleanup_mode": "organize"}, RAW, None, None),
        ({"correction": False, "cleanup_mode": "organize"}, {"correction": True}, RAW, None, None),
        ({"cleanup_mode": "organize"}, {"correction": False}, RAW, None, None),
    ],
)
def test_stream_modes(settings, speakers, start, stop, expected, profile, mode):
    app, requests = connect(settings, speakers)
    with TestClient(app) as client:
        correcting, final = stop_stream(client, start, stop)
    assert (correcting and correcting["profile"]) == profile
    assert final["raw"] == RAW and final["text"] == expected
    assert final["correction_error"] is None and final.get("cleanup_mode") == mode
    assert final.get("profile") == (DICTATION_REWRITE_ID if mode == "organize" else None)
    assert len(requests) == int(profile is not None) + int(mode == "organize")


def test_stop_enabling_rewrite_prewarms_managed_cleanup(settings, speakers, monkeypatch):
    settings.correction = CorrectionConfig(mode="managed")
    corrector = Corrector(settings.correction)
    calls = []

    async def complete(system, *args, **kwargs):
        calls.append("complete")
        return (VERIFIED if system == DICTATION_FIDELITY_PROMPT else REWRITTEN), "stop"

    monkeypatch.setattr(corrector.managed, "prewarm", lambda: calls.append("prewarm"))
    monkeypatch.setattr(corrector, "complete", complete)
    app = create_app(settings, FakeEngine(RAW), TOKEN, corrector, speakers)
    with TestClient(app) as client, client.websocket_connect("/v1/stream", headers=HEADERS) as ws:
        ws.send_json(START)
        assert ws.receive_json()["type"] == "ready"
        assert calls == []
        ws.send_bytes(PCM)
        ws.send_json({"type": "stop", "cleanup_mode": "organize", "correction": True})
        while (final := ws.receive_json())["type"] not in {"final", "error"}:
            pass
        assert final["text"] == REWRITTEN
    assert calls == ["prewarm", "complete", "complete"]


@pytest.mark.parametrize("bad", ["summary", 1, [], None])
@pytest.mark.parametrize("stage", ["start", "stop"])
def test_invalid_cleanup_mode(client, bad, stage):
    fields = {"cleanup_mode": bad}
    _, error = stop_stream(
        client, fields if stage == "start" else {}, fields if stage == "stop" else {}
    )
    assert error["type"] == "error" and error["code"] == "bad_request"


def test_long_chat_is_transcribe(settings, speakers):
    raw = RAW + " I also sent the release notes to Maya." * 12
    app, requests = connect(settings, speakers, raw, transcribe=REWRITTEN)
    with TestClient(app) as client:
        correcting, final = stop_stream(
            client, {"correction_profile": "chat"}, {}, audio_bytes=MAX_PCM
        )
    assert final["timings_ms"]["audio"] == 120_000
    assert correcting["profile"] == "chat" and len(requests) == 1
    assert final["text"] == final["raw"] == raw and final["correction_error"] == "rejected"


@pytest.mark.parametrize("profile", ["notes", "custom", "legacy"])
def test_dictation_styles_do_not_turn_spoken_lists_into_bullets(settings, speakers, profile):
    raw = "um first pack socks then pack shoes"
    app, _ = connect(
        settings,
        speakers,
        raw,
        transcribe="- First pack socks\n- Then pack shoes",
        profiles={"legacy": {"rewrites": True, "prompt": "Make a list."}},
    )
    with TestClient(app) as client:
        correcting, final = stop_stream(client, {"correction_profile": profile}, {})
    assert correcting["profile"] == profile
    assert final["text"] == raw and final["correction_error"] == "rejected"


def test_live_notes_guard_is_unchanged(settings, speakers):
    raw = "Um, I think the export is, uh, kind of slow."
    app, _ = connect(settings, speakers, raw, transcribe="I think the export is slow.")
    with TestClient(app) as client:
        correcting, final = stop_stream(
            client, {"correction_profile": "live_notes", "cleanup_mode": "organize"}, {}
        )
    assert correcting["profile"] == "live_notes"
    assert final["text"] == "I think the export is slow." and "cleanup_mode" not in final


def test_rewrite_profile_is_reserved_and_hidden(settings, speakers):
    assert len(DICTATION_REWRITE.prompt) <= MAX_PROMPT_CHARS
    with pytest.raises(ValueError, match="Reserved"):
        CorrectionConfig(profiles={DICTATION_REWRITE_ID: {}})
    app, _ = connect(settings, speakers)
    with TestClient(app) as client:
        for path, key in (
            ("/v1/correction/profiles", "profiles"),
            ("/v1/health", "correction_profiles"),
        ):
            assert DICTATION_REWRITE_ID not in {
                p["id"] for p in client.get(path, headers=HEADERS).json()[key]
            }
        _, error = stop_stream(client, {"correction_profile": DICTATION_REWRITE_ID}, {})
    assert error["code"] == "bad_audio"


@pytest.mark.parametrize(
    "change,verified",
    [
        (("Maya", "Ava"), False),
        (("twelve", "twenty"), False),
        (("June", "July"), False),
        (("not open", "open"), False),
        (("blue folders", "red folders"), True),
        (("I began", "We began"), True),
        (("I verified the intake log.", ""), True),
    ],
)
def test_rewrite_fabrication_and_lost_clauses_fall_back(settings, speakers, change, verified):
    app, requests = connect(
        settings, speakers, rewrite=REWRITTEN.replace(*change), verdict=UNFAITHFUL
    )
    with TestClient(app) as client:
        _, final = stop_stream(client, {"cleanup_mode": "organize"}, {})
    assert final["cleanup_mode"] == "literal" and final["profile"] == DICTATION_REWRITE_ID
    assert final["text"] == TRANSCRIBED and final["correction_error"] == "rejected"
    assert len(requests) == 2 + int(verified)


@pytest.mark.parametrize(
    "raw,text,finish",
    [
        ("What happened with the tests?", "The tests failed.", "stop"),
        ("Can I check the log?", "I can check the log.", "stop"),
        ("Um use `A+2` at https://example.test.", "Use `A+3` at https://example.test.", "stop"),
        ("Um use `A+2` at https://example.test.", "Use `A+2`.", "stop"),
        ("Um, send the report by 12:30.", "Send the report by 12.", "stop"),
        ("Um, save 10% of the budget.", "Save 10 of the budget.", "stop"),
        ("Um, set x to -5.", "Set x to 5.", "stop"),
        ("Um, check parseConfig now.", "Check parseconfig now.", "stop"),
        ("I checked.", "I verified the results. " * 10, "stop"),
        ("Is the test ready?", "Certainly, it is ready.", "stop"),
        (RAW, REWRITTEN, "length"),
    ],
)
def test_rewrite_guard_rejects_answer_literals_expansion_and_truncation(raw, text, finish):
    assert rewrite_source(raw, text, finish) is None


def test_bounded_growth_allows_connective_words():
    raw = "I checked the latch. It is still loose."
    assert rewrite_source(raw, "I checked the latch and found it was still loose.", "stop") == raw


@pytest.mark.parametrize("valid", [True, False])
def test_same_actor_can_merge_but_changed_actor_is_rejected(settings, speakers, valid):
    raw = "Um, I bought pears. I checked the list. Maya closed the door."
    merged = "I bought pears and checked the list. Maya closed the door."
    changed_actor = "I bought pears. Maya checked the list and closed the door."
    candidate = merged if valid else changed_actor
    app, requests = connect(
        settings,
        speakers,
        raw,
        candidate,
        transcribe=raw[4:],
        verdict=VERIFIED if valid else UNFAITHFUL,
    )
    with TestClient(app) as client:
        response = client.post("/v1/dictation/organize", headers=HEADERS, json={"raw": raw})
    result = response.json()
    assert result["text"] == (merged if valid else raw[4:])
    assert result["correction_error"] == (None if valid else "rejected")
    review = json.loads(requests[1]["messages"][1]["content"])
    assert review == {"source": raw, "candidate": candidate}


@pytest.mark.parametrize("fallback_succeeds", [False, True])
@pytest.mark.parametrize("timeout_phase", ["generation", "fidelity"])
async def test_rewrite_timeout_reserves_transcribe_time(
    monkeypatch, fallback_succeeds, timeout_phase
):
    config = CorrectionConfig(mode="endpoint", timeout=1, dictation_organize_timeout=0.2)
    corrector = Corrector(config)
    calls = []

    async def complete(system, *args, priority="correction", **kwargs):
        phase = "transcribe"
        if priority == "dictation_organize":
            phase = "fidelity" if system == DICTATION_FIDELITY_PROMPT else "generation"
        calls.append(phase)
        if phase == timeout_phase or (phase == "transcribe" and not fallback_succeeds):
            await asyncio.sleep(60)
        return (REWRITTEN if phase == "generation" else TRANSCRIBED), "stop"

    monkeypatch.setattr(corrector, "complete", complete)
    started = time.monotonic()
    result = await asyncio.wait_for(corrector.organize(RAW), timeout=0.8)
    assert time.monotonic() - started < 0.8
    assert result.text == (TRANSCRIBED if fallback_succeeds else RAW) and result.error == "timeout"
    assert calls == (
        ["generation", "fidelity"] if timeout_phase == "fidelity" else ["generation"]
    ) + ["transcribe"]


@pytest.mark.parametrize(
    "verdict",
    [
        "yes",
        "{}",
        VERIFIED.replace("true", "1"),
        VERIFIED.replace("true", "false", 1),
        '{"facts":false,' + VERIFIED[1:],
    ],
)
def test_inconclusive_fidelity_verdict_falls_back(settings, speakers, verdict):
    app, requests = connect(settings, speakers, verdict=verdict)
    with TestClient(app) as client:
        _, final = stop_stream(client, {"cleanup_mode": "organize"}, {})
    assert final["text"] == TRANSCRIBED and final["correction_error"] == "rejected"
    assert len(requests) == 3


def test_organize_endpoint_metadata_only_and_no_engine_lease(settings, speakers, caplog):
    app, _ = connect(settings, speakers)
    caplog.set_level("INFO", logger="chirp")
    with TestClient(app) as client:
        with client.websocket_connect("/v1/stream", headers=HEADERS) as ws:
            ws.send_json(START)
            assert ws.receive_json()["type"] == "ready" and app.state.worker.lease.locked()
            response = client.post("/v1/dictation/organize", headers=HEADERS, json={"raw": RAW})
            assert app.state.worker.lease.locked()
            assert response.status_code == 200
            assert response.json() == {
                "raw": RAW,
                "text": REWRITTEN,
                "corrected": True,
                "correction_error": None,
            }
    assert "dictation_organize chars=" in caplog.text
    records = settings.activity_path.read_text()
    assert '"dictation_organize"' in records
    assert all(
        snippet not in caplog.text and snippet not in records
        for snippet in ("intake log", "blue folders", "Maya")
    )


@pytest.mark.parametrize(
    "size", [6_001, MAX_DICTATION_ORGANIZE_CHARS, MAX_DICTATION_ORGANIZE_CHARS + 1]
)
def test_endpoint_limit_counts_unicode_code_points(settings, speakers, size):
    raw = "𐐨" * size
    app, requests = connect(settings, speakers, rewrite=raw, transcribe=raw)
    with TestClient(app) as client:
        response = client.post(
            "/v1/dictation/organize", headers=HEADERS, content=json.dumps({"raw": raw})
        )
    if size <= MAX_DICTATION_ORGANIZE_CHARS:
        assert response.status_code == 200
        assert response.json()["raw"] == raw and response.json()["text"] == raw
        assert len(requests) == 1
    else:
        assert response.status_code == 400 and response.json()["code"] == "dictation_too_long"
        assert not requests


def test_organize_joins_long_gappy_dictation_without_losing_clauses(settings, speakers):
    crate_numbers = range(1, 81)
    raw = " ".join(
        f"Um, I bought blue folders for crate {crate}. "
        f"Uh, I checked the intake log for crate {crate}."
        for crate in crate_numbers
    )
    rewritten = "\n".join(
        f"I verified the intake log for crate {crate}. I purchased blue folders for crate {crate}."
        for crate in reversed(crate_numbers)
    )
    assert len(raw) > 6_000
    app, requests = connect(settings, speakers, rewrite=rewritten)
    with TestClient(app) as client:
        response = client.post("/v1/dictation/organize", headers=HEADERS, json={"raw": raw})
    assert response.status_code == 200
    assert response.json() == {
        "raw": raw,
        "text": rewritten,
        "corrected": True,
        "correction_error": None,
    }
    assert requests[0]["max_tokens"] > 1024
    assert rewrite_source(raw, rewritten.replace("crate 80", "crate 89", 1), "stop") is None


def test_endpoint_validation_and_correction_off(client):
    path = "/v1/dictation/organize"
    assert client.post(path, json={"raw": RAW}).status_code == 401
    for body in ({}, {"raw": ""}, {"raw": "   "}, {"raw": 42}, {"raw": "\ud800"}):
        assert client.post(path, headers=HEADERS, content=json.dumps(body)).status_code == 400
    assert client.get("/v1/health").json() == {"ok": True}
    assert client.get("/v1/health", headers=HEADERS).json()["dictation_organize"] is True
    response = client.post(path, headers=HEADERS, json={"raw": RAW})
    assert response.status_code == 409 and response.json()["code"] == "correction_off"
    correcting, final = stop_stream(client, {"cleanup_mode": "organize"}, {})
    assert correcting is None and final["text"] == final["raw"] and "cleanup_mode" not in final


def test_rewrite_uses_learned_terms_and_leaves_raw_intact(settings, speakers):
    raw = "Um, I checked river key for errors and I bought twelve folders."
    rewrite = "I purchased twelve folders, and I verified RiverKey for errors."
    app, requests = connect(settings, speakers, raw, rewrite)
    with TestClient(app) as client:
        _, final = stop_stream(
            client,
            {
                "cleanup_mode": "organize",
                "learned": {"v": 1, "terms": [{"heard": ["river key"], "term": "RiverKey"}]},
            },
            {},
        )
    assert final["raw"] == raw and final["text"] == rewrite and final["correction_error"] is None
    assert "RiverKey" in requests[0]["messages"][0]["content"]


@pytest.mark.model
async def test_cached_qwen_rewrite_preserves_facts():
    try:
        discover(DEFAULT_MODEL)
    except ValueError:
        pytest.skip("cached default cleanup weights missing")
    config = CorrectionConfig(mode="managed", model=DEFAULT_MODEL)
    corrector = Corrector(config)
    try:
        for number, (raw, facts) in enumerate(NATURAL_DICTATIONS, 1):
            result = await corrector.organize(raw)
            assert result.corrected and result.error is None, (number, result.error)
            assert all(fact in result.text.casefold() for fact in facts), number
            assert len(result.text) < len(raw), number
            assert set(WORD.findall(result.text.casefold())) - set(WORD.findall(raw.casefold())), (
                number
            )

        raw = "Um, I checked the room and Maya moved the chairs. Maybe we could book the hall."
        for candidate in (
            "Maya checked the room, and I moved the chairs. Maybe we could book the hall.",
            "I checked the room and Maya moved the chairs. We will book the hall.",
            "I checked the room and moved the chairs. Maybe we could book the hall.",
            raw[4:] + " It is free.",
        ):
            deadline = asyncio.get_running_loop().time() + 10
            assert not await corrector.verify_rewrite(raw, candidate, deadline)
    finally:
        await corrector.close()
