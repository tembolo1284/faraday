#!/usr/bin/env bash
# Build and publish the three images for the AWS execution test.
set -euo pipefail

if (( $# != 2 )); then
    printf 'Usage: %s <planck-live-linux-amd64> <output-manifest.json>\n' "$0" >&2
    exit 2
fi

binary="$1"
manifest="$2"
root_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
export AWS_PROFILE="${AWS_PROFILE:-faraday-deploy}"
export AWS_REGION=us-east-1 AWS_PAGER=""

[[ -f "$binary" && -x "$binary" ]] || {
    printf 'Missing executable test binary: %s\n' "$binary" >&2
    exit 1
}

account="$(aws sts get-caller-identity --query Account --output text)"
[[ "$account" == 602530655537 ]] || {
    printf 'Unexpected AWS account: %s\n' "$account" >&2
    exit 1
}
registry="${account}.dkr.ecr.${AWS_REGION}.amazonaws.com"

aws ecr describe-repositories \
    --repository-names faraday/planck faraday/maxwell faraday/execution-test-client \
    --output json >/dev/null

source "${root_dir}/versions.env"
"${root_dir}/scripts/bootstrap.sh"
"${root_dir}/scripts/build.sh"

work_dir="$(mktemp -d)"
trap 'rm -rf -- "$work_dir"' EXIT
mkdir -p "$work_dir/context" "$work_dir/docker"
install -m 0555 -- "$binary" "$work_dir/context/planck-live-linux-amd64"

client_image=faraday-execution-test-client:dev
docker build --platform linux/amd64 \
    --file "${root_dir}/docker/execution-test-client.Dockerfile" \
    --tag "$client_image" "$work_dir/context"

tests="$(docker run --rm --network none "$client_image" --list)"
grep -Fxq 'live_two_client_partial_fill: test' <<<"$tests"

aws ecr get-login-password |
    docker --config "$work_dir/docker" login \
        --username AWS --password-stdin "$registry" >&2

publish_image() {
    local name="$1" image="$2" prefix="$3"
    local platform image_id tag destination digest

    platform="$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$image")"
    if [[ "$platform" != linux/amd64 ]]; then
        printf 'Expected linux/amd64 for %s, got %s\n' "$image" "$platform" >&2
        return 1
    fi

    image_id="$(docker image inspect --format '{{.Id}}' "$image")"
    tag="${prefix}-${image_id#sha256:}"
    destination="${registry}/faraday/${name}:${tag}"

    digest="$(aws ecr batch-get-image --repository-name "faraday/$name" \
        --image-ids "imageTag=$tag" --query 'images[0].imageId.imageDigest' \
        --output text)"

    if [[ "$digest" == None ]]; then
        docker tag "$image" "$destination"
        docker --config "$work_dir/docker" push "$destination" >&2
        digest="$(aws ecr describe-images --repository-name "faraday/$name" \
            --image-ids "imageTag=$tag" --query 'imageDetails[0].imageDigest' \
            --output text)"
    fi

    if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
        printf 'Unexpected ECR digest for %s: %s\n' "$name" "$digest" >&2
        return 1
    fi
    printf '%s/faraday/%s@%s\n' "$registry" "$name" "$digest"
}

planck_ref="$(publish_image planck "$PLANCK_IMAGE" "$PLANCK_REVISION")"
maxwell_ref="$(publish_image maxwell "$MAXWELL_IMAGE" "$MAXWELL_REVISION")"
client_ref="$(publish_image execution-test-client "$client_image" client)"

mkdir -p -- "$(dirname -- "$manifest")"
python3 - "$manifest" "$planck_ref" "$maxwell_ref" "$client_ref" <<'PY'
import json
import sys
from pathlib import Path

path, planck, maxwell, client = sys.argv[1:]
payload = {"planck": planck, "maxwell": maxwell, "execution_test_client": client}
Path(path).write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
print(f"Wrote {path}")
PY
