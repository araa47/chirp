"""MLX Parakeet runs at fp16 by default (server.toml or --precision opts back to fp32) and
hands its buffer cache back after each final."""

import sys
from types import SimpleNamespace

import numpy as np
import pytest

from chirp_server import app, cli
from chirp_server.config import Settings
from chirp_server.engine.mlx import ParakeetMLX


def test_fp16_is_the_default(tmp_path):
    assert Settings().precision == "float16"
    assert Settings.read(tmp_path / "server.toml").precision == "float16"
    assert ParakeetMLX().precision == "float16"


def test_config_opts_back_to_fp32(tmp_path):
    path = tmp_path / "server.toml"
    path.write_text('precision = "float32"\n')
    assert Settings.read(path).precision == "float32"


@pytest.mark.parametrize("value", ['"fp16"', '"float64"', "16", "true"])
def test_config_rejects_unknown_precision(tmp_path, value):
    path = tmp_path / "server.toml"
    path.write_text(f"precision = {value}\n")
    with pytest.raises(ValueError, match="precision"):
        Settings.read(path)


@pytest.mark.parametrize(
    ("toml", "flags", "expected"),
    [
        ("", [], "float16"),
        ('precision = "float32"\n', [], "float32"),
        ("", ["--precision", "float32"], "float32"),
        ('precision = "float32"\n', ["--precision", "bfloat16"], "bfloat16"),
    ],
)
def test_flag_wins_and_omitting_it_keeps_the_config(tmp_path, monkeypatch, toml, flags, expected):
    monkeypatch.setattr(cli.Path, "home", lambda: tmp_path)
    path = tmp_path / "server.toml"
    path.write_text(toml)
    captured = []
    monkeypatch.setattr(app, "create_app", lambda settings: captured.append(settings))
    monkeypatch.setattr(app, "accept_prefix", lambda application, prefix: application)
    monkeypatch.setattr("uvicorn.run", lambda *args, **kwargs: None)
    monkeypatch.setattr(
        sys, "argv", ["chirp-server", "--config", str(path), "--engine", "mlx", *flags]
    )
    cli.main()
    assert captured[0].precision == expected


def test_cli_rejects_unknown_precision():
    with pytest.raises(SystemExit) as result:
        cli.parser().parse_args(["--precision", "fp16"])
    assert result.value.code == 2


def test_finals_hand_mlx_buffers_back(monkeypatch):
    """A final (or a failed one) clears MLX's buffer cache; previews leave it to reuse."""
    engine = ParakeetMLX()
    cleared = []
    engine.mx = SimpleNamespace(clear_cache=lambda: cleared.append(1))
    monkeypatch.setattr(engine, "decode", lambda pcm: None)
    assert engine.transcribe_timed(np.ones(16000, np.float32)).text == ""
    assert cleared == [1]

    def broken(pcm):
        raise RuntimeError("decode failed")

    monkeypatch.setattr(engine, "decode", broken)
    with pytest.raises(RuntimeError):
        engine.transcribe(np.ones(16000, np.float32))
    assert cleared == [1, 1]
