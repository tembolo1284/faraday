"""Gate 4C.2. Reconcile individual Planck paper reports on one local Ferrumlog node."""
import json
import re
import runpy
import signal
import subprocess as sp
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gate4c as g
import gate4_ready

tmp, out = map(Path, sys.argv[1:])
apps, fl = tmp / "build/apps", tmp / "target/debug"

test = tmp / "planck/tests/e2e/managed_report_replay.py"

g.check(
    g.sha(test) ==
    "f713e686a470b5e96ca02d600eefc61bab550231d133b5b63117899722741690",
    "test pin",
)

trial = runpy.run_path(str(test))["test"]


def collect(death):
    d = out / death.name
    d.mkdir()

    gate4_ready.replay(trial, apps, d, death)

    g.check(
        g.sha(d / "catalog") ==
        "78f311fff7437b5a56cfd4c6e2486036293f1593725cc7a4fdb7f39e7bb652c5",
        "catalog",
    )

    audit = sp.check_output(
        [
            apps / "planck-state-audit",
            "--journal", "venue",
            "--symbols", "1",
            "--shards", "1",
            "--orders", "1024",
            "--instruments", "catalog",
        ],
        cwd=d,
        text=True,
        timeout=20,
    )

    dump = sp.check_output(
        [
            apps / "planck-replay",
            "--file", "venue/shard-00.journal",
            "--dump",
        ],
        cwd=d,
        text=True,
        timeout=20,
    )

    (d / "audit.txt").write_text(audit)
    (d / "journal.txt").write_text(dump)

    history = re.match(
        r"audit_version=1 history=([a-f0-9]{32}) generation=2\n",
        audit,
    )[1]

    g.check(
        "commands=4 reports=5 events=3 trades=1 resting=0\n" in audit
        and audit.endswith("state audit verified\n")
        and dump.endswith("intact\n"),
        "journal",
    )

    for gen, name in enumerate(("create", "resume"), 1):
        identity = f"identity history={history} generation={gen} epoch="

        g.check(
            identity in (d / name).read_text(),
            "venue history mismatch",
        )

    commands = [
        line.split(" ", 2)
        for line in dump.splitlines()[1:5]
    ]

    g.check(
        [c[2] for c in commands] == [
            "all sessions closed",
            "session=7 buy symbol=1 qty=10000 price=9000000 day client_order_id=1",
            "session=8 sell symbol=1 qty=4000 price=9000000 day client_order_id=1",
            "all sessions closed",
        ],
        "wrong paper orders",
    )

    rows, orders = [], []

    for cid, label, role, leaves in [
        (7, "buyer", "maker", 6000),
        (8, "seller", "taker", 0),
    ]:
        original = (d / label).read_text()
        rec = (d / (label + "2")).read_text()

        login = f"logged in client_id={cid} session={cid}"

        g.check(
            login in original and login in rec,
            "client identity",
        )

        lines = re.findall(
            r"^earlier #(\d+): (.+)$",
            rec,
            re.M,
        )

        oid = re.fullmatch(
            r"accepted client_order_id=1 order_id=(\d+) time=\S+",
            lines[0][1],
        )[1]

        orders.append(oid)

        expected = [
            f"accepted client_order_id=1 order_id={oid} time={commands[cid-6][1]}",
            f"executed order_id={oid} qty=4000 price=9000000 leaves={leaves} {role} match_id=1 time={commands[2][1]}",
        ]

        if cid == 7:
            expected.append(
                f"canceled order_id={oid} qty=6000 reason=disconnected time={commands[3][1]}"
            )

        g.check(
            lines == [
                (str(i), msg)
                for i, msg in enumerate(expected, 1)
            ],
            "replay mismatch",
        )

        for n, message in lines:
            kind = message.split()[0]
            suffix = kind

            event = dict(
                history=history,
                client=cid,
                order=int(oid),
                report=int(n),
                kind=kind,
                raw=message,
                instrument="BTC-USD",
            )

            if kind == "executed":
                fields = dict(
                    t.split("=")
                    for t in message.split()
                    if "=" in t
                )

                suffix = "fill:" + fields["match_id"]

                event.update(
                    match=int(fields["match_id"]),
                    lots=int(fields["qty"]),
                    ticks=int(fields["price"]),
                    leaves=int(fields["leaves"]),
                    role=role,
                )

            key = f"planck:{history}:{cid}:{oid}:{suffix}"

            rows.append(
                (
                    key,
                    json.dumps(
                        event,
                        sort_keys=True,
                        separators=(",", ":"),
                    ),
                )
            )

    g.check(orders[0] != orders[1], "shared order")

    print(
        death.name,
        history,
        "5 reports verified against stopped journal",
        flush=True,
    )

    return [rows[i] for i in (0, 3, 1, 4, 2)]


