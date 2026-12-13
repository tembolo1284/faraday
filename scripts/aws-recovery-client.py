#!/usr/bin/env python3
"""Supervise the colocated distributed recovery workload."""

import argparse
from contextlib import contextmanager
import csv
import importlib.util
import ipaddress
import json
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import sys
import time


SCRIPT_DIR = Path(__file__).resolve().parent


class ClientError(RuntimeError):
    """Recovery client supervision failed."""


def write_json(path, data):
    temporary = path.with_suffix(
        path.suffix + ".tmp"
    )

    temporary.write_text(
        json.dumps(data, indent=2) + "\n"
    )

    temporary.replace(path)


def endpoint(value):
    try:
        host, port = value.rsplit(":", 1)
        ipaddress.IPv4Address(host)
        port = int(port)

        if not 1 <= port <= 65535:
            raise ValueError("Invalid port")

        return host, port

    except ValueError as error:
        raise argparse.ArgumentTypeError(
            f"Invalid IPv4 endpoint: {value}"
        ) from error


def format_endpoint(value):
    return f"{value[0]}:{value[1]}"


def validate_run_id(value):
    if not re.fullmatch(
        r"[0-9a-f]{32}", value
    ):
        raise ClientError("Invalid run ID")

    return value


def validate_image(value):
    # Permit immutable local Docker image IDs only when
    # explicitly authorized by the local integration harness.
    if (
        os.environ.get("FARADAY_LOCAL_RECOVERY") == "1"
        and re.fullmatch(r"sha256:[0-9a-f]{64}", value)
    ):
        return value

    pattern = (
        r"[0-9]{12}\.dkr\.ecr\."
        r"[a-z0-9-]+\.amazonaws\.com/"
        r"faraday/execution-test-client"
        r"@sha256:[0-9a-f]{64}"
    )

    if not re.fullmatch(pattern, value):
        raise ClientError(
            "Expected digest-pinned client image"
        )

    return value


def load_workload():
    spec = importlib.util.spec_from_file_location(
        "book_workload",
        SCRIPT_DIR / "book-workload.py",
    )

    module = importlib.util.module_from_spec(
        spec
    )

    spec.loader.exec_module(module)

    return module


def read_book(path, quantity):
    with path.open(newline="") as stream:
        reader = csv.DictReader(stream)

        if reader.fieldnames != [
            "instrument_id",
            "order_id",
            "side",
            "price_ticks",
            "remaining_quantity",
        ]:
            raise ClientError(
                "Invalid book header"
            )

        rows = list(reader)

    if len(rows) != 1:
        raise ClientError(
            "Expected exactly one resting order"
        )

    row = rows[0]

    if (
        row["instrument_id"] != "1"
        or row["side"] != "SELL"
        or row["price_ticks"] != "10004"
        or row["remaining_quantity"] != str(quantity)
        or int(row["order_id"]) <= 0
    ):
        raise ClientError(
            f"Unexpected resting order: {row}"
        )

    return row


def docker_command(
    image,
    name,
    run_id,
    exchange,
    planck_order,
):
    return [
        "docker", "run", "--pull=never",
        "--name", name,
        "--network", "host",
        "--cap-drop", "ALL",
        "--security-opt",
        "no-new-privileges",
        "--log-opt", "max-size=10m",
        "--log-opt", "max-file=3",
        "--label", f"faraday.run={run_id}",
        "--mount",
        (
            f"type=bind,src={exchange},"
            "dst=/exchange"
        ),
        "-e",
        (
            "PLANCK_TEST_ADDR="
            + format_endpoint(planck_order)
        ),
        "-e",
        (
            "PLANCK_TEST_READY_FILE="
            "/exchange/ferrumdesk-expected.csv"
        ),
        "-e",
        (
            "PLANCK_TEST_FILL_GATE="
            "/exchange/ferrumdesk-fill.go"
        ),
        image,
        "--ignored",
        "--exact",
        "live_two_client_partial_fill",
        "--nocapture",
    ]


