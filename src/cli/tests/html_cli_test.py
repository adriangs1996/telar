#!/usr/bin/env python3
"""`telar html` against a private runtime, as an agent uses it: put a page and print its rows, write
and read its state, follow the changes, and find it again after the runtime restarts."""
import argparse
import json
import re
import select
import subprocess
import tempfile
from pathlib import Path

from review_cli_test import Runtime

PAGE = "<!doctype html><title>Plan</title><p data-telar-key='step'>one</p>"
ROW = re.compile(r"^⟦t:([0-9a-hjkmnp-tv-z]{12}) (\d+)/(\d+)⟧$")


def put(runtime, cwd, *words, pane=None):
    env = dict(runtime.env)
    if pane is not None:
        env["TELAR_PANE_ID"] = str(pane)
    result = subprocess.run([runtime.binary, "html", "put", *words, "--socket", str(runtime.socket)], input=PAGE, env=env, cwd=cwd, capture_output=True, text=True, timeout=30)
    assert result.returncode == 0, (words, result.stdout, result.stderr)
    return result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--telar", required=True)
    arguments = parser.parse_args()

    with tempfile.TemporaryDirectory(prefix="tht-", dir="/tmp") as directory:
        root = Path(directory)
        runtime = Runtime(arguments.telar, root)

        with runtime.running():
            # Outside a pane the page is kept and named, and no rows are printed.
            printed = put(runtime, root, "--title", "Plan")
            match = re.fullmatch(r"t:(\w{12}) version 1\n", printed)
            assert match, printed
            id = match.group(1)

            # Inside one, without a window to measure it, the default rows; --rows gives their number.
            rows = put(runtime, root, "--title", "Rows", pane=5).splitlines()
            assert len(rows) == 12 and all(ROW.match(row) for row in rows), rows
            assert [ROW.match(row).group(2, 3) for row in rows[:2]] == [("1", "12"), ("2", "12")]
            rows = put(runtime, root, "--rows", "3", pane=5).splitlines()
            assert [ROW.match(row).group(2) for row in rows] == ["1", "2", "3"], rows
            assert runtime.telar("html", "show", id, "--rows", "2", cwd=root).splitlines()[1].endswith(" 2/2⟧")

            # A watcher hears the agent's writes, with their origin.
            watch = subprocess.Popen([runtime.binary, "html", "watch", id, "--socket", str(runtime.socket)], env=runtime.env, stdout=subprocess.PIPE, text=True)
            try:
                # It hears nothing written before it watches: write until it hears one.
                for _ in range(100):
                    runtime.telar("html", "set", id, "ready=true", cwd=root)
                    if select.select([watch.stdout], [], [], .1)[0]:
                        break
                assert json.loads(watch.stdout.readline())["entries"][0]["key"] == "ready"
                runtime.telar("html", "set", id, "step=two", "count=3", '{"items":[1,2],"gone":null}', cwd=root)
                runtime.telar("html", "set", id, "count=", cwd=root)
                first = json.loads(watch.stdout.readline())
                assert first["id"] == id and first["change"] == "state", first
                assert {entry["key"]: (entry["value"], entry["origin"]) for entry in first["entries"]} == {"step": ("two", "agent"), "count": (3, "agent"), "items": ([1, 2], "agent"), "gone": (None, "agent")}, first
                second = json.loads(watch.stdout.readline())
                assert second["revision"] == first["revision"] + 1 and second["entries"] == [{"key": "count", "value": None, "origin": "agent"}], second
            finally:
                watch.kill()
                watch.wait()

            state = json.loads(runtime.telar("html", "get", id, cwd=root))
            assert state["title"] == "Plan" and {entry["key"] for entry in state["state"]} == {"items", "ready", "step"}, state
            assert runtime.telar("html", "get", id, "step", cwd=root) == '"two"\n'
            runtime.telar("html", "get", id, "count", cwd=root, code=2)

            # A new version keeps the state; the page reads back as it was put.
            assert put(runtime, root, "--id", id) == f"t:{id} version 2\n"
            assert runtime.telar("html", "get", id, "--html", cwd=root) == PAGE
            assert json.loads(runtime.telar("html", "get", id, cwd=root))["version"] == 2

            # What is not a document, or not kept, is refused.
            runtime.telar("html", "get", "000000000000", cwd=root, code=1)
            runtime.telar("html", "get", "nope", cwd=root, code=1)

        # The history keeps it across a restart, until it is removed.
        with runtime.running():
            listed = json.loads(runtime.telar("html", "list", "--json", cwd=root))
            assert [document["id"] for document in listed].count(id) == 1 and len(listed) == 3, listed
            assert runtime.telar("html", "get", id, "step", cwd=root) == '"two"\n'
            runtime.telar("html", "rm", id, cwd=root)
            runtime.telar("html", "get", id, cwd=root, code=1)

    print("html cli passed")


if __name__ == "__main__":
    main()
