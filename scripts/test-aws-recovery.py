#!/usr/bin/env python3
"""Offline regression tests for distributed recovery preparation."""

import contextlib
import copy
import io
import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch


SCRIPT_DIR = Path(__file__).resolve().parent

MODULE = runpy.run_path(
    str(SCRIPT_DIR / "aws-recovery-test.py")
)

execution = MODULE["execution"]
RecoveryError = MODULE["RecoveryError"]
Preparation = MODULE["RecoveryPreparation"]

RUN_ID = "a" * 32

MANIFEST = {
    key: (
        f"{execution.REGISTRY}/faraday/"
        f"{role}@sha256:" + "b" * 64
    )
    for role, key in execution.MANIFEST_KEYS.items()
}

HOSTS = {
    role: {
        "InstanceId": f"i-{index:017x}",
        "PrivateIpAddress": f"10.42.1.{index + 10}",
        "SubnetId": "subnet-test",
        "VpcId": "vpc-test",
    }
    for index, role in enumerate(
        execution.CONTAINERS,
        start=1,
    )
}


class FakeRunner:
    def __init__(self, artifacts):
        self.artifacts = artifacts
        self.hosts = copy.deepcopy(HOSTS)
        self.calls = []
        self.failures = set()
        self.responses = {}
        self.discover_calls = 0
        self.fail_discovery = False

    def discover(self):
        self.discover_calls += 1

        if self.fail_discovery:
            raise RuntimeError(
                "Injected discovery failure"
            )

        return self.hosts

    def remote(
        self,
        instance,
        label,
        script,
        timeout=60,
    ):
        self.calls.append({
            "instance": instance,
            "label": label,
            "script": script,
            "timeout": timeout,
        })

        if label in self.failures:
            raise RuntimeError(
                f"Injected failure: {label}"
            )

        if label in self.responses:
            return self.responses[label]

        if label == "recovery-verify-sources":
            return "RECOVERY_SOURCES_VERIFIED\n"

        return ""

    def labels(self):
        return [
            call["label"]
            for call in self.calls
        ]


class RecoveryPreparationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)

        self.root = Path(self.temp.name)

        self.artifacts = self.root / "artifacts"
        self.artifacts.mkdir()

        self.runner = FakeRunner(self.artifacts)

        self.preparation = Preparation(
            self.runner,
            copy.deepcopy(MANIFEST),
            run_id=RUN_ID,
        )

        external = patch(
            "subprocess.run",
            side_effect=AssertionError(
                "Unexpected external command"
            ),
        )

        external.start()
        self.addCleanup(external.stop)

    def read_json(self, name):
        return json.loads(
            (self.artifacts / name).read_text()
        )

    def test_offline_plan(self):
        result = self.preparation.plan()

        self.assertEqual(
            result["result"], "planned"
        )

        self.assertEqual(
            result["run_id"], RUN_ID
        )

        self.assertEqual(
            len(result["sources"]), len(MODULE["RECOVERY_FILES"])
        )

        self.assertEqual(
            self.runner.discover_calls, 0
        )

        self.assertEqual(
            self.runner.calls, []
        )

        self.assertEqual(
            self.read_json("recovery-plan.json"),
            result,
        )

    def test_prepare_success(self):
        result = self.preparation.prepare()

        self.assertEqual(
            result["result"], "prepared"
        )

        self.assertEqual(
            self.runner.discover_calls, 1
        )

        self.assertEqual(
            self.runner.labels(),
            [
                "recovery-stage-directory",
                *[
                    f"recovery-upload-{name}"
                    for name in MODULE["RECOVERY_FILES"]
                ],
                "recovery-verify-sources",
            ],
        )

        self.assertEqual(
            self.read_json(
                "recovery-preparation.json"
            ),
            result,
        )

    def test_all_sources_sent_to_client(self):
        self.preparation.prepare()

        client_id = HOSTS[
            "execution-test-client"
        ]["InstanceId"]

        for call in self.runner.calls:
            self.assertEqual(
                call["instance"], client_id
            )

    def test_topology_endpoints(self):
        topology = MODULE["build_topology"](
            HOSTS
        )

        client = HOSTS[
            "execution-test-client"
        ]["PrivateIpAddress"]

        planck = HOSTS[
            "planck"
        ]["PrivateIpAddress"]

        maxwell = HOSTS[
            "maxwell"
        ]["PrivateIpAddress"]

        endpoints = topology["endpoints"]

        self.assertEqual(
            endpoints["planck_order"],
            f"{planck}:9000",
        )

        self.assertEqual(
            endpoints["planck_feed"],
            f"{client}:39100",
        )

        self.assertEqual(
            endpoints["planck_recovery"],
            f"{planck}:30002",
        )

        self.assertEqual(
            endpoints["maxwell_feed"],
            f"{maxwell}:9100",
        )

        self.assertEqual(
            endpoints["maxwell_recovery"],
            f"{client}:39102",
        )

        self.assertEqual(
            len(topology["flows"]), 5
        )

    def test_topology_evidence(self):
        self.preparation.prepare()

        topology = self.read_json(
            "topology.json"
        )

        self.assertEqual(
            len(topology["hosts"]), 3
        )

        self.assertEqual(
            len(topology["flows"]), 5
        )

    def test_invalid_manifest(self):
        manifest = copy.deepcopy(MANIFEST)
        manifest["planck"] = "planck:latest"

        with self.assertRaises(RecoveryError):
            Preparation(
                self.runner,
                manifest,
            )

        self.assertEqual(
            self.runner.discover_calls, 0
        )

    def test_missing_manifest_entry(self):
        manifest = copy.deepcopy(MANIFEST)
        del manifest["maxwell"]

        with self.assertRaises(RecoveryError):
            Preparation(
                self.runner,
                manifest,
            )

    def test_wrong_repository(self):
        manifest = copy.deepcopy(MANIFEST)

        manifest["planck"] = (
            manifest["planck"].replace(
                "/faraday/planck",
                "/other/planck",
            )
        )

        with self.assertRaises(RecoveryError):
            Preparation(
                self.runner,
                manifest,
            )

    def test_invalid_run_ids(self):
        for value in (
            "",
            "../other",
            "a" * 31,
            "a" * 33,
            "G" * 32,
            "a;rm -rf /",
        ):
            with self.subTest(value=value):
                with self.assertRaises(
                    RecoveryError
                ):
                    MODULE["validate_run_id"](
                        value
                    )

    def test_duplicate_ip(self):
        hosts = copy.deepcopy(HOSTS)

        hosts["maxwell"]["PrivateIpAddress"] = (
            hosts["planck"]["PrivateIpAddress"]
        )

        with self.assertRaises(RecoveryError):
            MODULE["validate_hosts"](hosts)

    def test_duplicate_instance(self):
        hosts = copy.deepcopy(HOSTS)

        hosts["maxwell"]["InstanceId"] = (
            hosts["planck"]["InstanceId"]
        )

        with self.assertRaises(RecoveryError):
            MODULE["validate_hosts"](hosts)

    def test_public_address(self):
        hosts = copy.deepcopy(HOSTS)

        hosts["planck"]["PublicIpAddress"] = (
            "8.8.8.8"
        )

        with self.assertRaises(RecoveryError):
            MODULE["validate_hosts"](hosts)

    def test_public_private_address(self):
        hosts = copy.deepcopy(HOSTS)

        hosts["planck"]["PrivateIpAddress"] = (
            "8.8.8.8"
        )

        with self.assertRaises(RecoveryError):
            MODULE["validate_hosts"](hosts)

    def test_different_subnet(self):
        hosts = copy.deepcopy(HOSTS)

        hosts["planck"]["SubnetId"] = (
            "subnet-other"
        )

        with self.assertRaises(RecoveryError):
            MODULE["validate_hosts"](hosts)

    def test_different_vpc(self):
        hosts = copy.deepcopy(HOSTS)

        hosts["planck"]["VpcId"] = "vpc-other"

        with self.assertRaises(RecoveryError):
            MODULE["validate_hosts"](hosts)

    def test_missing_host(self):
        hosts = copy.deepcopy(HOSTS)
        del hosts["maxwell"]

        with self.assertRaises(RecoveryError):
            MODULE["validate_hosts"](hosts)

    def test_discovery_failure(self):
        self.runner.fail_discovery = True

        with self.assertRaises(RuntimeError):
            self.preparation.prepare()

        self.assertEqual(
            self.runner.calls, []
        )

        result = self.read_json(
            "recovery-preparation.json"
        )

        self.assertEqual(
            result["result"], "failed"
        )

    def test_stage_failure(self):
        self.runner.failures.add(
            "recovery-stage-directory"
        )

        with self.assertRaises(RuntimeError):
            self.preparation.prepare()

        self.assertEqual(
            self.runner.labels(),
            [
                "recovery-stage-directory",
                "recovery-prepare-cleanup",
            ],
        )

    def test_upload_failure(self):
        self.runner.failures.add(
            "recovery-upload-recovery-gate.py"
        )

        with self.assertRaises(RuntimeError):
            self.preparation.prepare()

        self.assertIn(
            "recovery-prepare-cleanup",
            self.runner.labels(),
        )

        self.assertNotIn(
            "recovery-verify-sources",
            self.runner.labels(),
        )

    def test_remote_verification_failure(self):
        self.runner.failures.add(
            "recovery-verify-sources"
        )

        with self.assertRaises(RuntimeError):
            self.preparation.prepare()

        self.assertIn(
            "recovery-prepare-cleanup",
            self.runner.labels(),
        )

    def test_missing_verification_marker(self):
        self.runner.responses[
            "recovery-verify-sources"
        ] = "Unexpected output\n"

        with self.assertRaises(RecoveryError):
            self.preparation.prepare()

        self.assertIn(
            "recovery-prepare-cleanup",
            self.runner.labels(),
        )

    def test_cleanup_failure_retained(self):
        self.runner.failures.update({
            "recovery-verify-sources",
            "recovery-prepare-cleanup",
        })

        with self.assertRaises(RuntimeError):
            self.preparation.prepare()

        result = self.read_json(
            "recovery-preparation.json"
        )

        self.assertEqual(
            result["result"], "failed"
        )

        self.assertIn(
            "cleanup_error", result
        )

        self.assertIn(
            "recovery-verify-sources",
            result["error"],
        )

    def test_explicit_cleanup(self):
        result = self.preparation.cleanup()

        self.assertEqual(
            result["result"], "cleaned"
        )

        self.assertEqual(
            self.runner.labels(),
            ["recovery-cleanup"],
        )

        self.assertEqual(
            self.read_json(
                "recovery-cleanup.json"
            ),
            result,
        )

    def test_cleanup_is_run_scoped(self):
        command = MODULE["cleanup_command"](
            RUN_ID
        )

        self.assertIn(
            MODULE["remote_directory"](RUN_ID),
            command,
        )

        self.assertIn("/run-id", command)

    def test_local_checksum_mismatch(self):
        with self.assertRaises(RecoveryError):
            MODULE["upload_command"](
                RUN_ID,
                "recovery-gate.py",
                b"invalid",
                "0" * 64,
            )

    def test_invalid_upload_filename(self):
        with self.assertRaises(RecoveryError):
            MODULE["upload_command"](
                RUN_ID,
                "../unexpected.py",
                b"invalid",
                MODULE["sha256"](b"invalid"),
            )

    def test_missing_source(self):
        with self.assertRaises(RecoveryError):
            MODULE["collect_sources"](
                self.root
            )

    def test_invalid_python_source(self):
        for name in MODULE["RECOVERY_FILES"]:
            (self.root / name).write_text(
                "invalid python syntax !!!\n"
            )

        with self.assertRaises(SyntaxError):
            MODULE["collect_sources"](
                self.root
            )


class ShellStagingTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)

        self.root = Path(self.temp.name)
        self.remote_root = self.root / "remote"

        globals_dict = MODULE[
            "remote_directory"
        ].__globals__

        root_patch = patch.dict(
            globals_dict,
            {"REMOTE_ROOT": str(self.remote_root)},
        )

        root_patch.start()
        self.addCleanup(root_patch.stop)

        self.sources = MODULE["collect_sources"]()

    def shell(self, command, check=True):
        return subprocess.run(
            ["bash", "-c", "set -eu\n" + command],
            text=True,
            capture_output=True,
            check=check,
        )

    def stage(self):
        command = MODULE[
            "stage_directory_command"
        ](RUN_ID)

        # Docker availability is checked on EC2.
        # This local test only exercises file staging.
        command = command.replace(
            "command -v docker >/dev/null\n",
            "",
        )

        self.shell(command)

    def upload(self):
        for name, item in self.sources.items():
            self.shell(
                MODULE["upload_command"](
                    RUN_ID,
                    name,
                    item["data"],
                    item["sha256"],
                )
            )

    def test_real_staging_round_trip(self):
        self.stage()
        self.upload()

        directory = Path(
            MODULE["remote_directory"](RUN_ID)
        )

        for name, item in self.sources.items():
            actual = (
                directory / "scripts" / name
            ).read_bytes()

            self.assertEqual(
                actual, item["data"]
            )

        result = self.shell(
            MODULE["verify_sources_command"](
                RUN_ID,
                self.sources,
            )
        )

        self.assertIn(
            "RECOVERY_SOURCES_VERIFIED",
            result.stdout,
        )

    def test_corrupted_source_rejected(self):
        self.stage()
        self.upload()

        directory = Path(
            MODULE["remote_directory"](RUN_ID)
        )

        target = (
            directory
            / "scripts"
            / "recovery-gate.py"
        )

        target.write_bytes(b"corrupted")

        result = self.shell(
            MODULE["verify_sources_command"](
                RUN_ID,
                self.sources,
            ),
            check=False,
        )

        self.assertNotEqual(
            result.returncode, 0
        )

    def test_cleanup_preserves_other_run(self):
        self.stage()

        other = self.remote_root / ("c" * 32)
        other.mkdir()

        self.shell(
            MODULE["cleanup_command"](RUN_ID)
        )

        self.assertTrue(other.is_dir())

        self.assertFalse(
            Path(
                MODULE["remote_directory"](
                    RUN_ID
                )
            ).exists()
        )

    def test_cleanup_rejects_wrong_marker(self):
        self.stage()

        directory = Path(
            MODULE["remote_directory"](RUN_ID)
        )

        (directory / "run-id").write_text(
            "incorrect\n"
        )

        result = self.shell(
            MODULE["cleanup_command"](RUN_ID),
            check=False,
        )

        self.assertNotEqual(
            result.returncode, 0
        )

        self.assertTrue(directory.is_dir())



class DistributedRecoveryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)

        self.root = Path(self.temp.name)
        self.runner = FakeRunner(self.root)

        self.preparation = Preparation(
            self.runner,
            copy.deepcopy(MANIFEST),
            run_id=RUN_ID,
        )

        self.recovery = MODULE["DistributedRecovery"](
            self.preparation
        )

        self.topology = MODULE["build_topology"](
            HOSTS
        )

        self.images = self.preparation.images

    def test_historical_command(self):
        command = MODULE["historical_command"](
            RUN_ID,
            self.images,
            self.topology,
        )

        self.assertIn("--orders 100000", command)
        self.assertIn("--warmup 0", command)
        self.assertIn("--window 32", command)
        self.assertIn("--client-id 1999", command)
        self.assertIn("--pull=never", command)

        self.assertIn(
            "/usr/local/bin/planck-loadgen",
            command,
        )

        self.assertIn(
            self.topology["endpoints"]["planck_order"],
            command,
        )

        subprocess.run(
            ["bash", "-n"],
            input=command,
            text=True,
            check=True,
        )

    def test_planck_configuration(self):
        arguments = MODULE["planck_arguments"](
            self.topology
        )

        self.assertIn("0.0.0.0:30002", arguments)
        self.assertIn("127.0.0.1:30000", arguments)

        self.assertIn(
            self.topology["endpoints"]["planck_feed"],
            arguments,
        )

    def test_maxwell_configuration(self):
        arguments = MODULE["maxwell_arguments"](
            self.topology
        )

        self.assertIn("--tcp-recovery", arguments)

        self.assertIn(
            self.topology["endpoints"]["maxwell_recovery"],
            arguments,
        )

    def test_all_generated_shell_commands(self):
        plan = MODULE["distributed_command_plan"](
            RUN_ID,
            self.images,
            self.topology,
        )

        commands = [
            *plan["service_commands"].values(),
            plan["supervisor_start"],
            plan["authorize_client"],
            *plan["wait_commands"].values(),
            *plan["stop_commands"].values(),
            *plan["cleanup_commands"].values(),
        ]

        for command in commands:
            with self.subTest(command=command):
                subprocess.run(
                    ["bash", "-n"],
                    input=command,
                    text=True,
                    check=True,
                )

    def books(self, quantity=4):
        paths = {}

        for role in ("expected", "planck", "maxwell"):
            path = self.root / f"{role}.csv"

            path.write_text(
                "instrument_id,order_id,side,"
                "price_ticks,remaining_quantity\n"
                f"1,42,SELL,10004,{quantity}\n"
            )

            paths[role] = path

        return paths

    def test_identical_books(self):
        row = MODULE["verify_books"](
            self.books()
        )

        self.assertEqual(
            row["remaining_quantity"], "4"
        )

    def test_identical_but_incorrect_books(self):
        with self.assertRaises(RecoveryError):
            MODULE["verify_books"](
                self.books(quantity=6)
            )

    def test_book_discrepancy(self):
        paths = self.books()

        paths["maxwell"].write_text(
            "instrument_id,order_id,side,"
            "price_ticks,remaining_quantity\n"
            "1,43,SELL,10004,4\n"
        )

        with self.assertRaises(RecoveryError):
            MODULE["verify_books"](paths)

    def test_invalid_marker(self):
        with self.assertRaises(RecoveryError):
            MODULE["wait_client_marker_command"](
                RUN_ID, "../other"
            )

    def test_invalid_marker_timeout(self):
        with self.assertRaises(RecoveryError):
            MODULE["wait_client_marker_command"](
                RUN_ID, "ready", 0
            )

    def test_successful_run(self):
        with (
            patch.object(
                self.recovery,
                "execute",
                return_value={"checkpoint": 176162},
            ),
            patch.object(
                self.recovery,
                "cleanup",
                return_value=[],
            ) as cleanup,
        ):
            result = self.recovery.run()

        cleanup.assert_called_once_with(True)

        self.assertEqual(
            result["result"], "passed"
        )

        self.assertTrue(
            (self.root / "results.env").is_file()
        )

    def test_failed_run(self):
        with (
            patch.object(
                self.recovery,
                "execute",
                side_effect=RecoveryError(
                    "Injected failure"
                ),
            ),
            patch.object(
                self.recovery,
                "cleanup",
                return_value=[],
            ) as cleanup,
        ):
            with self.assertRaises(RecoveryError):
                self.recovery.run()

        cleanup.assert_called_once_with(False)

        result = json.loads(
            (
                self.root / "distributed-result.json"
            ).read_text()
        )

        self.assertEqual(
            result["result"], "failed"
        )

        self.assertFalse(
            (self.root / "results.env").exists()
        )

    def test_cleanup_failure_prevents_pass(self):
        with (
            patch.object(
                self.recovery,
                "execute",
                return_value={"checkpoint": 176162},
            ),
            patch.object(
                self.recovery,
                "cleanup",
                return_value=["Injected cleanup failure"],
            ),
        ):
            with self.assertRaises(RecoveryError):
                self.recovery.run()

        self.assertFalse(
            (self.root / "results.env").exists()
        )

    def test_no_cleanup_before_preparation(self):
        self.assertEqual(
            self.recovery.cleanup(False),
            [],
        )

        self.assertEqual(
            self.runner.calls, []
        )

    def test_failed_run_preserves_remote_directory(self):
        self.recovery.prepared = True

        self.recovery.ids = {
            role: host["InstanceId"]
            for role, host in HOSTS.items()
        }

        self.recovery.started = {
            "planck", "maxwell"
        }

        errors = self.recovery.cleanup(False)

        self.assertEqual(errors, [])

        labels = self.runner.labels()

        self.assertTrue(
            any("cleanup-planck" in x for x in labels)
        )

        self.assertTrue(
            any("cleanup-maxwell" in x for x in labels)
        )

        self.assertFalse(
            any("cleanup-directory" in x for x in labels)
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
