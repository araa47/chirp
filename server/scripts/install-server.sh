#!/bin/bash
# Installs the Chirp server from a source directory into ~/Library/Application Support/Chirp/server.
# The one installer behind scripts/install-mac.sh (source: this checkout's server/) and Chirp.app's
# "Update Server" (source: Chirp.app/Contents/Resources/server, the server the app was built with).
#
#   install-server.sh SOURCE_DIR
#
# SOURCE_DIR holds pyproject.toml, uv.lock and src/chirp_server/. Needs `uv` on PATH. It copies only those, keeps the
# existing virtual environment and optional speech runtimes, runs a locked `uv sync`, and writes the
# identity the server reports in its health (see build-id.sh). It never downloads models and never touches the LaunchAgent or a running server.
set -euo pipefail
if [ $# -ne 1 ] || [ ! -f "$1/pyproject.toml" ] || [ ! -f "$1/uv.lock" ] || [ ! -d "$1/src/chirp_server" ]; then
  echo 'Usage: install-server.sh SOURCE_DIR (a folder with pyproject.toml, uv.lock and src/chirp_server)' >&2
  exit 64
fi
SOURCE=$(cd "$1" && pwd)
SERVER="$HOME/Library/Application Support/Chirp/server"
if ! command -v uv >/dev/null 2>&1; then
  echo 'Install uv first: https://docs.astral.sh/uv/getting-started/installation/' >&2
  exit 1
fi
# Copy only the server source and locked environment definition; preserve its venv.
mkdir -p "$SERVER"
cp "$SOURCE/pyproject.toml" "$SOURCE/uv.lock" "$SERVER/"
mkdir -p "$SERVER/src/chirp_server"
rsync -a --exclude __pycache__ --exclude BUILD_COMMIT "$SOURCE/src/chirp_server/" "$SERVER/src/chirp_server/"
# Keep installed optional speech runtimes across server updates.
EXTRA=
# Intel Macs use portable Parakeet; MLX wheels are installed only on arm64.
if [ "$(uname -m)" != arm64 ]; then
  EXTRA='--extra onnx --extra cleanup'
  # Under Rosetta an arm64 clang interprets -march=native as an Apple CPU even
  # when building x86_64. Use llama.cpp's portable x86 CPU flags instead.
  # Chirp downloads through Python; llama.cpp needs no HTTPS/OpenSSL dependency
  # (which can otherwise resolve to an incompatible arm64 Homebrew library).
  export CMAKE_ARGS="${CMAKE_ARGS:-} -DGGML_NATIVE=OFF -DLLAMA_OPENSSL=OFF"
elif "$SERVER/.venv/bin/python" -c 'import importlib.util as u, sys; sys.exit(not u.find_spec("transcribe_cpp"))' 2>/dev/null; then
  EXTRA='--extra granite'
fi
if "$SERVER/.venv/bin/python" -c 'import importlib.util as u, sys; sys.exit(not u.find_spec("sherpa_onnx"))' 2>/dev/null; then
  EXTRA="$EXTRA --extra sensevoice"
fi
# shellcheck disable=SC2086
uv sync --project "$SERVER" --locked --no-dev $EXTRA
# The server reports this identity in its health; the copy has no .git to ask. A source that carries its own
# BUILD_COMMIT (the app's bundled server) wins; a checkout is asked through build-id.sh (the 12-character HEAD, or
# `<sha>-dirty-<hash>` when server/ has uncommitted edits); anything else reports none.
BUILD_ID="$(cd "$(dirname "$0")" && pwd)/build-id.sh"
if [ -s "$SOURCE/src/chirp_server/BUILD_COMMIT" ]; then
  cp "$SOURCE/src/chirp_server/BUILD_COMMIT" "$SERVER/src/chirp_server/BUILD_COMMIT"
elif [ -x "$BUILD_ID" ] && COMMIT=$("$BUILD_ID" "$SOURCE" 2>/dev/null); then
  printf '%s\n' "$COMMIT" >"$SERVER/src/chirp_server/BUILD_COMMIT"
else
  rm -f "$SERVER/src/chirp_server/BUILD_COMMIT"
fi
