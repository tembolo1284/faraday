"""Local paper venue restart with a late Maxwell receiver per generation."""
import json
import re
import signal
import socket
import struct
import subprocess as sp
import sys
import time
from contextlib import ExitStack
from pathlib import Path

BIN, MX, OUT = [Path(p).resolve(strict=True) for p in sys.argv[1:]]
CAT = Path("fixtures/gate2-btc-usd.txt").resolve(strict=True)
HEADER = "instrument_id,order_id,side,price_ticks,remaining_quantity\n"


def check(ok, why):
    if not ok:
        raise RuntimeError(why)


def capture(sock, n, order):
    events = []
    source = None
    end = time.monotonic() + 10
    while len(events) < n:
        sock.settimeout(max(.01, end - time.monotonic()))
        packet, addr = sock.recvfrom(65535)
        source = source or addr
        seq, count, stream, pad = struct.unpack_from("<QHHI", packet)
        check(time.monotonic() < end and addr == source and addr[0] == "127.0.0.1"
              and seq == len(events)+1 and stream == pad == 0, "bad feed header")
        pos = 16
        for _ in range(count):
            size, kind, flags, symbol, side, oid = struct.unpack_from("<HBBHHQ", packet, pos)
            i = len(events)
            check(i < n and (size, kind) == ((32, 64), (40, 65), (24, 66))[i]
                  and flags == side == 0 and symbol == 1 and oid == order, "bad event")
            events.append(packet[pos:pos+size])
            pos += size
        check(pos == len(packet), "feed framing")
    check(struct.unpack_from("<iI", events[0], 16) == (9000000, 10000)
          and struct.unpack_from("<QIi", events[1], 16) == (1, 4000, 9000000), "wrong fill")
    return events, f"{source[0]}:{source[1]}"


