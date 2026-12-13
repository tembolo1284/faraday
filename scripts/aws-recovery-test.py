#!/usr/bin/env python3
"""Prepare distributed gated recovery on existing Faraday EC2 hosts."""

import argparse
import base64
import hashlib
import importlib.util
import ipaddress
import json
from pathlib import Path
import re
import shlex
import sys
import uuid


SCRIPT_DIR = Path(__file__).resolve().parent

SPEC = importlib.util.spec_from_file_location(
    "aws_execution_test",
    SCRIPT_DIR / "aws-execution-test.py",
)

execution = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = execution
SPEC.loader.exec_module(execution)

Runner = execution.Runner

CLIENT_ROLE = "execution-test-client"

RECOVERY_FILES = (
    "recovery-protocol.py",
    "recovery-gate.py",
    "recovery-controller.py",
    "verify-recovery-gate.py",
    "aws-recovery-client.py",
    "book-workload.py",
    "aws-recovery-artifacts.py",
)

REMOTE_ROOT = "/var/tmp/faraday-recovery"

PORTS = {
    "order_entry": 9000,
    "udp_retransmission": 30000,
    "tcp_recovery": 30002,
    "maxwell_feed": 9100,
    "gate_udp": 39100,
    "gate_tcp": 39102,
}


class RecoveryError(RuntimeError):
    """Distributed recovery preparation failed."""


def write_json(path, data):
    temporary = path.with_suffix(path.suffix + ".tmp")

    temporary.write_text(
        json.dumps(data, indent=2) + "\n"
    )

    temporary.replace(path)


def validate_run_id(run_id):
    if not re.fullmatch(r"[0-9a-f]{32}", run_id):
        raise RecoveryError(
            f"Invalid recovery run ID: {run_id!r}"
        )

    return run_id


def remote_directory(run_id):
    return (
        f"{REMOTE_ROOT}/"
        f"{validate_run_id(run_id)}"
    )


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def validate_manifest(manifest):
    if not isinstance(manifest, dict):
        raise RecoveryError(
            "Expected an image manifest object"
        )

    images = {}

    for role, key in execution.MANIFEST_KEYS.items():
        image = manifest.get(key)

        pattern = (
            re.escape(
                f"{execution.REGISTRY}/faraday/{role}"
            )
            + r"@sha256:[0-9a-f]{64}"
        )

        if (
            not isinstance(image, str)
            or not re.fullmatch(pattern, image)
        ):
            raise RecoveryError(
                f"Invalid image reference for {role}"
            )

        images[role] = image

    return images


def validate_hosts(hosts):
    expected = set(execution.CONTAINERS)

    if set(hosts) != expected:
        raise RecoveryError(
            "Unexpected recovery host roles"
        )

    topology = {}
    addresses = set()
    instance_ids = set()
    subnets = set()
    vpcs = set()

    for role, host in hosts.items():
        instance_id = host["InstanceId"]
        address = host["PrivateIpAddress"]

        if not re.fullmatch(
            r"i-[0-9a-f]{8,17}",
            instance_id,
        ):
            raise RecoveryError(
                f"Invalid instance ID for {role}"
            )

        ip = ipaddress.IPv4Address(address)

        if (
            not ip.is_private
            or ip.is_loopback
            or ip.is_link_local
            or ip.is_unspecified
            or ip.is_multicast
            or ip.is_reserved
        ):
            raise RecoveryError(
                f"Invalid private address for {role}"
            )

        if host.get("PublicIpAddress"):
            raise RecoveryError(
                f"Unexpected public address for {role}"
            )

        if address in addresses:
            raise RecoveryError(
                "Duplicate private host address"
            )

        if instance_id in instance_ids:
            raise RecoveryError(
                "Duplicate EC2 instance ID"
            )

        addresses.add(address)
        instance_ids.add(instance_id)
        subnets.add(host["SubnetId"])
        vpcs.add(host["VpcId"])

        topology[role] = {
            "instance_id": instance_id,
            "private_ip": address,
            "subnet_id": host["SubnetId"],
            "vpc_id": host["VpcId"],
        }

    if len(subnets) != 1 or len(vpcs) != 1:
        raise RecoveryError(
            "Recovery hosts must share one VPC and subnet"
        )

    return topology


