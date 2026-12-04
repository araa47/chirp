"""The measured speech gate and Granite's existing Chirp protocol surface."""

import hashlib
import io
import logging
import sys
from pathlib import Path
from threading import get_ident
from types import SimpleNamespace

import numpy as np
import pytest
from conftest import HEADERS, PCM, START, TOKEN, use_home
from starlette.testclient import TestClient
from test_protocol import final

from chirp_server import app, cli, model_catalog
from chirp_server.audio import MAX_SECONDS, RATE
from chirp_server.engine import granite, granite_models, sensevoice_models
from chirp_server.profiles import LIVE_NOTES_ID
from chirp_server.speakers import NoteSpeakers, Span

TEXT = "Synthetic granite transcript."


@pytest.fixture
def native(monkeypatch, tmp_path):
    calls = []
    detector = SimpleNamespace()
    config = SimpleNamespace(silero_vad=SimpleNamespace(window_size=512, threshold=0.5))

    class Vad:
        def __init__(self, options, buffer_size_in_seconds):
            calls.append(("vad", get_ident()))
            assert vars(options) == {"silero_vad": config.silero_vad, "sample_rate": RATE}
            assert vars(options.silero_vad) == {
                "window_size": 512,
                "threshold": 0.5,
                "min_speech_duration": 0.10,
                "model": str(tmp_path / granite_models.VAD_FILENAME),
            }
            assert buffer_size_in_seconds == 125

        def reset(self):
            calls.append(("reset", get_ident()))
            self.present = False

        def accept_waveform(self, pcm):
            calls.append(("detect", get_ident()))
            assert len(pcm) % 512 == 0
            detector.pcm = pcm
            self.present = bool(np.any(pcm))

        def flush(self):
            calls.append(("flush", get_ident()))

        def empty(self):
            assert calls[-1][0] == "flush"
            return not self.present

    class Model:
        def __init__(self, path):
            calls.append(("load", get_ident()))
            assert path == str(tmp_path / granite_models.FILENAME)

        def session(self):
            calls.append(("session", get_ident()))
            return SimpleNamespace(run=self.run)

        def run(self, pcm):
            calls.append(("decode", get_ident()))
            detector.decoded = pcm
            return SimpleNamespace(text=f" {TEXT} ")

        def close(self):
            calls.append(("close", get_ident()))

    def silence_logs(handler):
        assert handler is None

    sherpa = SimpleNamespace(VadModelConfig=lambda: config, VoiceActivityDetector=Vad)
    transcribe = SimpleNamespace(Model=Model, set_log_callback=silence_logs)
    monkeypatch.setattr(granite, "discover", lambda _: tmp_path)
    monkeypatch.setattr(granite, "runtime", lambda: (sherpa, transcribe))
    return calls, detector


def test_long_final_runs_once_on_original_pcm_with_detector_only_padding(native):
    calls, detector = native
    engine = granite.Granite()
    engine.load()
    stream = engine.open_stream()
    long_audio = np.zeros(MAX_SECONDS * RATE - 1, dtype=np.float32)
    long_audio[RATE] = long_audio[-1] = 0.5
    stream.buffer(long_audio[:RATE])
    stream.buffer(long_audio[RATE:])
    transcript = stream.finish()
    assert (transcript.text, transcript.words) == (TEXT, None)
    np.testing.assert_array_equal(detector.decoded, long_audio)
    np.testing.assert_array_equal(detector.pcm[:-1], long_audio)
    assert detector.pcm[-1] == 0
    assert [call for call, _ in calls].count("decode") == 1
    assert engine.transcribe(np.zeros(RATE, dtype=np.float32)) == ""
    assert [call for call, _ in calls].count("decode") == 1
    engine.close()


