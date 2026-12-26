"""Exercise both restart modes and reject damaged copies of real samples."""
import signal
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gate4_events as e
from gate4_ready import sample

for death in (signal.SIGTERM, signal.SIGKILL):
    rows = e.collect(death)
    frame = (e.out/death.name/"prelogin.txt").read_text()
    good = "\nready\n" + frame

    if len(rows) != 5 or sample(good) != frame:
        raise RuntimeError("invalid reference sample")

    bad = [
        frame,
        good[:-1],
        good + "stopping\n",
        good + "stats engine commands=4\n"
    ]

    for field in (
        "unsent=1",
        "rebuilt=4",
        "disconnect_cancels=1",
        "resting=0",
        "logins=0",
        "failed=0",
        "records=1",
        "messages=3"
    ):
        bad.append(good.replace(field, field[:-1]+"9", 1))

    for i, text in enumerate(bad):
        if sample(text) is not None:
            raise RuntimeError(f"accepted damaged sample {i}")

    print(death.name, "pre-login refusals", len(bad), flush=True)
