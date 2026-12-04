"""Exercise standalone server installation with a fake uv and isolated HOME."""

import os
import subprocess
import sys
from pathlib import Path

import pytest

# install-mac.sh is a POSIX shell script.
pytestmark = pytest.mark.skipif(sys.platform == "win32", reason="POSIX shell installer")


@pytest.mark.parametrize("machine", ["arm64", "x86_64"])
def test_server_install_requires_no_dotfiles_and_preserves_configuration(tmp_path, machine):
    home = tmp_path / "home with spaces"
    config = home / ".config/chirp/server.toml"
    config.parent.mkdir(parents=True)
    config.write_text('[correction]\nmode = "off"\n')
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    (fake_bin / "uname").write_text(
        f'#!/bin/sh\ncase "$1" in -s) echo Darwin;; -m) echo {machine};; esac\n'
    )
    (fake_bin / "uv").write_text(
        '#!/bin/sh\nprintf "%s\\n" "$@" > "$TRACE"\nprintf "%s" "$CMAKE_ARGS" > "$CMAKE_TRACE"\n'
    )
    for tool in fake_bin.iterdir():
        tool.chmod(0o755)
    trace = tmp_path / "trace"
    cmake_trace = tmp_path / "cmake-trace"
    script = Path(__file__).resolve().parents[2] / "scripts/install-mac.sh"
    result = subprocess.run(
        [str(script), "--server-only"],
        capture_output=True,
        text=True,
        env={
            **os.environ,
            "HOME": str(home),
            "TRACE": str(trace),
            "CMAKE_TRACE": str(cmake_trace),
            "CMAKE_ARGS": "-DUSER_OPTION=ON",
            "CHIRP_PORT": "1",  # never look at, or restart, the real server on 7821
            "PATH": str(fake_bin) + ":" + os.environ["PATH"],
        },
    )
    assert result.returncode == 0, result.stderr
    server = home / "Library/Application Support/Chirp/server"
    assert (server / "src/chirp_server/model_catalog.py").is_file()
    assert (server / "uv.lock").is_file()
    assert trace.read_text().splitlines() == [
        "sync",
        "--project",
        str(server),
        "--locked",
        "--no-dev",
        *(["--extra", "onnx", "--extra", "cleanup"] if machine == "x86_64" else []),
    ]
    assert cmake_trace.read_text() == "-DUSER_OPTION=ON" + (
        " -DGGML_NATIVE=OFF -DLLAMA_OPENSSL=OFF" if machine == "x86_64" else ""
    )
    assert config.read_text() == '[correction]\nmode = "off"\n'
    assert not (home / ".dotfiles").exists()


@pytest.mark.parametrize(
    "packages, extras",
    [("sherpa_onnx", ["sensevoice"]), ("transcribe_cpp|sherpa_onnx", ["granite", "sensevoice"])],
)
def test_reinstall_keeps_installed_speech_runtimes(tmp_path, packages, extras):
    home = tmp_path / "home"
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    (fake_bin / "uname").write_text(
        '#!/bin/sh\ncase "$1" in -s) echo Darwin;; -m) echo arm64;; esac\n'
    )
    (fake_bin / "uv").write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$TRACE"\n')
    python = home / "Library/Application Support/Chirp/server/.venv/bin/python"
    python.parent.mkdir(parents=True)
    python.write_text(f'#!/bin/sh\nprintf "%s\\n" "$2" | /usr/bin/grep -Eq "{packages}"\n')
    for tool in [*fake_bin.iterdir(), python]:
        tool.chmod(0o755)
    trace = tmp_path / "trace"
    script = Path(__file__).resolve().parents[2] / "scripts/install-mac.sh"
    result = subprocess.run(
        [str(script), "--server-only"],
        capture_output=True,
        text=True,
        env={
            **os.environ,
            "HOME": str(home),
            "TRACE": str(trace),
            "CHIRP_PORT": "1",
            "PATH": str(fake_bin) + ":" + os.environ["PATH"],
        },
    )
    assert result.returncode == 0, result.stderr
    expected = [arg for extra in extras for arg in ("--extra", extra)]
    assert trace.read_text().splitlines()[5:] == expected


