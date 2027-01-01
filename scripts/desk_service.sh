#!/usr/bin/env bash
# The two view-only desk watchers as long-running services.
# Same images, mounts and limits as the one-shot live read. Counts only.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
stop() { echo "STOP - $*"; exit 1; }
usage="usage: desk_service.sh up DESK_RUN SHA256 | check DESK_RUN SHA256 | status | down"
store="$HOME/faraday-evidence"
credentials=${DESK_CREDENTIALS:-$HOME/desk-credentials/coinbase-view.env}
policy=${DESK_POLICY:-$HOME/desk-snapshots/exposure-policy.json}
snapshot=${DESK_CONTAINER_SNAPSHOT:-$HOME/desk-snapshots/container-live}
products=${DESK_MARKS:-BTC-USD,ETH-USD,SOL-USD,ADA-USD,XRP-USD,LINK-USD}
seconds=${DESK_WATCH_SECONDS:-15}
portfolio=${DESK_PORTFOLIO:-0}
marker="ferrumdesk-snapshot-v1 live"
both="desk-exposure desk-observer"
files=(pauli/coinbase-accounts.json pauli/coinbase-marks.json
    pauli/coinbase-history.json riskrt/crypto-exposure.json)
once=(docker compose -f compose.desk.yaml -f compose.desk.live.yaml)
compose=("${once[@]}" -f compose.desk.service.yaml)
[[ $portfolio == [01] ]] || stop "DESK_PORTFOLIO must be 0 or 1"
[[ $portfolio == 0 ]] || compose+=(-f compose.desk.portfolio.yaml)
[[ $seconds =~ ^[0-9]{2,4}$ ]] && ((seconds >= 10 && seconds <= 3600)) \
    || stop "DESK_WATCH_SECONDS must be 10 to 3600"
[[ $products =~ ^[A-Z0-9]+-[A-Z0-9]+(,[A-Z0-9]+-[A-Z0-9]+)*$ ]] || stop "bad DESK_MARKS"
DESK_UID=$(id -u)
DESK_GID=$(id -g)
export DESK_UID DESK_GID DESK_SNAPSHOT="$snapshot" DESK_POLICY="$policy"
export DESK_CREDENTIALS="$credentials" DESK_MARKS="$products" DESK_WATCH_SECONDS="$seconds"
unset DESK_OBSERVER_IMAGE DESK_EXPOSURE_IMAGE COMPOSE_PROJECT_NAME

