#!/usr/bin/env bash
# Run the rendered host script on this machine against stand-ins for AWS,
# Docker and systemd, in a folder that plays the host. No real key, no
# container and no network: the stand-ins only record what they were asked.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
stop() { echo "STOP - $*"; exit 1; }
[[ $# == 2 && $1 =~ ^desk\.[A-Za-z0-9_-]+$ && $2 =~ ^[0-9a-f]{64}$ ]] \
    || stop "usage: check_observer_script.sh DESK_RUN SHA256"
store="$HOME/faraday-evidence"
./faraday verify "$1" "$2"
mkdir -p "$store/work"
box=$(mktemp -d "$store/work/observer-script.XXXXXXXX")
trap 'rm -rf -- "$box"' EXIT
host="$box/host" cloud="$box/cloud" state="$box/state"
mkdir -p "$box/bin" "$cloud/s3/config" "$state/containers"
owner="$(id -u):$(id -g)"
bucket=faraday-observer-snapshot-standin0001
registry=000000000000.dkr.ecr.us-east-1.amazonaws.com
limits="$store/$1/policy/exposure-policy.json"
key="$host/credentials/coinbase.env"

cat > "$box/bin/aws" <<AWS
#!/usr/bin/env bash
# Stand-in for the AWS command line on the host, with the host role's limits:
# it may read config/ and write snapshot/ in the bucket, and nothing else there.
set -euo pipefail
place() { echo "$cloud/s3/\${1#s3://$bucket/}"; }
case "\$1 \$2" in
"s3 cp")
    [[ \$3 == --only-show-errors && \$# == 5 ]]
    case "\$4 \$5" in
    "s3://$bucket/config/"*" /"*) cp "\$(place "\$4")" "\$5" ;;
    "/"*" s3://$bucket/snapshot/"*)
        mkdir -p "\$(dirname "\$(place "\$5")")"
        cp "\$4" "\$(place "\$5")" ;;
    *) echo "stand-in aws: the host role may not do this: \$*" >&2; exit 254 ;;
    esac ;;
"ecr get-login-password") echo stand-in-token ;;
"secretsmanager get-secret-value")
    [[ "\$*" == *"--secret-id faraday/observer/coinbase-view-only --output json" ]]
    cat "$cloud/secret.json" ;;
*) echo "stand-in aws: unexpected call \$1 \$2" >&2; exit 64 ;;
esac
AWS
cat > "$box/bin/docker" <<DOCKER
#!/usr/bin/env bash
# Stand-in for Docker on the host. It records what it is asked and runs nothing.
set -euo pipefail
state=$state
case "\$1" in
ps) ls "\$state/containers" ;;
login)
    [[ \$(cat) == stand-in-token && \${DOCKER_CONFIG:-} == $host/docker ]]
    touch "\$DOCKER_CONFIG/config.json"
    echo "login \${*: -1}" >> "\$state/registry" ;;
