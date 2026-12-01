"""Chirp.app's Install Update helper (mac/scripts/install-update.sh) and install.sh's precise stop.

Everything runs against a local bare repository, a fake bundle step and an isolated HOME: no
network, no real build, and never the operator's ~/Applications/Chirp.app, their server or `open`.
"""

import json
import os
import shutil
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path

import pytest

pytestmark = pytest.mark.skipif(sys.platform == "win32", reason="POSIX shell scripts")

ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "mac/scripts/install-update.sh"
INSTALL = ROOT / "mac/scripts/install.sh"
DARWIN = sys.platform == "darwin"
SLEEP = shutil.which("sleep") or "/bin/sleep"
FALSE = shutil.which("false") or "/usr/bin/false"
GIT_ENV = {
    "GIT_AUTHOR_NAME": "t",
    "GIT_AUTHOR_EMAIL": "t@example.com",
    "GIT_COMMITTER_NAME": "t",
    "GIT_COMMITTER_EMAIL": "t@example.com",
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_CONFIG_NOSYSTEM": "1",
}

FAKE_BUNDLE = r"""#!/bin/sh
# The fake bundle step: records how it ran, then makes mac/build/Chirp.app for this commit.
set -eu
cd "$(dirname "$0")/.."
echo "scratch=$CHIRP_MAC_SCRATCH" >>"$TRACE_DIR/bundle"
if [ -n "${FAKE_BUNDLE_FAIL:-}" ]; then echo 'error: "ld" failed \ badly'; exit 1; fi
sha=$(git rev-parse HEAD)
app=build/Chirp.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/server/src/chirp_server"
ln -sf "${FAKE_APP_EXE:-/bin/sleep}" "$app/Contents/MacOS/ChirpMac"
cat >"$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>ChirpBuildCommit</key><string>$sha</string>
</dict>
</plist>
PLIST
printf '%.12s\n' "$sha" >"$app/Contents/Resources/server/src/chirp_server/BUILD_COMMIT"
cat >"$app/Contents/Resources/install-server.sh" <<'SH'
#!/bin/sh
echo "install-server $*" >>"$TRACE_DIR/server"
SH
chmod +x "$app/Contents/Resources/install-server.sh"
"""

FAKE_MAKE_CERT = '#!/bin/sh\necho make-cert >>"$TRACE_DIR/make-cert"\n'


def git(*args, cwd=None):
    out = subprocess.run(
        ["git", *args],
        cwd=cwd,
        check=True,
        capture_output=True,
        text=True,
        env={**os.environ, **GIT_ENV},
    )
    return out.stdout.strip()


def executable(path: Path, text: str):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(0o755)


def ps_paths():
    out = subprocess.run(["ps", "-axo", "pid=,comm="], capture_output=True, text=True).stdout
    for line in out.splitlines():
        pid, _, command = line.strip().partition(" ")
        yield int(pid), command.strip()


