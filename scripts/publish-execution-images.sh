#!/usr/bin/env bash

# Build, validate and publish the Faraday execution images.
# AWS publication requires explicit authorization.

set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
    cat <<'HELP'
Usage:
  publish-execution-images.sh --validate-only <binary>
  publish-execution-images.sh --allow-aws <binary> <manifest>

Options:
  --validate-only
      Build and validate the local execution-client image.
      Does not contact AWS.

  --allow-aws
      Build, validate and publish all three execution images.
      Requires existing ECR repositories and AWS credentials.
HELP
}

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

if [[ "${1:-}" == "--help" ]]; then
    usage
    exit 0
fi

MODE="${1:-}"

case "$MODE" in
    --validate-only)
        [[ $# -eq 2 ]] || {
            usage >&2
            exit 2
        }
        ;;
    --allow-aws)
        [[ $# -eq 3 ]] || {
            usage >&2
            exit 2
        }
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac

BINARY="$(realpath "$2")"
CLIENT_IMAGE="faraday-execution-test-client:dev"

[[ -f "$BINARY" && -x "$BINARY" ]] \
    || fail "Missing executable binary: $BINARY"

printf '\n=== Validating execution client ===\n'

"$ROOT/scripts/build-execution-client.sh" \
    "$BINARY" \
    "$CLIENT_IMAGE"

CLIENT_ID="$(
    docker image inspect \
        --format '{{.Id}}' \
        "$CLIENT_IMAGE"
)"

BINARY_SHA256="$(sha256sum "$BINARY" | awk '{print $1}')"

[[ "$CLIENT_ID" =~ ^sha256:[0-9a-f]{64}$ ]] \
    || fail "Invalid execution-client image ID"

if [[ "$MODE" == "--validate-only" ]]; then
    printf '\nPASS: local execution-client validation\n'
    printf 'Image ID: %s\n' "$CLIENT_ID"
    printf 'Binary SHA256: %s\n' "$BINARY_SHA256"
    printf 'No AWS operations performed.\n'
    exit 0
fi

MANIFEST="$(realpath -m "$3")"

export AWS_PROFILE="${AWS_PROFILE:-faraday-deploy}"
export AWS_REGION=us-east-1
export AWS_DEFAULT_REGION="$AWS_REGION"
export AWS_PAGER=""

EXPECTED_ACCOUNT="602530655537"

printf '\n=== Validating AWS identity ===\n'

ACCOUNT="$(
    aws sts get-caller-identity \
        --query Account \
        --output text
)"

[[ "$ACCOUNT" == "$EXPECTED_ACCOUNT" ]] \
    || fail "Unexpected AWS account: $ACCOUNT"

REGISTRY="${ACCOUNT}.dkr.ecr.${AWS_REGION}.amazonaws.com"

printf 'Account: %s\n' "$ACCOUNT"
printf 'Region: %s\n' "$AWS_REGION"
printf 'Profile: %s\n' "$AWS_PROFILE"

aws ecr describe-repositories \
    --repository-names \
        faraday/planck \
        faraday/maxwell \
        faraday/execution-test-client \
    --output json >/dev/null

printf '\n=== Building exchange and market-data images ===\n'

source "$ROOT/versions.env"

"$ROOT/scripts/bootstrap.sh"
"$ROOT/scripts/build.sh"

PLANCK_ID="$(
    docker image inspect \
        --format '{{.Id}}' \
        "$PLANCK_IMAGE"
)"

MAXWELL_ID="$(
    docker image inspect \
        --format '{{.Id}}' \
        "$MAXWELL_IMAGE"
)"

WORK="$(mktemp -d)"

cleanup() {
    rm -rf -- "$WORK"
}

trap cleanup EXIT

mkdir -p "$WORK/docker"

printf '\n=== Authenticating to ECR ===\n'

aws ecr get-login-password |
    docker --config "$WORK/docker" login \
        --username AWS \
        --password-stdin "$REGISTRY" >&2

