"""Handoff and lineage on wire v5. Where generations decide, and where they cannot."""
import hashlib, json, re, secrets, shutil, signal, sys, tempfile
from contextlib import ExitStack
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from gate4_fork import IOC, accepted
from gate4_handoff import JOURNAL, grown, stop, stopped, successor, venue
from gate4_owner import check, paused, sha, wait
from gate4_settle import grant, refused
from gate4_v5 import admit, login

STALE = r"^planckd: WARNING: a client has seen generation (\d+) of this history\."


def warned(root):
    return [int(g) for g in re.findall(STALE, (root / "startup").read_text(), re.M)]


def hang_up(sock, process, root):
    """Close a session and wait for the venue to journal it."""
    size = (root / JOURNAL).stat().st_size
    sock.close()
    grown(process, root, size)


def begin(out, tools):
    """A seed, then an original that owns term 2."""
    seed, old = out / "seed", out / "original"
    record = out / "owner"
    for path in (seed / "venue", record):
        path.mkdir(parents=True)
    k, ka, ks = [secrets.randbits(62) + 1 for _ in range(3)]
    check(len({k, ka, ks}) == 3, "key collision")
    with venue(seed, tools, k, "create") as (p, _, history, g, e0):
        check(int(history, 16) and g == 1, "seed identity")
        stop(p)
    grant(record, 1, history, 1, e0, "seed", sha(seed / JOURNAL))
    shutil.copytree(seed / "venue", old / "venue")
    name = (int(history[:16], 16), int(history[16:], 16))
    return seed, old, record, history, name, e0, ka, ks


def stale(out, tools):
    """The old owner has an order queued when ownership moves on."""
    seed, old, record, history, name, e0, ka, ks = begin(out, tools)
    new = out / "successor"
    origin = (seed / JOURNAL).read_bytes()
    with ExitStack() as stack:
        a, to_a, ha, ga, ea = stack.enter_context(venue(old, tools, ka))
        check((ha, ga) == (history, 2) and ea != e0, "old owner identity")
        grown(a, old, len(origin))
        grant(record, 2, history, 2, ea, "original", sha(seed / JOURNAL))
        sa, was = login(stack, to_a, ka, epoch=ea, known=(*name, 2))
        check(admit(record, was) == 2, "old owner refused")
        a.send_signal(signal.SIGSTOP)
        wait(a, lambda: paused(a))
        sa.sendall(IOC)
        base = (old / JOURNAL).read_bytes()
        shutil.copytree(old / "venue", new / "venue")
        s, to_s, hs, gs, es = stack.enter_context(venue(new, tools, ks))
        check((hs, gs) == (history, 3) and es not in (e0, ea), "successor identity")
        grown(s, new, len(base))
        successor(base, (new / JOURNAL).read_bytes())
        grant(record, 3, history, 3, es, "successor", hashlib.sha256(base).hexdigest())
        follows = dict(epoch=es, known=(*name, 3))
        _, now = login(stack, to_s, ks, **follows)
        check(admit(record, now) == 3, "successor refused")
        a.send_signal(signal.SIGCONT)
        order = accepted(sa, old)
        no = dict(late_reports=refused(admit, record, was))
        hang_up(sa, a, old)
        no["old_owner"] = login(stack, to_a, ka, **follows)[1]
        check(no["old_owner"] == "stale venue", f"the old owner answered {no}")
        check(s.poll() is None, "successor exited early")
        stop(a)
        stop(s)
    check(warned(old) == [3] and not warned(new), "operator warnings")
    was_audit = stopped(old, tools, history, 2, 3, 1)
    now_audit = stopped(new, tools, history, 3, 3, 0)
    print("stale | the old owner refused the informed client, after one void order")
    return dict(drill="stale", history=history, seed_epoch=e0, original_epoch=ea,
                successor_epoch=es, order=order, refusals=no, original=was_audit,
                successor=now_audit, handoff=hashlib.sha256(base).hexdigest(),
                claim="void on the stale writer, absent on the owner", resent=False,
                void_orders=1, fenced="venue, at the next login", trades=0)


def restart(root, tools, key, count):
    """Start a stopped venue again, keeping each startup log."""
    (root / "startup").rename(root / f"startup.{count}")
    return venue(root, tools, key)