def build_topology(hosts):
    topology = validate_hosts(hosts)

    planck = topology["planck"]["private_ip"]
    maxwell = topology["maxwell"]["private_ip"]
    client = topology[CLIENT_ROLE]["private_ip"]

    flows = [
        {
            "source": CLIENT_ROLE,
            "destination": "planck",
            "protocol": "tcp",
            "port": PORTS["order_entry"],
            "purpose": "Ferrumdesk order entry",
        },
        {
            "source": "planck",
            "destination": CLIENT_ROLE,
            "protocol": "udp",
            "port": PORTS["gate_udp"],
            "purpose": "Market data to recovery gate",
        },
        {
            "source": CLIENT_ROLE,
            "destination": "maxwell",
            "protocol": "udp",
            "port": PORTS["maxwell_feed"],
            "purpose": "Gated market data forwarding",
        },
        {
            "source": "maxwell",
            "destination": CLIENT_ROLE,
            "protocol": "tcp",
            "port": PORTS["gate_tcp"],
            "purpose": "Snapshot and replay requests",
        },
        {
            "source": CLIENT_ROLE,
            "destination": "planck",
            "protocol": "tcp",
            "port": PORTS["tcp_recovery"],
            "purpose": "Proxied snapshot and replay",
        },
    ]

    return {
        "hosts": topology,
        "flows": flows,
        "endpoints": {
            "planck_order": (
                f"{planck}:{PORTS['order_entry']}"
            ),
            "planck_feed": (
                f"{client}:{PORTS['gate_udp']}"
            ),
            "planck_recovery": (
                f"{planck}:{PORTS['tcp_recovery']}"
            ),
            "maxwell_feed": (
                f"{maxwell}:{PORTS['maxwell_feed']}"
            ),
            "maxwell_recovery": (
                f"{client}:{PORTS['gate_tcp']}"
            ),
            "gate_udp": (
                f"{client}:{PORTS['gate_udp']}"
            ),
            "gate_tcp": (
                f"{client}:{PORTS['gate_tcp']}"
            ),
        },
    }


def collect_sources(script_dir=SCRIPT_DIR):
    sources = {}

    for name in RECOVERY_FILES:
        path = script_dir / name

        if not path.is_file():
            raise RecoveryError(
                f"Missing recovery source: {path}"
            )

        data = path.read_bytes()

        if not data:
            raise RecoveryError(
                f"Empty recovery source: {path}"
            )

        compile(data, str(path), "exec")

        sources[name] = {
            "data": data,
            "size": len(data),
            "sha256": sha256(data),
        }

    return sources


def source_manifest(sources):
    return {
        name: {
            "size": item["size"],
            "sha256": item["sha256"],
        }
        for name, item in sources.items()
    }


def stage_directory_command(run_id):
    directory = shlex.quote(
        remote_directory(run_id)
    )

    root = shlex.quote(REMOTE_ROOT)

    return "\n".join([
        "umask 077",
        "command -v python3 >/dev/null",
        "command -v base64 >/dev/null",
        "command -v sha256sum >/dev/null",
        "command -v docker >/dev/null",
        f"install -d -m 0700 {root}",
        f"mkdir -m 0700 {directory}",
        f"mkdir -m 0700 {directory}/scripts",
        f"mkdir -m 0700 {directory}/artifacts",
        f"printf '%s\\n' {run_id} > {directory}/run-id",
        f"printf '%s\\n' {directory}",
    ])


def upload_command(
    run_id,
    name,
    data,
    expected_sha256,
):
    if name not in RECOVERY_FILES:
        raise RecoveryError(
            f"Unexpected recovery filename: {name}"
        )

    if sha256(data) != expected_sha256:
        raise RecoveryError(
            f"Local checksum mismatch: {name}"
        )

    directory = remote_directory(run_id)

    destination = shlex.quote(
        f"{directory}/scripts/{name}"
    )

    temporary = shlex.quote(
        f"{directory}/scripts/{name}.tmp"
    )

    encoded = base64.b64encode(data).decode("ascii")

    chunks = [
        encoded[index:index + 1024]
        for index in range(0, len(encoded), 1024)
    ]

    lines = [
        "umask 077",
        f"test ! -e {destination}",
        f"base64 -d > {temporary} <<'FARADAY_SOURCE'",
        *chunks,
        "FARADAY_SOURCE",
        (
            f"printf '%s  %s\\n' "
            f"{expected_sha256} {temporary} "
            "| sha256sum -c -"
        ),
        f"chmod 0600 {temporary}",
        f"mv {temporary} {destination}",
    ]

    return "\n".join(lines)


def verify_sources_command(run_id, sources):
    directory = shlex.quote(
        remote_directory(run_id)
    )

    lines = [
        f"cd {directory}/scripts",
    ]

    for name in RECOVERY_FILES:
        digest = sources[name]["sha256"]

        lines.append(
            f"printf '%s  %s\\n' "
            f"{digest} {shlex.quote(name)} "
            "| sha256sum -c -"
        )

    lines.append(
        "python3 -m py_compile "
        + shlex.join(RECOVERY_FILES)
    )

    for name in (
        "recovery-gate.py",
        "recovery-controller.py",
        "verify-recovery-gate.py",
        "aws-recovery-client.py",
        "book-workload.py",
        "aws-recovery-artifacts.py",
    ):
        lines.append(
            f"python3 {name} --help >/dev/null"
        )

    lines.append(
        "printf '%s\\n' RECOVERY_SOURCES_VERIFIED"
    )

    return "\n".join(lines)


