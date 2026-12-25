"""Gate 4C.1, single-node paper audit recovery. Run with python3 -IB."""
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess as sp
import sys
import tempfile
import time
from contextlib import contextmanager

PIN = "be5eac3ec3588d94767be7301e5d8ae32e8d5a2f"
SHA = "f5d6c2a5cf0c4360bc8c2cb76e616911a8633513c2919e9f5f129ae6005cdae0"
TOPIC = "paper.audit"
HERE = Path(__file__).resolve()
ROOT = HERE.parents[1]
GATE = ROOT / "artifacts/gate4"
ENV = dict(PATH=os.environ["PATH"], RUST_LOG="info", TOKIO_WORKER_THREADS="2")


def check(ok, message):
    if not ok:
        raise ValueError(message)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def cli(bin, addr, *args):
    check(re.fullmatch(r"127\.0\.0\.1:\d+", addr), "expected loopback")
    return sp.check_output([bin / "fl", "--endpoints", addr, *args],
                           env=ENV, stdin=sp.DEVNULL, timeout=20)


@contextmanager
def node(bin, out, stage):
    log = out / f"node-{stage}.log"
    with log.open("xb") as f:
        p = sp.Popen([bin / "fl-server", "--listen", "127.0.0.1:0",
                      "--no-metrics", "--data-dir", out / "data"],
                     stdin=sp.DEVNULL, stdout=f, stderr=sp.STDOUT, env=ENV)
    try:
        for _ in range(300):
            text = re.sub(r"\x1b\[[0-9;]*m", "", log.read_text())
            match = re.search(r"grpc\s*=\s*(127\.0\.0\.1:\d+)", text)
            check(p.poll() is None, log)
            if match:
                break
            time.sleep(.05)
        check(match, log)
        addr = match[1]
        state = cli(bin, addr, "status")
        (out / f"status-{stage}.txt").write_bytes(state)
        row = state.decode().splitlines()[1].split()
        check(row[1:3] == ["1", "leader"] and row[4] == "1"
              and row[5] == row[6] == row[7], "leader not caught up")
        yield addr
        check(p.poll() is None, "early node exit")
        if stage == 3:
            p.terminate()
            check(p.wait(15) == 0, "shutdown")
        else:
            p.kill()
            check(p.wait(15) == -signal.SIGKILL, "node kill")
    finally:
        if p.poll() is None:
            p.kill()
        p.wait()


def append(bin, addr, i, record):
    key, value = record
    result = cli(bin, addr, "produce", TOPIC, "--key", key, value)
    check(result == f"wrote 1 record to {TOPIC}, offsets {i} to {i}\n".encode(),
          "ambiguous append, stop and inspect")


def stream(records):
    return "".join(f"{i}\t{k}\t{v}\n" for i, (k, v) in enumerate(records)).encode()


def reconcile(bin, addr, records, expected):
    got = cli(bin, addr, "consume", TOPIC)
    check(got == stream(records[:expected]), "unexpected committed prefix")
    for i in range(expected, len(records)):
        append(bin, addr, i, records[i])
    check(cli(bin, addr, "consume", TOPIC) == stream(records), "readback failed")


