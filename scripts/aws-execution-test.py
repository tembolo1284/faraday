#!/usr/bin/env python3
"""Run live execution and recovery tests on existing Faraday EC2 hosts."""

import argparse
import csv
import io
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import time
import uuid

ACCOUNT = "602530655537"
REGION = "us-east-1"
REGISTRY = f"{ACCOUNT}.dkr.ecr.{REGION}.amazonaws.com"
CONTAINERS = {
    "planck": "faraday-planck",
    "maxwell": "faraday-maxwell",
    "execution-test-client": "faraday-execution-test-client",
}
MANIFEST_KEYS = {
    "planck": "planck",
    "maxwell": "maxwell",
    "execution-test-client": "execution_test_client",
}


class AwsError(RuntimeError):
    pass


class Runner:
    def __init__(self, profile, artifacts):
        self.profile = profile
        self.artifacts = artifacts

    def aws(self, *args):
        result = subprocess.run(
            ["aws", *args, "--profile", self.profile, "--region", REGION,
             "--output", "json", "--no-cli-pager"],
            text=True, capture_output=True, timeout=30,
        )
        if result.returncode:
            raise AwsError(result.stderr.strip())
        return json.loads(result.stdout)

    def remote(self, instance, label, script, timeout=60):
        command_id = self.aws(
            "ssm", "send-command",
            "--instance-ids", instance,
            "--document-name", "AWS-RunShellScript",
            "--comment", f"Faraday: {label}",
            "--parameters", json.dumps({
                "commands": ["set -eu\n" + script],
                "executionTimeout": [str(timeout)],
            }),
        )["Command"]["CommandId"]

        deadline = time.monotonic() + timeout + 30
        while time.monotonic() < deadline:
            try:
                result = self.aws(
                    "ssm", "get-command-invocation",
                    "--command-id", command_id,
                    "--instance-id", instance,
                )
            except AwsError as error:
                if "InvocationDoesNotExist" not in str(error):
                    raise
            else:
                status = result["Status"]
                if status not in {"Pending", "InProgress", "Delayed", "Cancelling"}:
                    (self.artifacts / f"{label}.json").write_text(
                        json.dumps(result, indent=2) + "\n"
                    )
                    if status != "Success":
                        raise RuntimeError(
                            f"{label}: {status} (SSM command {command_id}). "
                            f"See {self.artifacts / (label + '.json')}"
                        )
                    return result["StandardOutputContent"]
            time.sleep(2)

        raise TimeoutError(f"{label}: timed out waiting for SSM command {command_id}")

    def discover(self):
        if self.aws("sts", "get-caller-identity")["Account"] != ACCOUNT:
            raise RuntimeError("Unexpected AWS account")

        result = self.aws(
            "ec2", "describe-instances", "--filters",
            "Name=tag:Project,Values=Faraday",
            "Name=tag:Environment,Values=dev",
            "Name=instance-state-name,Values=running",
            "Name=tag:Name,Values=" + ",".join(f"faraday-dev-{app}" for app in CONTAINERS),
        )
        instances = [
            instance for reservation in result["Reservations"]
            for instance in reservation["Instances"]
        ]
        hosts = {}
        for app in CONTAINERS:
            matches = [
                instance for instance in instances
                if {"Key": "Name", "Value": f"faraday-dev-{app}"} in instance["Tags"]
            ]
            if len(matches) != 1:
                raise RuntimeError(f"Expected one running {app} host, found {len(matches)}")
            hosts[app] = matches[0]

        if len({host["SubnetId"] for host in hosts.values()}) != 1:
            raise RuntimeError("Expected the three hosts in one Faraday subnet")

        ids = [host["InstanceId"] for host in hosts.values()]
        managed = self.aws(
            "ssm", "describe-instance-information",
            "--filters", "Key=InstanceIds,Values=" + ",".join(ids),
        )
        online = {
            host["InstanceId"] for host in managed["InstanceInformationList"]
            if host["PingStatus"] == "Online"
        }
        if not set(ids) <= online:
            raise RuntimeError(f"SSM is not online on: {', '.join(sorted(set(ids) - online))}")
        return hosts


def docker_run(name, image, args=(), options=(), label=""):
    return shlex.join([
        "docker", "run", "--detach", "--pull=never", "--network", "host",
        "--cap-drop", "ALL", "--security-opt", "no-new-privileges:true",
        "--log-opt", "max-size=10m", "--log-opt", "max-file=3",
        "--label", f"faraday.execution-run={label}",
        "--name", name, *options, image, *args,
    ])


