#!/usr/bin/env bash
# Operate the view-only desk observer on its AWS host: start, status and stop
# through SSM, and a copy of its snapshot to this machine. Prints its plan and
# touches nothing on AWS unless given --allow-aws. Creates and destroys nothing.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
stop() { echo "STOP - $*"; exit 1; }
usage="usage: observer_remote.sh start|status|stop|sync [--watch SECONDS] [--allow-aws]"
store="$HOME/faraday-evidence"
receipts=${OBSERVER_RECEIPTS:-$store/receipts}
target=${OBSERVER_SNAPSHOT:-$HOME/desk-snapshots/aws-live}
poll=${OBSERVER_POLL_SECONDS:-2}
region=us-east-1
root=/opt/faraday-observer
marker="ferrumdesk-snapshot-v1 live"
files=(pauli/coinbase-accounts.json pauli/coinbase-marks.json
    pauli/coinbase-history.json riskrt/crypto-exposure.json)
allow=0
watch=0
action=""
while (($#)); do
    case $1 in
    --allow-aws) allow=1 ;;
    --watch)
        [[ ${2:-} =~ ^[1-9][0-9]{0,3}$ ]] && (($2 >= 5 && $2 <= 3600)) || stop "$usage"
        watch=$2
        shift
        ;;
    start | status | stop | sync)
        [[ -z $action ]] || stop "$usage"
        action=$1
        ;;
    *) stop "$usage" ;;
    esac
    shift
