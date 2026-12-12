#!/usr/bin/env python3
"""Standalone UDP relay and TCP recovery gate for integration tests."""

import argparse
import importlib.util
import json
from pathlib import Path
import signal
import socket
import sys
import threading
import time


def load_protocol():
    path = Path(__file__).resolve().with_name(
        "recovery-protocol.py"
    )
    spec = importlib.util.spec_from_file_location(
        "recovery_protocol", path
    )
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


protocol = load_protocol()
Kind = protocol.RecoveryKind


def endpoint(value):
    host, separator, port = value.rpartition(":")

    if not separator or not host:
        raise argparse.ArgumentTypeError(
            f"Invalid endpoint: {value}"
        )

    try:
        port = int(port)
    except ValueError as error:
        raise argparse.ArgumentTypeError(
            f"Invalid port: {value}"
        ) from error

    if not 0 <= port <= 65535:
        raise argparse.ArgumentTypeError(
            f"Port out of range: {port}"
        )

    return host, port


class RecoveryGate:
    def __init__(
        self,
        udp_listen,
        udp_target,
        tcp_listen,
        tcp_target,
        artifacts,
        mode="replay",
        snapshot_rows=1,
        hold_timeout=4.0,
        io_timeout=3.0,
        strict_wire=False,
    ):
        if mode not in ("replay", "concurrent-book"):
            raise ValueError(f"Invalid mode: {mode}")

        if snapshot_rows < 0:
            raise ValueError("Negative snapshot row count")

        if hold_timeout <= 0 or io_timeout <= 0:
            raise ValueError("Timeouts must be positive")

        self.udp_listen = udp_listen
        self.udp_target = udp_target
        self.tcp_listen = tcp_listen
        self.tcp_target = tcp_target

        self.artifacts = Path(artifacts)
        self.mode = mode
        self.snapshot_rows = snapshot_rows
        self.hold_timeout = hold_timeout
        self.io_timeout = io_timeout
        self.strict_wire = strict_wire

        self.stop_event = threading.Event()
        self.held = threading.Event()
        self.released = threading.Event()
        self.watermark = threading.Event()

        self.lock = threading.Lock()
        self.threads = []
        self.errors = []

        self.udp = None
        self.listener = None

        self.stats = {
            "mode": mode,
            "checkpoint": None,
            "snapshot_rows": 0,
            "snapshots_held": 0,
            "snapshots_released": 0,
            "dropped": 0,
            "forwarded": 0,
            "heartbeats_forwarded": 0,
            "watermark_sequence": None,
            "replay_requests": 0,
            "replayed_events": 0,
        }

    def evidence(self):
        with self.lock:
            return dict(self.stats)

    def write_json(self, name, data):
        destination = self.artifacts / name
        temporary = destination.with_suffix(
            destination.suffix + ".tmp"
        )

        temporary.write_text(
            json.dumps(data, indent=2) + "\n"
        )

        temporary.replace(destination)

    def marker(self, name):
        (self.artifacts / name).touch()

    def start(self):
        self.artifacts.mkdir(
            parents=True, exist_ok=False
        )

        try:
            self.udp = socket.socket(
                socket.AF_INET, socket.SOCK_DGRAM
            )
            self.udp.bind(self.udp_listen)
            self.udp.settimeout(0.1)

            self.listener = socket.socket(
                socket.AF_INET, socket.SOCK_STREAM
            )

            self.listener.setsockopt(
                socket.SOL_SOCKET,
                socket.SO_REUSEADDR,
                1,
            )

            self.listener.bind(self.tcp_listen)
            self.listener.listen(8)
            self.listener.settimeout(0.1)

            for target in (self.relay, self.proxy):
                thread = threading.Thread(
                    target=self.guarded,
                    args=(target,),
                    daemon=True,
                )
                thread.start()
                self.threads.append(thread)

            self.write_json(
                "endpoints.json",
                {
                    "udp_listen": self.udp.getsockname(),
                    "tcp_listen": self.listener.getsockname(),
                    "udp_target": self.udp_target,
                    "tcp_target": self.tcp_target,
                },
            )

            self.marker("ready")

        except BaseException:
            self.close()
            raise

    def guarded(self, target):
        try:
            target()
        except Exception as error:
            if not self.stop_event.is_set():
                with self.lock:
                    self.errors.append(
                        f"{type(error).__name__}: {error}"
                    )
                    evidence = dict(self.stats)
                    evidence["errors"] = list(self.errors)

                    try:
                        self.write_json(
                            "gate-failure.json", evidence
                        )
                    finally:
                        self.stop_event.set()

    def relay(self):
        while not self.stop_event.is_set():
            try:
                data, _ = self.udp.recvfrom(65535)
            except socket.timeout:
                continue

            header = protocol.parse_feed_header(data)

            with self.lock:
                held = self.held.is_set()
                checkpoint = self.stats["checkpoint"]

                if header.count and self.mode == "replay":
                    if held:
                        self.stats["dropped"] += header.count
                    continue

                self.udp.sendto(data, self.udp_target)

                if header.count:
                    if held:
                        self.stats["forwarded"] += header.count
                else:
                    self.stats["heartbeats_forwarded"] += 1

                    if (
                        held
                        and checkpoint is not None
                        and header.sequence > checkpoint + 1
                    ):
                        self.stats["watermark_sequence"] = (
                            header.sequence
                        )
                        self.watermark.set()

            if self.watermark.is_set():
                self.marker("watermark")

    def proxy(self):
        while not self.stop_event.is_set():
            try:
                downstream, _ = self.listener.accept()
            except socket.timeout:
                continue

            with downstream:
                downstream.settimeout(self.io_timeout)

                with socket.create_connection(
                    self.tcp_target,
                    timeout=self.io_timeout,
                ) as upstream:

                    upstream.settimeout(self.io_timeout)

                    request = protocol.read_frame(
                        downstream
                    )

                    if self.strict_wire:
                        protocol.validate_wire_frame(request)

                    upstream.sendall(request.data)

                    first = protocol.read_frame(upstream)

                    if request.kind == Kind.SNAPSHOT_REQUEST:
                        self.handle_snapshot(
                            upstream, downstream, first
                        )

                    elif request.kind == Kind.REPLAY_REQUEST:
                        self.handle_replay(
                            upstream, downstream, first
                        )

                    else:
                        raise protocol.ProtocolError(
                            "Unexpected recovery request: "
                            f"{request.kind:#x}"
                        )

    def handle_snapshot(
        self, upstream, downstream, first
    ):
        if self.held.is_set():
            raise RuntimeError(
                "Unexpected second snapshot"
            )

        snapshot = protocol.read_snapshot(
            upstream,
            first,
            expected_rows=self.snapshot_rows,
        )

        if self.strict_wire:
            protocol.validate_wire_response(
                snapshot.payload,
                snapshot=True,
            )

        with self.lock:
            self.stats["checkpoint"] = snapshot.checkpoint
            self.stats["snapshot_rows"] = snapshot.rows
            self.stats["snapshots_held"] += 1
            self.held.set()

        self.write_json(
            "snapshot.json", self.evidence()
        )

        self.marker("snapshot-held")

        print(
            f"SNAPSHOT_HELD checkpoint={snapshot.checkpoint} "
            f"rows={snapshot.rows}",
            flush=True,
        )

        deadline = time.monotonic() + self.hold_timeout
        release_path = self.artifacts / "release"

        while not self.stop_event.is_set():
            if time.monotonic() >= deadline:
                raise TimeoutError(
                    "Snapshot gate deadline expired"
                )

            if release_path.exists():
                break

            self.stop_event.wait(0.01)

        if self.stop_event.is_set():
            return

        if not self.watermark.is_set():
            raise RuntimeError(
                "Snapshot release before post-snapshot heartbeat"
            )

        with self.lock:
            if (
                self.mode == "replay"
                and self.stats["dropped"] < 1
            ):
                raise RuntimeError(
                    "No post-snapshot event was suppressed"
                )

            if (
                self.mode == "concurrent-book"
                and self.stats["forwarded"] < 1
            ):
                raise RuntimeError(
                    "No post-snapshot event was forwarded"
                )

        if self.strict_wire:
            # Preserve the heartbeat settling interval
            # used by the reference replay harness.
            if self.stop_event.wait(0.25):
                return

            if time.monotonic() >= deadline:
                raise TimeoutError(
                    "Snapshot gate deadline expired"
                )

        downstream.sendall(snapshot.payload)

        with self.lock:
            self.stats["snapshots_released"] += 1
            self.released.set()

        self.write_json(
            "gate.json", self.evidence()
        )

        self.marker("released")

        print("SNAPSHOT_RELEASED", flush=True)

    def handle_replay(
        self, upstream, downstream, first
    ):
        if not self.released.is_set():
            raise RuntimeError(
                "Replay requested before snapshot release"
            )

        replay = protocol.read_replay(
            upstream, first
        )

        if self.strict_wire:
            protocol.validate_wire_response(
                replay.payload
            )

        downstream.sendall(replay.payload)

        with self.lock:
            self.stats["replay_requests"] += 1
            self.stats["replayed_events"] += replay.count

        self.write_json(
            "gate.json", self.evidence()
        )

        self.marker("replay-forwarded")

        print(
            f"REPLAY_FORWARDED count={replay.count}",
            flush=True,
        )

    def close(self):
        self.stop_event.set()

        for sock in (self.listener, self.udp):
            if sock is not None:
                sock.close()

        for thread in self.threads:
            thread.join(
                timeout=self.io_timeout * 3 + 1
            )

        if any(t.is_alive() for t in self.threads):
            with self.lock:
                self.errors.append(
                    "Worker did not stop before deadline"
                )

        if self.artifacts.is_dir():
            evidence = self.evidence()
            evidence["errors"] = list(self.errors)

            self.write_json(
                "gate-final.json", evidence
            )

    def wait(self):
        while not self.stop_event.wait(0.1):
            pass

        if self.errors:
            raise RuntimeError(
                "; ".join(self.errors)
            )


def main():
    parser = argparse.ArgumentParser(
        description=__doc__
    )

    parser.add_argument(
        "--udp-listen", type=endpoint, required=True
    )
    parser.add_argument(
        "--udp-target", type=endpoint, required=True
    )
    parser.add_argument(
        "--tcp-listen", type=endpoint, required=True
    )
    parser.add_argument(
        "--tcp-target", type=endpoint, required=True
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
        "--snapshot-rows", type=int, default=1
    )
    parser.add_argument(
        "--hold-timeout", type=float, default=4.0
    )
    parser.add_argument(
        "--io-timeout", type=float, default=3.0
    )

    parser.add_argument(
        "--strict-wire",
        action="store_true",
        help="Validate actual Planck v4 wire frames",
    )

    args = parser.parse_args()
    gate = RecoveryGate(**vars(args))

    def stop(signum, frame):
        gate.stop_event.set()

    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGTERM, stop)

    gate.start()

    try:
        gate.wait()
    finally:
        gate.close()

    if gate.errors:
        raise RuntimeError("; ".join(gate.errors))


if __name__ == "__main__":
    main()
