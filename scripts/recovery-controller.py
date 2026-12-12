#!/usr/bin/env python3
"""Coordinate gated Ferrumdesk execution and market data recovery."""

import argparse
import csv
import io
import json
import math
from pathlib import Path
import sys
import time


class ControllerError(RuntimeError):
    """Recovery coordination failed."""


def write_json(path, data):
    temporary = path.with_suffix(path.suffix + ".tmp")

    temporary.write_text(
        json.dumps(data, indent=2) + "\n"
    )

    temporary.replace(path)


def read_json(path):
    data = json.loads(path.read_text())

    if not isinstance(data, dict):
        raise ControllerError(
            f"Expected JSON object: {path}"
        )

    return data


def require_counter(data, key, expected):
    value = data.get(key)

    if type(value) is not int or value != expected:
        raise ControllerError(
            f"{key}: expected {expected}, got {value!r}"
        )


def validate_book(text, expected_quantity=4):
    """Validate the deterministic final resting order."""

    rows = list(csv.DictReader(io.StringIO(text)))

    if len(rows) != 1:
        raise ControllerError(
            f"Expected one resting order, got {len(rows)}"
        )

    row = rows[0]

    expected = {
        "instrument_id": "1",
        "side": "SELL",
        "price_ticks": "10004",
        "remaining_quantity": str(expected_quantity),
    }

    for key, value in expected.items():
        if row.get(key) != value:
            raise ControllerError(
                f"Unexpected final book: {key} "
                f"expected {value!r}, got {row.get(key)!r}"
            )

    try:
        order_id = int(row["order_id"])
    except (KeyError, TypeError, ValueError) as error:
        raise ControllerError(
            "Invalid resting order ID"
        ) from error

    if order_id <= 0:
        raise ControllerError(
            "Resting order ID must be positive"
        )

    return row


