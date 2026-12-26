"""Gate 4C.5. A single paper writer with one unresolved append."""
import contextlib
import io
import json
import select
import signal
import socket
import subprocess as sp
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gate4_raft as q

g, out, fl = q.g, q.out, q.fl
check = g.check


def take(sock, n):
    data = bytearray()
    while len(data) < n:
        chunk = sock.recv(n - len(data))
        check(chunk, "early EOF in fault relay")
        data.extend(chunk)
    return bytes(data)


def relay(client, server, offset, record, forward):
    # One cleartext HTTP/2 connection for the pinned unary Produce RPC.
    client.settimeout(5)
    preface = take(client, 24)
    check(preface == b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", "client preface")
    server.sendall(preface)

    request = reply = b""

    for _ in range(64):
        ready, _, _ = select.select([client, server], [], [], 5)
        check(ready, "relay stalled")

        src = ready[0]
        header = take(src, 9)
        size = int.from_bytes(header[:3], "big")
        stream = int.from_bytes(header[5:], "big") & 0x7fffffff

        check(size <= 65536 and stream in (0, 1), "unexpected frame")
        payload = take(src, size)

        if not stream:
            dst = server if src is client else client
            dst.sendall(header + payload)
            continue

        if src is client:
            if forward:
                server.sendall(header + payload)
            if header[3] == 0:
                request += payload
        elif header[3] == 0:
            reply += payload

        # Never pass a response stream to the writer.
        if all(v.encode() in request for v in record) and (not forward or len(reply) >= 9):
            # Uncompressed gRPC, four protobuf bytes: offset and count.
            expected = bytes([0, 0, 0, 0, 4, 8, offset, 16, 1]) if forward else b""
            check(reply == expected, "unexpected ProduceResponse")
            return reply

    raise RuntimeError("relay frame limit")


def inject(leader, offset, record, forward):
    host = "127.0.0.1"
    port = int(q.addr[leader].split(":")[1])

    with socket.socket() as listener:
        listener.bind((host, 0))
        listener.listen(1)
        listener.settimeout(8)

        endpoint = f"{host}:{listener.getsockname()[1]}"

        cmd = [
            fl/"fl",
            "--endpoints", endpoint,
            "--timeout", "4",
            "produce", g.TOPIC,
            "--key", *record
        ]

        with sp.Popen(cmd, stdin=sp.DEVNULL, stdout=sp.PIPE,
                      stderr=sp.PIPE, env=g.ENV) as p:
            try:
                with listener.accept()[0] as client, socket.create_connection((host, port), 5) as server:
                    reply = relay(client, server, offset, record, forward)
                    stdout, error = p.communicate(timeout=8)
            finally:
                if p.poll() is None:
                    p.kill()

            (out/f"client-{offset}.txt").write_bytes(error)

            check(
                p.returncode == 1 and not stdout and
                b"after 1 try: no reply from" in error,
                "expected one ambiguous attempt"
            )

    return reply.hex()


def barrier(tag):
    # A status-only poll cannot give the number of committed paper records.
    with contextlib.redirect_stdout(io.StringIO()):
        state = q.snapshot(tag)

    q.stages[-1]["reports"] = None

    print(
        tag,
        "leader", state[0],
        "term", state[1],
        "applied", state[2],
        flush=True
    )

    return state


def resolve(rows, offset, copies):
    # The decision gets no fault flag or intercepted reply.
    check(len(copies) == 2 and copies[0] == copies[1], "survivors disagree")

    for count in (offset, offset + 1):
        if copies[0] == g.stream(rows[:count]):
            return count

    raise ValueError("unrecognized committed prefix")


def refusals(rows):
    prefix = g.stream(rows[:3])
    present = g.stream(rows[:4])

    bad = [
        [prefix],
        [prefix, present]
    ]

    for wrong in (
        g.stream(rows[:2]),
        g.stream(rows[:5]),
        present[:-1],
        g.stream(rows[:3]+[rows[2]]),
        g.stream(rows[:3]+[rows[8]])
    ):
        bad.append([wrong, wrong])

    for copies in bad:
        try:
            resolve(rows, 3, copies)
        except ValueError:
            continue

        raise RuntimeError("accepted unsafe recovery")

    return len(bad)


def run():
    parent = out.parent

    prior = json.loads((parent/"report.json").read_bytes())
    data = (parent/"committed.tsv").read_bytes()
    rev = (parent/"source.txt").read_text().splitlines()[0]

    check(
        prior["faraday"] == rev and prior["ferrumlog"] == g.PIN and
        prior["committed_sha256"] == g.sha(parent/"committed.tsv") and
        data == (parent/"single/expected.tsv").read_bytes(),
        "baseline mismatch"
    )

    rows = [line.split("\t", 2)[1:] for line in data.decode().splitlines()]

    check(
        len(rows) == len({k for k, v in rows}) == 10 and
        data == g.stream(rows),
        "input"
    )

    rejected = refusals(rows)

    ports = {n: socket.socket() for n in q.nodes}

    try:
        for n, s in ports.items():
            s.bind(("127.0.0.1", 0))
            q.addr[n] = f"127.0.0.1:{s.getsockname()[1]}"

        for n in q.nodes:
            ports[n].close()
            q.start(n, "initial")
    finally:
        for s in ports.values():
            s.close()

    leader, _, _ = q.snapshot("ready")

    check(
        g.cli(fl, q.addr[leader], "create-topic", g.TOPIC).startswith(b"created topic "),
        "topic"
    )

    g.reconcile(fl, q.addr[leader], rows[:3], 0)

    state = q.snapshot("prefix", rows[:3])
    cases = []

    for a, b, forward in ((3, 8, True), (8, 10, False)):
        old, term, _ = state

        ack = inject(old, a, rows[a], forward)

        current = barrier(f"timeout-{a}")

        check(current[:2] == state[:2], "leadership changed during injection")

        p = q.live[old]

        check(p.poll() is None, "leader exited early")
        p.kill()
        check(p.wait(10) == -signal.SIGKILL, "kill failed")

        del q.live[old]

        elected = barrier(f"elected-{a}")
        leader = elected[0]

        check(
            leader != old and
            elected[1] > term and
            elected[2] > current[2],
            "missing election"
        )

        copies = []

        for n in sorted(q.live):
            raw = g.cli(fl, q.addr[n], "consume", g.TOPIC)
            (out/f"observed-{a}-{n}.tsv").write_bytes(raw)
            copies.append(raw)

        count = resolve(rows, a, copies)

        check(count == a + int(forward), "fault outcome mismatch")

        check(
            q.snapshot(f"confirmed-{a}", rows[:count]) == elected,
            "leadership drift"
        )

        action = "skip" if count > a else "append_once"

        print(
            "Offset", a,
            "observed", count,
            "decision", action,
            flush=True
        )

        g.reconcile(fl, q.addr[leader], rows[:b], count)

        state = q.snapshot(f"majority-{b}", rows[:b])

        check(
            state[:2] == elected[:2] and state[2] > elected[2],
            "quorum write"
        )

        q.start(old, f"return-{b}")

        check(
            q.snapshot(f"rejoined-{b}", rows[:b]) == state,
            "rejoin drift"
        )

        cases.append(dict(
            offset=a,
            old_leader=old,
            new_leader=leader,
            observed=count,
            decision=action,
            withheld_reply_hex=ack,
            error_sha256=g.sha(out/f"client-{a}.txt")
        ))

    before = (out/f"rejoined-10-{leader}.tsv").read_bytes()

    g.reconcile(fl, q.addr[leader], rows, 10)

    check(q.snapshot("replay", rows) == state, "replay drift")

    final = (out/f"replay-{leader}.tsv").read_bytes()

    check(final == before == data, "final stream")

    (out/"committed.tsv").write_bytes(final)

    for p in q.live.values():
        check(p.poll() is None, "early exit")
        p.terminate()

    for p in q.live.values():
        check(p.wait(15) == 0, "shutdown")

    report = dict(
        schema="faraday-paper-reply-v1",
        faraday=rev,
        ferrumlog=g.PIN,
        baseline_sha256=g.sha(parent/"report.json"),
        runner_sha256=g.sha(Path(__file__)),
        client_test_sha256=g.sha(out/"client-test.txt"),
        stages=q.stages,
        cases=cases,
        refused=rejected,
        reports=len(rows),
        committed_sha256=g.sha(out/"committed.tsv"),
        replay_appends=len(final.splitlines()) - len(before.splitlines()),
        gate4_closed=False,
        aws_verified=False,
        live_trading=False
    )

    (out/"report.json").write_text(json.dumps(report, indent=2, sort_keys=True)+"\n")

    print("PASS ambiguous writes, refusals", rejected, "reports", len(rows))


if __name__ == "__main__":
    try:
        run()
    finally:
        for p in q.live.values():
            if p.poll() is None:
                p.kill()
            p.wait(10)