def require_stat(log, prefix, key, expected=None, positive=False):
    lines = [line for line in log.splitlines() if line.startswith(prefix)]
    if not lines:
        raise RuntimeError(f"Missing statistics prefix: {prefix!r}")

    match = re.search(
        rf"(?:^|\s){re.escape(key)}=([0-9]+)(?:\s|$)",
        lines[-1],
    )
    if match is None:
        raise RuntimeError(f"Missing statistic: {prefix}{key}")

    value = int(match.group(1))
    if expected is not None and value != expected:
        raise RuntimeError(f"{key}: expected {expected}, got {value}")
    if positive and value <= 0:
        raise RuntimeError(f"{key}: expected positive value, got {value}")
    return value


def require_summary(log, key, expected=None, positive=False):
    prefix = f"{key}: "
    values = [
        line[len(prefix):].strip()
        for line in log.splitlines()
        if line.startswith(prefix)
    ]
    if not values:
        raise RuntimeError(f"Missing Maxwell summary: {key}")

    value = values[-1]
    if expected is not None and value != str(expected):
        raise RuntimeError(f"{key}: expected {expected}, got {value}")
    if positive and (not value.isdecimal() or int(value) <= 0):
        raise RuntimeError(f"{key}: expected positive value, got {value}")
    return value


def verify_live_execution(logs):
    planck = logs["planck"]
    maxwell = logs["maxwell"]

    for key, expected in {
        "accepted": 2,
        "trades": 1,
        "resting": 1,
        "disconnect_cancels": 0,
    }.items():
        require_stat(planck, "stats engine ", key, expected)

    for key, expected in {
        "messages": 2,
        "retransmit_requests": 0,
        "retransmitted": 0,
    }.items():
        require_stat(planck, "stats feed ", key, expected)

    for key, expected in {
        "Events consumed": 2,
        "Next upstream sequence": 3,
        "Resting orders": 1,
        "Synchronized": "true",
        "Books consistent": "true",
        "Publication watermark": 2,
        "Duplicate events": 0,
        "Blocked events": 0,
        "Rejected datagrams": 0,
        "Foreign datagrams": 0,
        "Retransmission requests": 0,
    }.items():
        require_summary(maxwell, key, expected)


def verify_recovery(runner, logs, mode):
    if mode not in ("late-start-udp", "late-start-tcp"):
        raise ValueError(f"Unsupported recovery mode: {mode}")

    tcp = mode == "late-start-tcp"
    planck = logs["planck"]
    maxwell = logs["maxwell"]

    for key, expected in {
        "accepted": 2,
        "trades": 1,
        "resting": 1,
        "disconnect_cancels": 0,
    }.items():
        require_stat(planck, "stats engine ", key, expected)

    require_stat(planck, "stats feed ", "messages", 2)

    planck_requests = require_stat(
        planck, "stats feed ", "retransmit_requests",
        expected=0 if tcp else None,
        positive=not tcp,
    )
    retransmitted = require_stat(
        planck, "stats feed ", "retransmitted",
        expected=0 if tcp else None,
        positive=not tcp,
    )

    for key, expected in {
        "Events consumed": 0 if tcp else 2,
        "Next upstream sequence": 3,
        "Resting orders": 1,
        "Synchronized": "true",
        "Books consistent": "true",
        "Publication watermark": 0,
        "Duplicate events": 0,
        "Blocked events": 0,
        "Rejected datagrams": 0,
        "Foreign datagrams": 0,
    }.items():
        require_summary(maxwell, key, expected)

    maxwell_requests = require_summary(
        maxwell, "Retransmission requests", positive=True
    )

    evidence = {
        "mode": mode,
        "accepted_orders": 2,
        "executed_trades": 1,
        "resting_orders": 1,
        "published_events": 2,
        "next_upstream_sequence": 3,
        "publication_watermark": 0,
        "planck_retransmission_requests": planck_requests,
        "planck_retransmitted_events": retransmitted,
        "maxwell_retransmission_requests": int(maxwell_requests),
        "recovery_verified": True,
    }

    if tcp:
        snapshots = require_stat(
            planck, "stats recovery ", "made", expected=1
        )
        replays = require_stat(
            planck, "stats recovery ", "replays", expected=0
        )
        resynchronizations = require_summary(
            maxwell, "Resynchronizations", expected=1
        )

        evidence.update({
            "planck_tcp_snapshots": snapshots,
            "planck_tcp_replays": replays,
            "maxwell_resynchronizations": int(resynchronizations),
        })

    (runner.artifacts / "recovery.json").write_text(
        json.dumps(evidence, indent=2) + "\n"
    )


