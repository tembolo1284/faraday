#!/usr/bin/env python3
"""Offline regression tests for recovery protocol helpers."""

import importlib.util
from pathlib import Path
import struct
import sys
import unittest


SCRIPT = Path(__file__).resolve().with_name(
    "recovery-protocol.py"
)

SPEC = importlib.util.spec_from_file_location(
    "recovery_protocol", SCRIPT
)

protocol = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = protocol
SPEC.loader.exec_module(protocol)

Kind = protocol.RecoveryKind
ProtocolError = protocol.ProtocolError


class FragmentedSocket:
    """Simulate TCP fragmentation and end-of-stream."""

    def __init__(self, data, fragment_size=3):
        self.data = bytearray(data)
        self.fragment_size = fragment_size

    def recv(self, size):
        count = min(
            size,
            self.fragment_size,
            len(self.data),
        )

        result = bytes(self.data[:count])
        del self.data[:count]

        return result


def frame(kind, payload=b"", reserved=0):
    return struct.pack(
        "<HBB",
        len(payload) + 4,
        kind,
        reserved,
    ) + payload


def begin(kind, checkpoint=100002, count=1):
    return frame(
        kind,
        struct.pack(
            "<IQI", 0, checkpoint, count
        ),
    )


def decoded(data):
    return protocol.read_frame(
        FragmentedSocket(data)
    )


