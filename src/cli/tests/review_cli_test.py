#!/usr/bin/env python3
"""`telar review --json` and `telar review comment` against a private runtime, as a coordinator
script uses them: read the change set, file comments, and be refused what only the person does."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time


class Runtime:
    def __init__(self, binary, root):
        self.binary = str(Path(binary).resolve())
        self.root = root
        self.env = {key: value for key, value in os.environ.items() if not key.startswith(("TELAR_", "GIT_"))}
        for key in ("HOME", "XDG_RUNTIME_DIR", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "TMPDIR"):
            directory = root / key.lower()
            directory.mkdir(mode=0o700)
            self.env[key] = str(directory)
        # A socket path must fit sun_path: the root is short.
        self.socket = root / "s"

    def telar(self, *words, cwd, code=0):
        result = subprocess.run([self.binary, *words, "--socket", str(self.socket)], env=self.env, cwd=cwd, capture_output=True, text=True, timeout=30)
        assert result.returncode == code, (words, result.returncode, result.stdout, result.stderr)
        return result.stdout

    @contextlib.contextmanager
    def running(self):
        with (self.root / "server.log").open("wb") as log:
            process = subprocess.Popen([self.binary, "server", "--socket", str(self.socket), "--no-config"], env=self.env, stdout=log, stderr=log)
            try:
                deadline = time.monotonic() + 10
                while not self.socket.exists():
                    assert process.poll() is None, (self.root / "server.log").read_bytes()
                    assert time.monotonic() < deadline, "the runtime did not listen"
                    time.sleep(.02)
                yield
            finally:
                subprocess.run([self.binary, "server", "stop", "--socket", str(self.socket)], env=self.env, capture_output=True, timeout=10)
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--telar", required=True)
    parser.add_argument("--fixture", required=True, help="review-fixture.sh, which builds the repository")
    arguments = parser.parse_args()

    with tempfile.TemporaryDirectory(prefix="trv-", dir="/tmp") as directory:
        root = Path(directory)
        subprocess.run([arguments.fixture, str(root / "fixture"), "--git-only"], check=True, capture_output=True)
        worktree = root / "fixture" / "fix-scrollback"
        runtime = Runtime(arguments.telar, root)

        with runtime.running():
            # The coordinator reads the change set...
            review = json.loads(runtime.telar("review", "--json", cwd=worktree))
            assert review["source"] == "uncommitted" and review["files"] and review["hunks"], review
            hunk = review["hunks"][0]
            path, line = hunk["path"], hunk["new_start"]

            # ...files its findings, each a draft the person accepts or dismisses...
            on_lines = json.loads(runtime.telar("review", "comment", f"{path}:{line}", "**Bounds**: check `size` first", "--json", cwd=worktree))["id"]
            runtime.telar("review", "comment", "--hunk", f"{path}:{line}", "This hunk drops the cursor line", cwd=worktree)
            runtime.telar("review", "comment", "--global", "Two findings", cwd=worktree)
            # ...and answers a question asked of it, which the asker reads.
            runtime.telar("review", "comment", "--reply", str(on_lines), "Yes: `trim` keeps it", cwd=worktree)

            comments = json.loads(runtime.telar("review", "--json", cwd=worktree))["comments"]
            assert [comment["state"] for comment in comments] == ["draft", "draft", "draft", "pending"], comments
            assert comments[0]["path"] == path and comments[0]["from"] == line and comments[2]["path"] == "", comments
            assert comments[3]["parent"] == on_lines, comments

            # What is not in the change set, or past its cap, is refused.
            runtime.telar("review", "comment", f"{path}:900000", "far", cwd=worktree, code=1)
            runtime.telar("review", "comment", "not/there.cpp:1", "nowhere", cwd=worktree, code=1)
            runtime.telar("review", "comment", "--reply", "999", "nobody", cwd=worktree, code=1)
            runtime.telar("review", "comment", "--global", "x" * (16 * 1024 + 1), cwd=worktree, code=1)
            # The command line has no way to accept a draft, stage, revert or send: only to add text.
            for verb in ("accept", "send", "stage", "viewed"):
                runtime.telar("review", "comment", "--" + verb, "1", cwd=worktree, code=1)

            assert len(json.loads(runtime.telar("review", "--json", cwd=worktree))["comments"]) == 4, "nothing refused was filed"

    print("review CLI passed")


if __name__ == "__main__":
    main()
