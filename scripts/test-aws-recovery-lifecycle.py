#!/usr/bin/env python3

"""Offline lifecycle tests for distributed AWS recovery."""

import json
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import Mock, patch


SCRIPT_DIR = Path(__file__).resolve().parent

MODULE = runpy.run_path(
    str(SCRIPT_DIR / "aws-recovery-test.py")
)

DistributedRecovery = MODULE["DistributedRecovery"]
RecoveryPreparation = MODULE["RecoveryPreparation"]
RecoveryError = MODULE["RecoveryError"]

RUN_ID = "a" * 32

ACCOUNT = "602530655537"
REGION = "us-east-1"

REGISTRY = (
    f"{ACCOUNT}.dkr.ecr.{REGION}.amazonaws.com"
)

DIGEST = "sha256:" + "b" * 64

MANIFEST = {
    "planck": f"{REGISTRY}/faraday/planck@{DIGEST}",
    "maxwell": f"{REGISTRY}/faraday/maxwell@{DIGEST}",
    "execution_test_client": (
        f"{REGISTRY}/faraday/execution-test-client@{DIGEST}"
    ),
}

HOSTS = {
    "planck": {
        "InstanceId": "i-" + "1" * 17,
        "PrivateIpAddress": "10.42.1.11",
        "SubnetId": "subnet-test",
        "VpcId": "vpc-test",
    },
    "maxwell": {
        "InstanceId": "i-" + "2" * 17,
        "PrivateIpAddress": "10.42.1.12",
        "SubnetId": "subnet-test",
        "VpcId": "vpc-test",
    },
    "execution-test-client": {
        "InstanceId": "i-" + "3" * 17,
        "PrivateIpAddress": "10.42.1.13",
        "SubnetId": "subnet-test",
        "VpcId": "vpc-test",
    },
}


class LifecycleTests(unittest.TestCase):

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)

        self.root = Path(self.temp.name)
        self.artifacts = self.root / "artifacts"
        self.artifacts.mkdir()

        self.runner = Mock()
        self.runner.artifacts = self.artifacts
        self.runner.discover.return_value = HOSTS

        self.preparation = RecoveryPreparation(
            self.runner,
            MANIFEST,
            run_id=RUN_ID,
        )

        self.recovery = DistributedRecovery(
            self.preparation
        )

        guard = patch(
            "subprocess.run",
            side_effect=AssertionError(
                "Unexpected external process"
            ),
        )

        guard.start()
        self.addCleanup(guard.stop)

    def test_construction_does_not_contact_aws(self):
        self.runner.discover.assert_not_called()
        self.runner.remote.assert_not_called()

    def test_local_plan_does_not_contact_aws(self):
        self.preparation.plan()

        self.runner.discover.assert_not_called()
        self.runner.remote.assert_not_called()

        path = self.artifacts / "recovery-plan.json"

        self.assertTrue(path.is_file())

        result = json.loads(path.read_text())

        self.assertEqual(result["result"], "planned")

    def test_run_identity_is_preserved(self):
        self.assertEqual(
            self.recovery.run_id,
            RUN_ID,
        )

    def test_service_names_are_run_scoped(self):
        names = MODULE["service_names"](RUN_ID)

        self.assertEqual(
            set(names),
            {"planck", "maxwell"},
        )

        for name in names.values():
            self.assertTrue(name.endswith(RUN_ID))

    def test_supervisor_unit_is_run_scoped(self):
        unit = MODULE["supervisor_unit"](RUN_ID)

        self.assertEqual(
            unit,
            f"faraday-recovery-{RUN_ID}",
        )

    def test_remote_directory_is_run_scoped(self):
        directory = MODULE["remote_directory"](RUN_ID)

        self.assertEqual(
            directory,
            f"/var/tmp/faraday-recovery/{RUN_ID}",
        )

    def test_cleanup_before_preparation_is_safe(self):
        self.recovery.cleanup(False)

        self.runner.remote.assert_not_called()

    def test_successful_run_invokes_cleanup(self):
        with (
            patch.object(
                self.recovery,
                "execute",
                return_value={
                    "checkpoint": 176170,
                    "final_events": 176171,
                    "tcp_replays": 1,
                    "tcp_replayed_events": 1,
                    "resting_orders": 1,
                },
            ) as execute,
            patch.object(
                self.recovery,
                "cleanup",
                return_value=[],
            ) as cleanup,
        ):
            self.recovery.run()

        execute.assert_called_once()
        cleanup.assert_called_once_with(True)

        path = self.artifacts / "distributed-result.json"

        self.assertTrue(path.is_file())

        result = json.loads(path.read_text())

        self.assertEqual(result["result"], "passed")

    def test_execution_failure_invokes_failure_cleanup(self):
        with (
            patch.object(
                self.recovery,
                "execute",
                side_effect=RecoveryError(
                    "simulated recovery failure"
                ),
            ),
            patch.object(
                self.recovery,
                "cleanup",
                return_value=[],
            ) as cleanup,
        ):
            with self.assertRaises(Exception):
                self.recovery.run()

        cleanup.assert_called_once_with(False)

        path = self.artifacts / "distributed-result.json"

        self.assertTrue(path.is_file())

        result = json.loads(path.read_text())

        self.assertEqual(result["result"], "failed")

    def test_cleanup_failure_prevents_success(self):
        with (
            patch.object(
                self.recovery,
                "execute",
                return_value={
                    "checkpoint": 176170,
                    "final_events": 176171,
                    "tcp_replays": 1,
                    "tcp_replayed_events": 1,
                    "resting_orders": 1,
                },
            ),
            patch.object(
                self.recovery,
                "cleanup",
                return_value=[
                    "simulated container cleanup failure"
                ],
            ),
        ):
            with self.assertRaises(Exception):
                self.recovery.run()

        path = self.artifacts / "distributed-result.json"

        self.assertTrue(path.is_file())

        result = json.loads(path.read_text())

        self.assertEqual(result["result"], "failed")

    def test_historical_workload_exceeds_replay_capacity(self):
        self.assertGreater(
            MODULE["HISTORICAL_ORDERS"],
            MODULE["HISTORY_CAPACITY"],
        )

    def test_cleanup_command_checks_run_ownership(self):
        command = MODULE["cleanup_command"](RUN_ID)

        self.assertIn(RUN_ID, command)
        self.assertIn("run-id", command)
        self.assertIn("rm -rf", command)

    def test_service_cleanup_checks_container_ownership(self):
        names = MODULE["service_names"](RUN_ID)

        for role, name in names.items():
            with self.subTest(role=role):
                command = MODULE["remove_service_command"](
                    RUN_ID,
                    role,
                )

                self.assertIn(
                    "faraday.execution-run",
                    command,
                )

                self.assertIn(RUN_ID, command)
                self.assertIn(name, command)

    def test_supervisor_has_bounded_runtime(self):
        topology = MODULE["build_topology"](HOSTS)

        command = MODULE["supervisor_start_command"](
            RUN_ID,
            self.preparation.images,
            topology,
        )

        self.assertIn("RuntimeMaxSec=900", command)
        self.assertIn("TimeoutStopSec=30", command)
        self.assertIn("KillMode=control-group", command)

    def test_invalid_marker_is_rejected(self):
        with self.assertRaises(
            (RecoveryError, ValueError)
        ):
            MODULE["wait_client_marker_command"](
                RUN_ID,
                "../../invalid",
            )


if __name__ == "__main__":
    unittest.main()