class Rig:
    """A bare 'GitHub' repository, an upstream tree to push from, fake tools, an isolated HOME."""

    def __init__(self, tmp: Path):
        self.tmp = tmp.resolve()
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.trace = self.tmp / "trace"
        self.trace.mkdir()
        self.bin = self.tmp / "bin"
        self.bare = self.tmp / "remote.git"
        self.upstream = self.tmp / "upstream"
        git("init", "-q", "--bare", "-b", "main", str(self.bare))
        git("config", "uploadpack.allowFilter", "true", cwd=self.bare)
        git("init", "-q", "-b", "main", str(self.upstream))
        executable(self.upstream / "mac/scripts/bundle.sh", FAKE_BUNDLE)
        executable(self.upstream / "mac/scripts/make-cert.sh", FAKE_MAKE_CERT)
        (self.upstream / "mac/.gitignore").write_text("build/\n")
        (self.upstream / "README.md").write_text("chirp\n")
        self.commit("first")
        git("remote", "add", "origin", str(self.bare), cwd=self.upstream)
        git("push", "-q", "origin", "main", cwd=self.upstream)
        executable(
            self.bin / "xcode-select", "#!/bin/sh\necho /Library/Developer/CommandLineTools\n"
        )
        executable(self.bin / "security", "#!/bin/sh\nexit 0\n")  # no "Chirp Local Dev" identity
        executable(self.bin / "uv", "#!/bin/sh\nexit 0\n")
        # Stub the prerequisite and keychain probes independently of the helper's PATH ordering.
        self.bash_env = self.tmp / "bash-env"
        self.bash_env.write_text(
            'xcode-select() { "$TEST_TOOLS/xcode-select" "$@"; }\n'
            'security() { "$TEST_TOOLS/security" "$@"; }\n'
        )
        # `open`: records the app and starts its executable for a while, as LaunchServices would.
        executable(
            self.bin / "fake-open",
            '#!/bin/sh\necho "$1" >>"$TRACE_DIR/open"\n"$1/Contents/MacOS/ChirpMac" 15 &\n',
        )
        executable(
            self.home / "Library/Application Support/Chirp/server/.venv/bin/chirp-server",
            '#!/bin/sh\necho "chirp-server $*" >>"$TRACE_DIR/server"\n',
        )

    @property
    def app(self):
        return self.home / "Applications/Chirp.app"

    @property
    def source(self):
        return self.home / "Library/Application Support/Chirp/source"

    @property
    def status_path(self):
        return self.home / "Library/Application Support/Chirp/update-status.json"

    @property
    def log(self):
        return self.home / "Library/Logs/Chirp/update.log"

    def commit(self, message, path="README.md"):
        with open(self.upstream / path, "a") as f:
            f.write(message + "\n")
        git("add", "-A", cwd=self.upstream)
        git("commit", "-q", "-m", message, cwd=self.upstream)
        return git("rev-parse", "HEAD", cwd=self.upstream)

    def push(self, message):
        sha = self.commit(message)
        git("push", "-q", "origin", "HEAD:main", cwd=self.upstream)
        return sha

    def head(self):
        return git("rev-parse", "HEAD", cwd=self.upstream)

    def install_old_app(self):
        """The app already in ~/Applications, as the previous install left it."""
        (self.app / "Contents/MacOS").mkdir(parents=True)
        (self.app / "Contents/MacOS/ChirpMac").symlink_to(SLEEP)
        (self.app / "Contents/Info.plist").write_text("old\n")

    def env(self, **extra):
        return {
            **{k: v for k, v in os.environ.items() if not k.startswith("GIT_")},
            "HOME": str(self.home),
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "BASH_ENV": str(self.bash_env),
            "TEST_TOOLS": str(self.bin),
            "TRACE_DIR": str(self.trace),
            "CHIRP_UPDATE_REMOTE": self.bare.as_uri(),
            "CHIRP_UPDATE_OPEN": str(self.bin / "fake-open"),
            "CHIRP_UPDATE_QUIT_TIMEOUT": "2",
            # Linux's ps does not print executable paths, so the launch check is a macOS one.
            "CHIRP_UPDATE_LAUNCH_TIMEOUT": "5" if DARWIN else "0",
            **extra,
        }

    def run(self, *args, target=None, env=None):
        command = [
            "/bin/bash",
            str(HELPER),
            "--repo",
            "someone/chirp",
            "--target",
            target or self.head(),
            "--uv",
            str(self.bin / "uv"),
            *args,
        ]
        return subprocess.run(
            command, capture_output=True, text=True, env=env or self.env(), timeout=120
        )

    def status(self):
        return json.loads(self.status_path.read_text())

    def traced(self, name):
        path = self.trace / name
        return path.read_text().splitlines() if path.exists() else []

    def stop_children(self):
        for pid, command in ps_paths():
            if command.startswith(str(self.tmp)):
                os.kill(pid, signal.SIGKILL)


@pytest.fixture
def rig(tmp_path):
    r = Rig(tmp_path)
    yield r
    r.stop_children()


def plist_commit(app: Path):
    return app.joinpath("Contents/Info.plist").read_text().split("<string>")[1].split("<")[0]


