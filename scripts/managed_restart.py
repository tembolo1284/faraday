"""Faraday's pinned Gate 3 lab. All credentials are disposable local tokens."""
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import subprocess as sp
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from paper_spot_recovery import (CAT, FIX, TWO, SEVEN, CENT, copy_external, digest,
                                 identity, intake, lab, new_json, require)
from restart_evidence import baseline, probe, seal, capture_ids, verify_observation


def read(path):
    return json.loads(path.read_bytes())


def stop(proc, kill=False):
    if kill:
        proc.kill()
        require(proc.wait(timeout=10) == -signal.SIGKILL, "forced stop failed")
    else:
        require(lab.stop_venue(proc), "unexpected venue exit")


def stage(run, binary, creds, name, pin, barrier=None, expected=0):
    state = run / "riskrt-state"
    cmd = [binary, name, pin, read(run / "case.json")["endpoint"], state]
    with (run / (name+".log")).open("xb") as log, sp.Popen(
            cmd, stdin=sp.PIPE, stdout=log, stderr=sp.STDOUT, cwd=run, env=lab.CHILD_ENV) as job:
        try:
            job.stdin.write(f"{creds[0]}\n{creds[1]}\n".encode())
            job.stdin.close()
            if barrier:
                proc, kill = barrier
                marker, release = (("partial.json", "stopped") if name == "open"
                                   else ("observed.json", "offline"))
                end = time.monotonic()+25
                while not (state / marker).is_file():
                    require(time.monotonic() < end and proc.poll() is None and job.poll() is None,
                            f"{name} failed before barrier in {run}")
                    time.sleep(.01)
                stop(proc, kill)
                (state / release).touch(exist_ok=False)
            require(job.wait(timeout=30) == expected, f"{name} failed in {run}, no retry")
        finally:
            if job.poll() is None:
                job.kill()


def ledgers(run):
    return {str(p.relative_to(run)): digest(p)
            for p in (run / "riskrt-state").glob("*/*") if p.is_file()}


