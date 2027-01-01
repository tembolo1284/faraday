#!/usr/bin/env bash
# The plain docker commands rendered for the observer host create the same
# containers as the reviewed compose files. Containers are created with the
# local images under names of their own and never started. No network, no key.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
stop() { echo "STOP - $*"; exit 1; }
[[ $# == 2 && $1 =~ ^desk\.[A-Za-z0-9_-]+$ && $2 =~ ^[0-9a-f]{64}$ ]] \
    || stop "usage: check_observer_host.sh DESK_RUN SHA256"
store="$HOME/faraday-evidence"
names=(desk-observer desk-exposure)
git diff --quiet || stop "unstaged Faraday changes"
./faraday verify "$1" "$2"
endpoint=${DOCKER_HOST:-$(docker context inspect --format '{{.Endpoints.docker.Host}}')}
[[ $endpoint == unix://* ]] || stop "local Docker socket required"
unset DOCKER_CONTEXT BUILDX_BUILDER DESK_OBSERVER_IMAGE DESK_EXPOSURE_IMAGE COMPOSE_PROJECT_NAME
unset DESK_MARKS DESK_WATCH_SECONDS SHUTDOWN_TIMEOUT_SECONDS
export DOCKER_HOST=$endpoint
[[ $(docker version --format '{{.Server.Os}}/{{.Server.Arch}}') == linux/amd64 ]] \
    || stop "start the local Linux Docker engine with WSL integration"
for name in "${names[@]}"; do
    [[ $(docker image inspect --format '{{.Id}}' "faraday-$name:dev" 2> /dev/null) \
        == "$(cat "$store/$1/$name.image.id")" ]] \
        || stop "faraday-$name:dev is not the image of $1. Rerun scripts/check_desk.sh"
done

mkdir -p "$store/work"
box=$(mktemp -d "$store/work/observer-host.XXXXXXXX")
compose=(docker compose -p faraday-hostcheck -f compose.desk.yaml -f compose.desk.live.yaml
    -f compose.desk.service.yaml -f compose.desk.portfolio.yaml)
plain=(faraday-hostrun-desk-observer faraday-hostrun-desk-exposure faraday-hostrun-altered)
clean() {
    docker rm "${plain[@]}" > /dev/null 2>&1 || true
    "${compose[@]}" down > /dev/null 2>&1 || true
    rm -rf -- "$box"
}
trap clean EXIT
[[ -z $(docker ps -aq --filter name=faraday-hostrun- --filter name=faraday-hostcheck-) ]] \
    || stop "containers of an earlier check exist"

# The mounts must exist to create a container. Nothing reads them: nothing starts.
mkdir "$box/snapshot"
cp "$store/$1/policy/exposure-policy.json" "$box/exposure-policy.json"
: > "$box/placeholder.env"
DESK_UID=$(id -u)
DESK_GID=$(id -g)
export DESK_UID DESK_GID DESK_SNAPSHOT="$box/snapshot" DESK_POLICY="$box/exposure-policy.json"
export DESK_CREDENTIALS="$box/placeholder.env"
"${compose[@]}" config --format json > "$box/composed.json"
python3 -IB scripts/desk_service.py "$DESK_CREDENTIALS" 15 1 < "$box/composed.json" \
    || stop "compose files not as reviewed"

echo "1 of 3 | what the host will run, rendered from the compose files"
for name in "${names[@]}"; do
    python3 -IB scripts/observer_host.py render "$name" "faraday-hostrun-$name" \
        < "$box/composed.json" > "$box/$name.arguments" || stop "could not render $name"
    echo "  $name: $(grep -c . "$box/$name.arguments") arguments"
done

echo "2 of 3 | created both ways and compared, nothing started"
"${compose[@]}" create --no-build > "$box/create.log" 2>&1 \
    || { cat "$box/create.log"; stop "compose could not create the containers"; }
for name in "${names[@]}"; do
    mapfile -t arguments < "$box/$name.arguments"
    docker create "${arguments[@]}" > /dev/null || stop "docker could not create $name"
    docker inspect "faraday-hostrun-$name" > "$box/$name.plain.json"
    docker inspect "$("${compose[@]}" ps -aq "$name")" > "$box/$name.compose.json"
    echo "  $name"
    python3 -IB scripts/observer_host.py compare "$box/$name.plain.json" \
        "$box/$name.compose.json" || stop "$name differs from the compose definition"
done

echo "3 of 3 | the comparison notices a command that was altered"
mapfile -t arguments < <(grep -vx -e '--read-only' "$box/desk-observer.arguments" \
    | sed 's/^faraday-hostrun-desk-observer$/faraday-hostrun-altered/')
docker create "${arguments[@]}" > /dev/null || stop "docker could not create the altered copy"
docker inspect faraday-hostrun-altered > "$box/altered.json"
if python3 -IB scripts/observer_host.py compare "$box/altered.json" \
    "$box/desk-observer.compose.json" > "$box/altered.log"; then
    stop "a container without a read-only root passed the comparison"
fi
grep -q 'DIFFERENT read-only root' "$box/altered.log" || { cat "$box/altered.log"
    stop "the altered copy differed in an unexpected way"; }
echo "  a copy without the read-only root was told apart"

[[ -z $(docker ps -q --filter name=faraday-hostrun- --filter name=faraday-hostcheck-) ]] \
    || stop "a check container is running"
clean
trap - EXIT
[[ -z $(docker ps -aq --filter name=faraday-hostrun- --filter name=faraday-hostcheck-) ]] \
    || stop "check containers remain"
echo "PASS plain docker creates what the compose files define. Nothing was started."
