"""Explicit acquisition and offline verification of the measured Granite artifacts."""

import os
from pathlib import Path
from tempfile import TemporaryDirectory

from chirp_server.platforms import supports_mlx

from .models import model_root
from .sensevoice_models import VAD_SHA256, fetch_vad, matches_sha256

MODEL_ID = "granite-speech-5.0-470m-turboctc-q8"
REPOSITORY = "handy-computer/granite-speech-5.0-470m-turboctc-gguf"
REVISION = "0cf5be9f4bcd479989e6a24d142094d34d552daa"
FILENAME = "granite-speech-5.0-470m-turboctc-Q8_0.gguf"
SHA256 = "0408fe0b33be19af5be423d8ba6b43768608b6f065e1ac97b78c84b55c140738"
VAD_FILENAME = "silero_vad.onnx"
FETCH_COMMAND = "chirp-server model fetch --engine granite"


def require_platform():
    if not supports_mlx():
        raise ValueError("Granite requires native Apple Silicon macOS")


def discover(explicit: Path | None = None) -> Path:
    require_platform()
    directory = explicit if explicit is not None else model_root() / MODEL_ID
    if not matches_sha256(directory / FILENAME, SHA256) or not matches_sha256(
        directory / VAD_FILENAME, VAD_SHA256
    ):
        raise ValueError(f"Granite assets missing or checksum mismatch; run {FETCH_COMMAND}")
    return directory


def fetch() -> Path:
    require_platform()
    from huggingface_hub import hf_hub_download

    directory = model_root() / MODEL_ID
    directory.mkdir(parents=True, exist_ok=True)
    target = directory / FILENAME
    if not matches_sha256(target, SHA256):
        # Granite memory-maps the GGUF. Publish by rename, including on repair.
        with TemporaryDirectory(prefix=".granite-", dir=directory) as staging:
            staged = Path(
                hf_hub_download(REPOSITORY, FILENAME, revision=REVISION, local_dir=staging)
            )
            if not matches_sha256(staged, SHA256):
                raise ValueError("Granite GGUF checksum mismatch; model was not installed")
            os.replace(staged, target)
    fetch_vad(directory)
    return directory
