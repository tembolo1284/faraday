#!/usr/bin/env python3
"""Integrated gate, controller and evidence verification tests."""

import contextlib
import importlib.util
import io
import json
from pathlib import Path
import runpy
import socket
import struct
import sys
import tempfile
import threading
import time
import unittest


ROOT = Path(__file__).resolve().parent


def load(name, filename):
    spec = importlib.util.spec_from_file_location(
        name, ROOT / filename
    )

    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)

    return module


gate_module = load(
    "recovery_gate", "recovery-gate.py"
)

controller_module = runpy.run_path(
    str(ROOT / "recovery-controller.py")
)

verifier_module = runpy.run_path(
    str(ROOT / "verify-recovery-gate.py")
)

RecoveryGate = gate_module.RecoveryGate
Controller = controller_module["RecoveryController"]
verify = verifier_module["verify"]

protocol = gate_module.protocol
Kind = protocol.RecoveryKind

CHECKPOINT = 100002

BOOK = (
    "instrument_id,order_id,side,"
    "price_ticks,remaining_quantity\n"
    "1,42,SELL,10004,4\n"
)


def frame(kind, payload=b""):
    return struct.pack(
        "<HBB", len(payload) + 4, kind, 0
    ) + payload


def begin(kind, checkpoint, count):
    return frame(
        kind,
        struct.pack("<IQI", 0, checkpoint, count),
    )


def datagram(sequence, count):
    return struct.pack(
        "<QHHI", sequence, count, 0, 0
    ) + (b"synthetic-event" if count else b"")


SNAPSHOT = (
    begin(Kind.SNAPSHOT_BEGIN, CHECKPOINT, 1)
    + frame(0x60, b"synthetic-row")
    + frame(Kind.SNAPSHOT_END)
)


def replay_payload(count):
    return (
        begin(
            Kind.REPLAY_BEGIN,
            CHECKPOINT + 1,
            count,
        )
        + frame(0x61, b"synthetic-event") * count
    )


class StackHarness:
    def __init__(
        self,
        root,
        mode,
        omit_event=False,
        replay_count=1,
    ):
        self.root = Path(root)
        self.mode = mode
        self.omit_event = omit_event
        self.replay_count = replay_count

        self.gate_dir = self.root / "gate"
        self.controller_dir = self.root / "controller"
        self.fill_gate = self.root / "ferrumdesk-fill.go"

        self.stop = threading.Event()
        self.threads = []
        self.errors = []
        self.requests = []
        self.received_udp = []

        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(8)
        self.listener.settimeout(0.1)

        self.receiver = socket.socket(
            socket.AF_INET, socket.SOCK_DGRAM
        )

        self.receiver.bind(("127.0.0.1", 0))
        self.receiver.settimeout(0.1)

        self.sender = socket.socket(
            socket.AF_INET, socket.SOCK_DGRAM
        )

        self.gate = RecoveryGate(
            udp_listen=("127.0.0.1", 0),
            udp_target=self.receiver.getsockname(),
            tcp_listen=("127.0.0.1", 0),
            tcp_target=self.listener.getsockname(),
            artifacts=self.gate_dir,
            mode=mode,
            snapshot_rows=1,
            hold_timeout=4,
            io_timeout=2,
        )

    def spawn(self, name, target):
        def guarded():
            try:
                target()
            except Exception as error:
                if not self.stop.is_set():
                    self.errors.append(
                        f"{name}: {error}"
                    )

        thread = threading.Thread(
            target=guarded,
            name=name,
            daemon=True,
        )

        self.threads.append(thread)
        thread.start()

    def wait_path(self, path, timeout=5):
        deadline = time.monotonic() + timeout

        while not path.exists():
            if self.stop.is_set():
                return False

            if time.monotonic() >= deadline:
                raise TimeoutError(str(path))

            self.stop.wait(0.005)

        return True

    def venue(self):
        while not self.stop.is_set():
            try:
                client, _ = self.listener.accept()
            except socket.timeout:
                continue

            with client:
                client.settimeout(2)

                request = protocol.read_frame(client)
                self.requests.append(request.kind)

                if request.kind == Kind.SNAPSHOT_REQUEST:
                    client.sendall(SNAPSHOT)

                elif request.kind == Kind.REPLAY_REQUEST:
                    client.sendall(
                        replay_payload(self.replay_count)
                    )

                else:
                    raise RuntimeError(
                        "Unexpected recovery request"
                    )

    def ferrumdesk(self):
        if not self.wait_path(self.fill_gate):
            return

        temporary = self.root / "expected.tmp"
        temporary.write_text(BOOK)

        temporary.replace(
            self.fill_gate.with_suffix(".csv")
        )

        if not self.omit_event:
            self.sender.sendto(
                datagram(CHECKPOINT + 1, 1),
                self.gate.udp.getsockname(),
            )

        self.sender.sendto(
            datagram(CHECKPOINT + 2, 0),
            self.gate.udp.getsockname(),
        )

    def collect_udp(self):
        while not self.stop.is_set():
            try:
                data, _ = self.receiver.recvfrom(65535)
            except socket.timeout:
                continue

            header = protocol.parse_feed_header(data)

            self.received_udp.append(
                (header.sequence, header.count)
            )

    def maxwell(self):
        address = self.gate.listener.getsockname()

        with socket.create_connection(
            address, timeout=2
        ) as client:

            client.settimeout(5)

            client.sendall(
                frame(Kind.SNAPSHOT_REQUEST)
            )

            snapshot = protocol.recv_exact(
                client, len(SNAPSHOT)
            )

            if snapshot != SNAPSHOT:
                raise RuntimeError(
                    "Snapshot bytes differ"
                )

        if self.mode == "replay":
            with socket.create_connection(
                address, timeout=2
            ) as client:

                client.settimeout(3)

                client.sendall(
                    frame(Kind.REPLAY_REQUEST)
                )

                expected = replay_payload(
                    self.replay_count
                )

                actual = protocol.recv_exact(
                    client, len(expected)
                )

                if actual != expected:
                    raise RuntimeError(
                        "Replay bytes differ"
                    )

    def start(self):
        self.spawn("venue", self.venue)
        self.gate.start()

        self.spawn("udp-receiver", self.collect_udp)
        self.spawn("ferrumdesk", self.ferrumdesk)
        self.spawn("maxwell", self.maxwell)

    def execute(self):
        controller = Controller(
            gate_dir=self.gate_dir,
            fill_gate=self.fill_gate,
            artifacts=self.controller_dir,
            mode=self.mode,
            startup_timeout=3,
            fill_timeout=1.5,
            release_timeout=2.5,
            recovery_timeout=3,
            expected_checkpoint=CHECKPOINT,
        )

        return controller.run()

    def close(self):
        self.stop.set()
        self.gate.close()

        for sock in (
            self.listener,
            self.receiver,
            self.sender,
        ):
            sock.close()

        for thread in self.threads:
            thread.join(timeout=6)

        if any(t.is_alive() for t in self.threads):
            raise RuntimeError(
                "Stack worker failed to terminate"
            )

    def final_evidence(self):
        return json.loads(
            (
                self.gate_dir / "gate-final.json"
            ).read_text()
        )