def run_test(runner, manifest, mode="live"):
    if mode not in ("live", "late-start-udp", "late-start-tcp"):
        raise ValueError(f"Unsupported execution mode: {mode}")

    tcp = mode == "late-start-tcp"
    recovery = mode != "live"

    images = {}
    for app, key in MANIFEST_KEYS.items():
        image = manifest[key]
        pattern = re.escape(f"{REGISTRY}/faraday/{app}@sha256:") + r"[0-9a-f]{64}"
        if not re.fullmatch(pattern, image):
            raise ValueError(f"Expected a Faraday ECR digest reference for {key}")
        images[app] = image

    hosts = runner.discover()
    ids = {app: host["InstanceId"] for app, host in hosts.items()}
    planck_ip = hosts["planck"]["PrivateIpAddress"]
    maxwell_ip = hosts["maxwell"]["PrivateIpAddress"]
    run_id = uuid.uuid4().hex
    ready_dir = f"/var/tmp/faraday-execution-{run_id}"
    started = []
    cleanup_errors = []

    for app, instance in ids.items():
        runner.remote(instance, f"pull-{app}", f"""
timeout 90s cloud-init status --wait
if ! timeout 30s sh -c 'until systemctl is-active --quiet docker; do sleep 2; done'; then
    systemctl status docker --no-pager || true
    journalctl -u docker -b -n 30 --no-pager || true
    exit 1
fi
export DOCKER_CONFIG="$(mktemp -d)"
trap 'rm -rf -- "$DOCKER_CONFIG"' EXIT
aws ecr get-login-password --region {REGION} |
    docker login --username AWS --password-stdin {REGISTRY}
docker pull {images[app]}
""", timeout=240)

    def start(app, args=(), options=(), before=""):
        name = CONTAINERS[app]
        started.append(app)
        runner.remote(ids[app], f"start-{app}", before + docker_run(
            name, images[app], args, options, run_id
        ))

    def wait_for_log(app, pattern, label):
        runner.remote(ids[app], label, f"""
timeout 30s sh -c 'until docker logs --tail 30 "$1" 2>&1 | grep -Eq "$2"; do
    test "$(docker inspect -f "{{{{.State.Running}}}}" "$1")" = true || exit 1
    sleep 1
done' sh {shlex.quote(CONTAINERS[app])} {shlex.quote(pattern)}
""")

    def start_maxwell():
        recovery_args = (
            ["--tcp-recovery", f"{planck_ip}:30002"]
            if tcp else []
        )

        start("maxwell", [
            "run", "--feed", "planck", "--listen", "0.0.0.0:9100",
            "--retransmit", f"{planck_ip}:30000", "--stream-id", "0",
            "--symbols", "8", "--band-low", "0", "--band-ticks", "65536",
            "--max-orders", "65536", "--request-batch", "128",
            "--status-interval-ms", "1000",
            "--book-export", "/var/lib/maxwell/book.csv",
        ] + recovery_args)
        wait_for_log("maxwell", r"Maxwell server listening", "maxwell-ready")

    try:
        if mode == "live":
            start_maxwell()

        retransmit_address = (
            "127.0.0.1:30000" if tcp else "0.0.0.0:30000"
        )
        recovery_args = (
            ["--recovery", "0.0.0.0:30002"]
            if tcp else []
        )

        start("planck", [
            "--listen", "0.0.0.0:9000", "--feed", f"{maxwell_ip}:9100",
            "--retransmit", retransmit_address, "--shards", "1",
            "--symbols", "8", "--band-low", "0", "--band-ticks", "65536",
            "--orders", "1048576", "--stats", "1", "--huge", "off",
            "--idle", "sleep", "--book-export", "/var/lib/planck/book.csv",
        ] + recovery_args)
        wait_for_log("planck", r"^ready$", "planck-ready")

        client = "execution-test-client"
        start(client, options=[
            "--env", f"PLANCK_TEST_ADDR={planck_ip}:9000",
            "--env", "PLANCK_TEST_READY_FILE=/exchange/expected.csv",
            "--mount", f"type=bind,src={ready_dir},dst=/exchange",
        ], before=f"install -d -m 0700 -o 65532 -g 65532 {ready_dir}\n")

        expected = runner.remote(ids[client], "expected-book", f"""
timeout 30s sh -c 'until test -s "$1"; do
    test "$(docker inspect -f "{{{{.State.Running}}}}" "$2")" = true || exit 1
    sleep 1
done' sh {ready_dir}/expected.csv {CONTAINERS[client]}
cat {ready_dir}/expected.csv
""")
        rows = list(csv.DictReader(io.StringIO(expected)))
        if len(rows) != 1 or any(rows[0].get(key) != value for key, value in {
            "instrument_id": "1", "side": "SELL",
            "price_ticks": "10004", "remaining_quantity": "6",
        }.items()) or not re.fullmatch(r"[1-9][0-9]*", rows[0].get("order_id", "")):
            raise RuntimeError(f"Unexpected Ferrumdesk book: {expected!r}")
        (runner.artifacts / "expected.csv").write_text(expected)

        if recovery:
            # Confirm that the historical workload was published before
            # Maxwell starts. No additional orders are required.
            wait_for_log(
                "planck",
                r"^stats feed .*messages=2( |$)",
                "planck-historical-published",
            )
            start_maxwell()
            requests_pattern = r"[1-9][0-9]*"
        else:
            requests_pattern = "0"

        expected_consumed = 0 if tcp else 2

        wait_for_log(
            "maxwell",
            r"synchronized=true next_expected=3 "
            + rf".*events={expected_consumed} "
            + r"duplicates=0 rejected=0 retransmit_requests="
            + requests_pattern + "$",
            "maxwell-converged",
        )

        logs = {}
        for app in ("maxwell", "planck"):
            name = CONTAINERS[app]
            runner.remote(ids[app], f"stop-{app}", f"""
docker stop -t 15 {name} >/dev/null
test "$(docker inspect -f '{{{{.State.ExitCode}}}}' {name})" = 0
""")
            book = runner.remote(ids[app], f"export-{app}", f"""
set -o pipefail
docker cp {name}:/var/lib/{app}/book.csv - | tar -xO
""")
            (runner.artifacts / f"{app}.csv").write_text(book)
            if list(csv.DictReader(io.StringIO(book))) != rows:
                raise RuntimeError(f"{app} book differs from expected.csv")

            logs[app] = runner.remote(
                ids[app], f"logs-{app}",
                f"docker logs --tail 60 {name} 2>&1",
            )
            (runner.artifacts / f"{app}.log").write_text(logs[app])

        if recovery:
            verify_recovery(runner, logs, mode)
        else:
            verify_live_execution(logs)

        runner.remote(ids[client], "client-result", f"""
exit_code="$(timeout 20s docker wait {CONTAINERS[client]})"
docker logs {CONTAINERS[client]}
test "$exit_code" = 0
""")
    finally:
        for app in ("maxwell", "planck", "execution-test-client"):
            if app not in started:
                continue
            name = CONTAINERS[app]
            try:
                runner.remote(ids[app], f"cleanup-{app}", f"""
if test "$(docker inspect -f '{{{{index .Config.Labels "faraday.execution-run"}}}}' \
    {name} 2>/dev/null || true)" = {run_id}; then
    docker rm -f {name} >/dev/null
fi
""" + (f"rm -f -- {ready_dir}/expected.csv {ready_dir}/expected.csv.pending\n"
       f"if test -d {ready_dir}; then rmdir -- {ready_dir}; fi\n"
       if app == "execution-test-client" else ""))
            except Exception as error:
                message = f"Cleanup failed for {app}: {error}"
                cleanup_errors.append(message)
                print(message, file=os.sys.stderr)

        if cleanup_errors:
            (runner.artifacts / "cleanup-errors.json").write_text(
                json.dumps(cleanup_errors, indent=2) + "\n"
            )

    if cleanup_errors:
        raise RuntimeError(
            "Execution completed but container cleanup failed"
        )

    (runner.artifacts / "results.env").write_text(
        f"mode={mode}\n"
        "accepted_orders=2\n"
        "executed_trades=1\n"
        "resting_orders=1\n"
        "published_events=2\n"
        "result=passed\n"
    )
    print(f"PASS [{mode}]: Ferrumdesk, Planck, and Maxwell agree on 6 units at 10004")
    print(f"Artifacts: {runner.artifacts}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("artifacts", type=Path, help="New directory for test evidence")
    parser.add_argument("--profile", default="faraday-deploy")
    parser.add_argument(
        "--mode",
        choices=("live", "late-start-udp", "late-start-tcp"),
        default="live",
        help="Execution test mode (default: live)",
    )
    args = parser.parse_args()
    manifest = json.loads(args.manifest.read_text())
    args.artifacts.mkdir(parents=True, exist_ok=False)
    run_test(Runner(args.profile, args.artifacts), manifest, args.mode)


if __name__ == "__main__":
    main()
