#!/usr/bin/env bash

# Build and validate the local Ferrumdesk execution image.
# This script does not contact AWS.

set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

BINARY="${1:-$HOME/rust-workspace/ferrumdesk/target/faraday/planck-live-linux-amd64}"

IMAGE="${2:-faraday-execution-test-client:dev}"

WORK="$(mktemp -d)"
CONTAINER=""

cleanup() {
    if [[ -n "$CONTAINER" ]]; then
        docker rm "$CONTAINER" >/dev/null 2>&1 || true
    fi

    rm -rf -- "$WORK"
}

trap cleanup EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

[[ -f "$BINARY" ]] || fail \
    "Execution binary not found: $BINARY"

[[ -x "$BINARY" ]] || fail \
    "Execution binary is not executable"

printf '\n=== Source executable ===\n'

file "$BINARY"

sha256sum "$BINARY"

printf '\n=== Checking gated-fill support ===\n'

if ! grep -aF 'PLANCK_TEST_FILL_GATE' \
    "$BINARY" >/dev/null
then
    fail "Execution binary lacks gated-fill support"
fi

printf 'PASS: gated-fill marker present\n'

mkdir -p "$WORK/context"

install -m 0555 \
    "$BINARY" \
    "$WORK/context/planck-live-linux-amd64"

printf '\n=== Building execution-client image ===\n'

docker build \
    --platform linux/amd64 \
    --file "$ROOT/docker/execution-test-client.Dockerfile" \
    --tag "$IMAGE" \
    "$WORK/context"

printf '\n=== Validating image architecture ===\n'

architecture="$(
    docker image inspect "$IMAGE" \
        --format '{{.Architecture}}'
)"

[[ "$architecture" == amd64 ]] || fail \
    "Unexpected architecture: $architecture"

printf 'PASS: AMD64 architecture\n'

printf '\n=== Validating test entrypoint ===\n'

tests="$(
    docker run \
        --rm \
        --pull=never \
        --network none \
        "$IMAGE" \
        --list
)"

printf '%s\n' "$tests"

grep -Fxq \
    'live_two_client_partial_fill: test' \
    <<< "$tests" || fail \
    "Required execution test missing"

printf '\n=== Verifying packaged executable ===\n'

CONTAINER="$(docker create "$IMAGE")"

docker cp \
    "$CONTAINER:/planck-live" \
    "$WORK/packaged-planck-live"

cmp -s "$BINARY" "$WORK/packaged-planck-live" \
    || fail "Packaged executable differs from source"

grep -aF 'PLANCK_TEST_FILL_GATE' \
    "$WORK/packaged-planck-live" >/dev/null \
    || fail "Packaged executable lacks gated-fill support"

printf 'PASS: packaged executable matches source\n'

printf '\n=== Image identity ===\n'

docker image inspect "$IMAGE" \
    --format 'ID={{.Id}} Architecture={{.Architecture}} User={{.Config.User}} Entrypoint={{json .Config.Entrypoint}}'

printf '\n=== Executable checksums ===\n'

sha256sum \
    "$BINARY" \
    "$WORK/packaged-planck-live"

printf '\nPASS: execution-client image built and verified\n'