class RecoveryController:
    def __init__(
        self,
        gate_dir,
        fill_gate,
        artifacts,
        mode="replay",
        startup_timeout=30.0,
        fill_timeout=2.0,
        release_timeout=2.8,
        recovery_timeout=15.0,
        poll_interval=0.01,
        expected_checkpoint=None,
    ):
        if mode not in ("replay", "concurrent-book"):
            raise ValueError(f"Unsupported mode: {mode}")

        for name, value in {
            "startup_timeout": startup_timeout,
            "fill_timeout": fill_timeout,
            "release_timeout": release_timeout,
            "recovery_timeout": recovery_timeout,
            "poll_interval": poll_interval,
        }.items():
            if not math.isfinite(value) or value <= 0:
                raise ValueError(
                    f"{name} must be finite and positive"
                )

        if not fill_timeout < release_timeout < 4.0:
            raise ValueError(
                "Require fill_timeout < release_timeout < 4"
            )

        self.gate_dir = Path(gate_dir)
        self.fill_gate = Path(fill_gate)
        self.final_book = self.fill_gate.with_suffix(".csv")
        self.artifacts = Path(artifacts)

        self.mode = mode
        self.startup_timeout = startup_timeout
        self.fill_timeout = fill_timeout
        self.release_timeout = release_timeout
        self.recovery_timeout = recovery_timeout
        self.poll_interval = poll_interval
        self.expected_checkpoint = expected_checkpoint

        self.started = None
        self.events = []

    def record(self, name, **details):
        elapsed = time.monotonic() - self.started

        event = {
            "event": name,
            "elapsed_ms": round(elapsed * 1000, 3),
            **details,
        }

        self.events.append(event)

        print(
            f"{name} elapsed_ms={event['elapsed_ms']}",
            flush=True,
        )

    def check_gate_health(self):
        for name in (
            "gate-failure.json",
            "gate-final.json",
        ):
            path = self.gate_dir / name

            if path.exists():
                evidence = read_json(path)

                raise ControllerError(
                    "Recovery gate stopped during coordination: "
                    f"{evidence.get('errors', [])}"
                )

    def wait_for(self, condition, deadline, description):
        while True:
            self.check_gate_health()

            remaining = deadline - time.monotonic()

            if remaining <= 0:
                raise TimeoutError(
                    f"Deadline expired: {description}"
                )

            if condition():
                return

            time.sleep(
                min(self.poll_interval, remaining)
            )

    def wait_marker(self, name, deadline):
        self.wait_for(
            lambda: (self.gate_dir / name).is_file(),
            deadline,
            name,
        )

    def validate_initial_state(self):
        if not self.fill_gate.parent.is_dir():
            raise ControllerError(
                "Ferrumdesk control directory does not exist"
            )

        paths = [
            self.fill_gate,
            self.final_book,
            self.gate_dir / "release",
            self.gate_dir / "released",
            self.gate_dir / "replay-forwarded",
            self.gate_dir / "gate-final.json",
            self.gate_dir / "gate-failure.json",
        ]

        for path in paths:
            if path.exists():
                raise ControllerError(
                    f"Stale coordination artifact: {path}"
                )

    def wait_final_book(self, deadline):
        """Wait for a complete, valid Ferrumdesk CSV."""

        last_error = None

        def ready():
            nonlocal last_error

            if not self.final_book.is_file():
                return False

            try:
                text = self.final_book.read_text()

                if not text.endswith("\n"):
                    return False

                validate_book(text)
                return True

            except (
                OSError,
                ControllerError,
                UnicodeError,
            ) as error:
                last_error = error
                return False

        try:
            self.wait_for(
                ready,
                deadline,
                "Ferrumdesk final book",
            )

        except TimeoutError as error:
            if last_error is not None:
                raise ControllerError(
                    f"Ferrumdesk final book invalid: {last_error}"
                ) from error

            raise

        text = self.final_book.read_text()
        validate_book(text)

        return text

    def coordinate(self):
        self.validate_initial_state()

        startup_deadline = (
            time.monotonic() + self.startup_timeout
        )

        self.wait_marker("ready", startup_deadline)
        self.record("gate-ready")

        self.wait_marker(
            "snapshot-held", startup_deadline
        )

        observed = time.monotonic()

        release_deadline = (
            observed + self.release_timeout
        )

        snapshot = read_json(
            self.gate_dir / "snapshot.json"
        )

        require_counter(snapshot, "snapshots_held", 1)
        require_counter(snapshot, "snapshots_released", 0)
        require_counter(snapshot, "snapshot_rows", 1)

        if snapshot.get("mode") != self.mode:
            raise ControllerError(
                "Controller and gate modes differ"
            )

        checkpoint = snapshot.get("checkpoint")

        if type(checkpoint) is not int or checkpoint <= 0:
            raise ControllerError(
                f"Invalid checkpoint: {checkpoint!r}"
            )

        if self.expected_checkpoint is not None:
            require_counter(
                snapshot,
                "checkpoint",
                self.expected_checkpoint,
            )

        self.record(
            "snapshot-held",
            checkpoint=checkpoint,
        )

        # Exclusive creation prevents accidental reuse.
        with self.fill_gate.open("x"):
            pass

        self.record("fill-authorized")

        fill_deadline = min(
            time.monotonic() + self.fill_timeout,
            release_deadline,
        )

        final_book = self.wait_final_book(
            fill_deadline
        )

        self.record("fill-book-verified")

        self.wait_marker(
            "watermark", release_deadline
        )

        self.record("watermark-observed")

        self.check_gate_health()

        if time.monotonic() >= release_deadline:
            raise TimeoutError(
                "Snapshot release deadline expired"
            )

        with (self.gate_dir / "release").open("x"):
            pass

        self.record("snapshot-release-authorized")

        recovery_deadline = (
            time.monotonic() + self.recovery_timeout
        )

        self.wait_marker(
            "released", recovery_deadline
        )

        self.record("snapshot-released")

        if self.mode == "replay":
            self.wait_marker(
                "replay-forwarded",
                recovery_deadline,
            )

            self.record("replay-forwarded")

        evidence = read_json(
            self.gate_dir / "gate.json"
        )

        require_counter(
            evidence, "checkpoint", checkpoint
        )

        require_counter(
            evidence, "snapshots_released", 1
        )

        if evidence.get("mode") != self.mode:
            raise ControllerError(
                "Unexpected final gate mode"
            )

        watermark = evidence.get("watermark_sequence")

        if (
            type(watermark) is not int
            or watermark < checkpoint + 2
        ):
            raise ControllerError(
                f"Invalid recovery watermark: {watermark!r}"
            )

        if self.mode == "replay":
            require_counter(evidence, "dropped", 1)
            require_counter(evidence, "forwarded", 0)
            require_counter(evidence, "replayed_events", 1)

            requests = evidence.get("replay_requests")

            if type(requests) is not int or requests < 1:
                raise ControllerError(
                    "Missing TCP replay request"
                )

        else:
            require_counter(evidence, "dropped", 0)
            require_counter(evidence, "forwarded", 1)
            require_counter(evidence, "replay_requests", 0)
            require_counter(evidence, "replayed_events", 0)

        self.check_gate_health()

        # Persist the book after the timing-sensitive section.
        (self.artifacts / "expected.csv").write_text(
            final_book
        )

        self.record("coordination-complete")

        return {
            "mode": self.mode,
            "checkpoint": checkpoint,
            "watermark_sequence": watermark,
            "remaining_quantity": 4,
            "price_ticks": 10004,
            "result": "passed",
        }

    def run(self):
        self.artifacts.mkdir(
            parents=True, exist_ok=False
        )

        self.started = time.monotonic()

        result = {
            "mode": self.mode,
            "result": "failed",
        }

        try:
            result = self.coordinate()
            return result

        except BaseException as error:
            result["error"] = (
                f"{type(error).__name__}: {error}"
            )

            self.record(
                "coordination-failed",
                error=result["error"],
            )

            raise

        finally:
            result["events"] = self.events

            result["duration_ms"] = round(
                (time.monotonic() - self.started) * 1000,
                3,
            )

            write_json(
                self.artifacts / "controller.json",
                result,
            )


def main():
    parser = argparse.ArgumentParser(
        description=__doc__
    )

    parser.add_argument(
        "--gate-dir", type=Path, required=True
    )
    parser.add_argument(
        "--fill-gate", type=Path, required=True
    )
    parser.add_argument(
        "--artifacts", type=Path, required=True
    )
    parser.add_argument(
        "--mode",
        choices=("replay", "concurrent-book"),
        default="replay",
    )
    parser.add_argument(
        "--startup-timeout",
        type=float,
        default=30.0,
    )
    parser.add_argument(
        "--fill-timeout",
        type=float,
        default=2.0,
    )
    parser.add_argument(
        "--release-timeout",
        type=float,
        default=2.8,
    )
    parser.add_argument(
        "--recovery-timeout",
        type=float,
        default=15.0,
    )
    parser.add_argument(
        "--poll-interval",
        type=float,
        default=0.01,
    )
    parser.add_argument(
        "--expected-checkpoint",
        type=int,
    )

    args = parser.parse_args()

    try:
        controller = RecoveryController(
            **vars(args)
        )

        controller.run()

    except (
        ControllerError,
        TimeoutError,
        OSError,
        ValueError,
    ) as error:

        print(
            f"FAIL: {error}",
            file=sys.stderr,
        )

        return 1

    print(
        f"PASS: {args.mode} recovery coordination",
        flush=True,
    )

    return 0


if __name__ == "__main__":
    sys.exit(main())
