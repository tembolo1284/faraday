"""Offline checks. The runner owns the stopped directory and both processes."""
import hashlib
import json
import re
import subprocess
from paper_spot_recovery import CAT, digest, lab, new_json, require


def tool(binary, *args):
    return subprocess.check_output([binary, *args], text=True, env=lab.CHILD_ENV, timeout=20)


def audit(run, apps, args, name):
    text = tool(apps / "planck-state-audit", *args)
    with (run / name).open("x") as out:
        out.write(text)
    m = re.fullmatch(
        r"audit_version=1 history=([0-9a-f]{32}) generation=(\d+)\n"
        r"shard=0 commands=(\d+) reports=(\d+) events=(\d+) trades=(\d+) resting=(\d+)\n"
        r"shard=0 command=([0-9a-f]{16}) state=([0-9a-f]{16}) reports=([0-9a-f]{16}) "
        r"market=([0-9a-f]{16}) clients=([0-9a-f]{16})\nstate audit verified\n", text)
    require(m, "invalid offline audit")
    keys = "history generation commands reports events trades resting command state report market clients"
    return {k: int(v) if 1 <= i <= 6 else v
            for i, (k, v) in enumerate(zip(keys.split(), m.groups(), strict=True))}


def baseline(run, apps, args, case, opened):
    journal = run / "venue-journal"
    before = audit(run, apps, args, "before.audit")
    require(before["history"] == case["history"] and before["generation"] == 1
            and before["trades"] == 1 and before["resting"] == int(opened)
            and before["reports"] == 5-int(opened), "wrong restart boundary")
    tool(apps / "planck-checkpoint", "--capture", "--journal", journal, "--shards", "1")
    raw = tool(apps / "planck-checkpoint", "--verify", "--journal", journal)
    require(" appended=0 " in raw, "unverified baseline")
    with (run / "baseline.txt").open("x") as f:
        f.write(raw)
    return before, digest(journal / "venue.checkpoint"), digest(CAT)


def probe(run, case, endpoint, baseline_data):
    before, checkpoint, catalog = baseline_data
    text = (run / "resume.log").read_text()
    lines = [s for s in text.splitlines() if s.startswith("identity ")]
    require(len(lines) == 1, "ambiguous resume")
    m = re.fullmatch(r"identity history=([0-9a-f]{32}) generation=(\d+) epoch=(\d+)", lines[0])
    require(m and m[1] == case["history"] and int(m[2]) > case["generation"]
            and 0 < int(m[3]) < 2**64 and int(m[3]) != case["epoch"]
            and digest(CAT) == catalog, "unrelated resume")
    return dict(history=case["history"], generation=case["generation"], epoch=case["epoch"],
                resumed_history=m[1], resumed_generation=int(m[2]), resumed_epoch=int(m[3]),
                endpoint=endpoint, catalog=catalog, checkpoint=checkpoint, open=bool(before["resting"]))


def id_record(previous, payload):
    """Exact client-ID journal checksum encoding, not a venue identity decision."""
    hashed = hashlib.sha256(b"pauli-planck-client-ids-v1\n" + previous + b"\n" + payload)
    return hashed.hexdigest().encode("ascii") + b" " + payload + b"\n"


def floor_record(history, generation, epoch):
    value = int(history, 16)
    return json.dumps(dict(history_high=value >> 64, history_low=value & (2**64 - 1),
                           generation=generation, epoch=epoch), separators=(",", ":")).encode()


def verify_id_append(before, after, resume):
    # This runner has exactly one allocation per client before observation.
    # Keep the original bytes and require the one canonical floor record;
    # the Rust ClientIds reader independently validates the chain and Following.
    lines = before.splitlines(keepends=True)
    require(len(lines) == 3 and before.endswith(b"\n"), "unexpected original ID records")
    old = floor_record(resume["history"], resume["generation"], resume["epoch"])
    require(lines[1] == id_record(lines[0][:64], old), "wrong original venue floor")
    previous = b""
    for line in lines:
        require(line == id_record(previous, line[65:-1]), "bad original ID chain")
        previous = line[:64]
    new = floor_record(resume["resumed_history"], resume["resumed_generation"], resume["resumed_epoch"])
    require(after == before + id_record(previous, new), "unexpected venue ID journal change")


def capture_ids(run):
    base = run / "identity-before"
    base.mkdir()
    for who in ("maker", "taker"):
        source = run / "riskrt-state" / who / "ids.journal"
        require(source.is_file() and not source.is_symlink(), "invalid ID file")
        with (base / (who + ".journal")).open("xb") as out:
            out.write(source.read_bytes())


def verify_observation(run, original, current, resume):
    changed = set()
    added = {f"riskrt-state/{who}/resume.{kind}" for who in ("maker", "taker")
             for kind in ("orders", "reports")}
    require(current.keys() == original.keys() | added, "unexpected files during observation")
    for who in ("maker", "taker"):
        name = f"riskrt-state/{who}/ids.journal"
        old = (run / "identity-before" / (who + ".journal")).read_bytes()
        require(hashlib.sha256(old).hexdigest() == original[name], "prior ID snapshot changed")
        now = (run / name).read_bytes()
        require(hashlib.sha256(now).hexdigest() == current[name], "observed ID changed")
        verify_id_append(old, now, resume)
        changed.add(name)
    require(all(current[name] == value for name, value in original.items() if name not in changed),
            "observation mutated prior execution state")
    return {name: dict(before=original[name], after=current[name]) for name in sorted(changed)}


def seal(run, apps, args, before, resume, wire_v5=False):
    journal = run / "venue-journal"
    require(digest(journal / "venue.checkpoint") == resume["checkpoint"]
            and digest(CAT) == resume["catalog"], "changed checkpoint or catalog")
    raw = tool(apps / "planck-checkpoint", "--verify", "--journal", journal)
    with (run / "verified.txt").open("x") as f:
        f.write(raw)
    after = audit(run, apps, args, "after.audit")
    require(raw.startswith(f'history={resume["history"]} checkpoint_generation=1 '
                           f'current_generation={resume["resumed_generation"]}\n'
                           f'shard=0 checkpoint_sequence={before["commands"]} '
                           f'current_sequence={after["commands"]} appended=1 ')
            and raw.endswith("checkpoint verified\n"), "invalid checkpoint continuation")
    dump = tool(apps / "planck-replay", "--file", journal / "shard-00.journal", "--dump")
    with (run / "commands.txt").open("x") as f:
        f.write(dump)
    lines = dump.splitlines()
    require(lines[-1] == "intact" and " new_orders=2 " in lines[-2]
            and lines[-3].endswith(" all sessions closed")
            and lines[-3].split()[0] == str(after["commands"]), "unexpected command suffix")
    names = ["case.json", "venue-journal/shard-00.journal", "before.audit", "after.audit", "verified.txt"]
    names += [f"riskrt-state/{side}/{file}" for side in ("maker", "taker")
              for file in ("reports.journal", "orders.journal", "claims.journal", "cancels.journal",
                           "resume.reports", "resume.orders")]
    if wire_v5:
        for side in ("maker", "taker"):
            names += [f"identity-before/{side}.journal", f"riskrt-state/{side}/ids.journal"]
    doc = dict(before=before, after=after, resume=resume, appended=1,
               files={name: digest(run / name) for name in names})
    new_json(run / "continuation.json", doc)
    return digest(run / "continuation.json")
