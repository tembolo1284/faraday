#!/usr/bin/env bash
# Exercise scripts/observer_load.sh against stand-ins for AWS and the registry.
# The images, the key file and the limits file are the real local ones.
# Nothing here can reach AWS: the stand-in is the only aws on the path and
# the AWS settings point at empty files.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
stop() { echo "STOP - $*"; exit 1; }
[[ $# == 2 ]] || stop "usage: check_observer_load.sh DESK_RUN SHA256"
key=${OBSERVER_CREDENTIALS:-$HOME/desk-credentials/coinbase-aws-observer.env}
desk_key=$HOME/desk-credentials/coinbase-view.env
policy=${DESK_POLICY:-$HOME/desk-snapshots/exposure-policy.json}
registry=000000000000.dkr.ecr.us-east-1.amazonaws.com
mkdir -p "$HOME/faraday-evidence/work"
box=$(mktemp -d "$HOME/faraday-evidence/work/observer-check.XXXXXXXX")
cloud="$box/cloud"
mkdir -p "$box/bin" "$cloud"
: > "$box/none"
: > "$cloud/calls"
real=$(command -v docker) || stop "docker not found"
tags=("$registry/faraday/desk-observer:$1" "$registry/faraday/desk-exposure:$1")
trap 'docker image rm "${tags[@]}" > /dev/null 2>&1 || true; rm -rf -- "$box"' EXIT

cat > "$box/bin/aws" <<'AWS'
#!/usr/bin/env bash
# Stand-in for the AWS command line. Keeps its state in files and logs every call.
set -euo pipefail
cloud=$(dirname "$0")/../cloud
echo "$1 $2" >> "$cloud/calls"
value() { # option name: the argument that follows it
    local seen=0 word
    for word in "${arguments[@]}"; do
        [[ $seen == 1 ]] && { echo "$word"; return; }
        [[ $word == "$1" ]] && seen=1
    done
    return 1
}
arguments=("$@")
stack() { [[ -e $cloud/stack ]] || exit 254; }
case "$1 $2" in
"sts get-caller-identity") echo 000000000000 ;;
"ecr describe-repositories")
    stack
    printf 'faraday/desk-exposure\tIMMUTABLE\nfaraday/desk-observer\tIMMUTABLE\n' ;;
"s3api list-buckets") [[ ! -e $cloud/stack ]] || echo faraday-observer-snapshot-standin0001 ;;
"secretsmanager describe-secret")
    stack
    if [[ -e $cloud/secret ]]; then
        echo '{"Name": "standin", "VersionIdsToStages": {"v1": ["AWSCURRENT"]}}'
    else
        echo '{"Name": "standin"}'
    fi ;;
"ecr describe-images")
    image=$cloud/ecr/$(value --repository-name)/$(value --image-ids | sed 's/^imageTag=//')
    [[ -e $image ]] || exit 254
    cut -d' ' -f1 "$image" ;;
"ecr batch-get-image")
    digest=$(value --image-ids | sed 's/^imageDigest=//')
    config=$(grep -h "^$digest " "$cloud/ecr/$(value --repository-name)"/* | cut -d' ' -f2)
    echo "{\"schemaVersion\": 2, \"config\": {\"digest\": \"$config\"}}" ;;
"ecr get-login-password") echo stand-in-token ;;
"s3api put-object")
    [[ $(value --bucket) == faraday-observer-snapshot-standin0001 ]]
    mkdir -p "$cloud/s3/$(dirname "$(value --key)")"
    cp "$(value --body)" "$cloud/s3/$(value --key)" ;;
"s3api get-object")
    cp "$cloud/s3/$(value --key)" "${arguments[-1]}" ;;
"secretsmanager put-secret-value")
    [[ $(value --secret-id) == faraday/observer/coinbase-view-only ]]
    file=$(value --secret-string)
    [[ $file == file://* ]]
    # Only a digest of the file is kept, to show which file was loaded.
    sha256sum < "${file#file://}" | cut -d' ' -f1 > "$cloud/secret" ;;
*) echo "stand-in aws: unexpected call $1 $2" >&2; exit 64 ;;
esac
AWS

cat > "$box/bin/docker" <<DOCKER
#!/usr/bin/env bash
# Stand-in for the registry side of Docker. Everything else is the real Docker.
set -euo pipefail
cloud=$cloud
# The registry token must go to the loader's own working directory.
private() { [[ \${DOCKER_CONFIG:-} == "\$HOME"/faraday-evidence/work/observer-load.*/docker ]]; }
case "\$1" in
login)
    private
    [[ "\$*" == *" $registry" ]]
    [[ \$(cat) == stand-in-token ]]
    touch "\$cloud/signed-in" ;;
