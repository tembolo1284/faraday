#!/usr/bin/env bash

set -Eeuo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

cd "$ROOT"

PLANCK_IMAGE="${PLANCK_IMAGE:-planck:dev}"
MAXWELL_IMAGE="${MAXWELL_IMAGE:-maxwell:dev}"
CLIENT_IMAGE="${CLIENT_IMAGE:-faraday-execution-test-client:dev}"

RUN_ID="$(python3 -c 'import uuid; print(uuid.uuid4().hex)')"

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"

ARTIFACTS="$ROOT/artifacts/local-aws-recovery/$STAMP-$RUN_ID"

PLANCK_NAME="faraday-recovery-planck-$RUN_ID"
MAXWELL_NAME="faraday-recovery-maxwell-$RUN_ID"
CLIENT_NAME="faraday-recovery-client-$RUN_ID"
HISTORY_NAME="faraday-history-$RUN_ID"

SUPERVISOR_PID=""

mkdir -p "$ARTIFACTS"

printf 'Run ID: %s\n' "$RUN_ID"
printf 'Artifacts: %s\n' "$ARTIFACTS"

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

remove_owned_container() {
    local name="$1"
    local label="$2"
    local owner

    if owner="$(
        docker inspect \
            --format "{{index .Config.Labels \"$label\"}}" \
            "$name" 2>/dev/null
    )"; then
        if [[ "$owner" != "$RUN_ID" ]]; then
            printf 'Refusing to remove unowned container: %s\n' \
                "$name" >&2
            return 1
        fi

        docker logs "$name" \
            > "$ARTIFACTS/$name.cleanup.log" 2>&1 || true

        docker rm -f "$name" >/dev/null
    else
        docker info >/dev/null
    fi
}

cleanup() {
    local rc=$?
    local cleanup_failed=0

    trap - EXIT INT TERM
    set +e

    if [[ -n "$SUPERVISOR_PID" ]]; then
        if kill -0 "$SUPERVISOR_PID" 2>/dev/null; then
            kill -TERM "$SUPERVISOR_PID" 2>/dev/null

            for _ in $(seq 1 30); do
                kill -0 "$SUPERVISOR_PID" 2>/dev/null || break
                sleep 1
            done

            if kill -0 "$SUPERVISOR_PID" 2>/dev/null; then
                kill -KILL "$SUPERVISOR_PID" 2>/dev/null
                cleanup_failed=1
            fi
        fi

        wait "$SUPERVISOR_PID" 2>/dev/null
    fi

    remove_owned_container \
        "$CLIENT_NAME" faraday.run || cleanup_failed=1

    for name in "$HISTORY_NAME" "$MAXWELL_NAME" "$PLANCK_NAME"; do
        remove_owned_container \
            "$name" faraday.execution-run || cleanup_failed=1
    done

    if (( cleanup_failed != 0 )); then
        rc=1
    fi

    if (( rc == 0 )); then
        printf 'result=passed\n' > "$ARTIFACTS/result.env"
        printf '\nPASS: local AWS recovery integration\n'
    else
        printf 'result=failed\n' > "$ARTIFACTS/result.env"
        printf '\nFAIL: local AWS recovery integration\n' >&2
    fi

    printf 'Evidence: %s\n' "$ARTIFACTS"

    exit "$rc"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

[[ "$EUID" -eq 0 ]] || fail \
    "Run using sudo so the supervisor can set exchange ownership"

for executable in docker python3 timeout ss; do
    command -v "$executable" >/dev/null || fail \
        "Missing executable: $executable"
done

docker info >/dev/null

for image in "$PLANCK_IMAGE" "$MAXWELL_IMAGE" "$CLIENT_IMAGE"; do
    docker image inspect "$image" >/dev/null || fail \
        "Missing local image: $image"
done

printf '\n=== Resolving immutable local client image ===\n'

CLIENT_DIGEST="$(
    docker image inspect "$CLIENT_IMAGE" \
        --format '{{.Id}}'
)"

