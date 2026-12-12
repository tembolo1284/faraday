#!/usr/bin/env python3
"""Regression tests for gated recovery coordination."""

import contextlib
import io
import json
from pathlib import Path
import runpy
import tempfile
import threading
import time
import unittest


MODULE = runpy.run_path(
    str(
        Path(__file__).resolve().with_name(
            "recovery-controller.py"
        )
    )
)

Controller = MODULE["RecoveryController"]
ControllerError = MODULE["ControllerError"]
validate_book = MODULE["validate_book"]

CHECKPOINT = 100002

BOOK = (
    "instrument_id,order_id,side,"
    "price_ticks,remaining_quantity\n"
    "1,42,SELL,10004,4\n"
)


class ControllerTests(unittest.TestCase):

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)

        self.root = Path(temporary.name)
        self.gate = self.root / "gate"
        self.gate.mkdir()

        self.fill_gate = (
            self.root / "ferrumdesk-fill.go"
        )

        self.artifacts = self.root / "controller"

        self.stop = threading.Event()
        self.worker_errors = []

    def controller(self, mode="replay", **overrides):
        options = {
            "gate_dir": self.gate,
            "fill_gate": self.fill_gate,
            "artifacts": self.artifacts,
            "mode": mode,
            "startup_timeout": 0.8,
            "fill_timeout": 0.4,
            "release_timeout": 0.7,
            "recovery_timeout": 0.8,
            "poll_interval": 0.005,
            "expected_checkpoint": CHECKPOINT,
        }

        options.update(overrides)

        return Controller(**options)

    def marker(self, name):
        (self.gate / name).touch()

    def write_json(self, name, data):
        destination = self.gate / name
        temporary = destination.with_suffix(".tmp")

        temporary.write_text(json.dumps(data))
        temporary.replace(destination)

    def wait_path(self, path):
        deadline = time.monotonic() + 3

        while not path.exists():
            if self.stop.is_set():
                return False

            if time.monotonic() >= deadline:
                raise TimeoutError(str(path))

            self.stop.wait(0.005)

        return True

    def snapshot(self, mode="replay", **overrides):
        evidence = {
            "mode": mode,
            "checkpoint": CHECKPOINT,
            "snapshot_rows": 1,
            "snapshots_held": 1,
            "snapshots_released": 0,
        }

        evidence.update(overrides)

        self.marker("ready")
        self.write_json("snapshot.json", evidence)
        self.marker("snapshot-held")

        return evidence

    def simulate(
        self,
        mode="replay",
        book=BOOK,
        snapshot_overrides=None,
        final_overrides=None,
        omit=None,
    ):
        def worker():
            try:
                evidence = self.snapshot(
                    mode,
                    **(snapshot_overrides or {}),
                )

                if not self.wait_path(self.fill_gate):
                    return

                if omit == "fill":
                    return

                temporary = self.root / "book.tmp"
                temporary.write_text(book)

                temporary.replace(
                    self.fill_gate.with_suffix(".csv")
                )

                if omit == "watermark":
                    return

                self.marker("watermark")

                if not self.wait_path(
                    self.gate / "release"
                ):
                    return

                if omit == "released":
                    return

                evidence.update({
                    "snapshots_released": 1,
                    "watermark_sequence": CHECKPOINT + 2,
                    "dropped": int(mode == "replay"),
                    "forwarded": int(
                        mode == "concurrent-book"
                    ),
                    "replay_requests": int(
                        mode == "replay"
                    ),
                    "replayed_events": int(
                        mode == "replay"
                    ),
                })

                evidence.update(final_overrides or {})

                self.write_json("gate.json", evidence)
                self.marker("released")

                if (
                    mode == "replay"
                    and omit != "replay"
                ):
                    self.marker("replay-forwarded")

            except Exception as error:
                self.worker_errors.append(error)

        thread = threading.Thread(
            target=worker, daemon=True
        )

        def cleanup():
            self.stop.set()
            thread.join(timeout=3)

            self.assertFalse(thread.is_alive())
            self.assertEqual(self.worker_errors, [])

        self.addCleanup(cleanup)
        thread.start()

    def execute(self, mode="replay", **overrides):
        with contextlib.redirect_stdout(io.StringIO()):
            return self.controller(
                mode, **overrides
            ).run()

    def saved_result(self):
        return json.loads(
            (
                self.artifacts / "controller.json"
            ).read_text()
        )

    def assert_failed(self):
        result = self.saved_result()

        self.assertEqual(result["result"], "failed")
        self.assertIn("error", result)

        self.assertFalse(
            (self.artifacts / "expected.csv").exists()
        )

    def test_valid_book(self):
        row = validate_book(BOOK)

        self.assertEqual(row["order_id"], "42")
        self.assertEqual(
            row["remaining_quantity"], "4"
        )

    def test_invalid_book_quantity(self):
        with self.assertRaisesRegex(
            ControllerError, "remaining_quantity"
        ):
            validate_book(
                BOOK.replace("10004,4", "10004,6")
            )

    def test_invalid_book_price(self):
        with self.assertRaisesRegex(
            ControllerError, "price_ticks"
        ):
            validate_book(
                BOOK.replace("10004", "10005")
            )

    def test_invalid_book_side(self):
        with self.assertRaisesRegex(
            ControllerError, "side"
        ):
            validate_book(
                BOOK.replace("SELL", "BUY")
            )

    def test_invalid_order_id(self):
        with self.assertRaisesRegex(
            ControllerError, "positive"
        ):
            validate_book(
                BOOK.replace("1,42,", "1,0,")
            )

    def test_multiple_book_rows(self):
        with self.assertRaisesRegex(
            ControllerError, "one resting order"
        ):
            validate_book(
                BOOK + "1,43,SELL,10004,4\n"
            )

    def test_replay_success(self):
        self.simulate()

        result = self.execute()

        self.assertEqual(result["result"], "passed")
        self.assertEqual(result["checkpoint"], CHECKPOINT)

        self.assertEqual(
            (
                self.artifacts / "expected.csv"
            ).read_text(),
            BOOK,
        )

        names = [
            event["event"]
            for event in self.saved_result()["events"]
        ]

        self.assertEqual(
            names,
            [
                "gate-ready",
                "snapshot-held",
                "fill-authorized",
                "fill-book-verified",
                "watermark-observed",
                "snapshot-release-authorized",
                "snapshot-released",
                "replay-forwarded",
                "coordination-complete",
            ],
        )

    def test_concurrent_book_success(self):
        self.simulate(mode="concurrent-book")

        result = self.execute("concurrent-book")

        self.assertEqual(result["result"], "passed")

        names = [
            event["event"]
            for event in self.saved_result()["events"]
        ]

        self.assertNotIn("replay-forwarded", names)

    def test_invalid_mode(self):
        with self.assertRaisesRegex(
            ValueError, "Unsupported mode"
        ):
            self.controller(mode="invalid")

    def test_invalid_timeout_ordering(self):
        with self.assertRaisesRegex(
            ValueError, "fill_timeout"
        ):
            self.controller(
                fill_timeout=1,
                release_timeout=0.5,
            )

    def test_nonfinite_timeout(self):
        with self.assertRaisesRegex(
            ValueError, "finite"
        ):
            self.controller(
                startup_timeout=float("nan")
            )

    def test_stale_fill_marker(self):
        self.fill_gate.touch()

        with self.assertRaisesRegex(
            ControllerError, "Stale"
        ):
            self.execute()

        self.assert_failed()

    def test_stale_release_marker(self):
        self.marker("release")

        with self.assertRaisesRegex(
            ControllerError, "Stale"
        ):
            self.execute()

        self.assert_failed()

    def test_gate_startup_timeout(self):
        with self.assertRaisesRegex(
            TimeoutError, "ready"
        ):
            self.execute(startup_timeout=0.15)

        self.assert_failed()

    def test_snapshot_timeout(self):
        self.marker("ready")

        with self.assertRaisesRegex(
            TimeoutError, "snapshot-held"
        ):
            self.execute(startup_timeout=0.15)

        self.assert_failed()

    def test_invalid_checkpoint(self):
        self.snapshot(checkpoint=CHECKPOINT + 1)

        with self.assertRaisesRegex(
            ControllerError, "checkpoint"
        ):
            self.execute()

        self.assertFalse(self.fill_gate.exists())
        self.assert_failed()

    def test_invalid_snapshot_rows(self):
        self.snapshot(snapshot_rows=2)

        with self.assertRaisesRegex(
            ControllerError, "snapshot_rows"
        ):
            self.execute()

        self.assert_failed()

    def test_snapshot_mode_mismatch(self):
        self.snapshot(mode="concurrent-book")

        with self.assertRaisesRegex(
            ControllerError, "modes differ"
        ):
            self.execute()

        self.assert_failed()

    def test_missing_fill(self):
        self.simulate(omit="fill")

        with self.assertRaisesRegex(
            TimeoutError, "Ferrumdesk final book"
        ):
            self.execute()

        self.assertFalse(
            (self.gate / "release").exists()
        )

        self.assert_failed()

    def test_invalid_final_book(self):
        self.simulate(
            book=BOOK.replace("10004,4", "10004,6")
        )

        with self.assertRaisesRegex(
            ControllerError, "remaining_quantity"
        ):
            self.execute()

        self.assert_failed()

    def test_missing_watermark(self):
        self.simulate(omit="watermark")

        with self.assertRaisesRegex(
            TimeoutError, "watermark"
        ):
            self.execute()

        self.assertFalse(
            (self.gate / "release").exists()
        )

        self.assert_failed()

    def test_missing_snapshot_release(self):
        self.simulate(omit="released")

        with self.assertRaisesRegex(
            TimeoutError, "released"
        ):
            self.execute()

        self.assert_failed()

    def test_missing_replay(self):
        self.simulate(omit="replay")

        with self.assertRaisesRegex(
            TimeoutError, "replay-forwarded"
        ):
            self.execute()

        self.assert_failed()

    def test_invalid_replayed_event_count(self):
        self.simulate(
            final_overrides={"replayed_events": 2}
        )

        with self.assertRaisesRegex(
            ControllerError, "replayed_events"
        ):
            self.execute()

        self.assert_failed()

    def test_invalid_watermark(self):
        self.simulate(
            final_overrides={
                "watermark_sequence": CHECKPOINT + 1
            }
        )

        with self.assertRaisesRegex(
            ControllerError, "watermark"
        ):
            self.execute()

        self.assert_failed()

    def test_missing_replay_request(self):
        self.simulate(
            final_overrides={"replay_requests": 0}
        )

        with self.assertRaisesRegex(
            ControllerError, "Missing TCP replay"
        ):
            self.execute()

        self.assert_failed()

    def test_gate_failure_during_coordination(self):
        def fail_gate():
            if self.wait_path(self.fill_gate):
                self.write_json(
                    "gate-final.json",
                    {"errors": ["worker failed"]},
                )

        self.snapshot()

        worker = threading.Thread(
            target=fail_gate, daemon=True
        )

        worker.start()

        def cleanup():
            self.stop.set()
            worker.join(timeout=3)

        self.addCleanup(cleanup)

        with self.assertRaisesRegex(
            ControllerError, "gate stopped"
        ):
            self.execute()

        self.assert_failed()

    def test_existing_artifact_directory(self):
        self.artifacts.mkdir()

        with self.assertRaises(FileExistsError):
            self.execute()


if __name__ == "__main__":
    unittest.main(verbosity=2)