def test_a_first_update_clones_builds_swaps_and_relaunches(rig):
    rig.install_old_app()
    old = None
    if DARWIN:  # the installed copy is running and is stopped, exactly that one
        old = subprocess.Popen([str(rig.app / "Contents/MacOS/ChirpMac"), "30"])
        time.sleep(0.3)
    sha = rig.head()
    result = rig.run("--server-note", 'The server at "studio" is remote, so it was left alone.')
    assert result.returncode == 0, rig.log.read_text()
    status = rig.status()
    assert status["phase"] == "done" and status["target"] == sha
    assert status["repository"] == "someone/chirp"
    assert status["server"] == 'The server at "studio" is remote, so it was left alone.'
    assert status["log"] == str(rig.log)
    assert plist_commit(rig.app) == sha
    assert (rig.app.parent / "Chirp.app.prev/Contents/Info.plist").read_text() == "old\n"
    assert not (rig.app.parent / ".Chirp.app.updating").exists()
    assert rig.traced("open") == [str(rig.app)]
    assert rig.traced("make-cert") == ["make-cert"]  # the identity was missing
    assert rig.traced("bundle") == [f"scratch={rig.home}/Library/Caches/Chirp/mac-build"]
    assert rig.traced("server") == []  # left alone
    assert git("rev-parse", "HEAD", cwd=rig.source) == sha
    assert git("status", "--porcelain", "--ignored", "--", ".", ":!mac/build", cwd=rig.source) == ""
    assert not (rig.home / "Library/Application Support/Chirp/update.lock").exists()
    if old:
        assert old.wait(timeout=5) == -signal.SIGTERM


def test_a_later_update_fetches_and_force_cleans_the_apps_own_clone(rig):
    assert rig.run().returncode == 0, rig.log.read_text()
    marker = rig.source / ".git/kept-between-updates"
    marker.write_text("same clone\n")
    (rig.source / "README.md").write_text("edited by hand\n")
    (rig.source / "stray.txt").write_text("untracked\n")
    (rig.source / "mac/build/junk").write_text("ignored\n")
    sha = rig.push("second")
    result = rig.run(target=sha)
    assert result.returncode == 0, rig.log.read_text()
    assert marker.exists(), "fetched into the same clone, not cloned again"
    assert git("rev-parse", "HEAD", cwd=rig.source) == sha
    assert (rig.source / "README.md").read_text() == "chirp\nfirst\nsecond\n"
    assert not (rig.source / "stray.txt").exists()
    assert not (rig.source / "mac/build/junk").exists()
    assert plist_commit(rig.app) == sha
    assert "Fetching main" in rig.log.read_text()


def test_system_git_takes_precedence_over_git_from_inherited_path_and_uv_directory(rig):
    inherited_bin = rig.tmp / "inherited-bin"
    failing_git = '#!/bin/sh\necho "$0" >>"$TRACE_DIR/wrong-git"\nexit 1\n'
    executable(inherited_bin / "git", failing_git)
    executable(rig.bin / "git", failing_git)

    sha = rig.head()
    assert rig.run(target=sha, env=rig.env(PATH=str(inherited_bin))).returncode == 0, (
        rig.log.read_text()
    )
    assert rig.traced("wrong-git") == []
    assert git("rev-parse", "HEAD", cwd=rig.source) == sha
    assert plist_commit(rig.app) == sha  # bundle.sh also calls Git via PATH


def test_git_certificate_failure_explains_system_keychain_and_keeps_log(rig):
    failing_git = rig.bin / "tls-failing-git"
    executable(
        failing_git,
        '#!/bin/sh\n[ "$1" != --version ] || exec /usr/bin/git "$@"\n'
        'echo "fatal: SSL certificate OpenSSL verify result: '
        'unable to get local issuer certificate (20)" >&2\n'
        "exit 128\n",
    )
    assert rig.run(env=rig.env(CHIRP_UPDATE_GIT=str(failing_git))).returncode == 1
    status = rig.status()
    assert status["phase"] == "failed"
    assert "TLS certificate verification failed" in status["message"]
    assert "proxy or security tool intercepts HTTPS" in status["message"]
    assert "trusted in the System keychain" in status["message"]
    assert status["log"] == str(rig.log)
    assert "unable to get local issuer certificate" in rig.log.read_text()


