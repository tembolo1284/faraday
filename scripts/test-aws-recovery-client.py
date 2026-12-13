#!/usr/bin/env python3
"""Offline regression tests for the recovery client supervisor."""

import argparse
import contextlib
import io
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch


SCRIPT_DIR = Path(__file__).resolve().parent

MODULE = runpy.run_path(
    str(SCRIPT_DIR / "aws-recovery-client.py")
)

ClientError = MODULE["ClientError"]
RecoveryClient = MODULE["RecoveryClient"]

RUN_ID = "a" * 32

IMAGE = (
    "123456789012.dkr.ecr.us-east-1.amazonaws.com/"
    "faraday/execution-test-client@sha256:"
    + "b" * 64
)

HEADER = (
    "instrument_id,order_id,side,"
    "price_ticks,remaining_quantity\n"
)


class ClientTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)

        self.root = Path(self.temp.name)

        self.args = argparse.Namespace(
            run_id=RUN_ID,
            image=IMAGE,
            artifacts=self.root / "artifacts",
            planck_order=("10.42.1.11", 9000),
            planck_recovery=("10.42.1.11", 30002),
            maxwell_feed=("10.42.1.12", 9100),
            gate_udp=("10.42.1.13", 39100),
            gate_tcp=("10.42.1.13", 39102),
            startup_timeout=180,
            shutdown_timeout=180,
        )

        self.client = RecoveryClient(self.args)

    def write_book(self, body):
        path = self.root / "book.csv"
        path.write_text(HEADER + body)
        return path

    def test_endpoint(self):
        self.assertEqual(
            MODULE["endpoint"]("10.42.1.11:9000"),
            ("10.42.1.11", 9000),
        )

    def test_invalid_endpoints(self):
        for value in (
            "invalid",
            "localhost:9000",
            "10.42.1.11:0",
            "10.42.1.11:65536",
            "10.42.1.999:9000",
        ):
            with self.subTest(value=value):
                with self.assertRaises(
                    argparse.ArgumentTypeError
                ):
                    MODULE["endpoint"](value)

    def test_format_endpoint(self):
        self.assertEqual(
            MODULE["format_endpoint"](
                ("10.42.1.11", 9000)
            ),
            "10.42.1.11:9000",
        )

    def test_invalid_run_id(self):
        with self.assertRaises(ClientError):
            MODULE["validate_run_id"]("../other")

    def test_digest_image(self):
        self.assertEqual(
            MODULE["validate_image"](IMAGE),
            IMAGE,
        )

    def test_mutable_image_rejected(self):
        with self.assertRaises(ClientError):
            MODULE["validate_image"](
                "client:latest"
            )

    def test_wrong_repository_rejected(self):
        with self.assertRaises(ClientError):
            MODULE["validate_image"](
                IMAGE.replace(
                    "execution-test-client",
                    "planck",
                )
            )

    def test_initial_book(self):
        path = self.write_book(
            "1,42,SELL,10004,6\n"
        )

        row = MODULE["read_book"](path, 6)

        self.assertEqual(row["order_id"], "42")

    def test_final_book(self):
        path = self.write_book(
            "1,42,SELL,10004,4\n"
        )

        row = MODULE["read_book"](path, 4)

        self.assertEqual(
            row["remaining_quantity"], "4"
        )

    def test_wrong_quantity(self):
        path = self.write_book(
            "1,42,SELL,10004,5\n"
        )

        with self.assertRaises(ClientError):
            MODULE["read_book"](path, 4)

    def test_wrong_side(self):
        path = self.write_book(
            "1,42,BUY,10004,4\n"
        )

        with self.assertRaises(ClientError):
            MODULE["read_book"](path, 4)

    def test_wrong_price(self):
        path = self.write_book(
            "1,42,SELL,10005,4\n"
        )

        with self.assertRaises(ClientError):
            MODULE["read_book"](path, 4)

    def test_wrong_instrument(self):
        path = self.write_book(
            "2,42,SELL,10004,4\n"
        )

        with self.assertRaises(ClientError):
            MODULE["read_book"](path, 4)

    def test_zero_order_id(self):
        path = self.write_book(
            "1,0,SELL,10004,4\n"
        )

        with self.assertRaises(ClientError):
            MODULE["read_book"](path, 4)

    def test_multiple_orders(self):
        path = self.write_book(
            "1,42,SELL,10004,4\n"
            "1,43,SELL,10004,4\n"
        )

        with self.assertRaises(ClientError):
            MODULE["read_book"](path, 4)

    def test_docker_command(self):
        command = MODULE["docker_command"](
            IMAGE,
            self.client.container,
            RUN_ID,
            self.client.exchange,
            self.args.planck_order,
        )

        self.assertIn("--cap-drop", command)
        self.assertIn("ALL", command)
        self.assertIn("--network", command)
        self.assertIn("host", command)
        self.assertIn(IMAGE, command)
        self.assertNotIn("--privileged", command)

        self.assertIn(
            f"faraday.run={RUN_ID}",
            command,
        )

        self.assertIn(
            "PLANCK_TEST_FILL_GATE="
            "/exchange/ferrumdesk-fill.go",
            command,
        )

    def test_gate_command(self):
        command = self.client.gate_command()

        self.assertIn("--strict-wire", command)
        self.assertIn("10.42.1.13:39100", command)
        self.assertIn("10.42.1.13:39102", command)
        self.assertIn("10.42.1.12:9100", command)
        self.assertIn("10.42.1.11:30002", command)

    def test_controller_command(self):
        command = self.client.controller_command()

        self.assertIn(
            str(
                self.client.exchange
                / "ferrumdesk-fill.go"
            ),
            command,
        )

        self.assertIn("replay", command)

    def test_marker_is_exclusive(self):
        self.client.artifacts.mkdir()

        self.client.marker("ready")

        with self.assertRaises(FileExistsError):
            self.client.marker("ready")

    def test_wait_existing_marker(self):
        marker = self.root / "ready"
        marker.touch()

        health = Mock()

        self.client.wait_path(
            marker,
            0.1,
            health,
        )

        health.assert_called_once()

    def test_wait_timeout(self):
        with self.assertRaises(TimeoutError):
            self.client.wait_path(
                self.root / "missing",
                0.03,
                lambda: None,
            )

    def test_wait_health_failure(self):
        health = Mock(
            side_effect=ClientError(
                "Process failed"
            )
        )

        with self.assertRaises(ClientError):
            self.client.wait_path(
                self.root / "missing",
                1,
                health,
            )

    def test_wait_interrupted(self):
        self.client.stopping = True

        with self.assertRaises(ClientError):
            self.client.wait_path(
                self.root / "missing",
                1,
                lambda: None,
            )

    def test_process_running(self):
        process = Mock()
        process.poll.return_value = None

        self.client.processes["gate"] = process

        self.client.check_process("gate")

    def test_process_exited(self):
        process = Mock()
        process.poll.return_value = 1

        self.client.processes["gate"] = process

        with self.assertRaises(ClientError):
            self.client.check_process("gate")

    def test_gate_failure_marker(self):
        self.client.gate_dir.mkdir(
            parents=True
        )

        (
            self.client.gate_dir
            / "gate-failure.json"
        ).write_text('{"errors":["failure"]}')

        process = Mock()
        process.poll.return_value = None

        self.client.processes["gate"] = process

        with self.assertRaises(ClientError):
            self.client.check_gate()

    def test_prepare_exchange(self):
        with patch("os.chown") as chown:
            self.client.prepare_exchange()

        self.assertTrue(
            self.client.exchange.is_dir()
        )

        chown.assert_called_once_with(
            self.client.exchange,
            65532,
            65532,
        )

    def test_cleanup_without_container(self):
        with patch("subprocess.run") as run:
            self.client.cleanup_container()

        run.assert_not_called()

    def test_cleanup_owned_container(self):
        self.client.container_attempted = True

        inspect = subprocess.CompletedProcess(
            [], 0, RUN_ID + "\n", ""
        )

        remove = subprocess.CompletedProcess(
            [], 0, "", ""
        )

        with patch(
            "subprocess.run",
            side_effect=[inspect, remove],
        ) as run:
            self.client.cleanup_container()

        self.assertEqual(run.call_count, 2)

        self.assertEqual(
            run.call_args_list[1].args[0],
            [
                "docker", "rm", "-f",
                self.client.container,
            ],
        )

    def test_cleanup_wrong_owner(self):
        self.client.container_attempted = True

        inspect = subprocess.CompletedProcess(
            [], 0, "different-owner\n", ""
        )

        with patch(
            "subprocess.run",
            return_value=inspect,
        ) as run:
            with self.assertRaises(ClientError):
                self.client.cleanup_container()

        run.assert_called_once()

    def test_cleanup_missing_container(self):
        self.client.container_attempted = True

        inspect = subprocess.CompletedProcess(
            [], 1, "", "No such object"
        )

        with patch(
            "subprocess.run",
            return_value=inspect,
        ) as run:
            self.client.cleanup_container()

        run.assert_called_once()

    def test_success_result(self):
        self.client.artifacts.mkdir()

        def supervise():
            self.client.venue_closed = True

        with (
            patch.object(
                self.client,
                "prepare_exchange",
            ),
            patch.object(
                self.client,
                "supervise",
                side_effect=supervise,
            ),
            patch.object(
                self.client,
                "cleanup_container",
            ),
        ):
            result = self.client.run()

        self.assertEqual(
            result["result"], "passed"
        )

        self.assertTrue(
            (
                self.client.artifacts / "passed"
            ).exists()
        )

    def test_failed_result(self):
        self.client.artifacts.mkdir()

        with (
            patch.object(
                self.client,
                "prepare_exchange",
            ),
            patch.object(
                self.client,
                "supervise",
                side_effect=ClientError(
                    "Injected failure"
                ),
            ),
            patch.object(
                self.client,
                "cleanup_container",
            ),
        ):
            with self.assertRaises(ClientError):
                self.client.run()

        result = json.loads(
            (
                self.client.artifacts
                / "client-result.json"
            ).read_text()
        )

        self.assertEqual(
            result["result"], "failed"
        )

        self.assertFalse(
            (
                self.client.artifacts / "passed"
            ).exists()
        )

    def test_cleanup_failure_prevents_success(self):
        self.client.artifacts.mkdir()

        def supervise():
            self.client.venue_closed = True

        with (
            patch.object(
                self.client,
                "prepare_exchange",
            ),
            patch.object(
                self.client,
                "supervise",
                side_effect=supervise,
            ),
            patch.object(
                self.client,
                "cleanup_container",
                side_effect=ClientError(
                    "Cleanup failure"
                ),
            ),
        ):
            with self.assertRaises(ClientError):
                self.client.run()

        self.assertFalse(
            (
                self.client.artifacts / "passed"
            ).exists()
        )


