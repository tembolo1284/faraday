#!/usr/bin/env python3
"""Loopback integration tests for the standalone recovery gate."""

import importlib.util
import json
from pathlib import Path
import socket
import struct
import sys
import tempfile
import threading
import time
import unittest


SCRIPT = Path(__file__).resolve().with_name(
    "recovery-gate.py"
)

SPEC = importlib.util.spec_from_file_location(
    "recovery_gate", SCRIPT
)

module = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = module
SPEC.loader.exec_module(module)

RecoveryGate = module.RecoveryGate
protocol = module.protocol
Kind = protocol.RecoveryKind

CHECKPOINT = 100002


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

REPLAY = (
    begin(Kind.REPLAY_BEGIN, CHECKPOINT + 1, 1)
    + frame(0x61, b"synthetic-event")
)


class FakeVenue:
    def __init__(self):
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(8)
        self.listener.settimeout(0.1)

        self.address = self.listener.getsockname()
        self.stop_event = threading.Event()
        self.errors = []
        self.requests = []

        self.thread = threading.Thread(
            target=self.run, daemon=True
        )
        self.thread.start()

    def run(self):
        try:
            while not self.stop_event.is_set():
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
                        client.sendall(REPLAY)

                    else:
                        raise RuntimeError(
                            "Unexpected request"
                        )

        except Exception as error:
            if not self.stop_event.is_set():
                self.errors.append(str(error))

    def close(self):
        self.stop_event.set()
        self.listener.close()
        self.thread.join(timeout=3)


