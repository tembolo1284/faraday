"""Compare deterministic results against a verified Gate 4D run."""
import hashlib, json, sys
from pathlib import Path

def check(ok, why):
    if not ok:
        raise ValueError(why)

def pick(d, fields):
    return {k: d[k] for k in fields.split()}

def results(path):
    def read(file):
        return json.loads((path / file).read_bytes())
    g, r, f = [read(x + "/report.json") for x in ("gate2", "gate3", "feed")]
    check(g["status"] == r["status"] == "passed", "failed run")
    check(all(x["live_trading"] is False for x in (g,r,f)), "paper flag")
    check(f["aws_verified"] is f["gate4_closed"] is False, "scope")
    check(len(g["runs"]) == 2 and len(r["runs"]) == 6, "trial count")
    seen, rows = set(), []
    for item in g["runs"]:
        ex, decision = item["execution"], item["sequence_7"]
        seen.add(ex["history"])
        check(decision["sent"] is False, "sequence 7 sent")
        sides = [pick(ex[k], "cash btc held held_btc reports send_claims") for k in ("buyer","seller")]
        rows.append([item["case"]["cash_cents"], pick(ex, "proposal ticks filled canceled quote"),
                     sides, pick(decision, "proposal decision free_final"), item["refusals"]])
    for item in r["runs"]:
        s, decision = item["settlement"], item["decision"]
        seen.add(s["history"])
        check(decision["sent"] is False, "restart sent sequence 7")
        rows.append([item["mode"], item["cash"], item["refusals"],
                     pick(s, "filled canceled recovery_cancel cash seller_cash held buyer_btc seller_btc"),
                     pick(decision, "proposal decision free_final")])
    for sig in ("SIGTERM", "SIGKILL"):
        first, last = f["runs"][sig]
        seen.add(first["history"])
        check(first["history"] == last["history"] and first["epoch"] != last["epoch"], sig)
        for item in (first, last):
            stats = item["stats"]
            check(int(stats["Retransmission requests"]) > 0, "no UDP recovery")
            rows.append([sig, item["generation"], item["book"], [e[:-16] for e in item["events"]],
                         stats["Synchronized"], stats["Books consistent"], stats["Foreign datagrams"]])
    check(len(seen) == 10, "history reuse")
    for file in ("dirac/day-sequence-2.json","dirac/day-sequence-7.json",
                 "gate2/manifest.json","gate3/manifest.json","feed/source.txt"):
        rows.append(hashlib.sha256((path/file).read_bytes()).hexdigest())
    return rows, seen

if __name__ == "__main__":
    baseline, native, docker = map(Path, sys.argv[1:])
    expected, histories = results(baseline)
    for name, path in (("native",native), ("docker",docker)):
        rows, ids = results(path)
        check(histories.isdisjoint(ids), name + " reused evidence")
        histories.update(ids)
        for i, (x, y) in enumerate(zip(expected, rows, strict=True)):
            check(json.dumps(x, sort_keys=True) == json.dumps(y, sort_keys=True),
                  f"{name} differs from 4D at comparison {i}")
    print(json.dumps(dict(status="passed", schema="faraday-4e-v1", histories=len(histories),
                          live_trading=False, aws_verified=False, gate4_closed=False,
                          compared=expected), indent=2))
