#!/usr/bin/env python3
"""Offline regression tests for Faraday AWS execution orchestration."""

import contextlib
import io
import json
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().with_name("aws-execution-test.py")
MODULE = runpy.run_path(str(SCRIPT))

RUN_TEST = MODULE["run_test"]
REGISTRY = MODULE["REGISTRY"]
CONTAINERS = MODULE["CONTAINERS"]
MANIFEST_KEYS = MODULE["MANIFEST_KEYS"]

CLIENT = "execution-test-client"

EXPECTED_BOOK = (
    "instrument_id,order_id,side,price_ticks,remaining_quantity\n"
    "1,42,SELL,10004,6\n"
)

INCORRECT_BOOK = (
    "instrument_id,order_id,side,price_ticks,remaining_quantity\n"
    "1,42,SELL,10004,4\n"
)

PLANCK_LOG = """\
stats engine accepted=2 trades=1 resting=1 disconnect_cancels=0
stats feed messages=2 retransmit_requests=1 retransmitted=2
"""

MAXWELL_LOG = """\
Events consumed: 2
Next upstream sequence: 3
Resting orders: 1
Synchronized: true
Books consistent: true
Publication watermark: 0
Duplicate events: 0
Blocked events: 0
Rejected datagrams: 0
Foreign datagrams: 0
Retransmission requests: 1
"""


def make_manifest():
    return {
        key: f"{REGISTRY}/faraday/{app}@sha256:" + "a" * 64
        for app, key in MANIFEST_KEYS.items()
    }


TCP_PLANCK_LOG = """\
stats engine accepted=2 trades=1 resting=1 disconnect_cancels=0
stats feed messages=2 retransmit_requests=0 retransmitted=0
stats recovery made=1 replays=0
"""

TCP_MAXWELL_LOG = """\
Events consumed: 0
Next upstream sequence: 3
Resting orders: 1
Synchronized: true
Books consistent: true
Publication watermark: 0
Duplicate events: 0
Blocked events: 0
Rejected datagrams: 0
Foreign datagrams: 0
Retransmission requests: 3
Resynchronizations: 1
"""


class FakeRunner:
    """Simulate remote commands without contacting AWS."""

    def __init__(self, artifacts):
        self.artifacts = artifacts
        self.calls = []
        self.failures = set()
        self.discover_calls = 0

        self.responses = {
            "expected-book": EXPECTED_BOOK,
            "export-planck": EXPECTED_BOOK,
            "export-maxwell": EXPECTED_BOOK,
            "logs-planck": PLANCK_LOG,
            "logs-maxwell": MAXWELL_LOG,
        }

        self.hosts = {
            app: {
                "InstanceId": f"fake-{app}",
                "PrivateIpAddress": f"10.42.1.{index}",
                "SubnetId": "fake-subnet",
            }
            for index, app in enumerate(CONTAINERS, start=10)
        }

    def discover(self):
        self.discover_calls += 1
        return self.hosts

    def remote(self, instance, label, script, timeout=60):
        self.calls.append({
            "instance": instance,
            "label": label,
            "script": script,
            "timeout": timeout,
        })

        if label in self.failures:
            raise RuntimeError(f"Simulated failure: {label}")

        return self.responses.get(label, "")

    @property
    def labels(self):
        return [call["label"] for call in self.calls]

    def command(self, label):
        matches = [
            call["script"]
            for call in self.calls
            if call["label"] == label
        ]

        if len(matches) != 1:
            raise AssertionError(
                f"Expected one command for {label}, got {len(matches)}"
            )

        return matches[0]