push)
    private
    [[ -e \$cloud/signed-in ]]
    reference=\${*: -1}
    [[ \$reference == $registry/faraday/desk-*:desk.* ]]
    id=\$("$real" image inspect --format '{{.Id}}' "\$reference")
    path=\${reference#$registry/}
    mkdir -p "\$cloud/ecr/\${path%:*}"
    echo "sha256:\$(printf '%s' "\$id" | sha256sum | cut -d' ' -f1) \$id" \\
        > "\$cloud/ecr/\${path%:*}/\${path##*:}" ;;
*) exec "$real" "\$@" ;;
esac
DOCKER
chmod 700 "$box/bin/aws" "$box/bin/docker"

load() { # the loader with the stand-ins in front, every line it prints kept in the box
    local status=0
    env PATH="$box/bin:$PATH" AWS_PROFILE=standin AWS_CONFIG_FILE="$box/none" \
        AWS_SHARED_CREDENTIALS_FILE="$box/none" bash scripts/observer_load.sh "$@" \
        > "$box/out" 2>&1 || status=$?
    cat "$box/out" >> "$box/all"
    return "$status"
}
[[ $(PATH="$box/bin:$PATH" command -v aws) == "$box/bin/aws" ]] || stop "stand-in not in front"
calls() { grep -c "${1:-.}" "$cloud/calls" || true; }
says() { grep -qF -- "$1" "$box/out" || { cat "$box/out"; stop "expected: $1"; }; }
refused() { # label, text, then the loader's arguments: it stops and changes nothing
    local label=$1 text=$2
    shift 2
    if load "$@"; then cat "$box/out"; stop "$label was not refused"; fi
    says "$text"
    [[ $(calls 'put\|get-login') == "$puts" ]] || stop "$label changed something"
    echo "  refused: $label"
}
puts=0

echo "1 of 6 | plan only: local checks, then no call to AWS at all"
load "$@" || { cat "$box/out"; stop "the plan failed"; }
says "PLAN ONLY"
grep -E '^(Images|and the|Plan|  [1-5]\.)' "$box/out"
[[ $(calls) == 0 ]] || stop "the plan called AWS"

echo "2 of 6 | allowed, but the stack does not exist: stops after reading"
refused "a load with no stack" "not on AWS yet" "$@" --allow-aws
[[ ! -e $cloud/ecr && ! -e $cloud/s3 && ! -e $cloud/secret ]] || stop "something was written"

echo "3 of 6 | a first load"
touch "$cloud/stack"
load "$@" --allow-aws || { cat "$box/out"; stop "the load failed"; }
says "LOADED for $1"
store="$HOME/faraday-evidence/$1"
for name in desk-observer desk-exposure; do
    [[ $(cut -d' ' -f2 "$cloud/ecr/faraday/$name/$1") == "$(cat "$store/$name.image.id")" ]] \
        || stop "$name in the registry is not the image of $1"
