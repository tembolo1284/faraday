"""Settle a recorded v4 fork against an ownership record. Offline only."""
import json, os, re, secrets, shutil, struct, tempfile
from pathlib import Path

from gate4c import check, sha

SCHEMA = "faraday-owner-record-v1"
ZERO = "0" * 64
IDENTITY = r"^identity history=([0-9a-f]{32}) generation=(\d+) epoch=(\d+)$"
KEYS = sorted(("schema", "term", "history", "generation", "epoch",
               "writer", "prefix", "previous"))


def entry(root, term):
    return root / f"term-{term:08d}.json"


def chain(root):
    """Validate every entry. The last one is the current owner."""
    names = sorted(p.name for p in root.iterdir())
    check(names == [entry(root, n + 1).name for n in range(len(names))],
          "gap or stray file in the ownership record")
    rows, previous = [], ZERO
    for term in range(1, len(names) + 1):
        row = json.loads(entry(root, term).read_bytes())
        check(sorted(row) == KEYS and row["schema"] == SCHEMA and
              row["term"] == term and row["previous"] == previous,
              "broken ownership record")
        if rows:
            check(row["history"] == rows[0]["history"] and
                  row["generation"] > rows[-1]["generation"] and
                  row["epoch"] not in {r["epoch"] for r in rows},
                  "inconsistent ownership record")
        rows.append(row)
        previous = sha(entry(root, term))
    return rows


def propose(root, term, history, generation, epoch, writer, prefix):
    """Validate one grant against the record as it stands now."""
    rows = chain(root)
    check(term == len(rows) + 1, "stale or skipped term")
    check(re.fullmatch("[0-9a-f]{32}", history) and int(history, 16) and
          generation > 0 and 0 < epoch < 2**64 and
          re.fullmatch("[0-9a-f]{64}", prefix), "bad grant")
    if rows:
        check(history == rows[0]["history"], "foreign history")
        check(generation > rows[-1]["generation"], "generation did not advance")
        check(epoch not in {r["epoch"] for r in rows}, "reused epoch")
    return dict(schema=SCHEMA, term=term, history=history, generation=generation,
                epoch=epoch, writer=writer, prefix=prefix,
                previous=sha(entry(root, term - 1)) if rows else ZERO)


def commit(root, row):
    """Publish a proposal. The hard link is the only compare and swap."""
    draft = root.parent / (".grant." + secrets.token_hex(8))
    try:
        with draft.open("x") as f:
            f.write(json.dumps(row, sort_keys=True) + "\n")
            f.flush()
            os.fsync(f.fileno())
        os.link(draft, entry(root, row["term"]))
    finally:
        draft.unlink(missing_ok=True)
    fd = os.open(root, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)
    return row


def grant(root, *request):
    return commit(root, propose(root, *request))


def admit(root, history, generation, ack):
    """Client rule before any send. Wire v4 supplies only the epoch."""
    check(len(ack) == 40, "short login acceptance")
    size, kind, _, _, epoch, _, _, _ = struct.unpack("<HHHHQQQQ", ack)
    check((size, kind) == (40, 2), "not a v4 login acceptance")
    now = chain(root)[-1]
    check((history, generation, epoch) ==
          (now["history"], now["generation"], now["epoch"]),
          "session is not bound to the current owner")
    return now["term"]


def refused(action, *args):
    try:
        action(*args)
    except (ValueError, FileExistsError) as error:
        return type(error).__name__ + ": " + str(error).split(":")[0][:60]
    raise ValueError("accepted a request that must be refused")


def identity(root):
    (history, generation, epoch), = re.findall(
        IDENTITY, (root / "startup").read_text(), re.M)
    return history, int(generation), int(epoch)


def branch(root):
    history, generation, epoch = identity(root)
    ack = (root / "login.bin").read_bytes()
    accepted, canceled = struct.iter_unpack(
        "<HHIQQQ", (root / "reports.bin").read_bytes())
    check(accepted[:4] == (32, 32, 0, 1) and
          canceled[:5] == (32, 35, 1, accepted[4], 1), "unexpected reports")
    return dict(history=history, generation=generation, epoch=epoch, ack=ack,
                order=accepted[4])