def trial(out, apps, examples, cash, mode, foreign, wire_v5=False):
    run = Path(tempfile.mkdtemp(prefix="run-", dir=out))
    print(mode, cash, run.name, flush=True)
    binary = examples / "managed_gate3"
    state = run / "riskrt-state"
    for n in (2, 7):
        filename = f"day-sequence-{n}.json"
        copy_external(FIX / filename, run / filename)
    intake(examples / "dirac_gate1", run, TWO, SEVEN)
    journal = run / "venue-journal"
    journal.mkdir()
    args = ["--journal", journal, "--shards", "1", "--symbols", "1", "--orders", "1024",
            "--instruments", CAT]
    creds = lab.tokens()
    clients = run / "clients.txt"
    opened = mode != "closed"
    faults = []
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sink:
        sink.bind(("127.0.0.1", 0))
        try:
            with clients.open("x") as f:
                os.fchmod(f.fileno(), 0o600)
                f.write(f"7 {creds[0]}\n8 {creds[1]}\n")
            for action, logname in (("create", "venue.log"), ("resume", "resume.log")):
                cmd = [apps / "planckd", *args, "--identity", action, "--durable",
                       "--listen", "127.0.0.1:0", "--feed", f"127.0.0.1:{sink.getsockname()[1]}",
                       "--retransmit", "127.0.0.1:0", "--clients", clients, "--heartbeat", "0",
                       "--retain-reports", "1024", "--retain-sessions", "8", "--idle-timeout", "0",
                       "--on-journal-failure", "stop", "--huge", "off", "--idle", "sleep"]
                log = run / logname
                started_ns = time.time_ns()
                with log.open("xb") as stream, sp.Popen(cmd, cwd=run, env=lab.CHILD_ENV,
                        stdin=sp.DEVNULL, stdout=stream, stderr=sp.STDOUT) as proc:
                    try:
                        endpoint = lab.wait_ready(proc, log)
                        if action == "create":
                            history, epoch = identity(log.read_text())
                            case = dict(history=history, generation=1, epoch=epoch, endpoint=endpoint,
                                        cash_cents=cash, review_ns=TWO, dispatch_ns=TWO+1000000, next_ns=SEVEN)
                            new_json(run / "case.json", case)
                            stage(run, binary, creds, "open" if opened else "closed",
                                  digest(run / "case.json"), (proc, mode == "kill") if opened else None)
                            if not opened:
                                stop(proc)
                        else:
                            resume = probe(run, case, endpoint, data)
                            resume.update(started_ns=started_ns, ready_ns=time.time_ns())
                            new_json(run / "probe.json", resume)
                            stage(run, binary, creds, "observe", digest(run / "probe.json"), (proc, False))
                    finally:
                        if proc.poll() is None:
                            lab.stop_venue(proc)
                if action == "create":
                    data = baseline(run, apps, args, case, opened)
                    original = ledgers(run)
                    if wire_v5:
                        capture_ids(run)
        finally:
            clients.unlink(missing_ok=True)
    identity_transition = None
    if wire_v5:
        identity_transition = verify_observation(run, original, ledgers(run), resume)
    else:
        require(original.items() <= ledgers(run).items(), "observation mutated prior state")
    pin = seal(run, apps, args, data[0], resume, wire_v5)
    if foreign is not None:
        faults = refuse(run, binary, creds, foreign, wire_v5)
    if mode == "kill":
        stage(run, binary, creds, "interrupt", pin, expected=75)
    stage(run, binary, creds, "settle", pin)
    saved = ledgers(run)
    stage(run, binary, creds, "repeat", pin)
    require(saved == ledgers(run) and (state / "settled.json").read_bytes()
            == (state / "replayed.json").read_bytes(), "non-idempotent replay")
    stage(run, binary, creds, "decide", pin)
    receipt = read(state / "settled.json")
    decision = read(state / "sequence-7.json")
    free = str((cash-360)*CENT)
    require(receipt["cash"] == free and receipt["seller_cash"] == str(1360*CENT)
            and receipt["held"] == "0" and receipt["recovery_cancel"] == opened
            and decision["review_epoch"] == resume["resumed_epoch"]
            and decision["sent"] is False and decision["free_final"] == free, "bad settlement")
    if cash == 1000:
        require(decision["decision"] == "InsufficientUsd", "bad refusal")
    else:
        require(decision["held"] == str(909*CENT) and decision["free_reserved"] == str(8731*CENT)
                and decision["decision"] == "NotSubmitted", "bad release")
    result = dict(run=run.name, mode=mode, cash=cash, proof=pin, settlement=receipt,
                  decision=decision, refusals=faults)
    if wire_v5:
        result["identity_transition"] = identity_transition
    return result