def test_a_clone_of_another_remote_is_replaced(rig):
    rig.source.mkdir(parents=True)
    git("init", "-q", "-b", "main", str(rig.source))
    git("remote", "add", "origin", "https://example.invalid/other.git", cwd=rig.source)
    assert rig.run().returncode == 0, rig.log.read_text()
    assert git("remote", "get-url", "origin", cwd=rig.source) == rig.bare.as_uri()


def test_a_commit_that_is_not_on_main_is_refused_and_nothing_changes(rig):
    rig.install_old_app()
    git("checkout", "-q", "-b", "feature", cwd=rig.upstream)
    branch_sha = rig.commit("unmerged")
    git("push", "-q", "origin", "feature", cwd=rig.upstream)
    result = rig.run(target=branch_sha)
    assert result.returncode == 1
    status = rig.status()
    assert status["phase"] == "failed"
    assert (
        status["message"]
        == f"{branch_sha[:7]} is not on main of someone/chirp, so Chirp will not install it."
    )
    assert (rig.app / "Contents/Info.plist").read_text() == "old\n"
    assert rig.traced("bundle") == [] and rig.traced("open") == []


@pytest.mark.parametrize(
    ("tool", "message"),
    [
        (
            "xcode-select",
            "Apple’s Command Line Tools are missing. Run xcode-select --install in Terminal, "
            "then try again.",
        ),
        (
            "uv",
            "uv is missing. Install it (https://docs.astral.sh/uv/getting-started/installation/), "
            "then try again.",
        ),
    ],
)
def test_a_missing_prerequisite_fails_before_anything_changes(rig, tool, message):
    rig.install_old_app()
    if tool == "uv":
        (rig.bin / "uv").unlink()
    else:
        executable(rig.bin / tool, "#!/bin/sh\nexit 2\n")
    result = rig.run()
    assert result.returncode == 1
    assert rig.status()["phase"] == "failed" and rig.status()["message"] == message
    assert not rig.source.exists()
    assert (rig.app / "Contents/Info.plist").read_text() == "old\n"
    assert rig.traced("open") == []


def test_a_failed_build_keeps_the_running_app_and_reports_valid_json(rig):
    rig.install_old_app()
    result = rig.run(env=rig.env(FAKE_BUNDLE_FAIL="1"))
    assert result.returncode == 1
    status = rig.status()  # json.loads: the quotes and backslash in the build output are escaped
    assert status["phase"] == "failed"
    assert status["message"].startswith("The build failed: ")
    assert 'error: "ld" failed \\ badly' in status["message"]
    assert (rig.app / "Contents/Info.plist").read_text() == "old\n"
    assert not (rig.app.parent / "Chirp.app.prev").exists()
    assert rig.traced("open") == []  # the app never quit, so nothing is reopened


def test_an_app_that_does_not_quit_is_not_replaced(rig):
    rig.install_old_app()
    running = subprocess.Popen([SLEEP, "30"])
    try:
        result = rig.run("--wait-pid", str(running.pid))
    finally:
        running.kill()
    assert result.returncode == 1
    assert rig.status()["message"] == "Chirp did not quit, so the update was not installed."
    assert (rig.app / "Contents/Info.plist").read_text() == "old\n"
    assert rig.traced("open") == []


def test_the_helper_waits_for_the_app_to_quit_then_swaps(rig):
    rig.install_old_app()
    quitting = subprocess.Popen([SLEEP, "1"])
    reaper = threading.Thread(
        target=quitting.wait
    )  # an exited child stays a zombie (kill -0 succeeds) until reaped
    reaper.start()
    result = rig.run("--wait-pid", str(quitting.pid), env=rig.env(CHIRP_UPDATE_QUIT_TIMEOUT="10"))
    reaper.join()
    assert result.returncode == 0, rig.log.read_text()
    assert plist_commit(rig.app) == rig.head()