def cleanup_command(run_id):
    directory = shlex.quote(
        remote_directory(run_id)
    )

    return "\n".join([
        f"if test -d {directory}; then",
        f"    test -f {directory}/run-id",
        (
            f'    test "$(cat {directory}/run-id)" '
            f"= {run_id}"
        ),
        f"    rm -rf -- {directory}",
        "fi",
    ])



def service_names(run_id):
    validate_run_id(run_id)

    return {
        role: f"faraday-recovery-{role}-{run_id}"
        for role in ("planck", "maxwell")
    }


def planck_arguments(topology):
    endpoints = topology["endpoints"]

    return [
        "--listen", "0.0.0.0:9000",
        "--feed", endpoints["planck_feed"],
        "--retransmit", "127.0.0.1:30000",
        "--recovery", "0.0.0.0:30002",
        "--shards", "1",
        "--symbols", "8",
        "--band-low", "0",
        "--band-ticks", "65536",
        "--orders", "1048576",
        "--stats", "1",
        "--huge", "off",
        "--idle", "sleep",
        "--book-export", "/var/lib/planck/book.csv",
    ]


def maxwell_arguments(topology):
    endpoints = topology["endpoints"]

    return [
        "run",
        "--feed", "planck",
        "--listen", "0.0.0.0:9100",
        "--retransmit", "127.0.0.1:30000",
        "--tcp-recovery",
        endpoints["maxwell_recovery"],
        "--stream-id", "0",
        "--symbols", "8",
        "--band-low", "0",
        "--band-ticks", "65536",
        "--max-orders", "65536",
        "--request-batch", "128",
        "--status-interval-ms", "1000",
        "--book-export", "/var/lib/maxwell/book.csv",
    ]


def service_commands(run_id, images, topology):
    names = service_names(run_id)

    return {
        "planck": execution.docker_run(
            names["planck"],
            images["planck"],
            planck_arguments(topology),
            label=run_id,
        ),
        "maxwell": execution.docker_run(
            names["maxwell"],
            images["maxwell"],
            maxwell_arguments(topology),
            label=run_id,
        ),
    }


def client_directory(run_id):
    return (
        remote_directory(run_id)
        + "/artifacts/client"
    )


def client_arguments(run_id, images, topology):
    directory = remote_directory(run_id)
    endpoints = topology["endpoints"]

    return [
        "python3",
        directory + "/scripts/aws-recovery-client.py",
        "--run-id", run_id,
        "--image", images[CLIENT_ROLE],
        "--artifacts", client_directory(run_id),
        "--planck-order", endpoints["planck_order"],
        "--planck-recovery",
        endpoints["planck_recovery"],
        "--maxwell-feed", endpoints["maxwell_feed"],
        "--gate-udp", endpoints["gate_udp"],
        "--gate-tcp", endpoints["gate_tcp"],
        "--startup-timeout", "180",
        "--shutdown-timeout", "180",
    ]


def pull_image_command(image):
    return "\n".join([
        "timeout 90s cloud-init status --wait",
        "systemctl is-active --quiet docker",
        'export DOCKER_CONFIG="$(mktemp -d)"',
        """trap 'rm -rf -- "$DOCKER_CONFIG"' EXIT""",
        (
            f"aws ecr get-login-password "
            f"--region {execution.REGION} | "
            "docker login --username AWS "
            f"--password-stdin {execution.REGISTRY}"
        ),
        f"docker pull {shlex.quote(image)}",
    ])


def supervisor_unit(run_id):
    return (
        "faraday-recovery-"
        + validate_run_id(run_id)
    )


def supervisor_start_command(
    run_id, images, topology
):
    directory = remote_directory(run_id)

    unit = supervisor_unit(run_id)

    arguments = client_arguments(
        run_id, images, topology
    )

    log_path = shlex.quote(
        directory + "/supervisor.log"
    )

    command = shlex.join(arguments)

    return "\n".join([
        "command -v systemd-run >/dev/null",
        (
            "systemd-run "
            f"--unit={unit} "
            "--property=Type=exec "
            "--property=RuntimeMaxSec=900 "
            "--property=TimeoutStopSec=30 "
            "--property=KillMode=control-group "
            "--property=UMask=0022 "
            "/bin/bash -c "
            + shlex.quote(
                f"exec {command} "
                f"> {log_path} 2>&1"
            )
        ),
    ])