def verify(data, rows, count):
    if data != g.stream(rows[:count]):
        raise ValueError("committed stream mismatch")


def recover(addr, rows, count):
    got = g.cli(fl, addr, "consume", g.TOPIC)

    verify(got, rows, count)

    g.reconcile(fl, addr, rows, count)

    return got


def run():
    rows = collect(signal.SIGTERM) + collect(signal.SIGKILL)

    g.check(
        len(set(k for k, _ in rows)) == 10,
        "event identity collision",
    )

    full = g.stream(rows)

    (out / "expected.tsv").write_bytes(full)

    bad = dict(
        truncated=full[:-1],
        missing=g.stream(rows[:-1]),
        duplicate=g.stream(rows + [rows[0]]),
        swapped=g.stream(rows[::-1]),
        changed=full.replace(b"qty=4000", b"qty=4001", 1),
        foreign=full.replace(
            rows[0][0].encode(),
            rows[5][0].encode(),
            1,
        ),
    )

    bad["future"] = g.stream(rows[:4])

    for case, payload in bad.items():
        try:
            verify(payload, rows, 3 if case == "future" else 10)
        except ValueError:
            print("Expected refusal:", case, flush=True)
            continue

        raise RuntimeError("accepted " + case)

    with g.node(fl, out, 1) as addr:
        g.check(
            g.cli(
                fl,
                addr,
                "create-topic",
                g.TOPIC,
            ).startswith(b"created topic "),
            "topic",
        )

        g.reconcile(fl, addr, rows[:3], 0)

        print("First kill after 3 reports", flush=True)

    with g.node(fl, out, 2) as addr:
        recover(addr, rows[:8], 3)

        print("Second kill after 8 reports", flush=True)

    with g.node(fl, out, 3) as addr:
        recover(addr, rows, 8)

        prior = recover(addr, rows, 10)
        data = g.cli(fl, addr, "consume", g.TOPIC)

        replay = (
            len(data.splitlines())
            - len(prior.splitlines())
        )

        g.check(
            data == prior == full and replay == 0,
            "replay drift",
        )

    (out / "committed.tsv").write_bytes(data)

    trades = {}

    for line in data.splitlines():
        event = json.loads(line.split(b"\t", 2)[2])

        if event["kind"] == "executed":
            pair = (event["history"], event["match"])

            trades.setdefault(pair, []).append(
                (
                    event["client"],
                    event["lots"],
                    event["ticks"],
                )
            )

    g.check(
        len({h for h, m in trades}) == len(trades) == 2
        and all(
            p == [
                (7, 4000, 9000000),
                (8, 4000, 9000000),
            ]
            for p in trades.values()
        ),
        "unpaired execution",
    )

    result = dict(
        schema="faraday-paper-events-v1",
        faraday=(out / "source.txt").read_text().splitlines()[0],
        ferrumlog=g.PIN,
        source_sha256=g.sha(out / "source.txt"),
        committed_sha256=g.sha(out / "committed.tsv"),
        reports=len(rows),
        matches=[
            dict(
                history=h,
                match=m,
                lots=p[0][1],
            )
            for (h, m), p in trades.items()
        ],
        node_kills=2,
        replay_appends=replay,
        refused=sorted(bad),
        gate4_closed=False,
        aws_verified=False,
        live_trading=False,
    )

    text = json.dumps(result, indent=2, sort_keys=True)

    (out / "report.json").write_text(text + "\n")

    print(text)


if __name__ == "__main__":
    run()