done
cmp -s "$policy" "$cloud/s3/config/exposure-policy.json" || stop "limits file differs"
python3 -IB - "$cloud" "$1" "$2" "$policy" "$registry" <<'PY' || stop "release file"
import hashlib, json, sys
from pathlib import Path
cloud, run, evidence, limits, registry = sys.argv[1:]
release = json.loads(Path(cloud, "s3/config/observer-release.json").read_text())
assert release["schema"] == "faraday-observer-release-v1" and release["tag"] == run
assert (release["desk_run"], release["desk_evidence_sha256"]) == (run, evidence)
assert sorted(release["pins"]) == ["pauli", "planck", "riskrt"]
assert release["limits_sha256"] == hashlib.sha256(Path(limits).read_bytes()).hexdigest()
for name, reference in release["images"].items():
    digest = Path(cloud, "ecr/faraday", name, run).read_text().split()[0]
    assert reference == f"{registry}/faraday/{name}@{digest}", reference
assert sorted(release["images"]) == ["desk-exposure", "desk-observer"]
print("  release file names both images by digest, the pins and the limits file")
PY
[[ $(cat "$cloud/secret") == "$(sha256sum < "$key" | cut -d' ' -f1)" ]] \
    || stop "the secret was not loaded from $key"
[[ $(calls 'ecr get-login-password') == 1 && $(calls 'secretsmanager put-secret-value') == 1 \
    && $(calls 's3api put-object') == 2 ]] || stop "unexpected calls"
puts=$(calls 'put\|get-login')
echo "  two images pushed, two files uploaded and read back, one key loaded"

echo "4 of 6 | a second load changes no image and leaves the key alone"
load "$@" --allow-aws || { cat "$box/out"; stop "the second load failed"; }
says "faraday/desk-observer:$1 is already there"
says "faraday/desk-exposure:$1 is already there"
says "already holds a key, left as it is"
[[ $(calls 'ecr get-login-password') == 1 && $(calls 'secretsmanager put-secret-value') == 1 ]] \
    || stop "the second load pushed or loaded again"
load "$@" --allow-aws --replace-key && says "Loaded the View-only key" \
    && [[ $(calls 'secretsmanager put-secret-value') == 2 ]] || stop "--replace-key"
puts=$(calls 'put\|get-login')
echo "  nothing pushed twice, and the key only replaced when asked"

echo "5 of 6 | a tag that holds another image is never replaced"
image="$cloud/ecr/faraday/desk-observer/$1"
cp "$image" "$box/keep"
echo "$(cut -d' ' -f1 "$image") sha256:$(printf other | sha256sum | cut -d' ' -f1)" > "$image"
refused "a different image under the same tag" "already holds a different image" \
    "$@" --allow-aws
cp "$box/keep" "$image"

echo "6 of 6 | bad inputs stop before AWS is read"
before=$(calls)
sed 's/"max_age_seconds"/"not_a_field": 1, "max_age_seconds"/' "$policy" > "$box/limits.json"
grep -q not_a_field "$box/limits.json" || stop "could not build the bad limits file"
DESK_POLICY="$box/limits.json" refused "a limits file the image does not know" \
    "refuses $box/limits.json" "$@" --allow-aws
printf 'COINBASE_API_KEY_NAME=standin\nCOINBASE_API_SECRET=%s\n%s\n' \
    "$(head -c 32 /dev/zero | base64)" "COINBASE_TRADING_API_KEY_NAME=standin" > "$box/both.env"
OBSERVER_CREDENTIALS="$box/both.env" refused "a key file that names a trading key" \
    "COINBASE_TRADING_API_KEY_NAME" "$@" --allow-aws
if [[ -e $desk_key ]]; then
    OBSERVER_CREDENTIALS="$desk_key" refused "the local desk's own key" \
        "hold the same key" "$@" --allow-aws
fi
[[ $(calls) == "$before" ]] || stop "a bad input reached AWS"

python3 -IB scripts/desk_service.py --scan "$key" "$box" || stop "key material check failed"
[[ ! -e $desk_key ]] || python3 -IB scripts/desk_service.py --scan "$desk_key" "$box" \
    || stop "key material check failed"
echo "No key material in anything the loader printed or the stand-ins kept"
echo "PASS the loader against stand-ins. AWS was not contacted."