@contextmanager
def managed_process(
    command,
    log_path,
    processes,
    name,
):
    with log_path.open("x") as log:
        process = subprocess.Popen(
            command,
            stdout=log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )

        processes[name] = process

        try:
            yield process

        finally:
            if process.poll() is None:
                process.terminate()

                try:
                    process.wait(timeout=10)

                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)


class RecoveryClient:
    def __init__(self, args):
        self.args = args
        self.run_id = validate_run_id(
            args.run_id
        )

        self.image = validate_image(
            args.image
        )

        self.artifacts = (
            args.artifacts.resolve()
        )

        self.exchange = (
            self.artifacts / "exchange"
        )

        self.gate_dir = (
            self.artifacts / "gate"
        )

        self.controller_dir = (
            self.artifacts / "controller"
        )

        self.container = (
            f"faraday-recovery-client-"
            f"{self.run_id}"
        )

        self.processes = {}
        self.events = []
        self.started = time.monotonic()
        self.stopping = False
        self.venue_closed = False
        self.container_attempted = False

    def event(self, name, **fields):
        entry = {
            "event": name,
            "elapsed_ms": round(
                (
                    time.monotonic()
                    - self.started
                ) * 1000,
                3,
            ),
            **fields,
        }

        self.events.append(entry)

        print(
            json.dumps(entry),
            flush=True,
        )

    def marker(self, name):
        path = self.artifacts / name

        with path.open("x"):
            pass

    def check_stop(self):
        if self.stopping:
            raise ClientError(
                "Supervisor interrupted"
            )

    def check_process(self, name):
        process = self.processes[name]

        status = process.poll()

        if status is not None:
            raise ClientError(
                f"{name} exited prematurely: "
                f"{status}"
            )

    def check_gate(self):
        self.check_process("gate")

        failure = (
            self.gate_dir
            / "gate-failure.json"
        )

        if failure.exists():
            raise ClientError(
                failure.read_text()
            )

    def wait_path(
        self,
        path,
        timeout,
        health,
        tick=None,
    ):
        deadline = (
            time.monotonic() + timeout
        )

        while True:
            self.check_stop()
            health()

            if path.exists():
                return

            if time.monotonic() >= deadline:
                raise TimeoutError(
                    f"Deadline expired: {path}"
                )

            if tick is not None:
                tick()

            else:
                time.sleep(0.02)

    def gate_command(self):
        return [
            sys.executable,
            str(
                SCRIPT_DIR
                / "recovery-gate.py"
            ),
            "--udp-listen",
            format_endpoint(
                self.args.gate_udp
            ),
            "--udp-target",
            format_endpoint(
                self.args.maxwell_feed
            ),
            "--tcp-listen",
            format_endpoint(
                self.args.gate_tcp
            ),
            "--tcp-target",
            format_endpoint(
                self.args.planck_recovery
            ),
            "--artifacts",
            str(self.gate_dir),
            "--mode", "replay",
            "--snapshot-rows", "1",
            "--strict-wire",
        ]

    def controller_command(self):
        return [
            sys.executable,
            str(
                SCRIPT_DIR
                / "recovery-controller.py"
            ),
            "--gate-dir",
            str(self.gate_dir),
            "--fill-gate",
            str(
                self.exchange
                / "ferrumdesk-fill.go"
            ),
            "--artifacts",
            str(self.controller_dir),
            "--mode", "replay",
            "--startup-timeout",
            str(self.args.startup_timeout),
        ]

    def prepare_exchange(self):
        self.artifacts.mkdir(
            parents=True,
            exist_ok=False,
        )

        self.exchange.mkdir(
            mode=0o700
        )

        # The existing execution image runs
        # as the non-root UID/GID 65532.
        os.chown(
            self.exchange,
            65532,
            65532,
        )

    def cleanup_container(self):
        if not self.container_attempted:
            return

        result = subprocess.run(
            [
                "docker", "inspect",
                "--format",
                '{{index .Config.Labels "faraday.run"}}',
                self.container,
            ],
            text=True,
            capture_output=True,
            timeout=15,
        )

        if result.returncode:
            message = result.stderr.lower()

            if (
                "no such object" in message
                or "no such container" in message
            ):
                return

            raise ClientError(
                result.stderr.strip()
            )

        if result.stdout.strip() != self.run_id:
            raise ClientError(
                "Container ownership mismatch"
            )

        subprocess.run(
            [
                "docker", "rm", "-f",
                self.container,
            ],
            check=True,
            capture_output=True,
            timeout=20,
        )

    def supervise(self):
        workload = load_workload()

        with managed_process(
            self.gate_command(),
            self.artifacts / "gate.log",
            self.processes,
            "gate",
        ) as gate:

            self.wait_path(
                self.gate_dir / "ready",
                10,
                self.check_gate,
            )

            self.event("gate-ready")
            self.marker("gate-ready")

            # The outer orchestrator starts
            # Planck and completes historical
            # traffic before authorizing this.
            self.wait_path(
                self.artifacts / "start-client",
                self.args.startup_timeout,
                self.check_gate,
            )

            with socket.create_connection(
                self.args.planck_order,
                timeout=5,
            ) as sock:

                sock.settimeout(0.05)

                sock.setsockopt(
                    socket.IPPROTO_TCP,
                    socket.TCP_NODELAY,
                    1,
                )

                client = workload.Client(sock)
                client.login(2000)

                def tick():
                    try:
                        kind, _ = client.receive(
                            time.monotonic() + 0.08
                        )

                    except TimeoutError:
                        return

                    raise ClientError(
                        f"Unexpected report: {kind}"
                    )

                command = docker_command(
                    self.image,
                    self.container,
                    self.run_id,
                    self.exchange,
                    self.args.planck_order,
                )

                self.container_attempted = True

                with managed_process(
                    command,
                    self.artifacts
                    / "ferrumdesk.log",
                    self.processes,
                    "ferrumdesk",
                ) as ferrumdesk:

                    def health():
                        self.check_gate()

                        self.check_process(
                            "ferrumdesk"
                        )

                    initial_path = (
                        self.exchange
                        / "ferrumdesk-expected.csv"
                    )

                    self.wait_path(
                        initial_path,
                        20,
                        health,
                        tick,
                    )

                    health()
                    client.send(4)

                    initial = read_book(
                        initial_path,
                        6,
                    )

                    self.event(
                        "initial-book-verified",
                        order_id=initial[
                            "order_id"
                        ],
                    )

                    with managed_process(
                        self.controller_command(),
                        self.artifacts
                        / "controller.log",
                        self.processes,
                        "controller",
                    ) as controller:

                        self.marker("ready")

                        self.event(
                            "ready-for-maxwell"
                        )

                        deadline = (
                            time.monotonic()
                            + self.args.startup_timeout
                            + 20
                        )

                        while (
                            controller.poll()
                            is None
                        ):
                            self.check_stop()
                            health()

                            if (
                                time.monotonic()
                                >= deadline
                            ):
                                raise TimeoutError(
                                    "Controller deadline"
                                )

                            tick()

                        if controller.returncode:
                            raise ClientError(
                                "Recovery controller failed"
                            )

                    expected_path = (
                        self.controller_dir
                        / "expected.csv"
                    )

                    final = read_book(
                        expected_path,
                        4,
                    )

                    if (
                        final["order_id"]
                        != initial["order_id"]
                    ):
                        raise ClientError(
                            "Resting order identity changed"
                        )

                    (
                        self.artifacts
                        / "expected.csv"
                    ).write_bytes(
                        expected_path.read_bytes()
                    )

                    self.event(
                        "recovery-complete"
                    )

                    self.marker(
                        "recovery-complete"
                    )

                    # Keep order sessions alive
                    # until the outer orchestrator
                    # stops Planck.
                    deadline = (
                        time.monotonic()
                        + self.args.shutdown_timeout
                    )

                    try:
                        while True:
                            self.check_stop()
                            self.check_gate()
                            returncode = ferrumdesk.poll()

                            if returncode not in (None, 0):
                                raise ClientError(
                                    "Ferrumdesk exited unsuccessfully"
                                )

                            if (
                                time.monotonic()
                                >= deadline
                            ):
                                raise TimeoutError(
                                    "Venue shutdown deadline"
                                )

                            tick()

                    except (
                        EOFError,
                        ConnectionResetError,
                        BrokenPipeError,
                    ):
                        self.venue_closed = True

                        self.event(
                            "venue-closed"
                        )

                    if ferrumdesk.wait(
                        timeout=20
                    ) != 0:
                        raise ClientError(
                            "Ferrumdesk test failed"
                        )

                    self.event(
                        "ferrumdesk-passed"
                    )

            gate.terminate()

            if gate.wait(timeout=15) != 0:
                raise ClientError(
                    "Recovery gate shutdown failed"
                )

        verifier = subprocess.run(
            [
                sys.executable,
                str(
                    SCRIPT_DIR
                    / "verify-recovery-gate.py"
                ),
                str(
                    self.gate_dir
                    / "gate-final.json"
                ),
                "--mode", "replay",
                "--output",
                str(
                    self.artifacts
                    / "gate-verified.json"
                ),
            ],
            text=True,
            capture_output=True,
            timeout=15,
        )

        (
            self.artifacts
            / "verifier.log"
        ).write_text(
            verifier.stdout
            + verifier.stderr
        )

        if verifier.returncode:
            raise ClientError(
                "Independent gate verification failed"
            )

        self.event("gate-verified")

    def run(self):
        self.prepare_exchange()

        result = {
            "run_id": self.run_id,
            "result": "failed",
        }

        try:
            self.supervise()

            if not self.venue_closed:
                raise ClientError(
                    "Venue shutdown not observed"
                )

            result["result"] = "passed"

        except BaseException as error:
            result["error"] = (
                f"{type(error).__name__}: {error}"
            )

            raise

        finally:
            try:
                self.cleanup_container()

            except Exception as error:
                result["result"] = "failed"
                result["cleanup_error"] = str(error)

            result["events"] = self.events

            result["duration_ms"] = round(
                (
                    time.monotonic()
                    - self.started
                ) * 1000,
                3,
            )

            write_json(
                self.artifacts
                / "client-result.json",
                result,
            )

        if result["result"] != "passed":
            raise ClientError(
                "Recovery client cleanup failed"
            )

        self.marker("passed")

        return result