done
[[ -n $action ]] && [[ $watch == 0 || $action == sync ]] || stop "$usage"
[[ $poll =~ ^[0-9]$ ]] || stop "OBSERVER_POLL_SECONDS must be 0 to 9"
mkdir -p "$store/work"
work=$(mktemp -d "$store/work/observer-remote.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT

# ---------- Local. Nothing here reads or changes AWS. ----------
if [[ $action == sync ]]; then
    if [[ -e $target ]]; then
        [[ -d $target ]] || stop "$target is not a directory"
        [[ -z $(ls -A "$target") ]] \
            || [[ $(cat "$target/DESK_SNAPSHOT" 2> /dev/null) == "$marker" ]] \
            || stop "$target is not a live snapshot directory"
    fi
    echo "Plan: copy the observer's snapshot from its bucket to $target"
    [[ $watch == 0 ]] || echo "      and again every ${watch}s until interrupted"
else
    bash scripts/observer_host.sh render > "$work/observer-host.sh" \
        || stop "could not render the host script"
    bash -n "$work/observer-host.sh"
    digest=$(sha256sum < "$work/observer-host.sh" | cut -d' ' -f1)
    echo "Plan: send the host script ($(grep -c . "$work/observer-host.sh") lines," \
        "sha256 $digest)"
    echo "      to the observer host through SSM and run: $action"
fi
if [[ $allow == 0 ]]; then
    echo "PLAN ONLY. Nothing on AWS was read or changed. Add --allow-aws to carry it out."
    exit 0
fi

# ---------- Read AWS. ----------
export AWS_PROFILE=${AWS_PROFILE:-faraday-deploy} AWS_REGION=$region AWS_DEFAULT_REGION=$region
export AWS_PAGER=""
aws sts get-caller-identity --query Account --output text > /dev/null 2>&1 \
    || stop "not signed in. Run: aws sso login --profile $AWS_PROFILE --use-device-code"
absent() { stop "the observer stack is not on AWS yet ($1 not found). Nothing was changed."; }
bucket=$(aws s3api list-buckets --output text \
    --query 'Buckets[?starts_with(Name, `faraday-observer-snapshot-`)].Name')
[[ $bucket =~ ^faraday-observer-snapshot-[a-z0-9]+$ ]] || absent "snapshot bucket"

if [[ $action == sync ]]; then
    pull() {
        [[ $(aws s3 cp --only-show-errors "s3://$bucket/snapshot/DESK_SNAPSHOT" - 2> /dev/null) \
            == "$marker" ]] || stop "the bucket holds no live snapshot. Start the observer first"
        mkdir -p "$target"
        aws s3 sync "s3://$bucket/snapshot/" "$target/" --exact-timestamps --only-show-errors \
            || stop "the copy failed"
        [[ $(cat "$target/DESK_SNAPSHOT") == "$marker" ]] || stop "$target is not marked live"
    }
    pull
    now=$(date +%s)
    for file in "${files[@]}"; do
        if [[ -f $target/$file ]]; then
            echo "  $file uploaded $((now - $(stat -c %Y "$target/$file")))s ago"
        else
            echo "  $file not there yet"
        fi
    done
    echo "SYNCED to $target"
    [[ $watch != 0 ]] || exit 0
    echo "Copying again every ${watch}s. Interrupt to stop. The observer keeps running."
    while sleep "$watch"; do pull; done
    exit 0
fi

instance=$(aws ec2 describe-instances --output text \
    --filters Name=tag:Name,Values=faraday-observer Name=tag:Environment,Values=observer \
    Name=instance-state-name,Values=running \
    --query 'Reservations[].Instances[].InstanceId')
[[ $instance =~ ^i-[0-9a-f]{8,17}$ ]] || absent "one running observer host"
[[ $(aws ssm describe-instance-information --output text \
    --filters "Key=InstanceIds,Values=$instance" \
    --query 'InstanceInformationList[0].PingStatus') == Online ]] \
    || stop "the host does not answer through SSM yet. Nothing was changed."
if [[ $action == start ]]; then
    aws s3api head-object --bucket "$bucket" --key config/observer-release.json \
        > /dev/null 2>&1 \
        || stop "nothing is loaded. Run scripts/observer_load.sh with --allow-aws first"
fi

# ---------- Send. The script travels whole and is checked on arrival. ----------
python3 -IB - "$work/observer-host.sh" "$root" "$action" "$bucket" > "$work/parameters.json" <<'PY'
import base64, hashlib, json, sys, textwrap
from pathlib import Path
script = Path(sys.argv[1]).read_bytes()
root, action, bucket = sys.argv[2:]
new = f"{root}/observer-host.sh.new"
commands = ["set -eu", "umask 077", f"install -d -m 755 {root}",
            f"base64 -d > {new} <<'FARADAY_SCRIPT'",
            *textwrap.wrap(base64.b64encode(script).decode(), 76), "FARADAY_SCRIPT",
            f"echo '{hashlib.sha256(script).hexdigest()}  {new}' | sha256sum -c --quiet -",
            f"chmod 700 {new}", f"mv -f {new} {root}/observer-host.sh",
            f"bash {root}/observer-host.sh {action} {bucket}"]
print(json.dumps({"commands": commands, "executionTimeout": ["600"]}))
PY
command=$(aws ssm send-command --instance-ids "$instance" --document-name AWS-RunShellScript \
    --comment "faraday observer $action" --parameters "file://$work/parameters.json" \
    --query Command.CommandId --output text) || stop "could not send the command"
[[ $command =~ ^[0-9a-f-]{36}$ ]] || stop "unexpected command id"
echo "Sent to $instance as command $command. Waiting for the host"
deadline=$(($(date +%s) + 660))
state=Pending
while :; do
    if aws ssm get-command-invocation --command-id "$command" --instance-id "$instance" \
        --output json > "$work/invocation.json" 2> /dev/null; then
        state=$(python3 -IB -c 'import json, sys
print(json.load(open(sys.argv[1]))["Status"])' "$work/invocation.json")
        [[ $state == Pending || $state == InProgress || $state == Delayed ]] || break
    fi
    (($(date +%s) < deadline)) || stop "no answer from the host in time. Command $command"
    sleep "$poll"
done
mkdir -p "$receipts"
receipt="$receipts/observer-$action.$(date -u +%Y%m%dT%H%M%SZ).txt"
python3 -IB - "$work/invocation.json" "$state" > "$receipt" <<'PY'
import json, sys
answer = json.load(open(sys.argv[1]))
print(answer.get("StandardOutputContent", "").rstrip())
if sys.argv[2] != "Success" and answer.get("StandardErrorContent", "").strip():
    print("--- the host's error output")
    print(answer["StandardErrorContent"].rstrip())
PY
cat "$receipt"
echo "Receipt $receipt"
[[ $state == Success ]] || stop "the host reported $state for $action"
echo "DONE $action on $instance"
