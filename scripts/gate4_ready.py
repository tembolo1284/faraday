"""Wait for the single-shard BTC-USD restart cancellation before buyer login."""
import os
import shlex
import sys
import tempfile
import time
from pathlib import Path


def sample(log):
    body = log.partition("\nready\n")[2]
    if "stopping" in body:
        return

    _, marker, tail = body.rpartition("stats engine ")
    lines = (marker + tail).splitlines(keepends=True)

    required = {
        "engine": "commands=4 trades=1 disconnect_cancels=1 resting=0",
        "gateway": "connections=0 logins=0 reports=0 unsent=1 rebuilt=4 recovery_gaps=0",
        "feed": "messages=3 send_failures=0",
        "journal": "records=1 discarded=0 failed=0",
    }

    if len(lines) < 4:
        return

    for line, (name, need) in zip(lines, required.items()):
        fields = line.split()

        if not line.endswith("\n") or fields[:2] != ["stats", name]:
            return

        keys = [f.partition("=")[0] for f in fields[2:]]

        if len(set(keys)) != len(keys) or not set(need.split()) <= set(fields[2:]):
            return

    return "".join(lines[:4])


def wait_for_cancel(work):
    end = time.monotonic() + 10

    while time.monotonic() < end:
        frame = sample((work/"resume").read_text())

        if frame:
            with (work/"prelogin.txt").open("x") as f:
                f.write(frame)
            return

        time.sleep(.025)

    raise RuntimeError("buyer login blocked, inspect " + str(work/"resume"))


def replay(trial, apps, work, death):
    # Keep the pinned trial intact. Each launcher replaces itself with
    # the native process so signals still reach the original child PID.
    with tempfile.TemporaryDirectory(dir=apps.parent) as tmp:
        for name in ("planckd", "planck-client"):
            path = Path(tmp)/name
            cmd = shlex.join([
                sys.executable,
                "-IB",
                str(Path(__file__).resolve()),
                str(work.resolve()),
                str((apps/name).resolve())
            ])

            path.write_text('#!/bin/sh\nexec ' + cmd + ' "$@"\n')
            path.chmod(0o700)

        trial(Path(tmp), work, death)

    frame = (work/"prelogin.txt").read_text()

    if not frame or frame not in (work/"resume").read_text():
        raise RuntimeError("missing pre-login evidence")

    buyer = (work/"buyer2").read_text()
    before, caught, after = buyer.partition("\ncaught up\n")

    if not caught or before.count("earlier #3: canceled ") != 1 or "canceled " in after:
        raise RuntimeError("missing, late or duplicate buyer cancellation")


if __name__ == "__main__":
    work, exe, *args = sys.argv[1:]

    if Path(exe).name == "planckd" and "resume" in args:
        args.extend(["--stats", "1"])

    if "--epoch" in args and args[args.index("--client-id")+1] == "7":
        wait_for_cancel(Path(work))

    os.execv(exe, [exe, *args])