def test_socket_partials_cancel_and_live_notes_untimed_fallback(settings, speakers, native, caplog):
    calls, detector = native
    settings.engine = "granite"
    settings.idle_seconds = 2
    caplog.set_level(logging.INFO, logger="chirp")

    async def spans(session, pcm):
        assert session == "notes-granite-1234" and pcm == PCM
        return NoteSpeakers(), [Span(0, 0, 0.1), Span(1, 0.1, 0.5)]

    speakers.spans = spans
    with TestClient(app.create_app(settings, token=TOKEN, speakers=speakers)) as client:
        health = client.get("/v1/health", headers=HEADERS).json()
        assert health["speech_model"] == granite_models.MODEL_ID
        assert health["engine"] == granite.Granite.name
        with client.websocket_connect("/v1/stream", headers=HEADERS) as ws:
            ws.send_json({**START, "word_timings": True})
            assert ws.receive_json()["type"] == "ready"
            ws.send_bytes(PCM + b"\0\0")
            partial = ws.receive_json()
            assert partial == {"type": "partial", "seq": 1, "text": TEXT, "stable": ""}
            ws.send_json({"type": "cancel"})
            ws.send_json({**START, "word_timings": True})
            assert ws.receive_json()["type"] == "ready"
            ws.send_bytes(bytes(len(PCM)))
            ws.send_json({"type": "stop"})
            assert final(ws)["text"] == ""

        with client.websocket_connect("/v1/stream", headers=HEADERS) as ws:
            ws.send_json(
                {
                    **START,
                    "word_timings": True,
                    "correction_profile": LIVE_NOTES_ID,
                    "speakers": {"session": "notes-granite-1234"},
                }
            )
            assert ws.receive_json()["type"] == "ready"
            ws.send_bytes(PCM)
            ws.send_json({"type": "stop"})
            result = final(ws)
            assert result["text"] == TEXT and "words" not in result
            (turn,) = result["speakers"]["turns"]
            assert turn["approximate"] and turn["speaker"] == 1 and turn["text"] == TEXT
            assert (turn["start"], turn["end"]) == (0.0, 0.5)
    assert len(detector.decoded) == len(PCM) // 2
    assert calls[-1][0] == "close"
    assert len({thread for _, thread in calls}) == 1
    assert not settings.debug_dir.exists()
    assert TEXT not in caplog.text


def test_explicit_fetch_verifies_and_repairs_both_assets(tmp_path, monkeypatch):
    import huggingface_hub

    model, vad = b"synthetic granite", b"synthetic silero"
    calls = []

    def download(repo, filename, *, revision, local_dir):
        assert (repo, filename, revision) == (
            granite_models.REPOSITORY,
            granite_models.FILENAME,
            granite_models.REVISION,
        )
        staged = Path(local_dir) / filename
        staged.write_bytes(calls[-1] if calls else b"tampered")
        return staged

    monkeypatch.setattr(granite_models, "supports_mlx", lambda: True)
    monkeypatch.setattr(granite_models, "model_root", lambda: tmp_path)
    monkeypatch.setattr(granite_models, "SHA256", hashlib.sha256(model).hexdigest())
    monkeypatch.setattr(granite_models, "VAD_SHA256", hashlib.sha256(vad).hexdigest())
    monkeypatch.setattr(sensevoice_models, "VAD_SHA256", granite_models.VAD_SHA256)
    monkeypatch.setattr(sensevoice_models, "urlopen", lambda *_a, **_kw: io.BytesIO(vad))
    monkeypatch.setattr(huggingface_hub, "hf_hub_download", download)

    directory = tmp_path / granite_models.MODEL_ID
    directory.mkdir()
    installed = directory / granite_models.FILENAME
    installed.write_bytes(b"previous")
    with pytest.raises(ValueError, match="checksum mismatch"):
        granite_models.discover()
    with pytest.raises(ValueError, match="checksum mismatch"):
        granite_models.fetch()
    assert installed.read_bytes() == b"previous"
    assert not list(directory.glob(".granite-*"))
    calls.append(model)
    assert granite_models.fetch() == granite_models.discover() == directory

    def offline(*_args, **_kwargs):
        pytest.fail("verified assets need no download")

    monkeypatch.setattr(huggingface_hub, "hf_hub_download", offline)
    monkeypatch.setattr(sensevoice_models, "urlopen", offline)
    assert granite_models.fetch() == granite_models.discover() == directory
    monkeypatch.setattr(granite_models, "supports_mlx", lambda: False)
    with pytest.raises(ValueError, match="Apple Silicon"):
        granite_models.discover()


def test_cli_engine_override_and_rollback_are_transient(tmp_path, monkeypatch):
    import uvicorn

    use_home(monkeypatch, tmp_path)
    model_dir = tmp_path / "parakeet"

    def select(settings):
        settings.model_dir = model_dir

    captured = []
    monkeypatch.setattr(model_catalog, "apply_settings", select)
    monkeypatch.setattr(app, "create_app", captured.append)
    monkeypatch.setattr(app, "accept_prefix", lambda app, prefix: app)
    monkeypatch.setattr(uvicorn, "run", lambda *_args, **_kwargs: None)
    config = tmp_path / "server.toml"
    config.write_text('engine = "mlx"\n')
    for args, expected in (
        (["--engine", "granite"], ("granite", None)),
        (["--engine", "granite", "--model-dir", str(tmp_path)], ("granite", tmp_path)),
        (["--engine", "mlx"], ("mlx", model_dir)),
        ([], ("mlx", model_dir)),
    ):
        monkeypatch.setattr(sys, "argv", ["chirp-server", "--config", str(config), *args])
        cli.main()
        assert (captured[-1].engine, captured[-1].model_dir) == expected
    assert config.read_text() == 'engine = "mlx"\n'