def lineage(out, tools):
    """A restored replacement owns term 3. The stale original reaches generation 4."""
    seed, old, record, history, name, e0, ka, kr = begin(out, tools)
    new = out / "replacement"
    with venue(old, tools, ka) as (a, _, ha, ga, ea):
        check((ha, ga) == (history, 2), "original identity")
        grown(a, old, len((seed / JOURNAL).read_bytes()))
        grant(record, 2, history, 2, ea, "original", sha(seed / JOURNAL))
        stop(a)
    base = (old / JOURNAL).read_bytes()
    shutil.copytree(old / "venue", new / "venue")
    with ExitStack() as stack:
        r, to_r, hr, gr, er = stack.enter_context(venue(new, tools, kr))
        check((hr, gr) == (history, 3), "replacement identity")
        grown(r, new, len(base))
        successor(base, (new / JOURNAL).read_bytes())
        grant(record, 3, history, 3, er, "replacement", hashlib.sha256(base).hexdigest())
        with restart(old, tools, ka, 1) as (a, _, _, g3, _):
            check(g3 == 3, "first restart")
            grown(a, old, len(base))
            stop(a)
        size = (old / JOURNAL).stat().st_size
        a, to_a, _, g4, e4 = stack.enter_context(restart(old, tools, ka, 2))
        check(g4 == 4 and e4 not in (e0, ea, er), "second restart")
        grown(a, old, size)
        # A client that follows generations alone believes the stale original.
        sock, seen = login(stack, to_a, ka)
        check(seen == dict(history=history, generation=4, epoch=e4), "stale original")
        by_generation = dict(
            original="accepted",
            replacement=login(stack, to_r, kr, epoch=e4, known=(*name, 4))[1])
        check(by_generation["replacement"] == "stale venue", f"{by_generation}")
        hang_up(sock, a, old)
        # A client that follows the record reaches the owner and no other.
        follows = dict(epoch=er, known=(*name, 3))
        sock, answer = login(stack, to_a, ka, **follows)
        check(answer == seen, "the stale original did not take the informed client in")
        by_record = dict(original=refused(admit, record, answer))
        hang_up(sock, a, old)
        sock, answer = login(stack, to_r, kr, **follows)
        check(admit(record, answer) == 3, "owner refused")
        sock.sendall(IOC)
        order = accepted(sock, new)
        by_record["replacement"] = "admitted, term 3"
        stop(a)
        stop(r)
    check(warned(new) == [4] and not warned(old), "operator warnings")
    stale_audit = stopped(old, tools, history, 4, 6, 0)
    owner_audit = stopped(new, tools, history, 3, 3, 1)
    print("lineage | generations favour the stale original, the record does not")
    return dict(drill="lineage", history=history, owner="replacement", order=order,
                owner_generation=3, stale_generation=4, by_generation=by_generation,
                by_record=by_record, owner_warned_as_stale=True,
                original=stale_audit, replacement=owner_audit,
                venue_refused_the_stale_original=False, fenced="client, by the record",
                result="generation-order-inverted", trades=0)


def exercise(tools, store, tree, pin, compiler):
    out = Path(tempfile.mkdtemp(prefix="v5.", dir=store))
    print("Wire v5 evidence", out, flush=True)
    names = ("planckd", "planck-state-audit", "planck-replay")
    built = {name: sha(tools / name) for name in names}
    trials = [stale(out / "stale", tools), lineage(out / "lineage", tools)]
    report = dict(schema="faraday-v5-handoff-v1", scope="loopback", live_trading=False,
                  pins=dict(planck=pin), compiler=compiler, tools=built, trials=trials,
                  wire_fields=["history", "generation", "epoch"], out_of_band=[])
    (out / "report.json").write_text(json.dumps(report, sort_keys=True, indent=2) + "\n")
    (out / "faraday.tree").write_text(tree + "\n")
    files = sorted(p for p in out.rglob("*") if p.is_file())
    sums = out / "evidence.sha256"
    sums.write_text("".join(f"{sha(p)}  {p.relative_to(out)}\n" for p in files))
    print("V5 HANDOFF AND LINEAGE - a stale generation is refused by the venue.",
          "A wrong lineage is refused only by the record. Gate 4 OPEN.")
    print("Recheck with ./faraday verify", out.name, sha(sums))


if __name__ == "__main__":
    check(len(sys.argv) == 6, "usage: gate4_v5_handoff.py TOOLS STORE TREE PIN COMPILER")
    exercise(Path(sys.argv[1]), Path(sys.argv[2]), *sys.argv[3:])
