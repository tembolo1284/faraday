#!/usr/bin/env bash
# Load what the view-only desk observer on AWS needs: the two watcher images,
# the limits file and the View-only key. Prints its plan and touches nothing
# on AWS unless given --allow-aws. Creates, starts and destroys nothing.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
stop() { echo "STOP - $*"; exit 1; }
usage="usage: observer_load.sh DESK_RUN SHA256 [--allow-aws] [--replace-key]"
store="$HOME/faraday-evidence"
key=${OBSERVER_CREDENTIALS:-$HOME/desk-credentials/coinbase-aws-observer.env}
desk_key=$HOME/desk-credentials/coinbase-view.env
policy=${DESK_POLICY:-$HOME/desk-snapshots/exposure-policy.json}
region=us-east-1
secret=faraday/observer/coinbase-view-only
names=(desk-observer desk-exposure)
allow=0
replace=0
words=()
for word in "$@"; do
    case $word in
    --allow-aws) allow=1 ;;
    --replace-key) replace=1 ;;
    -*) stop "$usage" ;;
    *) words+=("$word") ;;
    esac
done
[[ ${#words[@]} == 2 && ${words[0]} =~ ^desk\.[A-Za-z0-9_-]+$ && ${words[1]} =~ ^[0-9a-f]{64}$ ]] \
    || stop "$usage"
run=${words[0]}
tag=$run

# ---------- Local checks. Nothing here reads or changes AWS. ----------
git diff --quiet || stop "unstaged Faraday changes"
./faraday verify "$run" "${words[1]}"
cmp -s <(git show :fixtures/desk.pins) "$store/$run/pins" \
    || stop "$run was not built from the current desk pins. Rerun scripts/check_desk.sh"
endpoint=${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}')}
[[ $endpoint == unix://* ]] || stop "local Docker socket required"
unset DOCKER_CONTEXT BUILDX_BUILDER DESK_OBSERVER_IMAGE DESK_EXPOSURE_IMAGE COMPOSE_PROJECT_NAME
export DOCKER_HOST=$endpoint
[[ $(docker version --format '{{.Server.Os}}/{{.Server.Arch}}') == linux/amd64 ]] \
    || stop "start the local Linux Docker engine with WSL integration"
declare -A ids refs
for name in "${names[@]}"; do
    ids[$name]=$(cat "$store/$run/$name.image.id")
    [[ $(docker image inspect --format '{{.Id}}' "faraday-$name:dev" 2> /dev/null) \
        == "${ids[$name]}" ]] \
        || stop "faraday-$name:dev is not the image of $run. Rerun scripts/check_desk.sh"
done
python3 -IB scripts/desk_credentials.py check "$key" > /dev/null \
    || stop "the AWS key file was refused"
[[ ! -e $desk_key ]] || python3 -IB scripts/desk_credentials.py distinct "$key" "$desk_key" \
    || stop "the AWS host needs a key of its own"
[[ -f $policy ]] || stop "limits file not found at $policy"
mkdir -p "$store/work"
work=$(mktemp -d "$store/work/observer-load.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
# An image that does not know every field of the limits file refuses the whole
# file. Find that out here, on the paper fixture, and not on the host.
cp -r "$store/$run/docker/snapshot" "$work/snapshot"
DESK_UID=$(id -u) DESK_GID=$(id -g) DESK_SNAPSHOT="$work/snapshot" DESK_POLICY="$policy" \
    docker compose -f compose.desk.yaml run --rm -T desk-exposure \
    publish /snapshot /policy/exposure-policy.json --portfolio \
    < /dev/null > "$work/limits.log" 2>&1 \
    || { tail -n 2 "$work/limits.log"; stop "the exposure image of $run refuses $policy"; }
grep -q ', value ' "$work/limits.log" || stop "the exposure image of $run states no value"
echo "Images are those of $run, the key file holds one View-only key,"
echo "and the exposure image accepts the limits file."

echo "Plan for the view-only desk observer in $region:"
echo "  1. push faraday-desk-observer:dev as faraday/desk-observer:$tag"
echo "  2. push faraday-desk-exposure:dev as faraday/desk-exposure:$tag"
echo "  3. upload the limits file as config/exposure-policy.json"
echo "  4. upload config/observer-release.json, naming both images by digest"
echo "  5. load the key in $key into the secret $secret"
if [[ $allow == 0 ]]; then
    echo "PLAN ONLY. Nothing on AWS was read or changed. Add --allow-aws to carry it out."
    exit 0
fi

# ---------- Read AWS. Still no change. ----------
export AWS_PROFILE=${AWS_PROFILE:-faraday-deploy} AWS_REGION=$region AWS_DEFAULT_REGION=$region
export AWS_PAGER=""
account=$(aws sts get-caller-identity --query Account --output text 2> /dev/null) \
    || stop "not signed in. Run: aws sso login --profile $AWS_PROFILE --use-device-code"
[[ $account =~ ^[0-9]{12}$ ]] || stop "unexpected account"
registry=$account.dkr.ecr.$region.amazonaws.com
absent() { stop "the observer stack is not on AWS yet ($1 not found). Nothing was changed."; }
found=$(aws ecr describe-repositories \
    --repository-names faraday/desk-exposure faraday/desk-observer --output text \
    --query 'sort_by(repositories, &repositoryName)[].[repositoryName, imageTagMutability]' \
    2> /dev/null) || absent "image repositories"
[[ $found == $'faraday/desk-exposure\tIMMUTABLE\nfaraday/desk-observer\tIMMUTABLE' ]] \
    || stop "the image repositories are not as the observer stack creates them"
bucket=$(aws s3api list-buckets --output text \
    --query 'Buckets[?starts_with(Name, `faraday-observer-snapshot-`)].Name')
[[ $bucket =~ ^faraday-observer-snapshot-[a-z0-9]+$ ]] || absent "snapshot bucket"
aws secretsmanager describe-secret --secret-id "$secret" --output json \
    > "$work/secret.json" 2> /dev/null || absent "secret"
loaded=$(python3 -IB -c 'import json, sys
stages = json.load(open(sys.argv[1])).get("VersionIdsToStages") or {}
print(sum("AWSCURRENT" in labels for labels in stages.values()))' "$work/secret.json")
[[ $loaded == [01] ]] || stop "unexpected secret versions"
echo "Found the two repositories, the bucket $bucket and the secret."

# ---------- Images. A tag there can never be replaced. ----------
remote() { # name: the digest the tag has in the registry, if it has one
    aws ecr describe-images --repository-name "faraday/$1" --image-ids imageTag="$tag" \
        --query 'imageDetails[0].imageDigest' --output text 2> /dev/null || true
}
same() { # name, digest: the registry holds the local image under that digest
    [[ $2 == "${ids[$1]}" ]] && return 0
    docker image inspect --format '{{join .RepoDigests "\n"}}' "faraday-$1:dev" \
        | grep -qxF "$registry/faraday/$1@$2" && return 0
    aws ecr batch-get-image --repository-name "faraday/$1" --image-ids imageDigest="$2" \
        --query 'images[0].imageManifest' --output text | python3 -IB -c 'import json, sys
sys.exit(json.load(sys.stdin).get("config", {}).get("digest") != sys.argv[1])' "${ids[$1]}"
}
mkdir "$work/docker"
signed_in=0
for name in "${names[@]}"; do
    digest=$(remote "$name")
    if [[ $digest == sha256:* ]]; then
        same "$name" "$digest" || stop "faraday/$name:$tag already holds a different image." \
            "Build a new run with scripts/check_desk.sh and load that"
        echo "faraday/$name:$tag is already there"
    else
        if [[ $signed_in == 0 ]]; then
            # A registry token of twelve hours, kept in a directory removed on exit.
            aws ecr get-login-password | DOCKER_CONFIG="$work/docker" docker login \
                --username AWS --password-stdin "$registry" > /dev/null 2>&1 \
                || stop "registry sign-in failed"
            signed_in=1
        fi
        docker tag "faraday-$name:dev" "$registry/faraday/$name:$tag"
        DOCKER_CONFIG="$work/docker" docker push --quiet "$registry/faraday/$name:$tag" \
            > /dev/null || stop "push of faraday/$name:$tag failed"
        digest=$(remote "$name")
        [[ $digest == sha256:* ]] && same "$name" "$digest" \
            || stop "faraday/$name:$tag in the registry is not the local image"
        echo "Pushed faraday/$name:$tag"
    fi
    refs[$name]=$registry/faraday/$name@$digest
done

# ---------- Limits file and release file, each read back. ----------
upload() { # local file, key under config/
    aws s3api put-object --bucket "$bucket" --key "config/$2" --body "$1" \
        --content-type application/json > /dev/null || stop "upload of config/$2 failed"
    aws s3api get-object --bucket "$bucket" --key "config/$2" "$work/back" > /dev/null \
        && cmp -s "$1" "$work/back" || stop "config/$2 in the bucket is not the local file"
    echo "Uploaded config/$2"
}
upload "$policy" exposure-policy.json
python3 -IB - "$run" "${words[1]}" "$store/$run/pins" "$policy" "$tag" \
    "${refs[desk-observer]}" "${refs[desk-exposure]}" > "$work/release.json" <<'PY'
import hashlib, json, sys
from pathlib import Path
run, evidence, pins, limits, tag, observer, exposure = sys.argv[1:]
release = {
    "schema": "faraday-observer-release-v1",
    "desk_run": run,
    "desk_evidence_sha256": evidence,
    "pins": dict(row.split() for row in Path(pins).read_text().splitlines()),
    "tag": tag,
    "images": {"desk-observer": observer, "desk-exposure": exposure},
    "limits_sha256": hashlib.sha256(Path(limits).read_bytes()).hexdigest(),
}
print(json.dumps(release, indent=2, sort_keys=True))
PY
upload "$work/release.json" observer-release.json

# ---------- The key, last. Its value is never printed and never in the bucket. ----------
if [[ $loaded == 0 || $replace == 1 ]]; then
    aws secretsmanager put-secret-value --secret-id "$secret" --secret-string "file://$key" \
        --query VersionId --output text > /dev/null || stop "could not load the key"
    echo "Loaded the View-only key into $secret"
else
    echo "$secret already holds a key, left as it is. --replace-key loads the file again"
fi
echo "LOADED for $run. Nothing was started."
echo "  ${refs[desk-observer]}"
echo "  ${refs[desk-exposure]}"
