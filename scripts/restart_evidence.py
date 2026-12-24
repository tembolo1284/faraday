"""Offline checks. The runner owns the stopped directory and both processes."""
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


def seal(run, apps, args, before, resume):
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
    doc = dict(before=before, after=after, resume=resume, appended=1,
               files={name: digest(run / name) for name in names})
    new_json(run / "continuation.json", doc)
    return digest(run / "continuation.json")