class RecoveryGateTests(unittest.TestCase):

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)

        self.artifacts = (
            Path(temporary.name) / "gate"
        )

        self.venue = FakeVenue()
        self.addCleanup(self.venue.close)

        self.receiver = socket.socket(
            socket.AF_INET, socket.SOCK_DGRAM
        )
        self.receiver.bind(("127.0.0.1", 0))
        self.receiver.settimeout(1)
        self.addCleanup(self.receiver.close)

        self.sender = socket.socket(
            socket.AF_INET, socket.SOCK_DGRAM
        )
        self.addCleanup(self.sender.close)

    def start_gate(
        self, mode="replay", hold_timeout=4
    ):
        self.gate = RecoveryGate(
            udp_listen=("127.0.0.1", 0),
            udp_target=self.receiver.getsockname(),
            tcp_listen=("127.0.0.1", 0),
            tcp_target=self.venue.address,
            artifacts=self.artifacts,
            mode=mode,
            snapshot_rows=1,
            hold_timeout=hold_timeout,
            io_timeout=2,
        )

        self.gate.start()
        self.addCleanup(self.gate.close)

        self.udp_address = (
            self.gate.udp.getsockname()
        )

        self.tcp_address = (
            self.gate.listener.getsockname()
        )

    def wait_until(self, condition, timeout=3):
        deadline = time.monotonic() + timeout

        while time.monotonic() < deadline:
            if condition():
                return

            time.sleep(0.01)

        self.fail("Condition deadline expired")

    def wait_marker(self, name):
        self.wait_until(
            lambda: (self.artifacts / name).exists()
        )

    def request_snapshot(self):
        client = socket.create_connection(
            self.tcp_address, timeout=2
        )

        self.addCleanup(client.close)

        client.sendall(
            frame(Kind.SNAPSHOT_REQUEST)
        )

        self.wait_marker("snapshot-held")
        return client

    def send_post_snapshot(self):
        self.sender.sendto(
            datagram(CHECKPOINT + 1, 1),
            self.udp_address,
        )

        self.sender.sendto(
            datagram(CHECKPOINT + 2, 0),
            self.udp_address,
        )

        self.wait_marker("watermark")

    def release_snapshot(self):
        (self.artifacts / "release").touch()
        self.wait_marker("released")

    def test_endpoint_parser(self):
        self.assertEqual(
            module.endpoint("127.0.0.1:39100"),
            ("127.0.0.1", 39100),
        )

    def test_startup_evidence(self):
        self.start_gate()

        self.assertTrue(
            (self.artifacts / "ready").exists()
        )

        endpoints = json.loads(
            (self.artifacts / "endpoints.json").read_text()
        )

        self.assertGreater(
            endpoints["udp_listen"][1], 0
        )

        self.assertGreater(
            endpoints["tcp_listen"][1], 0
        )

    def test_heartbeat_forwarding(self):
        self.start_gate()

        heartbeat = datagram(CHECKPOINT, 0)

        self.sender.sendto(
            heartbeat, self.udp_address
        )

        data, _ = self.receiver.recvfrom(65535)
        self.assertEqual(data, heartbeat)

    def test_historical_event_suppression(self):
        self.start_gate()

        self.sender.sendto(
            datagram(CHECKPOINT, 1),
            self.udp_address,
        )

        heartbeat = datagram(CHECKPOINT + 1, 0)

        self.sender.sendto(
            heartbeat, self.udp_address
        )

        data, _ = self.receiver.recvfrom(65535)

        self.assertEqual(data, heartbeat)
        self.assertEqual(
            self.gate.evidence()["dropped"], 0
        )

    def test_snapshot_is_held(self):
        self.start_gate()

        client = self.request_snapshot()
        client.settimeout(0.1)

        with self.assertRaises(socket.timeout):
            client.recv(1)

        self.assertEqual(
            self.gate.evidence()["snapshots_held"], 1
        )

        self.assertEqual(
            self.gate.evidence()["snapshots_released"], 0
        )

        self.send_post_snapshot()
        self.release_snapshot()

        client.settimeout(2)

        self.assertEqual(
            protocol.recv_exact(client, len(SNAPSHOT)),
            SNAPSHOT,
        )

    def test_complete_gated_replay(self):
        self.start_gate()

        client = self.request_snapshot()
        self.send_post_snapshot()

        data, _ = self.receiver.recvfrom(65535)

        self.assertEqual(
            data, datagram(CHECKPOINT + 2, 0)
        )

        self.release_snapshot()

        self.assertEqual(
            protocol.recv_exact(client, len(SNAPSHOT)),
            SNAPSHOT,
        )

        with socket.create_connection(
            self.tcp_address, timeout=2
        ) as replay_client:

            replay_client.sendall(
                frame(Kind.REPLAY_REQUEST)
            )

            self.assertEqual(
                protocol.recv_exact(
                    replay_client, len(REPLAY)
                ),
                REPLAY,
            )

        self.wait_marker("replay-forwarded")

        evidence = self.gate.evidence()

        self.assertEqual(evidence["dropped"], 1)
        self.assertEqual(evidence["forwarded"], 0)
        self.assertEqual(evidence["replay_requests"], 1)
        self.assertEqual(evidence["replayed_events"], 1)

        self.assertEqual(
            self.venue.requests,
            [
                Kind.SNAPSHOT_REQUEST,
                Kind.REPLAY_REQUEST,
            ],
        )

    def test_concurrent_book_forwarding(self):
        self.start_gate(mode="concurrent-book")

        client = self.request_snapshot()
        self.send_post_snapshot()

        event, _ = self.receiver.recvfrom(65535)
        heartbeat, _ = self.receiver.recvfrom(65535)

        self.assertEqual(
            event, datagram(CHECKPOINT + 1, 1)
        )

        self.assertEqual(
            heartbeat, datagram(CHECKPOINT + 2, 0)
        )

        self.release_snapshot()

        self.assertEqual(
            protocol.recv_exact(client, len(SNAPSHOT)),
            SNAPSHOT,
        )

        evidence = self.gate.evidence()

        self.assertEqual(evidence["dropped"], 0)
        self.assertEqual(evidence["forwarded"], 1)
        self.assertEqual(evidence["replay_requests"], 0)

    def test_premature_release_rejected(self):
        self.start_gate()
        self.request_snapshot()

        (self.artifacts / "release").touch()

        self.wait_until(
            self.gate.stop_event.is_set
        )

        self.assertTrue(
            any(
                "before post-snapshot heartbeat" in error
                for error in self.gate.errors
            )
        )

    def test_release_without_event_rejected(self):
        self.start_gate()
        self.request_snapshot()

        self.sender.sendto(
            datagram(CHECKPOINT + 2, 0),
            self.udp_address,
        )

        self.wait_marker("watermark")
        (self.artifacts / "release").touch()

        self.wait_until(
            self.gate.stop_event.is_set
        )

        self.assertTrue(
            any(
                "No post-snapshot event" in error
                for error in self.gate.errors
            )
        )

    def test_snapshot_timeout(self):
        self.start_gate(hold_timeout=0.5)
        self.request_snapshot()

        self.wait_until(
            self.gate.stop_event.is_set
        )

        self.assertTrue(
            any(
                "Snapshot gate deadline expired" in error
                for error in self.gate.errors
            )
        )

    def test_malformed_udp_rejected(self):
        self.start_gate()

        self.sender.sendto(
            b"bad", self.udp_address
        )

        self.wait_until(
            self.gate.stop_event.is_set
        )

        self.assertTrue(
            any(
                "Truncated UDP header" in error
                for error in self.gate.errors
            )
        )

    def test_final_evidence(self):
        self.start_gate()

        self.gate.close()

        evidence = json.loads(
            (self.artifacts / "gate-final.json").read_text()
        )

        self.assertEqual(evidence["errors"], [])
        self.assertEqual(evidence["snapshots_held"], 0)

        self.assertFalse(
            any(
                thread.is_alive()
                for thread in self.gate.threads
            )
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