def wait_client_marker_command(
    run_id, marker, timeout=90
):
    allowed = {
        "gate-ready",
        "ready",
        "recovery-complete",
        "passed",
    }

    if marker not in allowed:
        raise RecoveryError(
            f"Invalid client marker: {marker}"
        )

    if type(timeout) is not int or not (
        1 <= timeout <= 600
    ):
        raise RecoveryError(
            "Invalid marker timeout"
        )

    path = shlex.quote(
        client_directory(run_id)
        + "/" + marker
    )

    unit = supervisor_unit(run_id)

    return "\n".join([
        f"deadline=$((SECONDS + {timeout}))",
        f"until test -f {path}; do",
        (
            f"    systemctl is-active "
            f"--quiet {unit} || exit 1"
        ),
        "    test \"$SECONDS\" -lt \"$deadline\"",
        "    sleep 1",
        "done",
        f"printf '%s\\n' {shlex.quote(marker)}",
    ])


def authorize_client_command(run_id):
    directory = shlex.quote(
        client_directory(run_id)
    )

    return "\n".join([
        f"test -f {directory}/gate-ready",
        f"test ! -e {directory}/start-client",
        "set -C",
        f": > {directory}/start-client",
    ])


def stop_service_command(run_id, role):
    name = service_names(run_id)[role]

    return "\n".join([
        (
            'owner="$(docker inspect -f '
            '\'{{index .Config.Labels '
            '"faraday.execution-run"}}\' '
            f'{name})"'
        ),
        f'test "$owner" = {run_id}',
        f"docker stop -t 15 {name} >/dev/null",
        (
            'test "$(docker inspect -f '
            "'{{.State.ExitCode}}' "
            f'{name})" = 0'
        ),
    ])


def remove_service_command(run_id, role):
    name = service_names(run_id)[role]

    return "\n".join([
        (
            'if owner="$(docker inspect -f '
            '\'{{index .Config.Labels '
            '"faraday.execution-run"}}\' '
            f'{name} 2>/dev/null)"; then'
        ),
        f'    test "$owner" = {run_id}',
        f"    docker rm -f {name} >/dev/null",
        "else",
        "    docker info >/dev/null",
        "fi",
    ])


def distributed_command_plan(
    run_id, images, topology
):
    return {
        "service_names": service_names(run_id),
        "service_commands": service_commands(
            run_id, images, topology
        ),
        "client_command": client_arguments(
            run_id, images, topology
        ),
        "supervisor_start": supervisor_start_command(
            run_id, images, topology
        ),
        "authorize_client": authorize_client_command(
            run_id
        ),
        "wait_commands": {
            marker: wait_client_marker_command(
                run_id, marker
            )
            for marker in (
                "gate-ready",
                "ready",
                "recovery-complete",
                "passed",
            )
        },
        "stop_commands": {
            role: stop_service_command(
                run_id, role
            )
            for role in ("planck", "maxwell")
        },
        "cleanup_commands": {
            role: remove_service_command(
                run_id, role
            )
            for role in ("planck", "maxwell")
        },
    }



HISTORICAL_ORDERS = 100000
HISTORY_CAPACITY = 65536


def load_module(filename, name):
    spec = importlib.util.spec_from_file_location(
        name, SCRIPT_DIR / filename
    )

    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)

    return module


def historical_command(run_id, images, topology):
    name = "faraday-history-" + validate_run_id(run_id)

    command = [
        "docker", "run",
        "--rm",
        "--pull=never",
        "--network", "host",
        "--cap-drop", "ALL",
        "--security-opt", "no-new-privileges:true",
        "--label", f"faraday.execution-run={run_id}",
        "--name", name,
        "--entrypoint", "/usr/local/bin/planck-loadgen",
        images["planck"],
        "--server", topology["endpoints"]["planck_order"],
        "--sessions", "1",
        "--orders", str(HISTORICAL_ORDERS),
        "--warmup", "0",
        "--cross", "20",
        "--depth", "1000",
        "--window", "32",
        "--symbols", "8",
        "--band-low", "0",
        "--band-ticks", "65536",
        "--client-id", "1999",
    ]

    directory = shlex.quote(remote_directory(run_id))

    return (
        "timeout --kill-after=10s 120s "
        + shlex.join(command)
        + f" > {directory}/historical.log 2>&1"
    )


def recent_logs_command(name):
    return (
        f"docker logs --tail 40 "
        f"{shlex.quote(name)} 2>&1"
    )


