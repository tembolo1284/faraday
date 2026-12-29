"""Client guard on v4. Two live copies of one history, one owner."""
import secrets, shutil, subprocess as sp

from gate4_fork import IOC, accepted, venue
from gate4_owner import ARGS, ENV, check, sha
from gate4_settle import admit, grant, refused

JOURNAL = "venue/shard-00.journal"


def stopped(root, tools, history, orders):
    """Audit a stopped copy. It holds two startup closes and the orders."""
    audit = sp.check_output([tools / "planck-state-audit", *ARGS], cwd=root,
                            env=ENV, text=True, timeout=15)
    (root / "audit").write_text(audit)
    dump = sp.check_output([tools / "planck-replay", "--file", JOURNAL, "--dump"],
                           cwd=root, env=ENV, text=True, timeout=15)
    (root / "replay").write_text(dump)
    counts = f"commands={2 + orders} reports={2 * orders} events=0 trades=0 resting=0\n"
    check(audit.startswith(f"audit_version=1 history={history} generation=2\n")
          and counts in audit and audit.endswith("state audit verified\n"), "audit")
    check(f"commands={2 + orders} new_orders={orders} cancels=0 closes=2 " in dump
          and dump.endswith("intact\n"), "replay")
    return dict(commands=2 + orders, new_orders=orders, reports=2 * orders,
                journal=sha(root / JOURNAL))


def demonstrate(out, tools, winner):
    """Grant term 2 to one live copy. The client must leave the other alone."""
    seed, old, new = (out / name for name in ("seed", "original", "replacement"))
    record = out / "owner"
    for path in (seed / "venue", record):
        path.mkdir(parents=True)
    k, ka, kb = [secrets.randbits(62) + 1 for _ in range(3)]
    check(len({k, ka, kb}) == 3, "key collision")
    with venue(seed, tools, k, True) as (_, _, history, first):
        pass
    prefix = sha(seed / JOURNAL)
    grant(record, 1, history, 1, first, "seed", prefix)
    for copy in (old, new):
        shutil.copytree(seed / "venue", copy / "venue")
        for name in ("venue.identity", "shard-00.journal"):
            check(sha(seed / "venue" / name) == sha(copy / "venue" / name), "bad copy")
    loser = "original" if winner == "replacement" else "replacement"
    with venue(old, tools, ka) as (a, sa, ha, ea):
        with venue(new, tools, kb) as (b, sb, hb, eb):
            check(history == ha == hb and len({first, ea, eb}) == 3, "lineage")
            live = dict(original=(sa, ea, old), replacement=(sb, eb, new))
            ack = {n: (c[2] / "login.bin").read_bytes() for n, c in live.items()}
            no = dict(before_transfer=[refused(admit, record, history, 2, ack[n])
                                       for n in sorted(live)])
            grant(record, 2, history, 2, live[winner][1], winner, prefix)
            no["rival_grant"] = refused(grant, record, 2, history, 2,
                                        live[loser][1], loser, prefix)
            no["stale_copy"] = refused(admit, record, history, 2, ack[loser])
            check(admit(record, history, 2, ack[winner]) == 2, "owner refused")
            sock, _, root = live[winner]
            sock.sendall(IOC)
            order = accepted(sock, root)
            check(a.poll() is None and b.poll() is None, "a copy exited early")
    check(not (live[loser][2] / "reports.bin").exists(), "stale copy has reports")
    used = stopped(live[winner][2], tools, history, 1)
    unused = stopped(live[loser][2], tools, history, 0)
    print("owner", winner, "took client order 1 |", loser, "stayed live and unused")
    return dict(owner=winner, history=history, generation=2, seed_epoch=first,
                original_epoch=ea, replacement_epoch=eb, order=order,
                refusals=no, used=used, unused=unused, fenced="client",
                result="stale-copy-unused", trades=0)