def _bundled_source(root: Path, commit: str | None) -> Path:
    """What mac/scripts/bundle.sh puts in Chirp.app/Contents/Resources/server."""
    source = root / "Chirp.app/Contents/Resources/server"
    package = source / "src/chirp_server"
    (package / "__pycache__").mkdir(parents=True)
    (package / "__pycache__/junk.pyc").write_text("")
    (package / "build.py").write_text("# bundled\n")
    (source / "pyproject.toml").write_text("[project]\nname = 'chirp-server'\n")
    (source / "uv.lock").write_text("# lock\n")
    if commit:
        (package / "BUILD_COMMIT").write_text(commit + "\n")
    return source


def _run_installer(tmp_path, source, extra_env=None, uv=True):
    home = tmp_path / "home"
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir(exist_ok=True)
    (fake_bin / "uname").write_text(
        '#!/bin/sh\ncase "$1" in -s) echo Darwin;; -m) echo arm64;; esac\n'
    )
    if uv:
        (fake_bin / "uv").write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$TRACE"\n')
    for tool in fake_bin.iterdir():
        tool.chmod(0o755)
    script = Path(__file__).resolve().parents[1] / "scripts/install-server.sh"
    result = subprocess.run(
        [str(script), str(source)],
        capture_output=True,
        text=True,
        env={
            **os.environ,
            "HOME": str(home),
            "TRACE": str(tmp_path / "trace"),
            "PATH": str(fake_bin) + ":/usr/bin:/bin",
            **(extra_env or {}),
        },
    )
    return home / "Library/Application Support/Chirp/server", result


def test_installer_installs_the_apps_bundled_server_and_its_commit(tmp_path):
    source = _bundled_source(tmp_path, "0123456789ab")
    server, result = _run_installer(tmp_path, source)
    assert result.returncode == 0, result.stderr
    package = server / "src/chirp_server"
    assert (package / "build.py").read_text() == "# bundled\n"
    assert not (package / "__pycache__").exists()
    assert (server / "pyproject.toml").is_file() and (server / "uv.lock").is_file()
    assert (package / "BUILD_COMMIT").read_text().strip() == "0123456789ab"
    assert (tmp_path / "trace").read_text().splitlines() == [
        "sync",
        "--project",
        str(server),
        "--locked",
        "--no-dev",
    ]


def test_installer_reports_no_commit_for_a_bundle_built_outside_git(tmp_path):
    source = _bundled_source(tmp_path, None)
    server, _ = _run_installer(tmp_path, source)
    stale = server / "src/chirp_server/BUILD_COMMIT"
    stale.write_text("stale\n")
    server, result = _run_installer(tmp_path, source)
    assert result.returncode == 0, result.stderr
    assert not stale.exists()


GIT = ["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"]


def _checkout(root: Path) -> Path:
    """A git checkout shaped like the repo (server/ and mac/), with one commit."""
    repo = root / "checkout"
    package = repo / "server/src/chirp_server"
    package.mkdir(parents=True)
    (package / "build.py").write_text("# v1\n")
    (repo / "server/pyproject.toml").write_text("[project]\nname = 'chirp-server'\n")
    (repo / "server/uv.lock").write_text("# lock\n")
    (repo / "mac").mkdir()
    (repo / "mac/App.swift").write_text("// app\n")
    (repo / ".gitignore").write_text("__pycache__/\nBUILD_COMMIT\n")
    subprocess.run([*GIT, "init", "-q", str(repo)], check=True)
    subprocess.run([*GIT, "-C", str(repo), "add", "-A"], check=True)
    subprocess.run([*GIT, "-C", str(repo), "commit", "-q", "-m", "one"], check=True)
    return repo


def _head(repo: Path) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), "rev-parse", "--short=12", "HEAD"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()