[[ "$CLIENT_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] \
    || fail "Invalid local Docker image ID"

docker image inspect "$CLIENT_DIGEST" >/dev/null

export FARADAY_LOCAL_RECOVERY=1

printf 'Client image ID: %s\n' "$CLIENT_DIGEST"

printf '\n=== Checking local ports ===\n'

if ss -H -lntu |
    grep -E ':(9000|9100|30000|30002|39100|39102)([[:space:]]|$)'
then
    fail "One or more required ports are already occupied"
fi

printf '\n=== Generating service commands ===\n'

python3 - \
    "$ARTIFACTS" \
    "$RUN_ID" \
    "$PLANCK_IMAGE" \
    "$MAXWELL_IMAGE" \
    "$CLIENT_DIGEST" <<'PY'
import json
from pathlib import Path
import runpy
import sys

artifacts = Path(sys.argv[1])
run_id = sys.argv[2]

images = {
    "planck": sys.argv[3],
    "maxwell": sys.argv[4],
    "execution-test-client": sys.argv[5],
}

module = runpy.run_path("scripts/aws-recovery-test.py")

topology = {
    "endpoints": {
        "planck_order": "127.0.0.1:9000",
        "planck_feed": "127.0.0.1:39100",
        "planck_recovery": "127.0.0.1:30002",
        "maxwell_feed": "127.0.0.1:9100",
        "maxwell_recovery": "127.0.0.1:39102",
        "gate_udp": "127.0.0.1:39100",
        "gate_tcp": "127.0.0.1:39102",
    }
}

commands = module["service_commands"](
    run_id,
    images,
    topology,
)

for role, command in commands.items():
    path = artifacts / f"start-{role}.sh"
    path.write_text(
        "#!/usr/bin/env bash\n"
        "set -euo pipefail\n"
        + command
        + "\n"
    )

(artifacts / "topology.json").write_text(
    json.dumps(topology, indent=2) + "\n"
)

(artifacts / "images.json").write_text(
    json.dumps(images, indent=2) + "\n"
)

print("PASS: generated shared service commands")
PY

check_supervisor() {
    if ! kill -0 "$SUPERVISOR_PID" 2>/dev/null; then
        tail -n 50 "$ARTIFACTS/supervisor.log" >&2 || true
        fail "Recovery supervisor exited prematurely"
    fi
}

wait_marker() {
    local marker="$1"
    local timeout="$2"
    local deadline=$((SECONDS + timeout))

    until [[ -f "$ARTIFACTS/client/$marker" ]]; do
        check_supervisor

        (( SECONDS < deadline )) || fail \
            "Timed out waiting for marker: $marker"

        sleep 0.1
    done

    printf 'PASS: marker %s\n' "$marker"
}

wait_log() {
    local name="$1"
    local pattern="$2"
    local timeout="$3"
    local deadline=$((SECONDS + timeout))

    while true; do
        check_supervisor

        [[ "$(docker inspect \
            --format '{{.State.Running}}' "$name")" == true ]] \
            || fail "Container stopped: $name"

        if docker logs --tail 60 "$name" 2>&1 |
            grep -E "$pattern" >/dev/null
        then
            return 0
        fi

        (( SECONDS < deadline )) || fail \
            "Timed out waiting for $name: $pattern"

        sleep 1
    done
}

wait_planck() {
    local accepted="$1"
    local resting="$2"
    local sessions="$3"
    local published="$4"

    python3 - \
        "$PLANCK_NAME" \
        "$accepted" \
        "$resting" \
        "$sessions" \
        "$published" <<'PY'
import runpy
import subprocess
import sys
import time

name = sys.argv[1]
accepted, resting, sessions, published = map(int, sys.argv[2:])

module = runpy.run_path("scripts/aws-execution-test.py")
stat = module["require_stat"]

deadline = time.monotonic() + 60
previous = None
stable = 0

while time.monotonic() < deadline:
    result = subprocess.run(
        ["docker", "logs", "--tail", "60", name],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        check=True,
        timeout=10,
    )

    log = result.stdout

    try:
        state = {
            "accepted": stat(log, "stats engine ", "accepted"),
            "resting": stat(log, "stats engine ", "resting"),
            "sessions": stat(log, "stats gateway ", "sessions"),
            "published": stat(log, "stats feed ", "messages"),
            "mirrored": stat(log, "stats recovery ", "messages"),
        }
    except RuntimeError:
        time.sleep(1)
        continue

    if state["accepted"] > accepted:
        raise RuntimeError(
            f"Unexpected accepted order count: {state}"
        )

    valid = (
        state["accepted"] == accepted
        and state["resting"] == resting
        and state["published"] == state["mirrored"]
        and (sessions < 0 or state["sessions"] == sessions)
        and (published < 0 or state["published"] == published)
    )

    if valid:
        stable = stable + 1 if state == previous else 1
        previous = state

        if stable >= 3:
            print(state["published"])
            sys.exit(0)
    else:
        previous = None
        stable = 0

    time.sleep(1)

raise TimeoutError("Planck convergence deadline")
PY
}

printf '\n=== Starting actual AWS supervisor ===\n'

umask 022

python3 scripts/aws-recovery-client.py \
    --run-id "$RUN_ID" \
    --image "$CLIENT_DIGEST" \
    --artifacts "$ARTIFACTS/client" \
    --planck-order 127.0.0.1:9000 \
    --planck-recovery 127.0.0.1:30002 \
    --maxwell-feed 127.0.0.1:9100 \
    --gate-udp 127.0.0.1:39100 \
    --gate-tcp 127.0.0.1:39102 \
    --startup-timeout 180 \
    --shutdown-timeout 180 \
    > "$ARTIFACTS/supervisor.log" 2>&1 &

SUPERVISOR_PID=$!

wait_marker gate-ready 15

printf '\n=== Starting Planck ===\n'

bash "$ARTIFACTS/start-planck.sh"

wait_log "$PLANCK_NAME" '^ready$' 30

printf '\n=== Generating historical workload ===\n'

timeout --kill-after=10s 120s \
    docker run \
        --rm \
        --pull=never \
        --network host \
        --cap-drop ALL \
        --security-opt no-new-privileges:true \
        --label "faraday.execution-run=$RUN_ID" \
        --name "$HISTORY_NAME" \
        --entrypoint /usr/local/bin/planck-loadgen \
        "$PLANCK_IMAGE" \
        --server 127.0.0.1:9000 \
        --sessions 1 \
        --orders 100000 \
        --warmup 0 \
        --cross 20 \
        --depth 1000 \
        --window 32 \
        --symbols 8 \
        --band-low 0 \
        --band-ticks 65536 \
        --client-id 1999 \
    > "$ARTIFACTS/historical.log" 2>&1

HISTORICAL="$(wait_planck 100000 0 0 -1)"

(( HISTORICAL >= 100001 )) || fail \
    "Historical workload did not produce sufficient events"

printf 'Historical events: %s\n' "$HISTORICAL"

printf '\n=== Authorizing Ferrumdesk ===\n'

(
    set -C
    : > "$ARTIFACTS/client/start-client"
)

wait_marker ready 40

CHECKPOINT=$((HISTORICAL + 2))

wait_planck 100002 1 -1 "$CHECKPOINT" >/dev/null

printf 'Expected checkpoint: %s\n' "$CHECKPOINT"

printf '\n=== Starting Maxwell ===\n'

bash "$ARTIFACTS/start-maxwell.sh"

wait_marker recovery-complete 90

FINAL_EVENTS=$((CHECKPOINT + 1))
NEXT_EXPECTED=$((FINAL_EVENTS + 1))

printf '\n=== Verifying convergence ===\n'

wait_planck 100003 1 -1 "$FINAL_EVENTS" >/dev/null

wait_log \
    "$MAXWELL_NAME" \
    "synchronized=true next_expected=$NEXT_EXPECTED( |$)" \
    60

printf '\n=== Stopping Maxwell ===\n'

docker stop -t 15 "$MAXWELL_NAME" >/dev/null

[[ "$(docker inspect \
    --format '{{.State.ExitCode}}' "$MAXWELL_NAME")" == 0 ]] \
    || fail "Maxwell did not shut down cleanly"

docker logs "$MAXWELL_NAME" \
    > "$ARTIFACTS/maxwell.log" 2>&1

docker cp \
    "$MAXWELL_NAME:/var/lib/maxwell/book.csv" \
    "$ARTIFACTS/maxwell.csv"

printf '\n=== Stopping Planck ===\n'

docker stop -t 15 "$PLANCK_NAME" >/dev/null

[[ "$(docker inspect \
    --format '{{.State.ExitCode}}' "$PLANCK_NAME")" == 0 ]] \
    || fail "Planck did not shut down cleanly"

docker logs "$PLANCK_NAME" \
    > "$ARTIFACTS/planck.log" 2>&1

docker cp \
    "$PLANCK_NAME:/var/lib/planck/book.csv" \
    "$ARTIFACTS/planck.csv"

printf '\n=== Waiting for supervisor completion ===\n'

deadline=$((SECONDS + 60))

while kill -0 "$SUPERVISOR_PID" 2>/dev/null; do
    (( SECONDS < deadline )) || fail \
        "Supervisor shutdown deadline"

    sleep 0.2
done

wait "$SUPERVISOR_PID"

SUPERVISOR_PID=""

[[ -f "$ARTIFACTS/client/passed" ]] || fail \
    "Supervisor success marker missing"

cp "$ARTIFACTS/client/expected.csv" \
    "$ARTIFACTS/expected.csv"

printf '\n=== Independent evidence verification ===\n'

python3 scripts/verify-recovery-gate.py \
    "$ARTIFACTS/client/gate/gate-final.json" \
    --mode replay \
    --expected-checkpoint "$CHECKPOINT" \
    --output "$ARTIFACTS/gate-verified.json"

python3 - "$ARTIFACTS" "$CHECKPOINT" "$RUN_ID" <<'PY'
import json
from pathlib import Path
import runpy
import sys

root = Path(sys.argv[1])
checkpoint = int(sys.argv[2])
run_id = sys.argv[3]

module = runpy.run_path("scripts/aws-recovery-test.py")

result = json.loads(
    (root / "client/client-result.json").read_text()
)

assert result["result"] == "passed"
assert result["run_id"] == run_id

row = module["verify_books"]({
    role: root / f"{role}.csv"
    for role in ("expected", "planck", "maxwell")
})

statistics = module["verify_final_statistics"](
    {
        role: (root / f"{role}.log").read_text()
        for role in ("planck", "maxwell")
    },
    checkpoint,
)

gate = json.loads(
    (root / "client/gate/gate-final.json").read_text()
)

assert gate["replay_requests"] == 1
assert gate["replayed_events"] == 1
assert gate["errors"] == []

evidence = {
    "run_id": run_id,
    "book": row,
    "statistics": statistics,
    "gate": gate,
    "verification": "passed",
}

(root / "integration-result.json").write_text(
    json.dumps(evidence, indent=2) + "\n"
)

print(json.dumps(evidence, indent=2))
print("PASS: independent book and recovery verification")
PY

printf '\n=== Book checksums ===\n'

sha256sum \
    "$ARTIFACTS/expected.csv" \
    "$ARTIFACTS/planck.csv" \
    "$ARTIFACTS/maxwell.csv"

printf '\n=== Final order book ===\n'

cat "$ARTIFACTS/expected.csv"
