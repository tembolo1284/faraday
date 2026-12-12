#!/usr/bin/env python3
"""Binary protocol helpers for Faraday recovery test proxies."""

from dataclasses import dataclass
from enum import IntEnum
import socket
import struct


MAX_FRAME_SIZE = 1400

FRAME_HEADER = struct.Struct("<HBB")
UDP_HEADER = struct.Struct("<QHHI")


class ProtocolError(RuntimeError):
    """Invalid or unexpected recovery protocol data."""


class RecoveryKind(IntEnum):
    SNAPSHOT_REQUEST = 0x50
    REPLAY_REQUEST = 0x51
    SNAPSHOT_BEGIN = 0x52
    SNAPSHOT_END = 0x53
    REPLAY_BEGIN = 0x54


@dataclass(frozen=True)
class FeedHeader:
    sequence: int
    count: int
    stream: int

    @property
    def heartbeat(self):
        return self.count == 0


@dataclass(frozen=True)
class RecoveryFrame:
    kind: int
    data: bytes


@dataclass(frozen=True)
class Snapshot:
    checkpoint: int
    rows: int
    payload: bytes


@dataclass(frozen=True)
class Replay:
    count: int
    payload: bytes


def recv_exact(sock, size):
    """Read exactly size bytes or raise EOFError."""

    if size < 0:
        raise ValueError("Negative receive size")

    data = bytearray()

    while len(data) < size:
        chunk = sock.recv(size - len(data))

        if not chunk:
            raise EOFError(
                f"Expected {size} bytes, received {len(data)}"
            )

        data.extend(chunk)

    return bytes(data)


def read_frame(sock):
    """Read one length-prefixed recovery frame."""

    header = recv_exact(sock, FRAME_HEADER.size)
    size, kind, reserved = FRAME_HEADER.unpack(header)

    if not FRAME_HEADER.size <= size <= MAX_FRAME_SIZE:
        raise ProtocolError(
            f"Invalid recovery frame size: {size}"
        )

    if reserved != 0:
        raise ProtocolError(
            f"Invalid recovery reserved field: {reserved}"
        )

    payload = recv_exact(
        sock, size - FRAME_HEADER.size
    )

    return RecoveryFrame(
        kind=kind,
        data=header + payload,
    )


def parse_feed_header(datagram, expected_stream=0):
    """Decode and validate the Planck UDP feed header."""

    if len(datagram) < UDP_HEADER.size:
        raise ProtocolError("Truncated UDP header")

    sequence, count, stream, reserved = (
        UDP_HEADER.unpack_from(datagram)
    )

    if stream != expected_stream:
        raise ProtocolError(
            f"Unexpected stream: {stream}"
        )

    if reserved != 0:
        raise ProtocolError(
            f"Invalid UDP reserved field: {reserved}"
        )

    return FeedHeader(
        sequence=sequence,
        count=count,
        stream=stream,
    )


def require_kind(frame, expected):
    if frame.kind != expected:
        raise ProtocolError(
            f"Expected frame {expected:#x}, "
            f"received {frame.kind:#x}"
        )


def read_snapshot(
    sock,
    first,
    expected_rows=None,
    max_rows=65536,
):
    """Read a complete snapshot without forwarding it."""

    require_kind(
        first, RecoveryKind.SNAPSHOT_BEGIN
    )

    if len(first.data) < 20:
        raise ProtocolError(
            "Truncated snapshot begin frame"
        )

    checkpoint = struct.unpack_from(
        "<Q", first.data, 8
    )[0]

    count = struct.unpack_from(
        "<I", first.data, 16
    )[0]

    if count > max_rows:
        raise ProtocolError(
            f"Snapshot row limit exceeded: {count}"
        )

    if expected_rows is not None and count != expected_rows:
        raise ProtocolError(
            f"Expected {expected_rows} snapshot rows, "
            f"received {count}"
        )

    payload = bytearray(first.data)

    for _ in range(count):
        row = read_frame(sock)

        if row.kind in (
            RecoveryKind.SNAPSHOT_BEGIN,
            RecoveryKind.SNAPSHOT_END,
            RecoveryKind.REPLAY_BEGIN,
        ):
            raise ProtocolError(
                f"Unexpected snapshot row kind: {row.kind:#x}"
            )

        payload.extend(row.data)

    end = read_frame(sock)

    require_kind(
        end, RecoveryKind.SNAPSHOT_END
    )

    payload.extend(end.data)

    return Snapshot(
        checkpoint=checkpoint,
        rows=count,
        payload=bytes(payload),
    )


