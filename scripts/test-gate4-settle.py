"""Ownership record rules without a venue. Run with python3 -IB."""
import struct
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from gate4_settle import admit, chain, commit, entry, grant, propose, refused

H, P = "ab" * 16, "cd" * 32


def ack(epoch, kind=2):
    return struct.pack("<HHHHQQQQ", 40, kind, 7, 0, epoch, 1, 1, 0)


with tempfile.TemporaryDirectory() as tmp:
    record = Path(tmp) / "owner"
    record.mkdir()
    if chain(record) != []:
        raise RuntimeError("an empty record has an owner")
    for bad in ((2, H, 1, 11), (1, "0" * 32, 1, 11), (1, H, 1, 0),
                (1, H, 1, 2**64), (1, H, 0, 11)):
        refused(grant, record, *bad, "seed", P)
    refused(grant, record, 1, H, 1, 11, "seed", "short")
    grant(record, 1, H, 1, 11, "seed", P)
    if admit(record, H, 1, ack(11)) != 1:
        raise RuntimeError("the first owner was refused")
    for bad in ((H, 1, ack(12)), (H, 2, ack(11)), ("ef" * 16, 1, ack(11)),
                (H, 1, ack(11, 3)), (H, 1, ack(11)[:39])):
        refused(admit, record, *bad)
    for bad in ((1, H, 2, 12), (3, H, 2, 12), (2, "ef" * 16, 2, 12),
                (2, H, 1, 12), (2, H, 2, 11)):
        refused(grant, record, *bad, "rival", P)
    bids = [propose(record, 2, H, 2, e, w, P)
            for e, w in ((12, "replacement"), (13, "original"))]
    commit(record, bids[0])
    why = refused(commit, record, bids[1])
    if not why.startswith("FileExistsError"):
        raise RuntimeError("the second writer did not lose at the link")
    refused(grant, record, 2, H, 2, 13, "original", P)
    if admit(record, H, 2, ack(12)) != 2 or len(chain(record)) != 2:
        raise RuntimeError("the second owner was refused")
    for bad in ((H, 1, ack(11)), (H, 2, ack(13))):
        refused(admit, record, *bad)
    grant(record, 3, H, 5, 14, "later", P)
    if [r["term"] for r in chain(record)] != [1, 2, 3]:
        raise RuntimeError("generation gaps must be allowed")
    if list(Path(tmp).glob(".grant.*")):
        raise RuntimeError("a draft was left behind")
    entry(record, 2).write_bytes(entry(record, 2).read_bytes() + b" ")
    refused(chain, record)
    refused(admit, record, H, 5, ack(14))
    refused(grant, record, 4, H, 6, 15, "next", P)
    (record / "note.txt").write_text("stray\n")
    refused(chain, record)

print("Ownership record rules held. Lost race:", why)