class RecoveryStackTests(unittest.TestCase):

    def run_stack(self, mode, **options):
        with tempfile.TemporaryDirectory() as directory:
            harness = StackHarness(
                directory, mode, **options
            )

            with contextlib.redirect_stdout(
                io.StringIO()
            ):
                try:
                    harness.start()
                    result = harness.execute()

                finally:
                    harness.close()

            self.assertEqual(harness.errors, [])

            evidence = harness.final_evidence()

            verified = verify(
                evidence,
                mode,
                expected_checkpoint=CHECKPOINT,
            )

            self.assertEqual(
                result["result"], "passed"
            )

            self.assertEqual(
                verified["result"], "passed"
            )

            self.assertEqual(
                (
                    harness.controller_dir
                    / "expected.csv"
                ).read_text(),
                BOOK,
            )

            self.assertEqual(
                evidence["snapshots_held"], 1
            )

            self.assertEqual(
                evidence["snapshots_released"], 1
            )

            self.assertEqual(
                evidence["errors"], []
            )

            return (
                evidence,
                list(harness.requests),
                list(harness.received_udp),
            )

    def test_integrated_replay(self):
        evidence, requests, _ = self.run_stack(
            "replay"
        )

        self.assertEqual(evidence["dropped"], 1)
        self.assertEqual(evidence["replayed_events"], 1)

        self.assertEqual(
            requests,
            [
                Kind.SNAPSHOT_REQUEST,
                Kind.REPLAY_REQUEST,
            ],
        )

    def test_integrated_concurrent_book(self):
        evidence, requests, _ = self.run_stack(
            "concurrent-book"
        )

        self.assertEqual(evidence["forwarded"], 1)
        self.assertEqual(evidence["replayed_events"], 0)

        self.assertEqual(
            requests, [Kind.SNAPSHOT_REQUEST]
        )

    def test_missing_event_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            harness = StackHarness(
                directory,
                "replay",
                omit_event=True,
            )

            with contextlib.redirect_stdout(
                io.StringIO()
            ):
                try:
                    harness.start()

                    with self.assertRaisesRegex(
                        RuntimeError,
                        "gate stopped",
                    ):
                        harness.execute()

                finally:
                    harness.close()

            evidence = harness.final_evidence()

            self.assertEqual(evidence["dropped"], 0)

            self.assertTrue(
                any(
                    "No post-snapshot event" in error
                    for error in evidence["errors"]
                )
            )

            result = json.loads(
                (
                    harness.controller_dir
                    / "controller.json"
                ).read_text()
            )

            self.assertEqual(result["result"], "failed")

    def test_incorrect_replay_count_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            harness = StackHarness(
                directory,
                "replay",
                replay_count=2,
            )

            with contextlib.redirect_stdout(
                io.StringIO()
            ):
                try:
                    harness.start()

                    with self.assertRaisesRegex(
                        RuntimeError,
                        "replayed_events",
                    ):
                        harness.execute()

                finally:
                    harness.close()

            evidence = harness.final_evidence()

            self.assertEqual(
                evidence["replayed_events"], 2
            )

            with self.assertRaisesRegex(
                RuntimeError,
                "replayed_events",
            ):
                verify(evidence, "replay")

    def test_repeated_replay(self):
        for iteration in range(3):
            with self.subTest(iteration=iteration):
                self.run_stack("replay")

    def test_repeated_concurrent_book(self):
        for iteration in range(3):
            with self.subTest(iteration=iteration):
                self.run_stack("concurrent-book")


if __name__ == "__main__":
    unittest.main(verbosity=2)
