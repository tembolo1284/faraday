#!/usr/bin/env python3
"""Independently verify standalone recovery gate evidence."""

import argparse
import json
from pathlib import Path
import sys


class VerificationError(RuntimeError):
    """Recovery evidence did not satisfy the invariants."""


def require_integer(data, key, minimum=0):
    value = data.get(key)

    if type(value) is not int or value < minimum:
        raise VerificationError(
            f"{key}: expected integer >= {minimum}, "
            f"got {value!r}"
        )

    return value


def require_equal(data, key, expected):
    value = data.get(key)

    if type(value) is not type(expected) or value != expected:
        raise VerificationError(
            f"{key}: expected {expected!r}, got {value!r}"
        )

    return value


def verify(
    evidence,
    mode,
    expected_rows=1,
    expected_events=1,
    expected_checkpoint=None,
):
    if mode not in ("replay", "concurrent-book"):
        raise VerificationError(
            f"Unsupported verification mode: {mode}"
        )

    if expected_rows < 0 or expected_events < 1:
        raise VerificationError(
            "Invalid expected row or event count"
        )

    require_equal(evidence, "mode", mode)
    require_equal(evidence, "errors", [])

    checkpoint = require_integer(
        evidence, "checkpoint", minimum=1
    )

    if expected_checkpoint is not None:
        require_equal(
            evidence, "checkpoint", expected_checkpoint
        )

    require_equal(
        evidence, "snapshot_rows", expected_rows
    )

    require_equal(
        evidence, "snapshots_held", 1
    )

    require_equal(
        evidence, "snapshots_released", 1
    )

    require_integer(
        evidence,
        "heartbeats_forwarded",
        minimum=1,
    )

    watermark = require_integer(
        evidence,
        "watermark_sequence",
        minimum=checkpoint + expected_events + 1,
    )

    if mode == "replay":
        require_equal(
            evidence, "dropped", expected_events
        )

        require_equal(
            evidence, "forwarded", 0
        )

        require_integer(
            evidence,
            "replay_requests",
            minimum=1,
        )

        require_equal(
            evidence,
            "replayed_events",
            expected_events,
        )

    else:
        require_equal(
            evidence, "dropped", 0
        )

        require_equal(
            evidence, "forwarded", expected_events
        )

        require_equal(
            evidence, "replay_requests", 0
        )

        require_equal(
            evidence, "replayed_events", 0
        )

    return {
        "mode": mode,
        "checkpoint": checkpoint,
        "snapshot_rows": expected_rows,
        "watermark_sequence": watermark,
        "dropped": evidence["dropped"],
        "forwarded": evidence["forwarded"],
        "replay_requests": evidence["replay_requests"],
        "replayed_events": evidence["replayed_events"],
        "result": "passed",
    }


def main():
    parser = argparse.ArgumentParser(
        description=__doc__
    )

    parser.add_argument(
        "evidence",
        type=Path,
        help="Path to gate-final.json",
    )

    parser.add_argument(
        "--mode",
        choices=("replay", "concurrent-book"),
        required=True,
    )

    parser.add_argument(
        "--expected-rows",
        type=int,
        default=1,
    )

    parser.add_argument(
        "--expected-events",
        type=int,
        default=1,
    )

    parser.add_argument(
        "--expected-checkpoint",
        type=int,
    )

    parser.add_argument(
        "--output",
        type=Path,
        help="Optional verified JSON output",
    )

    args = parser.parse_args()

    try:
        evidence = json.loads(
            args.evidence.read_text()
        )

        if not isinstance(evidence, dict):
            raise VerificationError(
                "Evidence must be a JSON object"
            )

        result = verify(
            evidence,
            args.mode,
            args.expected_rows,
            args.expected_events,
            args.expected_checkpoint,
        )

        output = json.dumps(
            result, indent=2
        ) + "\n"

        if args.output:
            args.output.write_text(output)

        print(output, end="")

    except (
        OSError,
        ValueError,
        VerificationError,
    ) as error:

        print(
            f"FAIL: {error}",
            file=sys.stderr,
        )

        return 1

    return 0


if __name__ == "__main__":
    sys.exit(main())
