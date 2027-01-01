#!/bin/bash
# The view-only desk observer on its AWS host. Run as root.
# usage: observer-host.sh start|status|stop|upload BUCKET
#
# This file is a template. scripts/observer_host.sh render fills in the seven
# values below from the reviewed compose files, so the containers here are the
# ones those files define. The images come from the release file in the bucket.
set -euo pipefail
umask 077
root=@ROOT@
owner=@OWNER@
seconds=@SECONDS@
observer_options=(@OBSERVER_OPTIONS@)
observer_command=(@OBSERVER_COMMAND@)
exposure_options=(@EXPOSURE_OPTIONS@)
exposure_command=(@EXPOSURE_COMMAND@)

region=us-east-1
secret=faraday/observer/coinbase-view-only
unit=faraday-observer-upload
self=$root/observer-host.sh
key=$root/credentials/coinbase.env
limits=$root/config/exposure-policy.json
names=(desk-observer desk-exposure)
files=(DESK_SNAPSHOT pauli/coinbase-accounts.json pauli/coinbase-marks.json
    pauli/coinbase-history.json riskrt/crypto-exposure.json)
stop() { echo "STOP - $*"; exit 1; }
[[ $# -ge 2 && $2 =~ ^faraday-observer-snapshot-[a-z0-9]+$ ]] \
    || stop "usage: observer-host.sh start|status|stop|upload BUCKET"
bucket=$2
export AWS_DEFAULT_REGION=$region AWS_PAGER="" HOME="${HOME:-/root}"
# Docker keeps a registry token in its settings folder. Give it one that is emptied.
export DOCKER_CONFIG=$root/docker
existing() { docker ps -aq --filter 'name=^/?desk-(observer|exposure)$'; }
remove() {
    local name
    systemctl stop "$unit" > /dev/null 2>&1 || true
    for name in "${names[@]}"; do
        docker stop "$name" > /dev/null 2>&1 || true
        docker rm "$name" > /dev/null 2>&1 || true
    done
    rm -f -- "$key" "$DOCKER_CONFIG/config.json"
}

case $1 in
start)
    [[ -f $self ]] || stop "this script must be kept at $self"
    [[ -z $(existing) ]] || stop "the watchers already exist. Stop them first"
    started=0
    trap '[[ $started == 1 ]] || { remove; echo "Nothing was left running."; }' EXIT
    install -d -m 755 "$root" "$root/config"
    install -d -m 700 "$DOCKER_CONFIG"
    install -d -m 700 -o "${owner%:*}" -g "${owner#*:}" "$root/snapshot" "$root/credentials"

    # What to run: two images by digest and the limits file's digest.
    for file in observer-release.json exposure-policy.json; do
        aws s3 cp --only-show-errors "s3://$bucket/config/$file" "$root/config/$file"
    done
    chmod 644 "$limits"
    mapfile -t release < <(python3 -c 'import json, sys
release = json.load(open(sys.argv[1]))
assert release["schema"] == "faraday-observer-release-v1"
print(release["images"]["desk-observer"], release["images"]["desk-exposure"],
      release["limits_sha256"], release["desk_run"], sep="\n")' \
        "$root/config/observer-release.json")
    [[ ${#release[@]} == 4 ]] || stop "the release file could not be read"
    registry=${release[0]%%/*}
    [[ ${release[0]} == "$registry/faraday/desk-observer@sha256:"* \
        && ${release[1]} == "$registry/faraday/desk-exposure@sha256:"* ]] \
        || stop "the release names unexpected images"
    [[ $(sha256sum < "$limits" | cut -d' ' -f1) == "${release[2]}" ]] \
        || stop "the limits file is not the one the release names"

    # Images, by digest. The registry token is dropped again straight away.
    aws ecr get-login-password | docker login --username AWS --password-stdin "$registry" \
        > /dev/null 2>&1 || stop "registry sign-in failed"
    docker pull --quiet "${release[0]}" > /dev/null || stop "could not pull the observer image"
    docker pull --quiet "${release[1]}" > /dev/null || stop "could not pull the exposure image"
    docker logout "$registry" > /dev/null
    rm -f -- "$DOCKER_CONFIG/config.json"

    # The key, byte for byte, readable by the observer's user and nobody else.
    aws secretsmanager get-secret-value --secret-id "$secret" --output json \
        | python3 -c 'import json, sys
sys.stdout.write(json.load(sys.stdin)["SecretString"])' > "$key" \
        || stop "could not read the key"
    chown "$owner" "$key"
    chmod 600 "$key"
    [[ $(grep -c . "$key") == 2 && $(grep -c '^COINBASE_API_KEY_NAME=' "$key") == 1 \
        && $(grep -c '^COINBASE_API_SECRET=' "$key") == 1 ]] \
        || stop "the secret does not hold one View-only key and nothing else"

    docker run -d "${exposure_options[@]}" "${release[1]}" "${exposure_command[@]}" > /dev/null \
        || stop "could not start the exposure watcher"
    docker run -d "${observer_options[@]}" "${release[0]}" "${observer_command[@]}" > /dev/null \
        || stop "could not start the observer"
    systemctl reset-failed "$unit" > /dev/null 2>&1 || true
    systemd-run --quiet --collect --unit "$unit" --property Restart=on-failure \
        /bin/bash "$self" upload "$bucket" || stop "could not start the uploader"
    started=1
    echo "STARTED the view-only desk observer from ${release[3]}"
    ;;
status)
    healthy=1
    for name in "${names[@]}"; do
        state=$(docker inspect --format '{{.State.Status}}, restarted {{.RestartCount}} times' \
            "$name" 2> /dev/null) || state=missing
        echo "  $name $state"
        [[ $state == "running, "* ]] || healthy=0
        docker logs --tail 2 "$name" 2>&1 | sed 's/^/    /' || true
    done
    now=$(date +%s)
    for file in "${files[@]:1}"; do
        if [[ -f $root/snapshot/$file ]]; then
            age=$((now - $(stat -c %Y "$root/snapshot/$file")))
            echo "  $file written ${age}s ago"
            ((age <= 3 * seconds)) || healthy=0
        else
            echo "  $file missing"
            healthy=0
        fi
    done
    if systemctl is-active --quiet "$unit"; then
        echo "  uploader active"
    else
        echo "  uploader not active"
        healthy=0
    fi
    [[ $healthy == 1 ]] || { echo "NOT HEALTHY"; exit 1; }
    echo "HEALTHY"
    ;;
stop)
    remove
    [[ -z $(existing) ]] || stop "containers remain"
    echo "STOPPED. The key was removed from the host. The snapshot is left in $root/snapshot"
    ;;
upload)
    # Copy each snapshot file to the bucket when it changes. The host may only put.
    declare -A sent
    while :; do
        for file in "${files[@]}"; do
            path=$root/snapshot/$file
            [[ -f $path ]] || continue
            stamp=$(stat -c '%Y %s %i' "$path")
            [[ ${sent[$file]:-} != "$stamp" ]] || continue
            if aws s3 cp --only-show-errors "$path" "s3://$bucket/snapshot/$file"; then
                sent[$file]=$stamp
            fi
        done
        [[ ${3:-} != once ]] || break
        sleep 5
    done
    ;;
*) stop "usage: observer-host.sh start|status|stop|upload BUCKET" ;;
esac
