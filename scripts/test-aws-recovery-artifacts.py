#!/usr/bin/env python3
"""Regression tests for bounded remote artifact retrieval."""

import base64
import hashlib
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest


SCRIPT_DIR = Path(__file__).resolve().parent

MODULE = runpy.run_path(
    str(SCRIPT_DIR / "aws-recovery-artifacts.py")
)

ArtifactError = MODULE["ArtifactError"]


class LocalRunner:
    def __init__(self):
        self.calls = []
        self.transform = None

    def remote(
        self,
        instance,
        label,
        command,
        timeout=60,
    ):
        self.calls.append(label)

        result = subprocess.run(
            ["bash", "-c", "set -eu\n" + command],
            text=True,
            capture_output=True,
            check=True,
            timeout=timeout,
        )

        output = result.stdout

        if self.transform is not None:
            output = self.transform(label, output)

        return output


class ArtifactTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)

        self.root = Path(self.temp.name)
        self.source = self.root / "source.bin"
        self.destination = self.root / "copy.bin"
        self.runner = LocalRunner()

    def retrieve(self, data):
        self.source.write_bytes(data)

        return MODULE["retrieve_file"](
            self.runner,
            "local",
            str(self.source),
            self.destination,
            "test",
        )

    def test_single_chunk(self):
        data = b"Faraday recovery evidence"

        result = self.retrieve(data)

        self.assertEqual(
            self.destination.read_bytes(),
            data,
        )

        self.assertEqual(
            result["sha256"],
            hashlib.sha256(data).hexdigest(),
        )

    def test_multiple_chunks(self):
        data = bytes(range(256)) * 100

        result = self.retrieve(data)

        self.assertEqual(
            self.destination.read_bytes(),
            data,
        )

        self.assertEqual(
            result["size"], len(data)
        )

        chunks = [
            label for label in self.runner.calls
            if "-chunk-" in label
        ]

        self.assertEqual(len(chunks), 4)

    def test_exact_chunk_boundary(self):
        size = MODULE["CHUNK_SIZE"]

        self.retrieve(b"x" * size)

        chunks = [
            label for label in self.runner.calls
            if "-chunk-" in label
        ]

        self.assertEqual(len(chunks), 1)

    def test_empty_file(self):
        result = self.retrieve(b"")

        self.assertEqual(result["size"], 0)

        self.assertEqual(
            self.destination.read_bytes(),
            b"",
        )

    def test_binary_file(self):
        data = b"\x00\xff\x01\x80" * 5000

        self.retrieve(data)

        self.assertEqual(
            self.destination.read_bytes(),
            data,
        )

    def test_existing_destination(self):
        self.destination.write_bytes(b"existing")

        with self.assertRaises(ArtifactError):
            self.retrieve(b"replacement")

        self.assertEqual(
            self.destination.read_bytes(),
            b"existing",
        )

    def test_invalid_base64(self):
        with self.assertRaises(ArtifactError):
            MODULE["decode_chunk"]("!!!", 3)

    def test_truncated_chunk(self):
        with self.assertRaises(ArtifactError):
            MODULE["decode_chunk"](
                base64.b64encode(b"short").decode(),
                10,
            )

    def test_corrupted_chunk(self):
        def corrupt(label, output):
            if "-chunk-" in label:
                data = base64.b64decode(output)

                return base64.b64encode(
                    b"z" * len(data)
                ).decode()

            return output

        self.runner.transform = corrupt

        with self.assertRaises(ArtifactError):
            self.retrieve(b"original evidence")

        self.assertFalse(
            self.destination.exists()
        )

        self.assertTrue(
            self.destination.with_suffix(
                ".bin.partial"
            ).exists()
        )

    def test_remote_metadata_changed(self):
        def mutate(label, output):
            if label.endswith("metadata-final"):
                return output.replace(
                    hashlib.sha256(
                        b"evidence"
                    ).hexdigest(),
                    "0" * 64,
                )

            return output

        self.runner.transform = mutate

        with self.assertRaises(ArtifactError):
            self.retrieve(b"evidence")

        self.assertFalse(
            self.destination.exists()
        )

    def test_invalid_relative_paths(self):
        for path in (
            "",
            "../outside",
            "/absolute",
            "a/../b",
            "a//b",
            "a;command",
        ):
            with self.subTest(path=path):
                with self.assertRaises(ArtifactError):
                    MODULE["validate_relative_path"](
                        path
                    )

    def test_invalid_remote_paths(self):
        for path in (
            "relative",
            "/tmp/../outside",
            "/tmp/file;command",
        ):
            with self.subTest(path=path):
                with self.assertRaises(ArtifactError):
                    MODULE["validate_remote_path"](
                        path
                    )

    def test_invalid_metadata(self):
        for output in (
            "",
            "10",
            "invalid\n" + "a" * 64,
            "10\ninvalid",
        ):
            with self.subTest(output=output):
                with self.assertRaises(ArtifactError):
                    MODULE["parse_metadata"](output)

    def test_oversized_file(self):
        size = MODULE["MAX_FILE_SIZE"] + 1

        metadata = (
            f"{size}\n"
            + "a" * 64
            + "  file.bin\n"
        )

        with self.assertRaises(ArtifactError):
            MODULE["parse_metadata"](metadata)

    def test_invalid_chunk_ranges(self):
        for offset, size in (
            (-1, 1),
            (0, 0),
            (0, MODULE["CHUNK_SIZE"] + 1),
            (0.5, 1),
        ):
            with self.subTest(
                offset=offset, size=size
            ):
                with self.assertRaises(ArtifactError):
                    MODULE["chunk_command"](
                        str(self.source),
                        offset,
                        size,
                    )

    def test_symlink_rejected(self):
        actual = self.root / "actual.bin"
        actual.write_bytes(b"evidence")

        self.source.symlink_to(actual)

        with self.assertRaises(
            subprocess.CalledProcessError
        ):
            MODULE["retrieve_file"](
                self.runner,
                "local",
                str(self.source),
                self.destination,
                "symlink",
            )

    def test_nested_artifact_collection(self):
        remote = self.root / "remote"
        remote.mkdir()

        (remote / "gate").mkdir()

        (remote / "gate/result.json").write_text(
            '{"result":"passed"}\n'
        )

        (remote / "expected.csv").write_text(
            "example\n"
        )

        destination = self.root / "artifacts"

        results = MODULE["retrieve_client_artifacts"](
            self.runner,
            "local",
            str(remote),
            destination,
            files=(
                "gate/result.json",
                "expected.csv",
            ),
        )

        self.assertEqual(len(results), 2)

        self.assertTrue(
            (
                destination / "manifest.json"
            ).is_file()
        )

        self.assertEqual(
            (
                destination / "gate/result.json"
            ).read_bytes(),
            (
                remote / "gate/result.json"
            ).read_bytes(),
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