def verify_final_statistics(logs, checkpoint):
    final = checkpoint + 1

    planck = logs["planck"]
    maxwell = logs["maxwell"]

    groups = {
        "stats engine ": {
            "accepted": HISTORICAL_ORDERS + 3,
            "resting": 1,
            "disconnect_cancels": 0,
            "stalls": 0,
        },
        "stats gateway ": {
            "protocol_errors": 0,
            "unsent": 0,
        },
        "stats feed ": {
            "messages": final,
            "retransmit_requests": 0,
            "retransmitted": 0,
            "refused": 0,
        },
        "stats recovery ": {
            "messages": final,
            "made": 1,
            "replays": 1,
            "replayed": 1,
            "refused": 0,
            "rejected": 0,
            "protocol_errors": 0,
            "timeouts": 0,
            "overruns": 0,
            "streams_lost": 0,
            "tee_dropped": 0,
        },
    }

    for prefix, counters in groups.items():
        for key, expected in counters.items():
            execution.require_stat(
                planck, prefix, key, expected
            )

    summaries = {
        "Next upstream sequence": final + 1,
        "Synchronized": "true",
        "Books consistent": "true",
        "Resting orders": 1,
        "Resynchronizations": 1,
        "Publication watermark": 0,
        "Blocked events": 0,
        "Rejected datagrams": 0,
        "Foreign datagrams": 0,
        "Retransmission requests": 0,
    }

    for key, expected in summaries.items():
        execution.require_summary(
            maxwell, key, expected
        )

    return {
        "checkpoint": checkpoint,
        "final_events": final,
        "tcp_replays": 1,
        "tcp_replayed_events": 1,
        "resting_orders": 1,
    }


def verify_books(paths):
    import csv

    books = {}

    for role, path in paths.items():
        with Path(path).open(newline="") as stream:
            reader = csv.DictReader(stream)

            if reader.fieldnames != [
                "instrument_id",
                "order_id",
                "side",
                "price_ticks",
                "remaining_quantity",
            ]:
                raise RecoveryError(
                    f"Invalid book header: {role}"
                )

            books[role] = list(reader)

    expected = books["expected"]

    if len(expected) != 1:
        raise RecoveryError(
            "Expected exactly one resting order"
        )

    row = expected[0]

    required = {
        "instrument_id": "1",
        "side": "SELL",
        "price_ticks": "10004",
        "remaining_quantity": "4",
    }

    if any(
        row.get(key) != value
        for key, value in required.items()
    ):
        raise RecoveryError(
            f"Invalid expected book: {row}"
        )

    if not re.fullmatch(
        r"[1-9][0-9]*", row.get("order_id", "")
    ):
        raise RecoveryError("Invalid order ID")

    for role, rows in books.items():
        if rows != expected:
            raise RecoveryError(
                f"Book discrepancy: {role}"
            )

    return row