def settle(root, seed, prefix, copies, winner):
    """Grant term 2 to one copy and judge both recorded sessions."""
    loser, = set(copies) - {winner}
    record = root / "owner"
    record.mkdir(parents=True)
    history, _, first = seed
    win, lose = copies[winner], copies[loser]
    args = lambda c, name: (history, c["generation"], c["epoch"], name, prefix)
    grant(record, 1, history, 1, first, "seed", prefix)
    no = dict(
        before_transfer=[refused(admit, record, history, c["generation"], c["ack"])
                         for c in (win, lose)],
        skipped_term=refused(grant, record, 3, *args(win, winner)),
        foreign_history=refused(grant, record, 2, "f" * 32, 2, win["epoch"],
                                winner, prefix),
        same_generation=refused(grant, record, 2, history, 1, win["epoch"],
                                winner, prefix),
        reused_epoch=refused(grant, record, 2, history, 2, first, winner, prefix))
    first_bid, second_bid = (propose(record, 2, *args(c, n))
                             for c, n in ((win, winner), (lose, loser)))
    commit(record, first_bid)
    no["lost_race"] = refused(commit, record, second_bid)
    no["late_grant"] = refused(grant, record, 2, *args(lose, loser))
    no["superseded_seed"] = refused(
        admit, record, history, 1,
        struct.pack("<HHHHQQQQ", 40, 2, 7, 0, first, 1, 1, 0))
    damaged = root / "damaged"
    shutil.copytree(record, damaged)
    with entry(damaged, 1).open("a") as f:
        f.write(" ")
    no["damaged_record"] = refused(chain, damaged)
    verdicts = {}
    for name, c in sorted(copies.items()):
        try:
            term = admit(record, c["history"], c["generation"], c["ack"])
            verdicts[name] = dict(session="admitted", term=term, order=c["order"],
                                  epoch=c["epoch"], claim="terminal, canceled unfilled")
        except ValueError:
            verdicts[name] = dict(session="void", term=None, order=c["order"],
                                  epoch=c["epoch"],
                                  claim="unknown, keep the hold and never resend")
    check([n for n, v in verdicts.items() if v["session"] == "admitted"] == [winner]
          and verdicts[loser]["session"] == "void", "expected exactly one owner")
    print("owner", winner, "term 2 | void", loser, "| client order 1 settles once")
    return dict(owner=winner, verdicts=verdicts, refusals=no,
                record=[sha(entry(record, n)) for n in (1, 2)])


def exercise(fork, digest, tree):
    report = json.loads((fork / "report.json").read_bytes())
    trial, = report["trials"]
    check(report["schema"] == "faraday-v4-fork-v1" and report["scope"] == "loopback"
          and report["live_trading"] is False and trial["fenced"] is False
          and trial["result"] == "double-admission", "expected a recorded v4 fork")
    seed = identity(fork / "seed")
    copies = {name: branch(fork / name) for name in ("original", "replacement")}
    old, new = copies["original"], copies["replacement"]
    check(seed == (trial["history"], 1, trial["seed_epoch"]) and
          all((c["history"], c["generation"]) == (seed[0], 2) for c in copies.values())
          and (old["epoch"], new["epoch"]) ==
          (trial["original_epoch"], trial["replacement_epoch"])
          and old["order"] == new["order"] == trial["original_order"]
          == trial["replacement_order"] and old["ack"] != new["ack"],
          "evidence disagrees with its report")
    journal = "venue/shard-00.journal"
    start = (fork / "seed" / journal).read_bytes()
    extends = {name: (fork / name / journal).read_bytes().startswith(start)
               for name in sorted(copies)}
    prefix = sha(fork / "seed" / journal)
    out = Path(tempfile.mkdtemp(prefix="settle.", dir=fork.parent))
    print("Settlement evidence", out, flush=True)
    orderings = [settle(out / name, seed, prefix, copies, name)
                 for name in ("replacement", "original")]
    summary = dict(schema="faraday-v4-settle-v1", scope="recorded-loopback",
                   live_trading=False, source=fork.name, digest=digest,
                   pins=report["pins"], history=seed[0], prefix=prefix,
                   prefix_extends=extends, wire_fields=["epoch"],
                   out_of_band=["history", "generation"], orderings=orderings,
                   result="one-owner-per-ordering", prevented=False)
    (out / "report.json").write_text(json.dumps(summary, sort_keys=True, indent=2) + "\n")
    (out / "faraday.tree").write_text(tree + "\n")
    files = sorted(p for p in out.rglob("*") if p.is_file())
    sums = out / "evidence.sha256"
    sums.write_text("".join(f"{sha(p)}  {p.relative_to(out)}\n" for p in files))
    print("V4 SETTLED - one owner per ordering, stale session void.",
          "Admission was not prevented. Gate 4 OPEN.")
    return out, sha(sums)