def main():
    parser = argparse.ArgumentParser(
        description=__doc__
    )

    parser.add_argument(
        "--run-id", required=True
    )

    parser.add_argument(
        "--image", required=True
    )

    parser.add_argument(
        "--artifacts",
        type=Path,
        required=True,
    )

    for name in (
        "planck-order",
        "planck-recovery",
        "maxwell-feed",
        "gate-udp",
        "gate-tcp",
    ):
        parser.add_argument(
            f"--{name}",
            type=endpoint,
            required=True,
        )

    parser.add_argument(
        "--startup-timeout",
        type=float,
        default=180,
    )

    parser.add_argument(
        "--shutdown-timeout",
        type=float,
        default=180,
    )

    args = parser.parse_args()

    if not (
        10 <= args.startup_timeout <= 600
        and
        10 <= args.shutdown_timeout <= 600
    ):
        parser.error(
            "Timeouts must be between "
            "10 and 600 seconds"
        )

    try:
        supervisor = RecoveryClient(args)

        def stop(signum, frame):
            supervisor.stopping = True

        signal.signal(signal.SIGTERM, stop)
        signal.signal(signal.SIGINT, stop)

        result = supervisor.run()

        print(
            json.dumps(result, indent=2)
        )

        return 0

    except Exception as error:
        print(
            f"FAIL: {error}",
            file=sys.stderr,
        )

        return 1


if __name__ == "__main__":
    sys.exit(main())
