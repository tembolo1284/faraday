#!/usr/bin/env bash

# Run the complete Faraday AWS acceptance suite.
# Does not provision or destroy infrastructure.

set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

cd "$ROOT"

usage() {
    cat <<'HELP'
Usage:
  aws-acceptance-test.sh [options] <manifest.json>

Options:
  --plan
      Validate the manifest and print the execution plan.
      Default. No AWS operations.

  --allow-aws
      Execute all four acceptance scenarios against
      existing AWS infrastructure.

  --profile NAME
      AWS profile. Default: faraday-deploy.

  --help
      Display this help.
HELP
}

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

MODE="plan"
PROFILE="${AWS_PROFILE:-faraday-deploy}"
MANIFEST=""

while (( $# > 0 )); do
    case "$1" in
        --plan)
            MODE="plan"
            shift
            ;;
        --allow-aws)
            MODE="run"
            shift
            ;;
        --profile)
            (( $# >= 2 )) || fail "Missing profile"
            PROFILE="$2"
            shift 2
            ;;
        --help)
            usage
            exit 0
            ;;
        -*)
            fail "Unknown option: $1"
            ;;
        *)
            [[ -z "$MANIFEST" ]] \
                || fail "Multiple manifests supplied"

            MANIFEST="$1"
            shift
            ;;
    esac
done

[[ -n "$MANIFEST" ]] || {
    usage >&2
    exit 2
}

MANIFEST="$(realpath "$MANIFEST")"

[[ -f "$MANIFEST" ]] \
    || fail "Manifest not found: $MANIFEST"

[[ -n "$PROFILE" ]] \
    || fail "Empty AWS profile"

EXPECTED_ACCOUNT="602530655537"
REGION="us-east-1"

python3 - "$MANIFEST" "$EXPECTED_ACCOUNT" "$REGION" <<'PY'
import json
from pathlib import Path
import re
import sys

path, account, region = sys.argv[1:]

manifest = json.loads(Path(path).read_text())

expected = {
    "planck": "planck",
    "maxwell": "maxwell",
    "execution_test_client": "execution-test-client",
}

registry = (
    f"{account}.dkr.ecr.{region}.amazonaws.com"
)

if set(manifest) != set(expected):
    raise SystemExit("FAIL: unexpected manifest keys")

for key, repository in expected.items():
    pattern = (
        re.escape(f"{registry}/faraday/{repository}")
        + r"@sha256:[0-9a-f]{64}"
    )

    if not isinstance(manifest[key], str):
        raise SystemExit(f"FAIL: invalid image reference: {key}")

    if not re.fullmatch(pattern, manifest[key]):
        raise SystemExit(f"FAIL: invalid image reference: {key}")

    print(f"PASS: {key} digest verified")
PY

printf '\n=== AWS acceptance plan ===\n'

printf 'Mode: %s\n' "$MODE"
printf 'Account: %s\n' "$EXPECTED_ACCOUNT"
printf 'Region: %s\n' "$REGION"
printf 'Profile: %s\n' "$PROFILE"
printf 'Manifest: %s\n' "$MANIFEST"

printf '\nScenarios:\n'
printf '  1. live\n'
printf '  2. late-start-udp\n'
printf '  3. late-start-tcp\n'
printf '  4. gated-tcp-replay\n'

printf '\nInfrastructure lifecycle:\n'
printf '  Terraform apply: not performed\n'
printf '  Terraform destroy: not performed\n'

if [[ "$MODE" == "plan" ]]; then
    printf '\nPASS: acceptance plan validated\n'
    printf 'No AWS operations performed.\n'
    exit 0
fi

export AWS_PROFILE="$PROFILE"
export AWS_REGION="$REGION"
export AWS_DEFAULT_REGION="$REGION"
export AWS_PAGER=""

ACCOUNT="$(
    aws sts get-caller-identity \
        --query Account \
        --output text
)"

[[ "$ACCOUNT" == "$EXPECTED_ACCOUNT" ]] \
    || fail "Unexpected AWS account: $ACCOUNT"

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"

RUN_ID="$(
    python3 -c 'import uuid; print(uuid.uuid4().hex)'
)"

ARTIFACTS="$ROOT/artifacts/aws-acceptance/$STAMP-$RUN_ID"

mkdir -p "$(dirname "$ARTIFACTS")"
mkdir "$ARTIFACTS"

cp -- "$MANIFEST" "$ARTIFACTS/images.json"

MANIFEST="$ARTIFACTS/images.json"

SUMMARY="$ARTIFACTS/scenarios.tsv"

printf 'scenario\tresult\tevidence\n' > "$SUMMARY"

FINAL_RESULT="failed"
CURRENT_SCENARIO="initialization"

finish() {
    local status=$?

    trap - EXIT

    if [[ "$status" -ne 0 ]]; then
        FINAL_RESULT="failed"
    fi

    {
        printf 'result=%s\n' "$FINAL_RESULT"
        printf 'last_scenario=%s\n' "$CURRENT_SCENARIO"
        printf 'run_id=%s\n' "$RUN_ID"
    } > "$ARTIFACTS/results.env"

    printf '\n=== Acceptance summary ===\n'

    cat "$SUMMARY"

    printf '\nResult: %s\n' "$FINAL_RESULT"
    printf 'Evidence: %s\n' "$ARTIFACTS"

    printf '\nAWS infrastructure has not been destroyed.\n'
    printf 'Review evidence and perform explicit teardown.\n'

    exit "$status"
}

trap finish EXIT

run_scenario() {
    local scenario="$1"

    shift

    CURRENT_SCENARIO="$scenario"

    local evidence="$ARTIFACTS/$scenario"
    local log="$ARTIFACTS/$scenario.log"

    printf '\n========================================\n'
    printf 'Scenario: %s\n' "$scenario"
    printf '========================================\n'

    if "$@" 2>&1 | tee "$log"; then
        if [[ ! -f "$evidence/results.env" ]] ||
           ! grep -Fxq 'result=passed' \
               "$evidence/results.env"
        then
            printf '%s\tfailed\t%s\n' \
                "$scenario" "$evidence" >> "$SUMMARY"

            fail "Missing passing evidence: $scenario"
        fi

        printf '%s\tpassed\t%s\n' \
            "$scenario" "$evidence" >> "$SUMMARY"
    else
        printf '%s\tfailed\t%s\n' \
            "$scenario" "$evidence" >> "$SUMMARY"

        fail "Acceptance scenario failed: $scenario"
    fi
}

for scenario in \
    live \
    late-start-udp \
    late-start-tcp
do
    run_scenario "$scenario" \
        python3 scripts/aws-execution-test.py \
        --profile "$PROFILE" \
        --mode "$scenario" \
        "$MANIFEST" \
        "$ARTIFACTS/$scenario"
done

run_scenario gated-tcp-replay \
    python3 scripts/aws-recovery-test.py \
    --profile "$PROFILE" \
    --action run \
    --allow-aws \
    "$MANIFEST" \
    "$ARTIFACTS/gated-tcp-replay"

CURRENT_SCENARIO="complete"
FINAL_RESULT="passed"

printf '\nPASS: all four AWS acceptance scenarios\n'