class ProcessTests(unittest.TestCase):
    def test_real_process_completion(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "process.log"

            processes = {}

            with MODULE["managed_process"](
                [
                    sys.executable,
                    "-c",
                    "print('completed')",
                ],
                log,
                processes,
                "test",
            ) as process:
                self.assertEqual(
                    process.wait(timeout=5),
                    0,
                )

            self.assertIn(
                "completed",
                log.read_text(),
            )

    def test_real_process_cleanup(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "process.log"

            with MODULE["managed_process"](
                [
                    sys.executable,
                    "-c",
                    "import time; time.sleep(60)",
                ],
                log,
                {},
                "test",
            ) as process:
                self.assertIsNone(
                    process.poll()
                )

            self.assertIsNotNone(
                process.poll()
            )


class ImageAuthorizationTests(unittest.TestCase):
    LOCAL_IMAGE = "sha256:" + "c" * 64

    def validate(self, value, authorization=None):
        environment = {}

        if authorization is not None:
            environment["FARADAY_LOCAL_RECOVERY"] = authorization

        with patch.dict("os.environ", environment, clear=True):
            return MODULE["validate_image"](value)

    def test_production_accepts_ecr_digest(self):
        self.assertEqual(
            self.validate(IMAGE),
            IMAGE,
        )

    def test_production_rejects_local_image_id(self):
        with self.assertRaises(ClientError):
            self.validate(self.LOCAL_IMAGE)

    def test_local_mode_accepts_immutable_image_id(self):
        self.assertEqual(
            self.validate(self.LOCAL_IMAGE, "1"),
            self.LOCAL_IMAGE,
        )

    def test_local_mode_accepts_ecr_digest(self):
        self.assertEqual(
            self.validate(IMAGE, "1"),
            IMAGE,
        )

    def test_local_mode_requires_exact_opt_in(self):
        for authorization in ("0", "", "true", "yes", "2"):
            with self.subTest(authorization=authorization):
                with self.assertRaises(ClientError):
                    self.validate(
                        self.LOCAL_IMAGE,
                        authorization,
                    )

    def test_local_mode_rejects_mutable_tags(self):
        for image in (
            "faraday-execution-test-client:dev",
            "ubuntu:latest",
            "execution-test-client",
        ):
            with self.subTest(image=image):
                with self.assertRaises(ClientError):
                    self.validate(image, "1")

    def test_local_mode_rejects_malformed_ids(self):
        for image in (
            "sha256:",
            "sha256:" + "a" * 63,
            "sha256:" + "a" * 65,
            "sha256:" + "g" * 64,
            "sha256:" + "A" * 64,
        ):
            with self.subTest(image=image):
                with self.assertRaises(ClientError):
                    self.validate(image, "1")

    def test_production_rejects_wrong_repository(self):
        image = IMAGE.replace(
            "faraday/execution-test-client",
            "faraday/other-client",
        )

        with self.assertRaises(ClientError):
            self.validate(image)


if __name__ == "__main__":
    unittest.main(verbosity=2)
