#!/usr/bin/env python3
"""Bounded and checksum-verified SSM artifact retrieval."""

import argparse
import base64
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import shlex
import sys


CHUNK_SIZE = 8192
MAX_FILE_SIZE = 16 * 1024 * 1024

CLIENT_FILES = (
    "client-result.json",
    "expected.csv",
    "gate-verified.json",
    "gate/gate-final.json",
    "controller/controller.json",
    "controller/expected.csv",
    "exchange/ferrumdesk-expected.csv",
    "exchange/ferrumdesk-fill.csv",
    "ferrumdesk.log",
    "controller.log",
    "gate.log",
    "verifier.log",
)


class ArtifactError(RuntimeError):
    """Remote evidence retrieval failed."""


def validate_relative_path(value):
    path = PurePosixPath(value)

    if (
        not value
        or path.is_absolute()
        or ".." in path.parts
        or str(path) != value
        or not re.fullmatch(
            r"[a-zA-Z0-9_./-]+",
            value,
        )
    ):
        raise ArtifactError(
            f"Invalid artifact path: {value!r}"
        )

    return path


def validate_remote_path(value):
    path = PurePosixPath(value)

    if (
        not path.is_absolute()
        or ".." in path.parts
        or str(path) != value
        or not re.fullmatch(
            r"[a-zA-Z0-9_./-]+",
            value,
        )
    ):
        raise ArtifactError(
            f"Invalid remote path: {value!r}"
        )

    return value


def metadata_command(remote_path):
    path = shlex.quote(
        validate_remote_path(remote_path)
    )

    return "\n".join([
        f"test -f {path}",
        f"test ! -L {path}",
        f"stat -c '%s' {path}",
        f"sha256sum {path}",
    ])


def parse_metadata(output):
    lines = output.strip().splitlines()

    if len(lines) != 2:
        raise ArtifactError(
            "Invalid remote metadata"
        )

    if not re.fullmatch(
        r"[0-9]+", lines[0]
    ):
        raise ArtifactError(
            "Invalid remote file size"
        )

    size = int(lines[0])

    if size > MAX_FILE_SIZE:
        raise ArtifactError(
            f"Remote file exceeds size limit: {size}"
        )

    fields = lines[1].split()

    if (
        not fields
        or not re.fullmatch(
            r"[0-9a-f]{64}",
            fields[0],
        )
    ):
        raise ArtifactError(
            "Invalid remote SHA-256 digest"
        )

    return size, fields[0]


def chunk_command(remote_path, offset, size):
    path = shlex.quote(
        validate_remote_path(remote_path)
    )

    if (
        type(offset) is not int
        or type(size) is not int
        or offset < 0
        or not 1 <= size <= CHUNK_SIZE
    ):
        raise ArtifactError(
            "Invalid chunk range"
        )

    return "\n".join([
        "set -o pipefail",
        (
            f"dd if={path} "
            f"iflag=skip_bytes,count_bytes "
            f"skip={offset} count={size} "
            "status=none | base64 -w 0"
        ),
        "printf '\\n'",
    ])


def decode_chunk(output, expected_size):
    try:
        data = base64.b64decode(
            output.strip(),
            validate=True,
        )

    except ValueError as error:
        raise ArtifactError(
            "Invalid base64 chunk"
        ) from error

    if len(data) != expected_size:
        raise ArtifactError(
            f"Chunk length mismatch: "
            f"expected {expected_size}, "
            f"received {len(data)}"
        )

    return data


def retrieve_file(
    runner,
    instance,
    remote_path,
    destination,
    label,
):
    destination = Path(destination)

    if destination.exists():
        raise ArtifactError(
            f"Destination already exists: "
            f"{destination}"
        )

    metadata = runner.remote(
        instance,
        f"{label}-metadata",
        metadata_command(remote_path),
    )

    size, expected_digest = parse_metadata(
        metadata
    )

    destination.parent.mkdir(
        parents=True,
        exist_ok=True,
    )

    temporary = destination.with_suffix(
        destination.suffix + ".partial"
    )

    digest = hashlib.sha256()
    offset = 0

    with temporary.open("xb") as output:
        while offset < size:
            count = min(
                CHUNK_SIZE,
                size - offset,
            )

            encoded = runner.remote(
                instance,
                f"{label}-chunk-{offset}",
                chunk_command(
                    remote_path,
                    offset,
                    count,
                ),
            )

            data = decode_chunk(
                encoded,
                count,
            )

            output.write(data)
            digest.update(data)

            offset += len(data)

    actual_digest = digest.hexdigest()

    if actual_digest != expected_digest:
        raise ArtifactError(
            f"SHA-256 mismatch: {remote_path}"
        )

    # Ensure the remote source did not change
    # during the retrieval operation.
    final_metadata = runner.remote(
        instance,
        f"{label}-metadata-final",
        metadata_command(remote_path),
    )

    if parse_metadata(final_metadata) != (
        size, expected_digest
    ):
        raise ArtifactError(
            f"Remote file changed during retrieval: "
            f"{remote_path}"
        )

    temporary.replace(destination)

    return {
        "remote_path": remote_path,
        "local_path": str(destination),
        "size": size,
        "sha256": actual_digest,
    }


def retrieve_client_artifacts(
    runner,
    instance,
    remote_directory,
    destination,
    files=CLIENT_FILES,
):
    validate_remote_path(remote_directory)

    destination = Path(destination)

    results = []

    for name in files:
        relative = validate_relative_path(
            name
        )

        label = (
            "artifact-client-"
            + name.replace("/", "-")
        )

        result = retrieve_file(
            runner,
            instance,
            (
                remote_directory
                + "/"
                + str(relative)
            ),
            destination / relative,
            label,
        )

        results.append(result)

    manifest = destination / "manifest.json"

    manifest.write_text(
        json.dumps(results, indent=2) + "\n"
    )

    return results


def main():
    parser = argparse.ArgumentParser(
        description=__doc__
    )

    parser.add_argument(
        "--limits",
        action="store_true",
        help="Print artifact transfer limits",
    )

    args = parser.parse_args()

    if args.limits:
        print(json.dumps({
            "chunk_size": CHUNK_SIZE,
            "maximum_file_size": MAX_FILE_SIZE,
            "client_files": CLIENT_FILES,
        }, indent=2))

    return 0


if __name__ == "__main__":
    sys.exit(main())
