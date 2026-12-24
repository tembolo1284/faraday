"""Managed loopback acceptance for the pinned Faraday workspace."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "riskrt/scripts"))
import planck_risk_lab as lab
from dirac_planck_risk_lab import copy_external, intake, new_json

CAT = ROOT / "faraday/fixtures/gate2-btc-usd.txt"
FIX = ROOT / "dirac/fixtures/gate1"
TWO, SEVEN = 1704067201001000000, 1704067208001000000
CENT = 10**16


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def identity(log):
    lines = [s for s in log.splitlines() if s.startswith("identity ")]
    require(len(lines) == 1, "missing or ambiguous identity")
    m = re.fullmatch(r"identity history=([0-9a-f]{32}) generation=1 epoch=([1-9][0-9]*)", lines[0])
    require(m and int(m[1], 16) and int(m[2]) < 2**64, "invalid managed identity")
    return m[1], int(m[2])


def verify(run, case):
    state = run / "riskrt-state"
    raw = (state / "executed.json").read_bytes()
    require(raw == (state / "recovered.json").read_bytes(), "different receipts")
    r = json.loads(raw)
    s = json.loads((state / "sequence-7.json").read_bytes())
    p, q = json.loads((run / "intake.json").read_bytes())["proposals"]
    cash = case["cash_cents"]
    free = str((cash - 360) * CENT)
    b, a = r["buyer"], r["seller"]
    require(r["history"] == case["history"] and r["epoch"] == case["epoch"]
            and r["proposal"] == p["proposal_id"] and s["proposal"] == q["proposal_id"]
            and r["origin"] == p["origin_id"] and s["origin"] == q["origin_id"]
            and (r["filled"], r["canceled"], r["ticks"]) == (4000, 6000, 9000000)
            and r["quote"] == str(360 * CENT) and b["reserved_usd"] == str(909 * CENT)
            and a["reserved_btc"] == "4000" and (b["cash"], a["cash"]) == (free, str(1360 * CENT))
            and (b["btc"], a["btc"]) == (4000, 0) and (b["reports"], a["reports"]) == (3, 2)
            and all(x["send_claims"] == 1 and x["held"] == x["held_btc"] == "0" for x in (b, a))
            and s["sent"] is False and s["free_final"] == free, "accounting mismatch")
    if cash == 1000:
        require(s["decision"] == "InsufficientUsd" and "approval" not in s, "incorrect refusal")
    else:
        require(s["decision"] == "NotSubmitted" and s["approval"] != b["approval"]
                and s["reservation_version"] > b["reservation_version"]
                and s["held"] == str(909 * CENT) and s["free_reserved"] == str(8731 * CENT),
                "incorrect second hold")
    return {"case": case, "execution": r, "sequence_7": s, "receipt_sha256": hashlib.sha256(raw).hexdigest()}


def inject(run, binary, creds, case):
    # Challenge disposable copies only. This path has no execute stage.
    faults = {"wrong-history": "venue identity mismatch",
              "receipt": "receipt changed on recovery"}
    for fault, expected in faults.items():
        copy = run / ("run-" + fault)
        copy.mkdir()
        for name in ("venue.log", "day-sequence-2.json", "day-sequence-7.json"):
            shutil.copyfile(run / name, copy / name)
        modified = case.copy()
        if fault == "wrong-history":
            modified["history"] = f'{int(case["history"], 16) ^ 1:032x}'
        new_json(copy / "case.json", modified)
        state = copy / "riskrt-state"
        shutil.copytree(run / "riskrt-state", state)
        if fault == "receipt":
            (state / "executed.json").write_text("{}")
        files = [p for p in state.glob("*/*") if p.is_file()]
        initial = [digest(p) for p in files]
        rc = lab.run_stage(binary, "recover", case["endpoint"], copy, creds)
        require(rc != 0 and expected in (copy / "recover.log").read_text()
                and not (state / "sequence-7.json").exists()
                and [digest(p) for p in files] == initial, "fault was not safely refused")
    return faults


def trial(out, apps, examples, cash):
    run = Path(tempfile.mkdtemp(prefix="run-", dir=out))
    for seq in (2, 7):
        name = f"day-sequence-{seq}.json"
        copy_external(FIX / name, run / name)
    intake(examples / "dirac_gate1", run, TWO, SEVEN)
    journal = run / "venue-journal"
    journal.mkdir()
    args = ["--journal", str(journal), "--shards", "1", "--symbols", "1",
            "--orders", "1024", "--instruments", str(CAT)]
    creds = lab.tokens()
    clients = run / "clients.txt"
    log = run / "venue.log"
    try:
        with clients.open("x") as f:
            os.fchmod(f.fileno(), 0o600)
            f.write(f"7 {creds[0]}\n8 {creds[1]}\n")
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sink, log.open("xb") as stream:
            sink.bind(("127.0.0.1", 0))
            cmd = [apps / "planckd", *args, "--identity", "create", "--durable",
                   "--listen", "127.0.0.1:0", "--feed", f"127.0.0.1:{sink.getsockname()[1]}",
                   "--retransmit", "127.0.0.1:0", "--clients", clients, "--on-journal-failure", "stop",
                   "--retain-reports", "1024", "--retain-sessions", "8", "--heartbeat", "0",
                   "--idle-timeout", "0", "--huge", "off", "--idle", "sleep"]
            proc = subprocess.Popen(cmd, cwd=run, env=lab.CHILD_ENV, stdin=subprocess.DEVNULL,
                                    stdout=stream, stderr=subprocess.STDOUT, start_new_session=True)
            try:
                endpoint = lab.wait_ready(proc, log)
                history, epoch = identity(log.read_text())
                case = dict(history=history, generation=1, epoch=epoch, endpoint=endpoint,
                            cash_cents=cash, review_ns=TWO, dispatch_ns=TWO+1000000, next_ns=SEVEN)
                new_json(run / "case.json", case)
                for stage in ("execute", "recover"):
                    require(proc.poll() is None, "venue stopped")
                    rc = lab.run_stage(examples / "managed_gate2", stage, endpoint, run, creds)
                    require(rc == 0, f"{stage} failed in {run.name}, no retry")
                    if stage == "execute":
                        faults = inject(run, examples / "managed_gate2", creds, case)
            finally:
                stopped = lab.stop_venue(proc)
    finally:
        clients.unlink(missing_ok=True)
    require(stopped, "venue did not stop cleanly")
    audit = subprocess.check_output([apps / "planck-state-audit", *args], cwd=run,
                                   env=lab.CHILD_ENV, text=True, timeout=20)
    (run / "audit.txt").write_text(audit)
    require(f"history={history} generation=1\n" in audit and "state audit verified" in audit
            and re.search(r"(?m)^shard=0 commands=\d+ reports=5 events=\d+ trades=1 resting=0$", audit),
            "venue audit differs")
    return dict(verify(run, case), directory=run.name, venue_audit=audit, refusals=faults)


def main(out, apps, examples):
    report = {"status": "failed", "live_trading": False, "runs": []}
    try:
        files = [CAT, FIX / "SHA256SUMS", FIX / "day-sequence-2.json", FIX / "day-sequence-7.json",
                 apps / "planckd", apps / "planck-state-audit", examples / "managed_gate2",
                 examples / "dirac_gate1", ROOT / "riskrt/integrations/planck/Cargo.lock"]
        manifest = {"commits": dict(line.split() for line in (out / "pins").read_text().splitlines()),
                    "rust": "1.97.0", "sha256": {f.name: digest(f) for f in files}}
        new_json(out / "manifest.json", manifest)
        report["manifest_sha256"] = digest(out / "manifest.json")
        for cash in (1000, 10000):
            report["runs"].append(trial(out, apps, examples, cash))
        x, y = report["runs"]
        require(x["case"]["history"] != y["case"]["history"]
                and x["execution"]["request"] != y["execution"]["request"], "reused history")
        report["status"] = "passed"
    except Exception as error:
        report["error"] = str(error)
        raise
    finally:
        new_json(out / "report.json", report)
    print("Gate 2 passed. Both receipts matched. Sequence 7 was never sent.")
    print(out / "report.json")


if __name__ == "__main__":
    os.umask(0o077)
    main(*(Path(s).resolve(strict=True) for s in sys.argv[1:]))