class AwsExecutionTests(unittest.TestCase):

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)

        self.artifacts = Path(temporary.name)
        self.runner = FakeRunner(self.artifacts)
        self.manifest = make_manifest()

        # Fail immediately if the production code attempts to invoke
        # an external command instead of using the fake runner.
        guard = patch(
            "subprocess.run",
            side_effect=AssertionError(
                "External commands are forbidden in offline tests"
            ),
        )
        guard.start()
        self.addCleanup(guard.stop)

    def execute(self, mode=None):
        if mode in (None, "live"):
            if self.runner.responses["logs-planck"] == PLANCK_LOG:
                self.runner.responses["logs-planck"] = (
                    PLANCK_LOG
                    .replace("retransmit_requests=1", "retransmit_requests=0")
                    .replace("retransmitted=2", "retransmitted=0")
                )

            if self.runner.responses["logs-maxwell"] == MAXWELL_LOG:
                self.runner.responses["logs-maxwell"] = (
                    MAXWELL_LOG
                    .replace("Publication watermark: 0", "Publication watermark: 2")
                    .replace("Retransmission requests: 1", "Retransmission requests: 0")
                )

        with contextlib.redirect_stdout(io.StringIO()):
            if mode is None:
                RUN_TEST(self.runner, self.manifest)
            else:
                RUN_TEST(self.runner, self.manifest, mode)

    def assert_order(self, *labels):
        positions = [
            self.runner.labels.index(label)
            for label in labels
        ]

        self.assertEqual(positions, sorted(positions))
        self.assertEqual(len(positions), len(set(positions)))

    def assert_cleanup(self, *apps):
        for app in apps:
            self.assertIn(
                f"cleanup-{app}",
                self.runner.labels,
            )

    def assert_no_success(self):
        self.assertFalse(
            (self.artifacts / "results.env").exists()
        )

    def read_results(self):
        return dict(
            line.split("=", 1)
            for line in (
                self.artifacts / "results.env"
            ).read_text().splitlines()
        )

    def test_default_live_mode(self):
        self.execute()

        self.assert_order(
            "start-maxwell",
            "maxwell-ready",
            "start-planck",
            "planck-ready",
            f"start-{CLIENT}",
            "expected-book",
            "maxwell-converged",
        )

        self.assertIn(
            "retransmit_requests=0$",
            self.runner.command("maxwell-converged"),
        )

        self.assertNotIn(
            "planck-historical-published",
            self.runner.labels,
        )

        self.assertFalse(
            (self.artifacts / "recovery.json").exists()
        )

        self.assertEqual(self.read_results()["mode"], "live")
        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_explicit_live_mode(self):
        self.execute("live")

        self.assert_order(
            "start-maxwell",
            "start-planck",
            f"start-{CLIENT}",
        )

        self.assertEqual(
            self.read_results()["result"],
            "passed",
        )

    def test_late_start_udp_ordering(self):
        self.execute("late-start-udp")

        self.assert_order(
            "start-planck",
            "planck-ready",
            f"start-{CLIENT}",
            "expected-book",
            "planck-historical-published",
            "start-maxwell",
            "maxwell-ready",
            "maxwell-converged",
        )

        self.assertIn(
            "messages=2",
            self.runner.command(
                "planck-historical-published"
            ),
        )

        self.assertIn(
            "retransmit_requests=[1-9][0-9]*$",
            self.runner.command("maxwell-converged"),
        )

        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_udp_recovery_evidence(self):
        self.execute("late-start-udp")

        evidence = json.loads(
            (self.artifacts / "recovery.json").read_text()
        )

        self.assertEqual(
            evidence["mode"], "late-start-udp"
        )
        self.assertTrue(evidence["recovery_verified"])
        self.assertEqual(evidence["accepted_orders"], 2)
        self.assertEqual(evidence["executed_trades"], 1)
        self.assertEqual(evidence["resting_orders"], 1)
        self.assertEqual(evidence["published_events"], 2)
        self.assertEqual(evidence["next_upstream_sequence"], 3)
        self.assertEqual(evidence["publication_watermark"], 0)

        self.assertGreater(
            evidence["planck_retransmission_requests"], 0
        )
        self.assertGreater(
            evidence["planck_retransmitted_events"], 0
        )
        self.assertGreater(
            evidence["maxwell_retransmission_requests"], 0
        )

    def test_successful_evidence_files(self):
        self.execute("late-start-udp")

        for name in ("expected.csv", "planck.csv", "maxwell.csv"):
            self.assertEqual(
                (self.artifacts / name).read_text(),
                EXPECTED_BOOK,
            )

        for app in ("planck", "maxwell"):
            self.assertTrue(
                (self.artifacts / f"{app}.log").is_file()
            )

        self.assertEqual(
            self.read_results(),
            {
                "mode": "late-start-udp",
                "accepted_orders": "2",
                "executed_trades": "1",
                "resting_orders": "1",
                "published_events": "2",
                "result": "passed",
            },
        )

    def test_missing_planck_retransmission(self):
        self.runner.responses["logs-planck"] = (
            PLANCK_LOG.replace(
                "retransmit_requests=1",
                "retransmit_requests=0",
            )
        )

        with self.assertRaisesRegex(
            RuntimeError, "retransmit_requests"
        ):
            self.execute("late-start-udp")

        self.assert_no_success()
        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_no_retransmitted_events(self):
        self.runner.responses["logs-planck"] = (
            PLANCK_LOG.replace(
                "retransmitted=2",
                "retransmitted=0",
            )
        )

        with self.assertRaisesRegex(
            RuntimeError, "retransmitted"
        ):
            self.execute("late-start-udp")

        self.assert_no_success()
        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_missing_maxwell_retransmission(self):
        self.runner.responses["logs-maxwell"] = (
            MAXWELL_LOG.replace(
                "Retransmission requests: 1",
                "Retransmission requests: 0",
            )
        )

        with self.assertRaisesRegex(
            RuntimeError, "Retransmission requests"
        ):
            self.execute("late-start-udp")

        self.assert_no_success()
        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_incorrect_publication_watermark(self):
        self.runner.responses["logs-maxwell"] = (
            MAXWELL_LOG.replace(
                "Publication watermark: 0",
                "Publication watermark: 2",
            )
        )

        with self.assertRaisesRegex(
            RuntimeError, "Publication watermark"
        ):
            self.execute("late-start-udp")

        self.assert_no_success()
        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_inconsistent_maxwell_book(self):
        self.runner.responses["export-maxwell"] = INCORRECT_BOOK

        with self.assertRaisesRegex(
            RuntimeError, "maxwell book differs"
        ):
            self.execute("live")

        self.assert_no_success()
        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_inconsistent_planck_book(self):
        self.runner.responses["export-planck"] = INCORRECT_BOOK

        with self.assertRaisesRegex(
            RuntimeError, "planck book differs"
        ):
            self.execute("live")

        self.assert_no_success()
        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_incorrect_expected_book(self):
        self.runner.responses["expected-book"] = INCORRECT_BOOK

        with self.assertRaisesRegex(
            RuntimeError, "Unexpected Ferrumdesk book"
        ):
            self.execute("late-start-udp")

        self.assert_no_success()
        self.assert_cleanup("planck", CLIENT)

        self.assertNotIn(
            "start-maxwell", self.runner.labels
        )
        self.assertNotIn(
            "cleanup-maxwell", self.runner.labels
        )

    def test_client_failure(self):
        self.runner.failures.add("client-result")

        with self.assertRaisesRegex(
            RuntimeError, "Simulated failure: client-result"
        ):
            self.execute("live")

        self.assert_no_success()
        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_planck_start_failure(self):
        self.runner.failures.add("start-planck")

        with self.assertRaisesRegex(
            RuntimeError, "Simulated failure: start-planck"
        ):
            self.execute("live")

        self.assert_no_success()
        self.assert_cleanup("planck", "maxwell")

        self.assertNotIn(
            f"start-{CLIENT}", self.runner.labels
        )
        self.assertNotIn(
            f"cleanup-{CLIENT}", self.runner.labels
        )

    def test_udp_convergence_failure(self):
        self.runner.failures.add("maxwell-converged")

        with self.assertRaisesRegex(
            RuntimeError, "Simulated failure: maxwell-converged"
        ):
            self.execute("late-start-udp")

        self.assert_no_success()
        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_historical_publication_failure(self):
        self.runner.failures.add("planck-historical-published")

        with self.assertRaisesRegex(
            RuntimeError, "Simulated failure: planck-historical"
        ):
            self.execute("late-start-udp")

        self.assert_no_success()
        self.assert_cleanup("planck", CLIENT)

        self.assertNotIn(
            "start-maxwell", self.runner.labels
        )

    def test_cleanup_continues_after_failure(self):
        self.runner.failures.update({
            "maxwell-converged",
            "cleanup-maxwell",
        })

        stderr = io.StringIO()

        with contextlib.redirect_stderr(stderr):
            with self.assertRaisesRegex(
                RuntimeError, "Simulated failure: maxwell-converged"
            ):
                self.execute("live")

        self.assertIn(
            "Cleanup failed for maxwell",
            stderr.getvalue(),
        )

        self.assert_no_success()
        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_cleanup_is_scoped_to_run(self):
        self.execute("live")

        for app in CONTAINERS:
            command = self.runner.command(f"cleanup-{app}")

            self.assertIn("faraday.execution-run", command)
            self.assertIn("docker inspect", command)
            self.assertIn("docker rm -f", command)

    def test_invalid_image_reference(self):
        self.manifest["planck"] = "planck:latest"

        with self.assertRaisesRegex(
            ValueError, "Expected a Faraday ECR digest"
        ):
            self.execute("live")

        self.assertEqual(self.runner.discover_calls, 0)
        self.assertEqual(self.runner.calls, [])
        self.assert_no_success()

    def test_image_pull_failure(self):
        self.runner.failures.add("pull-planck")

        with self.assertRaisesRegex(
            RuntimeError, "Simulated failure: pull-planck"
        ):
            self.execute("live")

        self.assertFalse(
            any(
                label.startswith("start-")
                for label in self.runner.labels
            )
        )

        self.assert_no_success()


    def configure_tcp(self):
        self.runner.responses["logs-planck"] = TCP_PLANCK_LOG
        self.runner.responses["logs-maxwell"] = TCP_MAXWELL_LOG

    def test_tcp_startup_ordering(self):
        self.configure_tcp()
        self.execute("late-start-tcp")

        self.assert_order(
            "start-planck",
            "planck-ready",
            f"start-{CLIENT}",
            "expected-book",
            "planck-historical-published",
            "start-maxwell",
            "maxwell-ready",
            "maxwell-converged",
            "stop-maxwell",
            "stop-planck",
            "client-result",
        )

        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_tcp_network_configuration(self):
        self.configure_tcp()
        self.execute("late-start-tcp")

        planck = self.runner.command("start-planck")
        maxwell = self.runner.command("start-maxwell")
        planck_ip = self.runner.hosts["planck"]["PrivateIpAddress"]

        self.assertIn(
            "--retransmit 127.0.0.1:30000", planck
        )
        self.assertIn(
            "--recovery 0.0.0.0:30002", planck
        )
        self.assertIn(
            f"--retransmit {planck_ip}:30000", maxwell
        )
        self.assertIn(
            f"--tcp-recovery {planck_ip}:30002", maxwell
        )

    def test_tcp_convergence_condition(self):
        self.configure_tcp()
        self.execute("late-start-tcp")

        command = self.runner.command("maxwell-converged")

        self.assertIn("synchronized=true", command)
        self.assertIn("next_expected=3", command)
        self.assertIn("events=0", command)
        self.assertIn(
            "retransmit_requests=[1-9][0-9]*$", command
        )

    def test_tcp_recovery_evidence(self):
        self.configure_tcp()
        self.execute("late-start-tcp")

        evidence = json.loads(
            (self.artifacts / "recovery.json").read_text()
        )

        expected = {
            "mode": "late-start-tcp",
            "accepted_orders": 2,
            "executed_trades": 1,
            "resting_orders": 1,
            "published_events": 2,
            "next_upstream_sequence": 3,
            "publication_watermark": 0,
            "planck_retransmission_requests": 0,
            "planck_retransmitted_events": 0,
            "planck_tcp_snapshots": 1,
            "planck_tcp_replays": 0,
            "maxwell_resynchronizations": 1,
            "recovery_verified": True,
        }

        for key, value in expected.items():
            self.assertEqual(evidence[key], value, key)

        self.assertGreater(
            evidence["maxwell_retransmission_requests"], 0
        )

        self.assertEqual(
            self.read_results()["mode"], "late-start-tcp"
        )

        for name in ("expected.csv", "planck.csv", "maxwell.csv"):
            self.assertEqual(
                (self.artifacts / name).read_text(),
                EXPECTED_BOOK,
            )

    def test_tcp_missing_snapshot(self):
        self.configure_tcp()

        self.runner.responses["logs-planck"] = (
            TCP_PLANCK_LOG.replace("made=1", "made=0")
        )

        with self.assertRaisesRegex(RuntimeError, "made"):
            self.execute("late-start-tcp")

        self.assert_no_success()
        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_tcp_unexpected_replay(self):
        self.configure_tcp()

        self.runner.responses["logs-planck"] = (
            TCP_PLANCK_LOG.replace("replays=0", "replays=1")
        )

        with self.assertRaisesRegex(RuntimeError, "replays"):
            self.execute("late-start-tcp")

        self.assert_no_success()
        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_tcp_unexpected_udp_requests(self):
        self.configure_tcp()

        self.runner.responses["logs-planck"] = (
            TCP_PLANCK_LOG.replace(
                "retransmit_requests=0",
                "retransmit_requests=1",
            )
        )

        with self.assertRaisesRegex(
            RuntimeError, "retransmit_requests"
        ):
            self.execute("late-start-tcp")

        self.assert_no_success()

    def test_tcp_unexpected_udp_events(self):
        self.configure_tcp()

        self.runner.responses["logs-planck"] = (
            TCP_PLANCK_LOG.replace(
                "retransmitted=0", "retransmitted=2"
            )
        )

        with self.assertRaisesRegex(
            RuntimeError, "retransmitted"
        ):
            self.execute("late-start-tcp")

        self.assert_no_success()

    def test_tcp_missing_resynchronization(self):
        self.configure_tcp()

        self.runner.responses["logs-maxwell"] = (
            TCP_MAXWELL_LOG.replace(
                "Resynchronizations: 1",
                "Resynchronizations: 0",
            )
        )

        with self.assertRaisesRegex(
            RuntimeError, "Resynchronizations"
        ):
            self.execute("late-start-tcp")

        self.assert_no_success()

    def test_tcp_unexpected_consumed_events(self):
        self.configure_tcp()

        self.runner.responses["logs-maxwell"] = (
            TCP_MAXWELL_LOG.replace(
                "Events consumed: 0",
                "Events consumed: 2",
            )
        )

        with self.assertRaisesRegex(
            RuntimeError, "Events consumed"
        ):
            self.execute("late-start-tcp")

        self.assert_no_success()

    def test_tcp_inconsistent_book(self):
        self.configure_tcp()
        self.runner.responses["export-maxwell"] = INCORRECT_BOOK

        with self.assertRaisesRegex(
            RuntimeError, "maxwell book differs"
        ):
            self.execute("late-start-tcp")

        self.assert_no_success()
        self.assert_cleanup("planck", "maxwell", CLIENT)

    def test_unsupported_mode(self):
        with self.assertRaisesRegex(
            ValueError, "Unsupported execution mode"
        ):
            self.execute("invalid-mode")

        self.assertEqual(self.runner.discover_calls, 0)
        self.assertEqual(self.runner.calls, [])
        self.assert_no_success()


    def test_live_invalid_watermark(self):
        self.runner.responses["logs-maxwell"] = (
            MAXWELL_LOG.replace(
                "Retransmission requests: 1",
                "Retransmission requests: 0",
            )
        )

        with self.assertRaisesRegex(
            RuntimeError, "Publication watermark"
        ):
            self.execute("live")

        self.assert_no_success()

    def test_live_unexpected_retransmission(self):
        self.runner.responses["logs-planck"] = (
            PLANCK_LOG.replace(
                "retransmitted=2", "retransmitted=3"
            )
        )

        with self.assertRaisesRegex(
            RuntimeError, "retransmit_requests"
        ):
            self.execute("live")

        self.assert_no_success()

    def test_live_logs_are_retained(self):
        self.execute("live")

        for app in ("planck", "maxwell"):
            self.assertTrue(
                (self.artifacts / f"{app}.log").is_file()
            )

    def test_cleanup_failure_prevents_success(self):
        self.runner.failures.add("cleanup-maxwell")

        with contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaisesRegex(
                RuntimeError, "container cleanup failed"
            ):
                self.execute("live")

        self.assert_no_success()
        self.assert_cleanup("planck", "maxwell", CLIENT)

        errors = json.loads(
            (self.artifacts / "cleanup-errors.json").read_text()
        )

        self.assertEqual(len(errors), 1)
        self.assertIn("Cleanup failed for maxwell", errors[0])


if __name__ == "__main__":
    unittest.main(verbosity=2)
