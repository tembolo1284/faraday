"""Twin venues on wire v5. The venue refuses a client that follows the owner."""
import json, re, secrets, shutil, socket, struct, sys, tempfile
from contextlib import ExitStack
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from gate4_fork import IOC, accepted
from gate4_handoff import JOURNAL, grown, stop, stopped, venue
from gate4_owner import check, receive, sha
from gate4_settle import chain, grant, refused

REQUEST = struct.Struct("<HBBHHIIQQQQQQ")
ACCEPTED = struct.Struct("<HBBHHQQQQQQQ")
REASONS = {5: "wrong venue", 6: "stale venue", 7: "twin venue"}
TWIN = (r"^planckd: WARNING: a client follows generation 2 of this history "
        r"under another epoch\.")


def login(stack, addr, key, epoch=0, known=(0, 0, 0)):
    """Log in as client 7 on wire v5. Return the socket and the answer."""
    sock = stack.enter_context(socket.create_connection(addr, 5))
    sock.sendall(REQUEST.pack(64, 1, 0, 5, 0, 7, 0, key, epoch, 1, *known))
    head = receive(sock, 4)
    size, kind = struct.unpack("<HB", head[:3])
    body = receive(sock, size - 4)
    if kind == 3:
        check(size == 8 and body[0] in REASONS, "unexpected login refusal")
        return sock, REASONS[body[0]]
    check((size, kind) == (64, 2), "unexpected login answer")
    fields = ACCEPTED.unpack(head + body)
    check(fields[3] == 7 and fields[6:9] == (1, 1, 0), "unexpected session state")
    history = f"{fields[9]:016x}{fields[10]:016x}"
    return sock, dict(history=history, generation=fields[11], epoch=fields[5])


def admit(record, answer):
    """Client rule on v5. All three values come off the wire."""
    check(isinstance(answer, dict), "login was refused")
    now = chain(record)[-1]
    check((answer["history"], answer["generation"], answer["epoch"]) ==
          (now["history"], now["generation"], now["epoch"]),
          "session is not bound to the current owner")
    return now["term"]


def demonstrate(out, tools, winner):
    """Two venues from one journal. Only the granted one may take the order."""
    seed, old, new = (out / name for name in ("seed", "original", "replacement"))
    record = out / "owner"
    for path in (seed / "venue", record):
        path.mkdir(parents=True)
    k, ka, kb = [secrets.randbits(62) + 1 for _ in range(3)]
    check(len({k, ka, kb}) == 3, "key collision")
    with venue(seed, tools, k, "create") as (p, _, history, g, e0):
        check(int(history, 16) and g == 1, "seed identity")
        stop(p)
    origin = (seed / JOURNAL).read_bytes()
    prefix = sha(seed / JOURNAL)
    grant(record, 1, history, 1, e0, "seed", prefix)
    for copy in (old, new):
        shutil.copytree(seed / "venue", copy / "venue")
    high, low = int(history[:16], 16), int(history[16:], 16)
    loser = "original" if winner == "replacement" else "replacement"
    with ExitStack() as stack:
        a, to_a, ha, ga, ea = stack.enter_context(venue(old, tools, ka))
        b, to_b, hb, gb, eb = stack.enter_context(venue(new, tools, kb))
        check((ha, ga, hb, gb) == (history, 2, history, 2) and
              len({e0, ea, eb}) == 3, "twin identities")
        grown(a, old, len(origin))
        grown(b, new, len(origin))
        live = dict(original=(a, to_a, ka, ea, old), replacement=(b, to_b, kb, eb, new))
        # A client that knows nothing is taken in by either twin. Its
        # hang-up is one journal entry on each, and it sends no order.
        blind = {}
        for name, (process, addr, key, epoch, root) in sorted(live.items()):
            sock, answer = login(stack, addr, key)
            check(answer == dict(history=history, generation=2, epoch=epoch),
                  "the venue did not name itself")
            blind[name] = refused(admit, record, answer)
            size = (root / JOURNAL).stat().st_size
            sock.close()
            grown(process, root, size)
        _, good, good_key, owner_epoch, used_root = live[winner]
        _, bad, bad_key, _, unused_root = live[loser]
        grant(record, 2, history, 2, owner_epoch, winner, prefix)
        follows = dict(epoch=owner_epoch, known=(high, low, 2))
        no = dict(
            twin=login(stack, bad, bad_key, **follows)[1],
            stale=login(stack, bad, bad_key, known=(high, low, 3))[1],
            wrong=login(stack, bad, bad_key, known=(high ^ 1, low, 2))[1])
        check(no == dict(twin="twin venue", stale="stale venue", wrong="wrong venue"),
              f"the other twin answered {no}")
        sock, answer = login(stack, good, good_key, **follows)
        check(admit(record, answer) == 2, "owner refused")
        sock.sendall(IOC)
        order = accepted(sock, used_root)
        check(a.poll() is None and b.poll() is None, "a venue exited early")
        stop(b)
        stop(a)
    check(not (unused_root / "reports.bin").exists(), "the refused twin has reports")
    warned = len(re.findall(TWIN, (unused_root / "startup").read_text(), re.M))
    check(warned == 1, "the refused twin did not warn its operator")
    check(not re.search(TWIN, (used_root / "startup").read_text(), re.M),
          "the owner warned of a twin")
    used = stopped(used_root, tools, history, 2, 3, 1)
    unused = stopped(unused_root, tools, history, 2, 3, 0)
    print("owner", winner, "took client order 1 |", loser, "refused the client as a twin")
    return dict(owner=winner, history=history, generation=2, seed_epoch=e0,
                original_epoch=ea, replacement_epoch=eb, order=order,
                uninformed=blind, refusals=no, operator_warnings=warned,
                used=used, unused=unused, fenced="venue",
                result="twin-refused-by-venue", trades=0)


def exercise(tools, store, tree, pin, compiler):
    out = Path(tempfile.mkdtemp(prefix="v5.", dir=store))
    print("Wire v5 evidence", out, flush=True)
    names = ("planckd", "planck-state-audit", "planck-replay")
    built = {name: sha(tools / name) for name in names}
    trials = [demonstrate(out / name, tools, name)
              for name in ("replacement", "original")]
    report = dict(schema="faraday-v5-twin-v1", scope="loopback", live_trading=False,
                  pins=dict(planck=pin), compiler=compiler, tools=built, trials=trials,
                  wire_fields=["history", "generation", "epoch"], out_of_band=[])
    (out / "report.json").write_text(json.dumps(report, sort_keys=True, indent=2) + "\n")
    (out / "faraday.tree").write_text(tree + "\n")
    files = sorted(p for p in out.rglob("*") if p.is_file())
    sums = out / "evidence.sha256"
    sums.write_text("".join(f"{sha(p)}  {p.relative_to(out)}\n" for p in files))
    print("V5 TWIN REFUSED - the venue turned the informed client away.",
          "An uninformed client is still taken in. Gate 4 OPEN.")
    print("Recheck with ./faraday verify", out.name, sha(sums))


if __name__ == "__main__":
    check(len(sys.argv) == 6, "usage: gate4_v5.py TOOLS STORE TREE PIN COMPILER")
    exercise(Path(sys.argv[1]), Path(sys.argv[2]), *sys.argv[3:])