def _installed_id(tmp_path, source) -> str:
    server, result = _run_installer(tmp_path, source)
    assert result.returncode == 0, result.stderr
    return (server / "src/chirp_server/BUILD_COMMIT").read_text().strip()


def test_installer_takes_the_commit_of_a_clean_checkout_from_git(tmp_path):
    repo = _checkout(tmp_path)
    assert _installed_id(tmp_path, repo / "server") == _head(repo)


def test_installer_marks_a_checkout_with_uncommitted_server_edits_dirty(tmp_path):
    repo = _checkout(tmp_path)
    head = _head(repo)
    (repo / "server/src/chirp_server/build.py").write_text("# v2, edited\n")
    first = _installed_id(tmp_path, repo / "server")
    assert first.startswith(head + "-dirty-") and len(first) == 12 + len("-dirty-") + 8
    # The same tree gives the same id again.
    assert _installed_id(tmp_path, repo / "server") == first
    # A different dirty tree gives a different id, whether tracked or untracked files differ.
    (repo / "server/src/chirp_server/build.py").write_text("# v3, edited again\n")
    second = _installed_id(tmp_path, repo / "server")
    assert second.startswith(head + "-dirty-") and second != first
    (repo / "server/src/chirp_server/new.py").write_text("# new file\n")
    third = _installed_id(tmp_path, repo / "server")
    assert third != second
    (repo / "server/src/chirp_server/new.py").write_text("# new file, changed\n")
    assert _installed_id(tmp_path, repo / "server") != third
    # Going back to the committed code is clean again.
    (repo / "server/src/chirp_server/new.py").unlink()
    (repo / "server/src/chirp_server/build.py").write_text("# v1\n")
    assert _installed_id(tmp_path, repo / "server") == head


def test_dirty_identity_ignores_ignored_files_and_edits_outside_server(tmp_path):
    repo = _checkout(tmp_path)
    (repo / "mac/App.swift").write_text("// app, edited\n")
    (repo / "server/src/chirp_server/__pycache__").mkdir()
    (repo / "server/src/chirp_server/__pycache__/x.pyc").write_text("junk")
    assert _installed_id(tmp_path, repo / "server") == _head(repo)


def test_a_bundled_commit_beats_git_even_inside_a_dirty_checkout(tmp_path):
    repo = _checkout(tmp_path)
    (repo / "server/src/chirp_server/build.py").write_text("# edited\n")
    (repo / "server/src/chirp_server/BUILD_COMMIT").write_text("0123456789ab-dirty-1f2e3d4c\n")
    assert _installed_id(tmp_path, repo / "server") == "0123456789ab-dirty-1f2e3d4c"


def test_build_id_script_prints_nothing_outside_git(tmp_path):
    script = Path(__file__).resolve().parents[1] / "scripts/build-id.sh"
    result = subprocess.run([str(script), str(tmp_path)], capture_output=True, text=True)
    assert result.returncode == 1 and result.stdout == ""


def test_build_id_script_takes_the_checkout_or_its_server_folder(tmp_path):
    repo = _checkout(tmp_path)
    (repo / "server/src/chirp_server/build.py").write_text("# edited\n")
    script = Path(__file__).resolve().parents[1] / "scripts/build-id.sh"
    ids = {
        subprocess.run(
            [str(script), str(where)], capture_output=True, text=True, check=True
        ).stdout.strip()
        for where in (repo, repo / "server")
    }
    assert len(ids) == 1 and "-dirty-" in ids.pop()


def test_installer_says_so_when_uv_is_missing_and_changes_nothing(tmp_path):
    source = _bundled_source(tmp_path, "0123456789ab")
    server, result = _run_installer(tmp_path, source, uv=False)
    assert result.returncode == 1
    assert "Install uv first" in result.stderr
    assert not server.exists()


def test_installer_rejects_a_folder_that_is_not_a_server(tmp_path):
    empty = tmp_path / "empty"
    empty.mkdir()
    server, result = _run_installer(tmp_path, empty)
    assert result.returncode == 64
    assert not server.exists()
