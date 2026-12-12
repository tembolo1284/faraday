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
        choices=("plan", "prepare", "cleanup"),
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