def refuse(run, binary, creds, foreign, wire_v5=False):
    results = []
    original = json.loads((run / "continuation.json").read_bytes())
    cases = ["history", "epoch", "extra-trade", "changed-report", "unsealed", "missing-tail", "catalog"]
    if wire_v5:
        cases += ["changed-id", "old-floor", "changed-id-prefix"]
    for fault in cases:
        copy = run / ("run-" + fault)
        copy.mkdir()
        for f in ("case.json", "venue.log", "day-sequence-2.json", "day-sequence-7.json",
                  "before.audit", "after.audit", "verified.txt"):
            shutil.copyfile(run/f, copy/f)
        for d in ("riskrt-state", "venue-journal"):
            shutil.copytree(run/d, copy/d)
        if wire_v5:
            shutil.copytree(run/"identity-before", copy/"identity-before")
        proof = json.loads(json.dumps(original))
        if fault == "history":
            other = json.loads((foreign / "continuation.json").read_bytes())
            require(other["resume"]["history"] != proof["resume"]["history"], "same history")
            # Full alternate venue replay with reused numbers against this client's old state.
            for name in ("before.audit", "after.audit", "verified.txt", "venue-journal/venue.checkpoint",
                         "venue-journal/shard-00.journal", "riskrt-state/maker/resume.orders",
                         "riskrt-state/maker/resume.reports", "riskrt-state/taker/resume.orders",
                         "riskrt-state/taker/resume.reports"):
                shutil.copyfile(foreign/name, copy/name)
            proof = other
            proof["files"] = {name: digest(copy/name) for name in proof["files"]}
        elif fault == "changed-id":
            p = copy/"riskrt-state/maker/ids.journal"
            p.write_bytes(p.read_bytes()[:-1])
        elif fault == "old-floor":
            name = "riskrt-state/maker/ids.journal"
            shutil.copyfile(copy/"identity-before/maker.journal", copy/name)
            proof["files"][name] = digest(copy/name)
        elif fault == "changed-id-prefix":
            name = "identity-before/maker.journal"
            p = copy/name
            p.write_bytes(p.read_bytes().replace(b'"generation":1', b'"generation":0', 1))
            proof["files"][name] = digest(p)
        elif fault == "catalog":
            proof["resume"]["catalog"] = "0"*64
        elif fault == "missing-tail":
            p = copy/"riskrt-state/maker/resume.reports"
            p.write_bytes(b"".join(p.read_bytes().splitlines(keepends=True)[:-1]))
            proof["files"]["riskrt-state/maker/resume.reports"] = digest(p)
        elif fault == "epoch":
            proof["resume"]["resumed_epoch"] = proof["resume"]["epoch"]
        elif fault == "extra-trade":
            proof["after"]["trades"] += 1
        elif fault == "changed-report":
            p = copy / "riskrt-state/maker/resume.reports"
            p.write_bytes(p.read_bytes()[:-1])
        path = copy / "continuation.json"
        new_json(path, proof)
        before = ledgers(copy)
        stage(copy, binary, creds, "settle", "0"*64 if fault=="unsealed" else digest(path), expected=1)
        require("IdentityMismatch" in (copy/"settle.log").read_text() and before == ledgers(copy)
                and not (copy/"riskrt-state/settled.json").exists(), "unsafe refusal")
        results.append(fault)
    return results


def main(out, apps, examples, wire_v5=False):
    runs = []
    manifest = dict(commits=dict(line.split() for line in (out / "pins").read_text().splitlines()),
                    hashes={p.name: digest(p) for p in [CAT, FIX/"SHA256SUMS", examples/"managed_gate3",
                           examples/"dirac_gate1", apps/"planckd", apps/"planck-state-audit",
                           apps/"planck-replay", apps/"planck-checkpoint"]})
    if wire_v5:
        manifest["wire_version"] = 5
    new_json(out / "manifest.json", manifest)
    result = dict(status="failed", live_trading=False, manifest=digest(out/"manifest.json"), runs=runs)
    try:
        for mode in ("closed", "term", "kill"):
            for cash in (1000, 10000):
                foreign = out / runs[-1]["run"] if cash == 10000 else None
                runs.append(trial(out, apps, examples, cash, mode, foreign, wire_v5))
        require(len({x["settlement"]["history"] for x in runs}) == 6
                and len({(x["settlement"]["order"],x["settlement"]["match"]) for x in runs}) == 1,
                "history reuse case not exercised")
        result["status"] = "passed"
    finally:
        new_json(out / "report.json", result)
    if wire_v5:
        print("WIRE V5 PAPER RESTART PASSED. Six managed restarts. Sequence 7 was never sent. Gate 4 OPEN.", out)
    else:
        print("Gate 3 passed. Six managed restarts. Sequence 7 was never sent.", out)


if __name__ == "__main__":
    os.umask(0o077)
    args = sys.argv[1:]
    wire_v5 = args[:1] == ["--wire-v5"]
    if wire_v5:
        args = args[1:]
    require(len(args) == 3, "usage: managed_restart.py [--wire-v5] OUT APPS EXAMPLES")
    main(*(Path(p).resolve(strict=True) for p in args), wire_v5=wire_v5)