class DistributedRecovery:
    def __init__(self, preparation):
        self.preparation = preparation
        self.runner = preparation.runner
        self.artifacts = preparation.artifacts
        self.run_id = preparation.run_id
        self.images = preparation.images

        self.topology = None
        self.ids = {}
        self.names = service_names(self.run_id)
        self.started = set()
        self.supervisor_attempted = False
        self.prepared = False
        self.counter = 0

        self.transfer = load_module(
            "aws-recovery-artifacts.py",
            "aws_recovery_artifacts",
        )

    def remote(self, role, label, command, timeout=60):
        self.counter += 1

        return self.runner.remote(
            self.ids[role],
            f"{self.counter:04d}-{label}",
            command,
            timeout=timeout,
        )

    def wait_marker(self, marker, timeout=90):
        output = self.remote(
            CLIENT_ROLE,
            f"wait-{marker}",
            wait_client_marker_command(
                self.run_id, marker, timeout
            ),
            timeout=timeout + 10,
        )

        if marker not in output.splitlines():
            raise RecoveryError(
                f"Missing client marker: {marker}"
            )

    def wait_log(self, role, pattern, timeout=60):
        name = shlex.quote(self.names[role])
        pattern = shlex.quote(pattern)

        command = "\n".join([
            "set -o pipefail",
            f"deadline=$((SECONDS + {timeout}))",
            "while true; do",
            (
                '    test "$(docker inspect -f '
                "'{{.State.Running}}' "
                f'{name})" = true'
            ),
            (
                f"    if docker logs --tail 40 {name} "
                f"2>&1 | grep -E {pattern} >/dev/null; then"
            ),
            "        break",
            "    fi",
            '    test "$SECONDS" -lt "$deadline"',
            "    sleep 1",
            "done",
        ])

        self.remote(
            role,
            f"wait-log-{role}",
            command,
            timeout=timeout + 10,
        )

    def start(self, role):
        self.started.add(role)

        commands = service_commands(
            self.run_id,
            self.images,
            self.topology,
        )

        self.remote(
            role,
            f"start-{role}",
            commands[role],
        )

    def planck_state(self):
        log = self.remote(
            "planck",
            "planck-state",
            recent_logs_command(self.names["planck"]),
        )

        stat = execution.require_stat

        return {
            "accepted": stat(
                log, "stats engine ", "accepted"
            ),
            "resting": stat(
                log, "stats engine ", "resting"
            ),
            "sessions": stat(
                log, "stats gateway ", "sessions"
            ),
            "published": stat(
                log, "stats feed ", "messages"
            ),
            "mirrored": stat(
                log, "stats recovery ", "messages"
            ),
        }

    def wait_planck(
        self, accepted, resting,
        sessions=None, published=None,
        timeout=60,
    ):
        import time

        deadline = time.monotonic() + timeout
        previous = None
        stable = 0

        while time.monotonic() < deadline:
            state = self.planck_state()

            if state["accepted"] > accepted:
                raise RecoveryError(
                    "Planck accepted unexpected orders"
                )

            valid = (
                state["accepted"] == accepted
                and state["resting"] == resting
                and state["published"] == state["mirrored"]
                and (
                    sessions is None
                    or state["sessions"] == sessions
                )
                and (
                    published is None
                    or state["published"] == published
                )
            )

            if valid:
                stable = (
                    stable + 1
                    if state == previous else 1
                )

                previous = state

                if stable >= 3:
                    return state

            else:
                stable = 0
                previous = None

            time.sleep(1)

        raise TimeoutError(
            "Planck convergence deadline"
        )

    def client_json(self, relative, label):
        self.transfer.validate_relative_path(relative)

        remote = (
            client_directory(self.run_id)
            + "/" + relative
        )

        output = self.remote(
            CLIENT_ROLE,
            label,
            f"cat {shlex.quote(remote)}",
        )

        return json.loads(output)

    def stop_and_collect(self, role):
        self.remote(
            role,
            f"stop-{role}",
            stop_service_command(
                self.run_id, role
            ),
        )

        name = self.names[role]

        book = self.remote(
            role,
            f"book-{role}",
            (
                "set -o pipefail\n"
                f"docker cp {name}:/var/lib/{role}/book.csv - "
                "| tar -xO"
            ),
        )

        (self.artifacts / f"{role}.csv").write_text(book)

        log = self.remote(
            role,
            f"logs-{role}",
            f"docker logs --tail 60 {name} 2>&1",
        )

        (self.artifacts / f"{role}.log").write_text(log)

        return log

    def execute(self):
        prepared = self.preparation.prepare()
        self.prepared = True

        self.topology = prepared["topology"]

        self.ids = {
            role: host["instance_id"]
            for role, host in self.topology["hosts"].items()
        }

        for role, image in self.images.items():
            self.remote(
                role,
                f"pull-{role}",
                pull_image_command(image),
                timeout=180,
            )

        # The historical workload runs on the client
        # host using the existing Planck image.
        self.remote(
            CLIENT_ROLE,
            "pull-historical-image",
            pull_image_command(self.images["planck"]),
            timeout=180,
        )

        self.supervisor_attempted = True

        self.remote(
            CLIENT_ROLE,
            "start-supervisor",
            supervisor_start_command(
                self.run_id,
                self.images,
                self.topology,
            ),
        )

        self.wait_marker("gate-ready")

        self.start("planck")

        self.wait_log("planck", r"^ready$")

        self.remote(
            CLIENT_ROLE,
            "historical-workload",
            historical_command(
                self.run_id,
                self.images,
                self.topology,
            ),
            timeout=150,
        )

        historical = self.wait_planck(
            HISTORICAL_ORDERS,
            resting=0,
            sessions=0,
        )["published"]

        if historical < max(
            HISTORICAL_ORDERS + 1,
            HISTORY_CAPACITY + 1,
        ):
            raise RecoveryError(
                "Historical workload did not exceed UDP history"
            )

        self.remote(
            CLIENT_ROLE,
            "authorize-client",
            authorize_client_command(self.run_id),
        )

        self.wait_marker("ready")

        checkpoint = historical + 2

        self.wait_planck(
            HISTORICAL_ORDERS + 2,
            resting=1,
            published=checkpoint,
        )

        self.start("maxwell")

        self.wait_marker(
            "recovery-complete",
            timeout=90,
        )

        gate = self.client_json(
            "gate/gate.json",
            "gate-checkpoint",
        )

        if gate["checkpoint"] != checkpoint:
            raise RecoveryError(
                "Unexpected snapshot checkpoint"
            )

        final = checkpoint + 1

        self.wait_planck(
            HISTORICAL_ORDERS + 3,
            resting=1,
            published=final,
        )

        self.wait_log(
            "maxwell",
            (
                "synchronized=true "
                f"next_expected={final + 1}( |$)"
            ),
        )

        logs = {}

        # Maxwell must stop first. Planck shutdown
        # subsequently allows Ferrumdesk to finish.
        for role in ("maxwell", "planck"):
            logs[role] = self.stop_and_collect(role)

        self.wait_marker("passed")

        self.transfer.retrieve_client_artifacts(
            self.runner,
            self.ids[CLIENT_ROLE],
            client_directory(self.run_id),
            self.artifacts / "client",
        )

        client = self.artifacts / "client"

        result = json.loads(
            (client / "client-result.json").read_text()
        )

        if (
            result["result"] != "passed"
            or result["run_id"] != self.run_id
        ):
            raise RecoveryError(
                "Invalid supervisor result"
            )

        verifier = load_module(
            "verify-recovery-gate.py",
            "aws_gate_verifier",
        )

        verified = verifier.verify(
            json.loads(
                (
                    client / "gate/gate-final.json"
                ).read_text()
            ),
            "replay",
            1,
            1,
            checkpoint,
        )

        if verified["replay_requests"] != 1:
            raise RecoveryError(
                "Unexpected replay request count"
            )

        write_json(
            self.artifacts / "gate-verified.json",
            verified,
        )

        expected = client / "expected.csv"

        (self.artifacts / "expected.csv").write_bytes(
            expected.read_bytes()
        )

        verify_books({
            "expected": expected,
            "planck": self.artifacts / "planck.csv",
            "maxwell": self.artifacts / "maxwell.csv",
        })

        return verify_final_statistics(
            logs, checkpoint
        )

    def cleanup(self, successful):
        errors = []

        def attempt(role, label, command):
            try:
                self.remote(role, label, command)

            except Exception as error:
                errors.append(
                    f"{label}: {error}"
                )

        if self.supervisor_attempted:
            unit = supervisor_unit(self.run_id)

            attempt(
                CLIENT_ROLE,
                "stop-supervisor",
                (
                    f"if systemctl is-active --quiet {unit}; "
                    f"then systemctl stop {unit}; fi"
                ),
            )

            for name, label in (
                (
                    "faraday-recovery-client-" + self.run_id,
                    "faraday.run",
                ),
                (
                    "faraday-history-" + self.run_id,
                    "faraday.execution-run",
                ),
            ):
                command = (
                    "if owner=\"$(docker inspect -f "
                    "'{{index .Config.Labels "
                    f'"{label}"'
                    "}}' "
                    f"{name} 2>/dev/null)\"; then\n"
                    f'    test "$owner" = {self.run_id}\n'
                    f"    docker rm -f {name} >/dev/null\n"
                    "else\n"
                    "    docker info >/dev/null\n"
                    "fi"
                )

                attempt(
                    CLIENT_ROLE,
                    f"cleanup-{name}",
                    command,
                )

        for role in ("maxwell", "planck"):
            if role in self.started:
                attempt(
                    role,
                    f"cleanup-{role}",
                    remove_service_command(
                        self.run_id, role
                    ),
                )

        # Retain failed-run evidence on EC2.
        # Successful evidence has already been copied.
        if successful and self.prepared and not errors:
            attempt(
                CLIENT_ROLE,
                "cleanup-directory",
                cleanup_command(self.run_id),
            )

        return errors

    def run(self):
        result = {
            "run_id": self.run_id,
            "result": "failed",
        }

        successful = False

        try:
            result.update(self.execute())
            successful = True

        except BaseException as error:
            result["error"] = (
                f"{type(error).__name__}: {error}"
            )

            raise

        finally:
            errors = self.cleanup(successful)

            result["cleanup_errors"] = errors

            if successful and not errors:
                result["result"] = "passed"

            write_json(
                self.artifacts / "distributed-result.json",
                result,
            )

        if result["result"] != "passed":
            raise RecoveryError(
                "Distributed recovery cleanup failed"
            )

        evidence = {
            "mode": "replay",
            **result,
        }

        (self.artifacts / "results.env").write_text(
            "".join(
                f"{key}={value}\n"
                for key, value in evidence.items()
                if key != "cleanup_errors"
            )
        )

        return result


