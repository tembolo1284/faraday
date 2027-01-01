#!/usr/bin/env bash
# What the observer host runs, rendered from the reviewed compose files.
# Local only: it prints, and sends nothing anywhere.
set -euo pipefail
cd "$(dirname "$0")/.."
stop() { echo "STOP - $*" >&2; exit 1; }
usage="usage: observer_host.sh render|composed [ROOT OWNER]"
[[ $# == 1 || $# == 3 ]] || stop "$usage"
root=${2:-/opt/faraday-observer}
owner=${3:-10001:10001}
[[ $root =~ ^/[A-Za-z0-9._/-]+$ && $owner =~ ^[0-9]+:[0-9]+$ ]] || stop "$usage"
git diff --quiet || stop "unstaged Faraday changes"
unset DESK_OBSERVER_IMAGE DESK_EXPOSURE_IMAGE COMPOSE_PROJECT_NAME
unset DESK_MARKS DESK_WATCH_SECONDS SHUTDOWN_TIMEOUT_SECONDS
key=$root/credentials/coinbase.env
composed=$(DESK_UID=${owner%:*} DESK_GID=${owner#*:} DESK_SNAPSHOT="$root/snapshot" \
    DESK_POLICY="$root/config/exposure-policy.json" DESK_CREDENTIALS="$key" \
    docker compose -f compose.desk.yaml -f compose.desk.live.yaml -f compose.desk.service.yaml \
    -f compose.desk.portfolio.yaml config --format json) || stop "compose could not read the files"
python3 -IB scripts/desk_service.py "$key" 15 1 <<< "$composed" \
    || stop "compose files not as reviewed"
case $1 in
composed) echo "$composed" ;;
render)
    python3 -IB scripts/observer_host.py host "$root" "$owner" scripts/observer_host_script.sh \
        <<< "$composed" || stop "could not render the host script"
    ;;
*) stop "$usage" ;;
esac