def trial(death):
    root = OUT / death.name
    root.mkdir()
    (root / "venue").mkdir()
    opts = ["--journal", "venue", "--shards", "1", "--symbols", "1",
            "--orders", "1024", "--instruments", CAT]
    children = []
    evidence = []

    def launch(log, *cmd):
        with (root / log).open("xb") as f:
            p = sp.Popen(["stdbuf", "-oL", *cmd], cwd=root, stdin=sp.PIPE,
                         stdout=f, stderr=sp.STDOUT)
        children.append(p)
        return p, root / log

    def wait(child, pattern):
        p, log = child
        end = time.monotonic() + 15
        while time.monotonic() < end and p.poll() is None:
            match = re.search(pattern, log.read_text(), re.M)
            if match:
                return match[1] if match.groups() else match[0]
            time.sleep(.02)
        raise RuntimeError(f"{log} missing {pattern}\n{log.read_text()[-1500:]}")

    def order(cid, side, qty, marker):
        client = launch(side, BIN / "planck-client", "--connect", addr, "--client-id", cid)
        client[0].stdin.write(f"{side} 1 {qty} 9000000 day\n".encode())
        client[0].stdin.flush()
        wait(client, marker)
        return client

    try:
        with ExitStack() as stack:
            feeds = []
            for _ in range(2):
                sock = stack.enter_context(socket.socket(socket.AF_INET, socket.SOCK_DGRAM))
                sock.bind(("127.0.0.1", 0))
                feeds.append(sock)
            for gen, mode in enumerate(("create", "resume"), 1):
                n = gen + 1
                sock = feeds[gen-1]
                dest = sock.getsockname()
                feed = f"127.0.0.1:{dest[1]}"
                venue = launch(mode, BIN / "planckd", *opts, "--identity", mode,
                               "--durable", "--huge", "off", "--idle", "sleep",
                               "--listen", "127.0.0.1:0", "--feed", feed,
                               "--retransmit", "127.0.0.1:0", "--book-export", mode+".csv")
                wait(venue, "^ready$")
                address = r"(127\.0\.0\.1:\d+)$"
                addr = wait(venue, "^order entry on " + address)
                retx = wait(venue, "^retransmit requests on " + address)
                history = wait(venue, rf"^identity history=([a-f0-9]{{32}}) generation={gen} ")
                epoch = wait(venue, r"^identity .* epoch=(\d+)$")
                if gen == 1:
                    buyer = order("7", "buy", 10000, "^accepted client_order_id=1 ")
                    seller = order("8", "sell", 4000, "qty=4000 price=9000000 leaves=0")
                    oid = wait(buyer, r"^executed order_id=(\d+) qty=4000 price=9000000 leaves=6000 ")
                else:
                    check(history == evidence[0]["history"] and epoch != evidence[0]["epoch"],
                          "wrong history or epoch")
                events, producer = capture(sock, n, int(oid))
                if gen == 1:
                    prefix = events
                else:
                    check(events[:2] == prefix, "changed replay")
                sock.close()
                book = root / (mode + "-maxwell.csv")
                mx = launch(mode+"-maxwell", MX, "run", "--feed", "planck",
                            "--listen", feed, "--producer", producer, "--retransmit", retx,
                            "--symbols", "1", "--band-low", "8999000", "--band-ticks", "4096",
                            "--max-orders", "1024", "--status-interval-ms", "100",
                            "--book-export", book)
                if gen == 2:
                    wait(mx, "^Maxwell server listening on ")
                    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as other:
                        other.sendto(struct.pack("<QHHI", 1, 1, 0, 0) + prefix[0], dest)
                wait(mx, rf"^status .*synchronized=true next_expected={n+1} .*events={n} ")
                mx[0].terminate()
                check(mx[0].wait(10) == 0, "Maxwell shutdown")
                stats = dict(line.split(": ", 1) for line in mx[1].read_text().splitlines()
                             if ": " in line)
                check(stats["Synchronized"] == stats["Books consistent"] == "true"
                      and stats["Next upstream sequence"] == str(n+1)
                      and stats["Events consumed"] == str(n)
                      and stats["Resting orders"] == str(2-gen)
                      and int(stats["Retransmission requests"]) > 0
                      and int(stats["Heartbeats"]) > 0 and int(stats["Resynchronizations"]) > 0
                      and stats["Foreign datagrams"] == str(gen-1)
                      and all(stats[k] == "0" for k in ("Rejected datagrams",
                                                       "Blocked events", "Duplicate events")), stats)
                expected = HEADER + (f"1,{oid},BUY,9000000,6000\n" if gen == 1 else "")
                check(book.read_text() == expected, "wrong Maxwell book")
                sig = death if gen == 1 else signal.SIGTERM
                check(venue[0].poll() is None, "venue exited early")
                venue[0].send_signal(sig)
                check(venue[0].wait(10) == (-9 if sig == signal.SIGKILL else 0), "venue exit")
                if sig == signal.SIGTERM:
                    check((root / (mode+".csv")).read_text() == expected, "wrong Planck book")
                if gen == 1:
                    buyer[0].wait(5)
                    seller[0].wait(5)
                ck = sp.check_output([BIN / "planck-checkpoint", "--journal", "venue"] +
                                     (["--capture", "--shards", "1"] if gen == 1 else ["--verify"]),
                                     cwd=root, text=True, timeout=15)
                audit = sp.check_output([BIN / "planck-state-audit", *opts], cwd=root,
                                        text=True, timeout=15)
                check(ck.startswith(f"history={history} checkpoint_generation=1 current_generation={gen}\n")
                      and f"checkpoint_sequence=3 current_sequence={gen+2} appended={gen-1} " in ck
                      and audit.startswith(f"audit_version=1 history={history} generation={gen}\n")
                      and f"shard=0 commands={gen+2} reports={n+2} events={n} trades=1 resting={2-gen}\n" in audit
                      and audit.endswith("state audit verified\n"), ck+audit)
                evidence.append(dict(history=history, generation=gen, epoch=epoch, feed=feed,
                                     events=[e.hex() for e in events], stats=stats, book=expected,
                                     checkpoint=ck, audit=audit))
                print(death.name, mode, "events", n, "resting", 2-gen,
                      "requests", stats["Retransmission requests"],
                      "foreign", stats["Foreign datagrams"], flush=True)
    finally:
        for p in children:
            if p.poll() is None:
                p.kill()
            p.wait()
            p.stdin.close()
    return evidence


runs = {s.name: trial(s) for s in (signal.SIGTERM, signal.SIGKILL)}
check(len({v[0]["history"] for v in runs.values()}) == 2, "shared history")
report = dict(schema="faraday-local-feed-v1", runs=runs, source=(OUT/"source.txt").read_text(),
              aws_verified=False, gate4_closed=False, live_trading=False)
with (OUT/"report.json").open("x") as f:
    json.dump(report, f, indent=2, sort_keys=True)
    f.write("\n")
print("PASS local Maxwell UDP restart", OUT/"report.json")