def read_replay(sock, first, max_events=65536):
    """Read a complete TCP replay response."""

    require_kind(
        first, RecoveryKind.REPLAY_BEGIN
    )

    if len(first.data) < 20:
        raise ProtocolError(
            "Truncated replay begin frame"
        )

    count = struct.unpack_from(
        "<I", first.data, 16
    )[0]

    if count > max_events:
        raise ProtocolError(
            f"Replay event limit exceeded: {count}"
        )

    payload = bytearray(first.data)

    for _ in range(count):
        event = read_frame(sock)

        if event.kind in (
            RecoveryKind.SNAPSHOT_BEGIN,
            RecoveryKind.SNAPSHOT_END,
            RecoveryKind.REPLAY_BEGIN,
        ):
            raise ProtocolError(
                f"Unexpected replay event kind: {event.kind:#x}"
            )

        payload.extend(event.data)

    return Replay(
        count=count,
        payload=bytes(payload),
    )


# Planck protocol v4.
# See wire/recovery.hpp and wire/market_data.hpp.

WIRE_SIZES = {
    0x40: 32,
    0x41: 40,
    0x42: 24,
    0x50: 8,
    0x51: 24,
    0x52: 24,
    0x53: 16,
    0x54: 24,
    0x55: 8,
}


def validate_wire_frame(frame):
    """Validate a frame against the actual Planck wire layout."""

    expected = WIRE_SIZES.get(frame.kind)

    if expected is None or len(frame.data) != expected:
        raise ProtocolError(
            f"Invalid wire size/type: "
            f"{frame.kind:#x}/{len(frame.data)}"
        )

    if frame.kind in (0x50, 0x51):
        if struct.unpack_from("<HH", frame.data, 4) != (4, 0):
            raise ProtocolError(
                "Invalid recovery version/stream"
            )

    elif frame.kind in (0x52, 0x53, 0x54):
        if struct.unpack_from("<I", frame.data, 4)[0] != 0:
            raise ProtocolError(
                "Invalid recovery stream/reserved"
            )

    if frame.kind in (0x51, 0x52, 0x54):
        if struct.unpack_from("<I", frame.data, 20)[0]:
            raise ProtocolError(
                "Invalid trailing reserved field"
            )

    return frame


def validate_wire_response(payload, snapshot=False):
    """Validate all frames in a complete recovery response."""

    import io

    class Reader:
        def __init__(self):
            self.stream = io.BytesIO(payload)

        def recv(self, size):
            return self.stream.read(size)

    reader = Reader()

    first = validate_wire_frame(
        read_frame(reader)
    )

    require_kind(
        first,
        RecoveryKind.SNAPSHOT_BEGIN
        if snapshot
        else RecoveryKind.REPLAY_BEGIN,
    )

    count = struct.unpack_from(
        "<I", first.data, 16
    )[0]

    allowed = (
        (0x40,)
        if snapshot
        else (0x40, 0x41, 0x42)
    )

    for _ in range(count):
        row = validate_wire_frame(
            read_frame(reader)
        )

        if row.kind not in allowed:
            raise ProtocolError(
                "Invalid recovery market data kind"
            )

    if snapshot:
        end = validate_wire_frame(
            read_frame(reader)
        )

        require_kind(
            end, RecoveryKind.SNAPSHOT_END
        )

        if end.data[8:16] != first.data[8:16]:
            raise ProtocolError(
                "Snapshot end checkpoint mismatch"
            )

    if reader.recv(1):
        raise ProtocolError(
            "Trailing recovery bytes"
        )
