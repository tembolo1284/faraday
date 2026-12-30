"""Negative controls for the narrow managed paper ID-journal append exception."""
import hashlib
import tempfile
from pathlib import Path
import unittest
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))
from restart_evidence import floor_record, id_record, verify_id_append, verify_observation

H = "1234567890abcdef0123456789abcdef"
RESUME = dict(history=H, generation=1, epoch=100,
              resumed_history=H, resumed_generation=2, resumed_epoch=200)


def make_prefix():
    head = id_record(b"", b'{"header":"synthetic"}')
    floor = id_record(head[:64], floor_record(H, 1, 100))
    allocation = id_record(floor[:64], b'{"internal_id":"test","wire_id":1}')
    return head + floor + allocation


def extend(before, history=H, generation=2, epoch=200):
    return before + id_record(before.splitlines()[-1][:64], floor_record(history, generation, epoch))


class IdentityAppend(unittest.TestCase):
    def test_exact_transition(self):
        before = make_prefix()
        verify_id_append(before, extend(before), RESUME)

    def test_refuse_wrong_floor_and_other_changes(self):
        before = make_prefix()
        after = extend(before)
        for changed in (before, after[:-1], extend(before, generation=1),
                        extend(before, epoch=201), extend(before, history="1"*32),
                        after+b"extra\n", after.replace(b'"wire_id":1', b'"wire_id":2')):
            with self.subTest(changed=changed):
                with self.assertRaises(RuntimeError):
                    verify_id_append(before, changed, RESUME)
        with self.assertRaises(RuntimeError):
            verify_id_append(before.replace(b'"epoch":100', b'"epoch":101'), after, RESUME)

    def test_other_ledgers_immutable(self):
        with tempfile.TemporaryDirectory() as tmp:
            run = Path(tmp)
            (run/"identity-before").mkdir()
            before = make_prefix()
            after = extend(before)
            sha = lambda data: hashlib.sha256(data).hexdigest()
            original = {}
            current = {}
            for who in ("maker", "taker"):
                prefix = f"riskrt-state/{who}"
                (run/prefix).mkdir(parents=True)
                (run/"identity-before"/(who+".journal")).write_bytes(before)
                (run/prefix/"ids.journal").write_bytes(after)
                original[prefix+"/ids.journal"] = sha(before)
                current[prefix+"/ids.journal"] = sha(after)
                original[prefix+"/riskrt.paper"] = current[prefix+"/riskrt.paper"] = sha(b"risk")
                for kind in ("reports", "orders"):
                    current[f"{prefix}/resume.{kind}"] = sha(b"new")
            self.assertEqual(len(verify_observation(run, original, current, RESUME)), 2)
            bad = current.copy()
            bad["riskrt-state/maker/riskrt.paper"] = sha(b"changed")
            with self.assertRaises(RuntimeError):
                verify_observation(run, original, bad, RESUME)
            bad = current.copy()
            bad["riskrt-state/maker/unexpected"] = sha(b"extra")
            with self.assertRaises(RuntimeError):
                verify_observation(run, original, bad, RESUME)
            (run/"identity-before"/"maker.journal").write_bytes(before+b"changed")
            with self.assertRaises(RuntimeError):
                verify_observation(run, original, current, RESUME)


if __name__ == "__main__":
    unittest.main()