@pytest.mark.skipif(not DARWIN, reason="the launch check reads macOS ps executable paths")
def test_a_new_app_that_does_not_start_is_rolled_back_and_the_old_one_opens(rig):
    rig.install_old_app()
    result = rig.run(env=rig.env(FAKE_APP_EXE=FALSE, CHIRP_UPDATE_LAUNCH_TIMEOUT="2"))
    assert result.returncode == 1
    status = rig.status()
    assert status["phase"] == "failed"
    assert status["message"] == "The new Chirp did not start, so the previous one is back."
    assert (rig.app / "Contents/Info.plist").read_text() == "old\n"
    assert not (rig.app.parent / "Chirp.app.prev").exists()
    assert rig.traced("open") == [str(rig.app), str(rig.app)]  # the new one, then the previous one


def test_chirps_own_server_is_updated_from_the_new_app(rig):
    result = rig.run("--server-port", "17821")
    assert result.returncode == 0, rig.log.read_text()
    bundled = rig.app / "Contents/Resources/server"
    assert rig.traced("server") == [
        f"install-server {bundled}",
        "chirp-server --port 17821 setup restart",
    ]
    assert rig.status()["server"] == "Server updated and restarted."


def test_a_server_already_on_this_build_is_not_restarted(rig):
    build_commit = (
        rig.home / "Library/Application Support/Chirp/server/src/chirp_server/BUILD_COMMIT"
    )
    build_commit.parent.mkdir(parents=True)
    build_commit.write_text(rig.head()[:12] + "\n")
    assert rig.run("--server-port", "17821").returncode == 0, rig.log.read_text()
    assert rig.traced("server") == []
    assert rig.status()["server"] == "The server already runs this build."


def test_a_second_helper_does_not_run_while_one_holds_the_lock(rig):
    lock = rig.home / "Library/Application Support/Chirp/update.lock"
    lock.mkdir(parents=True)
    (lock / "pid").write_text(f"{os.getpid()}\n")  # alive
    result = rig.run()
    assert result.returncode == 75 and "Another update is running" in result.stderr
    assert not rig.status_path.exists() and not rig.source.exists()
    (lock / "pid").write_text("999999\n")  # gone: taken over
    assert rig.run().returncode == 0, rig.log.read_text()


@pytest.mark.parametrize(
    "args",
    [
        ["--repo", "someone/chirp", "--target", "abc"],
        ["--repo", "../x", "--target", "0" * 40],
        ["--repo", "a/b", "--target", "0" * 40, "--wait-pid", "1; rm -rf /"],
    ],
)
def test_bad_arguments_are_refused(rig, args):
    result = subprocess.run(
        ["/bin/bash", str(HELPER), *args], capture_output=True, text=True, env=rig.env()
    )
    assert result.returncode == 64
    assert not rig.status_path.exists() and not rig.log.exists() and not rig.source.exists()


@pytest.mark.skipif(not DARWIN, reason="macOS ps prints executable paths")
def test_install_sh_stops_only_the_installed_copy(tmp_path):
    tmp = tmp_path.resolve()
    home = tmp / "home"
    installed = home / "Applications/Chirp.app/Contents/MacOS/ChirpMac"
    other = tmp / "debug build/ChirpMac"
    for path in (installed, other):
        path.parent.mkdir(parents=True)
        path.symlink_to(SLEEP)
    tree = tmp / "checkout/mac"
    shutil.copytree(ROOT / "mac/scripts", tree / "scripts", ignore=lambda *_: ["speaker-bench"])
    (tree / "build/Chirp.app/Contents").mkdir(parents=True)
    (tree / "build/Chirp.app/Contents/Info.plist").write_text("new\n")
    a = subprocess.Popen([str(installed), "30"])
    b = subprocess.Popen([str(other), "30"])
    try:
        time.sleep(0.3)
        result = subprocess.run(
            ["/bin/sh", str(tree / "scripts/install.sh")],
            capture_output=True,
            text=True,
            env={**os.environ, "HOME": str(home)},
            timeout=30,
        )
        assert result.returncode == 0, result.stderr
        assert a.wait(timeout=5) == -signal.SIGTERM
        assert b.poll() is None, "a ChirpMac at another path keeps running"
        assert (home / "Applications/Chirp.app/Contents/Info.plist").read_text() == "new\n"
    finally:
        for p in (a, b):
            p.kill()