class RecoveryProtocolTests(unittest.TestCase):

    def test_exact_fragmented_read(self):
        sock = FragmentedSocket(
            b"abcdefghij", fragment_size=2
        )

        self.assertEqual(
            protocol.recv_exact(sock, 10),
            b"abcdefghij",
        )

    def test_exact_empty_read(self):
        sock = FragmentedSocket(b"")

        self.assertEqual(
            protocol.recv_exact(sock, 0),
            b"",
        )

    def test_exact_short_read(self):
        sock = FragmentedSocket(b"abc")

        with self.assertRaises(EOFError):
            protocol.recv_exact(sock, 4)

    def test_negative_receive_size(self):
        with self.assertRaises(ValueError):
            protocol.recv_exact(
                FragmentedSocket(b""), -1
            )

    def test_fragmented_frame(self):
        original = frame(
            Kind.SNAPSHOT_REQUEST,
            b"request",
        )

        result = decoded(original)

        self.assertEqual(
            result.kind, Kind.SNAPSHOT_REQUEST
        )

        self.assertEqual(result.data, original)

    def test_frame_size_too_small(self):
        data = struct.pack(
            "<HBB", 3, 0x50, 0
        )

        with self.assertRaisesRegex(
            ProtocolError, "frame size"
        ):
            decoded(data)

    def test_frame_size_too_large(self):
        data = struct.pack(
            "<HBB", 1401, 0x50, 0
        )

        with self.assertRaisesRegex(
            ProtocolError, "frame size"
        ):
            decoded(data)

    def test_frame_reserved_field(self):
        with self.assertRaisesRegex(
            ProtocolError, "reserved"
        ):
            decoded(
                frame(
                    Kind.SNAPSHOT_REQUEST,
                    reserved=1,
                )
            )

    def test_truncated_frame_payload(self):
        data = frame(
            Kind.REPLAY_REQUEST, b"abcdef"
        )

        with self.assertRaises(EOFError):
            decoded(data[:-1])

    def test_feed_event_header(self):
        data = struct.pack(
            "<QHHI", 100003, 1, 0, 0
        )

        header = protocol.parse_feed_header(data)

        self.assertEqual(header.sequence, 100003)
        self.assertEqual(header.count, 1)
        self.assertEqual(header.stream, 0)
        self.assertFalse(header.heartbeat)

    def test_feed_heartbeat(self):
        data = struct.pack(
            "<QHHI", 100004, 0, 0, 0
        )

        header = protocol.parse_feed_header(data)

        self.assertTrue(header.heartbeat)
        self.assertEqual(header.sequence, 100004)

    def test_feed_wrong_stream(self):
        data = struct.pack(
            "<QHHI", 100003, 1, 2, 0
        )

        with self.assertRaisesRegex(
            ProtocolError, "stream"
        ):
            protocol.parse_feed_header(data)

    def test_feed_reserved_field(self):
        data = struct.pack(
            "<QHHI", 100003, 1, 0, 1
        )

        with self.assertRaisesRegex(
            ProtocolError, "reserved"
        ):
            protocol.parse_feed_header(data)

    def test_feed_truncated_header(self):
        with self.assertRaisesRegex(
            ProtocolError, "Truncated UDP"
        ):
            protocol.parse_feed_header(b"short")

    def test_complete_snapshot(self):
        first = begin(
            Kind.SNAPSHOT_BEGIN,
            checkpoint=100002,
            count=1,
        )

        row = frame(0x60, b"synthetic-row")
        end = frame(Kind.SNAPSHOT_END)

        result = protocol.read_snapshot(
            FragmentedSocket(row + end),
            decoded(first),
            expected_rows=1,
        )

        self.assertEqual(
            result.checkpoint, 100002
        )
        self.assertEqual(result.rows, 1)
        self.assertEqual(
            result.payload,
            first + row + end,
        )

    def test_snapshot_wrong_row_count(self):
        first = begin(
            Kind.SNAPSHOT_BEGIN, count=2
        )

        with self.assertRaisesRegex(
            ProtocolError, "snapshot rows"
        ):
            protocol.read_snapshot(
                FragmentedSocket(b""),
                decoded(first),
                expected_rows=1,
            )

    def test_snapshot_row_limit(self):
        first = begin(
            Kind.SNAPSHOT_BEGIN, count=100
        )

        with self.assertRaisesRegex(
            ProtocolError, "row limit"
        ):
            protocol.read_snapshot(
                FragmentedSocket(b""),
                decoded(first),
                max_rows=10,
            )

    def test_snapshot_missing_end(self):
        first = begin(
            Kind.SNAPSHOT_BEGIN, count=1
        )

        row = frame(0x60, b"row")

        with self.assertRaises(EOFError):
            protocol.read_snapshot(
                FragmentedSocket(row),
                decoded(first),
            )

    def test_snapshot_premature_end(self):
        first = begin(
            Kind.SNAPSHOT_BEGIN, count=1
        )

        end = frame(Kind.SNAPSHOT_END)

        with self.assertRaisesRegex(
            ProtocolError, "row kind"
        ):
            protocol.read_snapshot(
                FragmentedSocket(end),
                decoded(first),
            )

    def test_snapshot_wrong_begin_kind(self):
        first = begin(
            Kind.REPLAY_BEGIN, count=0
        )

        with self.assertRaises(ProtocolError):
            protocol.read_snapshot(
                FragmentedSocket(b""),
                decoded(first),
            )

    def test_complete_replay(self):
        first = begin(
            Kind.REPLAY_BEGIN, count=1
        )

        event = frame(
            0x61, b"synthetic-event"
        )

        result = protocol.read_replay(
            FragmentedSocket(event),
            decoded(first),
        )

        self.assertEqual(result.count, 1)
        self.assertEqual(
            result.payload, first + event
        )

    def test_replay_event_limit(self):
        first = begin(
            Kind.REPLAY_BEGIN, count=100
        )

        with self.assertRaisesRegex(
            ProtocolError, "event limit"
        ):
            protocol.read_replay(
                FragmentedSocket(b""),
                decoded(first),
                max_events=10,
            )

    def test_replay_missing_event(self):
        first = begin(
            Kind.REPLAY_BEGIN, count=1
        )

        with self.assertRaises(EOFError):
            protocol.read_replay(
                FragmentedSocket(b""),
                decoded(first),
            )

    def test_replay_unexpected_control_frame(self):
        first = begin(
            Kind.REPLAY_BEGIN, count=1
        )

        event = frame(Kind.SNAPSHOT_END)

        with self.assertRaisesRegex(
            ProtocolError, "event kind"
        ):
            protocol.read_replay(
                FragmentedSocket(event),
                decoded(first),
            )

    def test_truncated_snapshot_begin(self):
        first = decoded(
            frame(Kind.SNAPSHOT_BEGIN)
        )

        with self.assertRaisesRegex(
            ProtocolError, "Truncated snapshot"
        ):
            protocol.read_snapshot(
                FragmentedSocket(b""), first
            )

    def test_truncated_replay_begin(self):
        first = decoded(
            frame(Kind.REPLAY_BEGIN)
        )

        with self.assertRaisesRegex(
            ProtocolError, "Truncated replay"
        ):
            protocol.read_replay(
                FragmentedSocket(b""), first
            )


if __name__ == "__main__":
    unittest.main(verbosity=2)