class RecoveryPreparation:
    def __init__(
        self,
        runner,
        manifest,
        run_id=None,
        script_dir=SCRIPT_DIR,
    ):
        self.runner = runner
        self.artifacts = runner.artifacts
        self.images = validate_manifest(manifest)

        self.run_id = validate_run_id(
            run_id or uuid.uuid4().hex
        )

        self.sources = collect_sources(script_dir)

    def local_plan(self):
        return {
            "run_id": self.run_id,
            "account": execution.ACCOUNT,
            "region": execution.REGION,
            "remote_directory": remote_directory(
                self.run_id
            ),
            "images": self.images,
            "sources": source_manifest(self.sources),
            "ports": PORTS,
            "result": "planned",
        }

    def plan(self):
        result = self.local_plan()

        write_json(
            self.artifacts / "recovery-plan.json",
            result,
        )

        return result

    def prepare(self):
        result = self.local_plan()
        result["result"] = "failed"

        client_id = None
        directory_attempted = False

        try:
            hosts = self.runner.discover()

            topology = build_topology(hosts)

            result["topology"] = topology

            write_json(
                self.artifacts / "distributed-commands.json",
                distributed_command_plan(
                    self.run_id,
                    self.images,
                    topology,
                ),
            )

            write_json(
                self.artifacts / "topology.json",
                topology,
            )

            client_id = topology[
                "hosts"
            ][CLIENT_ROLE]["instance_id"]

            directory_attempted = True

            self.runner.remote(
                client_id,
                "recovery-stage-directory",
                stage_directory_command(
                    self.run_id
                ),
            )

            for name, item in self.sources.items():
                command = upload_command(
                    self.run_id,
                    name,
                    item["data"],
                    item["sha256"],
                )

                self.runner.remote(
                    client_id,
                    f"recovery-upload-{name}",
                    command,
                )

            output = self.runner.remote(
                client_id,
                "recovery-verify-sources",
                verify_sources_command(
                    self.run_id,
                    self.sources,
                ),
            )

            if (
                "RECOVERY_SOURCES_VERIFIED"
                not in output.splitlines()
            ):
                raise RecoveryError(
                    "Missing remote verification marker"
                )

            result["result"] = "prepared"

            return result

        except BaseException as error:
            result["error"] = (
                f"{type(error).__name__}: {error}"
            )

            if directory_attempted and client_id:
                try:
                    self.runner.remote(
                        client_id,
                        "recovery-prepare-cleanup",
                        cleanup_command(
                            self.run_id
                        ),
                    )

                except Exception as cleanup_error:
                    result["cleanup_error"] = (
                        str(cleanup_error)
                    )

            raise

        finally:
            write_json(
                self.artifacts
                / "recovery-preparation.json",
                result,
            )

    def cleanup(self):
        hosts = self.runner.discover()
        topology = build_topology(hosts)

        client_id = topology[
            "hosts"
        ][CLIENT_ROLE]["instance_id"]

        self.runner.remote(
            client_id,
            "recovery-cleanup",
            cleanup_command(self.run_id),
        )

        result = {
            "run_id": self.run_id,
            "result": "cleaned",
        }

        write_json(
            self.artifacts / "recovery-cleanup.json",
            result,
        )

        return result