logout) echo "logout \$2" >> "\$state/registry" ;;
pull) echo "pull \${*: -1}" >> "\$state/registry" ;;
run)
    [[ \$2 == -d && \$3 == --name && ! -e \$state/fail-\$4 ]]
    shift 2
    # Like Docker, refuse a bind mount whose source does not exist.
    for word in "\$@"; do
        [[ \$word != type=bind,source=* ]] && continue
        source=\${word#type=bind,source=}
        [[ -e \${source%%,*} ]]
    done
    printf '%s\n' "\$@" > "\$state/containers/\$2" ;;
inspect) [[ -e \$state/containers/\${*: -1} ]] && echo "running, restarted 0 times" ;;
logs) echo "a log line with counts only" ;;
stop | rm) rm -f "\$state/containers/\${*: -1}" ;;
*) echo "stand-in docker: unexpected \$1" >&2; exit 64 ;;
esac
DOCKER
cat > "$box/bin/systemd-run" <<UNIT
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$state/unit"
UNIT
cat > "$box/bin/systemctl" <<UNIT
#!/usr/bin/env bash
case "\$1" in
stop) rm -f "$state/unit" ;;
is-active) [[ -e $state/unit ]] ;;
reset-failed) ;;
*) exit 64 ;;
esac
UNIT
chmod 700 "$box/bin"/*

release() { # observer image, exposure image, limits file: a release file in the bucket
    python3 -IB - "$1" "$2" "$3" "$4" > "$cloud/s3/config/observer-release.json" <<'PY'
import hashlib, json, sys
from pathlib import Path
observer, exposure, limits, run = sys.argv[1:]
print(json.dumps({"schema": "faraday-observer-release-v1", "desk_run": run,
                  "images": {"desk-observer": observer, "desk-exposure": exposure},
                  "limits_sha256": hashlib.sha256(Path(limits).read_bytes()).hexdigest()}))
PY
}
secret() { # lines of the key file: the secret as AWS returns it
    python3 -IB -c 'import json, sys
print(json.dumps({"Name": "standin", "SecretString": "".join(a + "\n" for a in sys.argv[1:])}))' \
        "$@" > "$cloud/secret.json"
}
observer="$registry/faraday/desk-observer@sha256:$(printf observer | sha256sum | cut -d' ' -f1)"
exposure="$registry/faraday/desk-exposure@sha256:$(printf exposure | sha256sum | cut -d' ' -f1)"
good=("COINBASE_API_KEY_NAME=standin" "COINBASE_API_SECRET=$(head -c 32 /dev/zero | base64)")
fresh() { # a bucket as the loader leaves it
    release "$observer" "$exposure" "$limits" "$1"
    cp "$limits" "$cloud/s3/config/exposure-policy.json"
    secret "${good[@]}"
}
on_host() { # the host script with the stand-ins in front, its output kept
    env PATH="$box/bin:$PATH" bash "$host/observer-host.sh" "$@" > "$box/out" 2>&1
}
says() { grep -qF -- "$1" "$box/out" || { cat "$box/out"; stop "expected: $1"; }; }
idle() { # nothing runs, and no key is on the host
    [[ -z $(ls "$state/containers") && ! -e $key && ! -e $state/unit ]]
}
refused() { # label, text: a start that stops and leaves nothing behind
    if on_host start "$bucket"; then cat "$box/out"; stop "$1 was not refused"; fi
    says "$2"
    idle || stop "$1 left something running or left the key on the host"
    echo "  refused: $1"
}

echo "1 of 6 | the script as the real host gets it, and as this check runs it"
bash scripts/observer_host.sh render > "$box/real" || stop "could not render"
bash -n "$box/real"
grep -qx 'root=/opt/faraday-observer' "$box/real" && grep -qx 'owner=10001:10001' "$box/real" \
    || stop "the real host script does not name the host's folder and user"
mkdir "$host"
bash scripts/observer_host.sh render "$host" "$owner" > "$host/observer-host.sh"
bash scripts/observer_host.sh composed "$host" "$owner" > "$box/composed.json"
bash -n "$host/observer-host.sh"
diff <(sed -e "s#$host#/opt/faraday-observer#g" -e "s#$owner#10001:10001#g" \
    "$host/observer-host.sh") "$box/real" > /dev/null \
    || stop "the checked script differs from the real one in more than folder and user"
echo "  $(grep -c . "$box/real") lines, the same but for the folder and the user"

echo "2 of 6 | start"
fresh "$1"
on_host start "$bucket" || { cat "$box/out"; stop "start failed"; }
says "STARTED the view-only desk observer from $1"
printf '%s\n' "${good[@]}" | cmp -s - "$key" || stop "the key file is not the secret, byte for byte"
[[ $(stat -c %a "$key") == 600 && $(stat -c %a "$host/credentials") == 700 ]] \
    || stop "the key is not private"
cmp -s "$limits" "$host/config/exposure-policy.json" || stop "limits file differs"
printf '%s\n' "login $registry" "pull $observer" "pull $exposure" "logout $registry" \
    | cmp -s - "$state/registry" || { cat "$state/registry"; stop "unexpected registry use"; }
[[ ! -e $host/docker/config.json ]] || stop "the registry token was left on the host"
for name in desk-observer desk-exposure; do
    image=$observer
    [[ $name == desk-observer ]] || image=$exposure
    python3 -IB scripts/observer_host.py render "$name" "$name" "$image" < "$box/composed.json" \
        | cmp -s - "$state/containers/$name" || stop "$name was not started as rendered"
done
printf '%s\n' /bin/bash "$host/observer-host.sh" upload "$bucket" \
    | cmp -s - <(tail -n 4 "$state/unit") || stop "unexpected uploader"
echo "  key private and exact, images pulled by digest, registry token dropped,"
echo "  both watchers as rendered, uploader started"

echo "3 of 6 | status follows the files, and the uploader only puts snapshot files"
mkdir -p "$host/snapshot/pauli" "$host/snapshot/riskrt"
for file in DESK_SNAPSHOT pauli/coinbase-accounts.json pauli/coinbase-marks.json \
    pauli/coinbase-history.json riskrt/crypto-exposure.json; do
    echo "stand-in $file" > "$host/snapshot/$file"
done
on_host status "$bucket" || { cat "$box/out"; stop "status failed"; }
says "HEALTHY"
touch -d '5 minutes ago' "$host/snapshot/riskrt/crypto-exposure.json"
if on_host status "$bucket"; then stop "a stale file was reported healthy"; fi
says "NOT HEALTHY"
on_host upload "$bucket" once || { cat "$box/out"; stop "upload failed"; }
diff -r "$host/snapshot" "$cloud/s3/snapshot" > /dev/null || stop "the bucket is not the snapshot"
[[ ! -e $cloud/s3/credentials && -z $(grep -rl COINBASE "$cloud/s3") ]] \
    || stop "the key reached the bucket"
echo "  healthy, then not healthy with a stale file, and five files uploaded"

echo "4 of 6 | a second start is refused and disturbs nothing"
if on_host start "$bucket"; then stop "a second start was not refused"; fi
says "already exist"
[[ $(ls "$state/containers" | wc -l) == 2 && -e $key && -e $state/unit ]] \
    || stop "the refused start disturbed the running watchers"
echo "  refused, watchers and key untouched"

echo "5 of 6 | stop"
on_host stop "$bucket" || { cat "$box/out"; stop "stop failed"; }
says "STOPPED"
idle || stop "stop left something behind"
[[ -f $host/snapshot/DESK_SNAPSHOT ]] || stop "stop removed the snapshot"
echo "  no watcher, no uploader, no key on the host, snapshot kept"

echo "6 of 6 | a start that cannot be trusted leaves nothing behind"
fresh "$1"
sed 's/"max_age_seconds"/"added_later": 1, "max_age_seconds"/' "$limits" \
    > "$cloud/s3/config/exposure-policy.json"
: > "$state/registry"
refused "a limits file the release does not name" "not the one the release names"
[[ ! -s $state/registry ]] || stop "the registry was used before the limits file was checked"
fresh "$1"
release "docker.io/someone/desk-observer@sha256:${observer##*:}" "$exposure" "$limits" "$1"
refused "an image from another registry" "unexpected images"
fresh "$1"
secret "${good[@]}" "COINBASE_TRADING_API_KEY_NAME=standin"
refused "a secret that also names a trading key" "does not hold one View-only key"
fresh "$1"
touch "$state/fail-desk-observer"
refused "an observer that fails to start" "could not start the observer"
rm -f "$state/fail-desk-observer"
echo "PASS the host script against stand-ins. Nothing real was started or contacted."