engine() {
    local endpoint
    endpoint=${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}')}
    [[ $endpoint == unix://* ]] || stop "local Docker socket required"
    unset DOCKER_CONTEXT BUILDX_BUILDER
    export DOCKER_HOST=$endpoint
    [[ $(docker version --format '{{.Server.Os}}/{{.Server.Arch}}') == linux/amd64 ]] \
        || stop "start the local Linux Docker engine with WSL integration"
}

running() { "${compose[@]}" ps --status running --services | LC_ALL=C sort | paste -sd' ' -; }
containers() { "${compose[@]}" ps -aq; }
down() { "${compose[@]}" down --remove-orphans; }

# Every snapshot file was written after the given second.
refreshed() {
    local file
    for file in "${files[@]}"; do
        [[ -f $snapshot/$file && $(stat -c %Y "$snapshot/$file") -gt $1 ]] || return 1
    done
}

# Wait for one full refresh after the given second, while both watchers run.
await() {
    local deadline=$(($(date +%s) + 30 + 4 * seconds))
    until refreshed "$1"; do
        [[ $(running) == "$both" ]] || { echo "a watcher stopped"; return 1; }
        (($(date +%s) < deadline)) || { echo "no refresh within the time allowed"; return 1; }
        sleep 1
    done
}

ages() {
    local file age now late=0
    now=$(date +%s)
    for file in "${files[@]}"; do
        if [[ -f $snapshot/$file ]]; then
            age=$((now - $(stat -c %Y "$snapshot/$file")))
            echo "  $file written ${age}s ago"
            ((age <= 3 * seconds)) || late=1
        else
            echo "  $file missing"
            late=1
        fi
    done
    return "$late"
}

preflight() {
    [[ $# == 2 && $1 =~ ^desk\.[A-Za-z0-9_-]+$ && $2 =~ ^[0-9a-f]{64}$ ]] || stop "$usage"
    git diff --quiet || stop "unstaged Faraday changes"
    ./faraday verify "$1" "$2"
    engine
    [[ -f $credentials && ! -L $credentials ]] \
        || stop "View-only key file not found at $credentials"
    [[ $(stat -c '%a %u' "$credentials") =~ ^(400|600)\ $(id -u)$ ]] \
        || stop "the key file must be yours with permissions 400 or 600"
    python3 -IB scripts/desk_credentials.py check "$credentials" > /dev/null \
        || stop "credentials file refused"
    [[ -f $policy ]] || stop "limits file not found at $policy"
    [[ $policy != "$snapshot"/* && $credentials != "$snapshot"/* ]] \
        || stop "the key and limits files must sit outside the snapshot directory"
    if [[ -e $snapshot ]]; then
        [[ -d $snapshot ]] || stop "$snapshot is not a directory"
        [[ -z $(ls -A "$snapshot") ]] \
            || [[ $(cat "$snapshot/DESK_SNAPSHOT" 2> /dev/null) == "$marker" ]] \
            || stop "$snapshot is not a live snapshot directory"
    else
        mkdir -p "$snapshot"
    fi
    local name
    for name in desk-observer desk-exposure; do
        [[ $(docker image inspect --format '{{.Id}}' "faraday-$name:dev" 2> /dev/null) \
            == "$(cat "$store/$1/$name.image.id")" ]] \
            || stop "faraday-$name:dev is not the image of $1. Rerun scripts/check_desk.sh"
    done
    "${compose[@]}" config --format json \
        | python3 -IB scripts/desk_service.py "$credentials" "$seconds" "$portfolio" \
        || stop "compose files not as reviewed"
    [[ -z $(containers) ]] || stop "desk watchers already exist. Run desk_service.sh down first"
}

report() {
    local name id state
    state=$(running)
    echo "Running: ${state:-none}"
    for name in desk-observer desk-exposure; do
        id=$("${compose[@]}" ps -aq "$name")
        [[ -z $id ]] || docker inspect --format \
            "  $name {{.State.Status}}, restarted {{.RestartCount}} times" "$id"
    done
    echo "Snapshot $snapshot"
    ages && [[ $state == "$both" ]]
}

verify() {
    local run=("${once[@]}" run --rm -T)
    "${run[@]}" desk-observer verify /snapshot/pauli/coinbase-accounts.json < /dev/null &&
    "${run[@]}" desk-observer verify /snapshot/pauli/coinbase-marks.json < /dev/null &&
    "${run[@]}" desk-observer verify /snapshot/pauli/coinbase-history.json < /dev/null &&
    "${run[@]}" desk-exposure verify /snapshot/riskrt/crypto-exposure.json --counts-only \
        < /dev/null
}

case ${1:-} in
up)
    preflight "${@:2}"
    started=$(date +%s)
    "${compose[@]}" up -d --no-build
    await $((started - 1)) || { "${compose[@]}" logs --no-color --tail 20 || true; down
        stop "the watchers did not publish a first snapshot and were stopped"; }
    report || stop "the watchers started but are not healthy"
    echo "View-only desk watchers running. Stop with: bash scripts/desk_service.sh down"
    ;;
status)
    [[ $# == 1 ]] || stop "$usage"
    engine
    report || { echo "NOT HEALTHY"; exit 1; }
    echo "HEALTHY"
    ;;
down)
    [[ $# == 1 ]] || stop "$usage"
    engine
    down
    [[ -z $(containers) ]] || stop "containers remain"
    echo "Desk watchers stopped. Snapshot left in $snapshot"
    ;;
check)
    preflight "${@:2}"
    out=$(mktemp -d "$store/deskservice.XXXXXXXX")
    echo "Evidence $out (counts only, no balances)"
    cp "$store/$2/pins" "$store/$2"/desk-*.image.id "$out/"
    git write-tree > "$out/faraday.tree"
    printf '%s %s\n' "$2" "$3" > "$out/source"
    "${compose[@]}" config --format json > "$out/compose.json"
    trap 'down > /dev/null 2>&1 || true' EXIT
    started=$(date +%s)
    "${compose[@]}" up -d --no-build
    logs() {
        "${compose[@]}" logs --no-color --no-log-prefix desk-observer > "$out/observer.log" 2>&1
        "${compose[@]}" logs --no-color --no-log-prefix desk-exposure > "$out/exposure.log" 2>&1
    }
    fail() { logs || true; tail -n 5 "$out/observer.log" "$out/exposure.log"; stop "$1"; }
    await $((started - 1)) || fail "no first refresh"
    first=$(date +%s)
    echo "First refresh after $((first - started))s. Waiting for the next one"
    sleep 1
    await "$first" || fail "no second refresh"
    echo "Second refresh after $(($(date +%s) - started))s"
    report | tee "$out/status" || fail "watchers not healthy"
    format='{{.RestartCount}} {{.HostConfig.RestartPolicy.Name}}'
    format+=' {{.HostConfig.RestartPolicy.MaximumRetryCount}}'
    for name in desk-observer desk-exposure; do
        [[ $(docker inspect --format "$format" "$("${compose[@]}" ps -aq "$name")") \
            == "0 on-failure 5" ]] || fail "$name restart policy or count is not as reviewed"
    done
    verify > "$out/verify.log" 2>&1 || { cat "$out/verify.log"; fail "verification failed"; }
    grep -v -e '^ Container ' -e '^View-only display aid' "$out/verify.log" || true
    # With the portfolio option the counts line ends in a word about the value.
    if [[ $portfolio == 1 ]]; then
        grep -q ', value ' "$out/verify.log" || fail "no portfolio value in the file"
    else
        ! grep -q ', value ' "$out/verify.log" || fail "unexpected portfolio value"
    fi
    [[ $(cat "$snapshot/DESK_SNAPSHOT") == "$marker" ]] || fail "snapshot is not marked live"
    [[ -z $(find "$snapshot" ! -user "$DESK_UID") ]] || fail "snapshot files are not yours"
    [[ -z $(find "$snapshot/pauli" -type f ! -perm 600) ]] || fail "Pauli files must be private"
    logs
    printf 'observer wrote %s lines, exposure wrote %s lines\n' \
        "$(wc -l < "$out/observer.log")" "$(wc -l < "$out/exposure.log")"
    down > "$out/down.log" 2>&1 || { cat "$out/down.log"; stop "could not stop the watchers"; }
    trap - EXIT
    [[ -z $(containers) ]] || stop "containers remain after down"
    [[ $(cat "$snapshot/DESK_SNAPSHOT") == "$marker" ]] && refreshed "$first" \
        || stop "the snapshot did not survive the stop"
    python3 -IB scripts/desk_service.py --scan "$credentials" "$out" "$snapshot" \
        || stop "key material check failed"
    echo "No key material in the snapshot, the logs or the evidence"
    cd "$out"
    find . -type f ! -name evidence.sha256 -print0 | LC_ALL=C sort -z | xargs -0 sha256sum \
        > evidence.sha256
    sha256sum --strict --quiet -c evidence.sha256
    echo "PASS two refreshes from the watchers as services, then a clean stop."
    digest=$(sha256sum < evidence.sha256 | cut -d' ' -f1)
    echo "Recheck with ./faraday verify $(basename "$out") $digest"
    ;;
*) stop "$usage" ;;
esac