def main():
    parser = argparse.ArgumentParser(
        description=__doc__
    )

    parser.add_argument(
        "manifest",
        type=Path,
        help="Digest-pinned execution image manifest",
    )

    parser.add_argument(
        "artifacts",
        type=Path,
        help="New local evidence directory",
    )

    parser.add_argument(
        "--profile",
        default="faraday-deploy",
    )

    parser.add_argument(
        "--action",
        choices=("plan", "prepare", "run", "cleanup"),
        default="plan",
        help="Defaults to offline planning",
    )

    parser.add_argument(
        "--run-id",
        help="Existing or explicitly assigned run ID",
    )

    parser.add_argument(
        "--allow-aws",
        action="store_true",
        help="Explicitly permit AWS API operations",
    )

    args = parser.parse_args()

    if (
        args.action != "plan"
        and not args.allow_aws
    ):
        parser.error(
            "Remote actions require --allow-aws"
        )

    if (
        args.action == "cleanup"
        and not args.run_id
    ):
        parser.error(
            "Cleanup requires --run-id"
        )

    try:
        manifest = json.loads(
            args.manifest.read_text()
        )

        args.artifacts.mkdir(
            parents=True,
            exist_ok=False,
        )

        runner = Runner(
            args.profile,
            args.artifacts,
        )

        preparation = RecoveryPreparation(
            runner,
            manifest,
            run_id=args.run_id,
        )

        if args.action == "plan":
            result = preparation.plan()

        elif args.action == "prepare":
            result = preparation.prepare()

        elif args.action == "run":
            result = DistributedRecovery(
                preparation
            ).run()

        else:
            result = preparation.cleanup()

    except (
        RecoveryError,
        RuntimeError,
        OSError,
        ValueError,
        KeyError,
    ) as error:

        print(
            f"FAIL: {error}",
            file=sys.stderr,
        )

        return 1

    print(json.dumps(result, indent=2))

    return 0


if __name__ == "__main__":
    sys.exit(main())