def drill(bin, out, rev):
    start = ("start", rev)
    with node(bin, out, 1) as addr:
        check(cli(bin, addr, "create-topic", TOPIC).startswith(b"created topic "), "topic")
        reconcile(bin, addr, [start], 0)

    print("Node stopped. Running Planck restore during outage", flush=True)

    before = set(GATE.glob("local.*"))
    sp.run(["bash", "scripts/check_gate4a.sh"], check=True, timeout=1200)
    folder, = set(GATE.glob("local.*")) - before
    source = folder / "report.json"
    raw = source.read_bytes()
    doc = json.loads(raw)

    check(doc["schema"] == "faraday-local-restore-v1" and doc["maintenance_image"] is None
          and f"Faraday base {rev}" in doc["release"]
          and all(doc[k] is False for k in ("aws_verified", "live_trading", "gate4_closed")),
          "wrong restore report")

    runs = doc["runs"]
    check([r["mode"] for r in runs] == ["SIGTERM", "SIGKILL"], "trial order")

    records = [start]

    for r in runs:
        ev = r["evidence"]
        check(" reports=5 events=3 trades=1 resting=0\n" in ev["audit"], "audit mismatch")
        records.append((ev["history"], json.dumps(r, sort_keys=True, separators=(",", ":"))))

    check(records[1][0] != records[2][0], "shared history")

    spool = out / "pending.json"

    with spool.open("xb") as f:
        f.write(json.dumps(records).encode())
        f.flush()
        os.fsync(f.fileno())

    fd = os.open(out, os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)

    with node(bin, out, 2) as addr:
        check(cli(bin, addr, "consume", TOPIC) == stream([start]), "marker lost")

        child = sp.run(
            [sys.executable, "-IB", HERE, bin, addr, spool],
            timeout=30
        )

        check(child.returncode == -signal.SIGKILL, "publisher fault missing")
        check(cli(bin, addr, "consume", TOPIC) == stream(records[:2]), "write missing")

    with node(bin, out, 3) as addr:
        pending = json.loads(spool.read_bytes())
        check(stream(pending) == stream(records), "spool changed")

        reconcile(bin, addr, pending, 2)
        reconcile(bin, addr, pending, 3)

        observed = cli(bin, addr, "consume", TOPIC)

        check(observed == stream(records), "duplicate or changed record")
        (out / "committed.tsv").write_bytes(observed)

    check(source.read_bytes() == raw, "source changed")

    return dict(
        restore=folder.name,
        restore_sha256=sha(source),
        histories=[r[0] for r in records[1:]],
        committed=3,
        committed_sha256=sha(out / "committed.tsv"),
        replay_appends=0,
        node_kills=2,
        publisher_kills=1,
    )


def main():
    os.chdir(ROOT)
    os.umask(0o077)

    archive = Path(os.environ.get(
        "FERRUMLOG_ARCHIVE",
        Path.home() / f"ferrumlog-{PIN[:12]}.tar.gz"
    ))

    check(sha(archive) == SHA, "wrong Ferrumlog archive")

    rev = sp.check_output(
        ["git", "rev-parse", "HEAD"], text=True
    ).strip()

    check(
        not sp.check_output(["git", "status", "--porcelain"]),
        "dirty checkout"
    )

    if "PLANCK_REPO" not in os.environ:
        for parent in (
            "riskrt-gate3",
            "cpp-workspace",
            "rust-workspace",
            "cpp-workspace/faraday/sources",
        ):
            path = Path.home() / parent / "planck"
            if path.is_dir() and (path / ".git").exists():
                os.environ["PLANCK_REPO"] = str(path)
                break

    GATE.mkdir(parents=True, exist_ok=True)

    out = Path(tempfile.mkdtemp(dir=GATE, prefix="audit."))

    print("Evidence", out, flush=True)

    with tempfile.TemporaryDirectory() as tmp:
        sp.run(["tar", "xzf", archive, "-C", tmp], check=True)

        src = Path(tmp) / "ferrumlog"
        bin = Path(tmp) / "target/debug"

        env = dict(
            os.environ,
            RUSTUP_TOOLCHAIN="1.97.0",
            CARGO_TARGET_DIR=str(bin.parent),
            CARGO_PROFILE_DEV_DEBUG="0",
        )

        print("Building pinned Ferrumlog server and CLI", flush=True)

        with (out / "build.log").open("xb") as f:
            build = sp.run(
                [
                    "cargo", "build", "--locked",
                    "-p", "fl-cli",
                    "-p", "fl-server",
                    "--bins",
                ],
                cwd=src,
                env=env,
                stdout=f,
                stderr=sp.STDOUT,
            )

        if build.returncode:
            sys.exit(
                (out / "build.log").read_text()[-1800:]
                or "Cargo failed"
            )

        report = drill(bin, out, rev)

        report.update(
            schema="faraday-local-audit-v1",
            faraday=rev,
            ferrumlog=PIN,
            archive_sha256=SHA,
            runner_sha256=sha(HERE),
            cli_sha256=sha(bin / "fl"),
            server_sha256=sha(bin / "fl-server"),
            gate4_closed=False,
            aws_verified=False,
            live_trading=False,
        )

    result = out / "report.json"

    result.write_text(
        json.dumps(report, sort_keys=True, indent=2) + "\n"
    )

    print(result.read_text(), "SHA-256", sha(result), flush=True)


if __name__ == "__main__":
    if len(sys.argv) == 4:
        append(
            Path(sys.argv[1]),
            sys.argv[2],
            1,
            json.loads(Path(sys.argv[3]).read_bytes())[1],
        )
        os.kill(os.getpid(), signal.SIGKILL)
    else:
        check(len(sys.argv) == 1, "unexpected arguments")
        main()