publish_image() {
    local name="$1"
    local image_id="$2"
    local prefix="$3"

    local platform
    local tag
    local destination
    local digest
    local config_digest

    [[ "$image_id" =~ ^sha256:[0-9a-f]{64}$ ]] \
        || fail "Invalid image ID: $image_id"

    platform="$(
        docker image inspect \
            --format '{{.Os}}/{{.Architecture}}' \
            "$image_id"
    )"

    [[ "$platform" == "linux/amd64" ]] \
        || fail "Unexpected platform for $name: $platform"

    tag="${prefix}-${image_id#sha256:}"
    destination="${REGISTRY}/faraday/${name}:${tag}"

    printf 'Publishing %s\n' "$destination" >&2

    digest="$(
        aws ecr batch-get-image \
            --repository-name "faraday/$name" \
            --image-ids "imageTag=$tag" \
            --query 'images[0].imageId.imageDigest' \
            --output text
    )"

    if [[ "$digest" == "None" ]]; then
        docker tag "$image_id" "$destination"

        docker --config "$WORK/docker" \
            push "$destination" >&2

        digest="$(
            aws ecr describe-images \
                --repository-name "faraday/$name" \
                --image-ids "imageTag=$tag" \
                --query 'imageDetails[0].imageDigest' \
                --output text
        )"
    fi

    [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] \
        || fail "Unexpected ECR digest for $name: $digest"

    # Verify that the remote manifest references the exact
    # configuration digest of the local image.
    config_digest="$(
        aws ecr batch-get-image \
            --repository-name "faraday/$name" \
            --image-ids "imageDigest=$digest" \
            --query 'images[0].imageManifest' \
            --output text |
        python3 -c '
import json
import sys

manifest = json.load(sys.stdin)
print(manifest["config"]["digest"])
'
    )"

    [[ "$config_digest" == "$image_id" ]] \
        || fail "Remote image configuration mismatch: $name"

    printf '%s/faraday/%s@%s\n' \
        "$REGISTRY" "$name" "$digest"
}

PLANCK_REF="$(
    publish_image planck "$PLANCK_ID" "$PLANCK_REVISION"
)"

MAXWELL_REF="$(
    publish_image maxwell "$MAXWELL_ID" "$MAXWELL_REVISION"
)"

CLIENT_REF="$(
    publish_image execution-test-client "$CLIENT_ID" client
)"

mkdir -p -- "$(dirname -- "$MANIFEST")"

python3 - \
    "$MANIFEST" \
    "$PLANCK_REF" \
    "$MAXWELL_REF" \
    "$CLIENT_REF" \
    "$PLANCK_ID" \
    "$MAXWELL_ID" \
    "$CLIENT_ID" \
    "$BINARY_SHA256" \
    "$PLANCK_REVISION" \
    "$MAXWELL_REVISION" <<'PY'
from datetime import datetime, timezone
import json
from pathlib import Path
import sys
import tempfile

(
    path,
    planck,
    maxwell,
    client,
    planck_id,
    maxwell_id,
    client_id,
    binary_sha256,
    planck_revision,
    maxwell_revision,
) = sys.argv[1:]

path = Path(path)

manifest = {
    "planck": planck,
    "maxwell": maxwell,
    "execution_test_client": client,
}

provenance = {
    "created_at": datetime.now(timezone.utc).isoformat(),
    "platform": "linux/amd64",
    "images": {
        "planck": {
            "reference": planck,
            "image_id": planck_id,
            "revision": planck_revision,
        },
        "maxwell": {
            "reference": maxwell,
            "image_id": maxwell_id,
            "revision": maxwell_revision,
        },
        "execution_test_client": {
            "reference": client,
            "image_id": client_id,
            "binary_sha256": binary_sha256,
            "gated_fill_marker_verified": True,
        },
    },
}


def atomic_json(destination, payload):
    temporary = None

    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=destination.parent,
            prefix=destination.name + ".",
            delete=False,
        ) as stream:
            temporary = Path(stream.name)
            json.dump(payload, stream, indent=2)
            stream.write("\n")

        temporary.replace(destination)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


provenance_path = path.with_suffix(".provenance.json")

atomic_json(provenance_path, provenance)
atomic_json(path, manifest)

print(f"Manifest: {path}")
print(f"Provenance: {provenance_path}")
PY

printf '\nPASS: execution images published and verified\n'
