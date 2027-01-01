#!/usr/bin/env bash
# Exercise scripts/observer_remote.sh against a stand-in for AWS. Nothing here
# can reach AWS: the stand-in is the only aws on the path and the AWS settings
# point at an empty file. The stand-in records what would be sent to the host.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
stop() { echo "STOP - $*"; exit 1; }
[[ $# == 0 ]] || stop "usage: check_observer_remote.sh"
store="$HOME/faraday-evidence"
mkdir -p "$store/work"
box=$(mktemp -d "$store/work/observer-remote-check.XXXXXXXX")
trap 'rm -rf -- "$box"' EXIT
cloud="$box/cloud"
mkdir -p "$box/bin" "$cloud/s3/snapshot" "$box/receipts"
: > "$box/none"
: > "$cloud/calls"
bucket=faraday-observer-snapshot-standin0001
instance=i-0123456789abcdef0
command=01234567-89ab-cdef-0123-456789abcdef

cat > "$box/bin/aws" <<AWS
#!/usr/bin/env bash
# Stand-in for the AWS command line on the operator's machine.
set -euo pipefail
cloud=$cloud
echo "\$1 \$2" >> "\$cloud/calls"
value() { # option name: the argument that follows it
    local seen=0 word
    for word in "\${arguments[@]}"; do
        [[ \$seen == 1 ]] && { echo "\$word"; return; }
        [[ \$word == "\$1" ]] && seen=1
    done
    return 1
}
arguments=("\$@")
case "\$1 \$2" in
"sts get-caller-identity") echo 000000000000 ;;
"s3api list-buckets") [[ ! -e \$cloud/stack ]] || echo $bucket ;;
"ec2 describe-instances")
    [[ "\$*" == *"Name=tag:Environment,Values=observer"* && "\$*" == *"Values=running"* ]]
    [[ ! -e \$cloud/stack ]] || echo $instance ;;
"ssm describe-instance-information") cat "\$cloud/ping" ;;
"s3api head-object") [[ -e \$cloud/s3/\$(value --key) ]] ;;
"ssm send-command")
    [[ \$(value --instance-ids) == $instance && \$(value --document-name) == AWS-RunShellScript ]]
    file=\$(value --parameters)
    cp "\${file#file://}" "\$cloud/sent.json"
    value --comment > "\$cloud/sent.comment"
    : > "\$cloud/polls"
    echo $command ;;
"ssm get-command-invocation")
    [[ \$(value --command-id) == $command && \$(value --instance-id) == $instance ]]
    echo poll >> "\$cloud/polls"
    # The first question comes too early, the second finds it still running.
    case \$(wc -l < "\$cloud/polls") in
    1) exit 254 ;;
    2) echo '{"Status": "InProgress", "StandardOutputContent": ""}' ;;
    *) cat "\$cloud/answer.json" 2> /dev/null \
        || echo '{"Status": "Failed", "StandardOutputContent": "no answer was prepared"}' ;;
    esac ;;
"s3 cp")
    [[ \$3 == --only-show-errors && \$4 == s3://$bucket/snapshot/DESK_SNAPSHOT && \$5 == - ]]
    cat "\$cloud/s3/snapshot/DESK_SNAPSHOT" ;;
"s3 sync")
    [[ \$3 == s3://$bucket/snapshot/ && "\$*" == *"--exact-timestamps --only-show-errors" ]]
    cp -r "\$cloud/s3/snapshot/." "\$4" ;;
*) echo "stand-in aws: unexpected call \$1 \$2" >&2; exit 64 ;;
esac
AWS
chmod 700 "$box/bin/aws"
[[ $(PATH="$box/bin:$PATH" command -v aws) == "$box/bin/aws" ]] || stop "stand-in not in front"

remote() { # the operator command with the stand-in in front, its output kept
    env PATH="$box/bin:$PATH" AWS_PROFILE=standin AWS_CONFIG_FILE="$box/none" \
        AWS_SHARED_CREDENTIALS_FILE="$box/none" OBSERVER_RECEIPTS="$box/receipts" \
        OBSERVER_SNAPSHOT="$box/desk" OBSERVER_POLL_SECONDS=0 \
        bash scripts/observer_remote.sh "$@" > "$box/out" 2>&1
}
calls() { grep -c "${1:-.}" "$cloud/calls" || true; }
says() { grep -qF -- "$1" "$box/out" || { cat "$box/out"; stop "expected: $1"; }; }
refused() { # label, text, then arguments: it stops and sends nothing to the host
    local label=$1 text=$2 before
    before=$(calls 'ssm send-command')
    shift 2
    if remote "$@"; then cat "$box/out"; stop "$label was not refused"; fi
    says "$text"
    [[ $(calls 'ssm send-command') == "$before" ]] || stop "$label sent a command"
    echo "  refused: $label"
}
answer() { # status, exit code, output: what the host will report
    python3 -IB -c 'import json, sys
print(json.dumps({"Status": sys.argv[1], "ResponseCode": int(sys.argv[2]),
                  "StandardOutputContent": sys.argv[3], "StandardErrorContent": ""}))' \
        "$@" > "$cloud/answer.json"
}

echo "1 of 5 | plan only: no call to AWS at all"
for action in sync stop status start; do
    remote "$action" || { cat "$box/out"; stop "the plan for $action failed"; }
    says "PLAN ONLY"
done
grep -E '^(Plan|      )' "$box/out"
[[ $(calls) == 0 ]] || stop "a plan called AWS"

echo "2 of 5 | nothing is sent to a host that is not there or not ready"
refused "a start with no stack" "not on AWS yet" start --allow-aws
touch "$cloud/stack"
echo ConnectionLost > "$cloud/ping"
refused "a host that does not answer" "does not answer through SSM" start --allow-aws
echo Online > "$cloud/ping"
refused "a start with nothing loaded" "nothing is loaded" start --allow-aws
refused "a copy with no live snapshot" "no live snapshot" sync --allow-aws

echo "3 of 5 | start: what travels, and what arrives"
mkdir -p "$cloud/s3/config"
echo '{}' > "$cloud/s3/config/observer-release.json"
answer Success 0 "STARTED the view-only desk observer from a stand-in"
remote start --allow-aws || { cat "$box/out"; stop "start failed"; }
says "STARTED the view-only desk observer"
says "DONE start on $instance"
[[ $(cat "$cloud/sent.comment") == "faraday observer start" ]] || stop "unexpected comment"
[[ $(wc -l < "$cloud/polls") == 3 ]] || stop "the wait did not go through three answers"
bash scripts/observer_host.sh render > "$box/rendered"
# Run everything the host would run except the last line, in a folder that plays the host.
python3 -IB - "$cloud/sent.json" "$bucket" > "$box/arrive.sh" <<'PY' || stop "unexpected command"
import json, sys
sent = json.load(open(sys.argv[1]))
assert sorted(sent) == ["commands", "executionTimeout"], sorted(sent)
*delivery, last = sent["commands"]
assert last == f"bash /opt/faraday-observer/observer-host.sh start {sys.argv[2]}", last
assert max(len(line) for line in sent["commands"]) <= 160, "a long line"
print("\n".join(delivery))
PY
mkdir "$box/host"
sed "s#/opt/faraday-observer#$box/host#g" "$box/arrive.sh" | sh || stop "delivery failed"
cmp -s "$box/rendered" "$box/host/observer-host.sh" || stop "the script that arrives differs"
[[ $(stat -c %a "$box/host/observer-host.sh") == 700 && ! -e $box/host/observer-host.sh.new ]] \
    || stop "the script did not arrive private and in place"
sed -i '0,/^[A-Za-z0-9+\/]\{76\}$/s//AAAA/' "$box/arrive.sh"
if sed "s#/opt/faraday-observer#$box/host#g" "$box/arrive.sh" | sh > /dev/null 2>&1; then
    stop "a damaged script was accepted on arrival"
fi
cmp -s "$box/rendered" "$box/host/observer-host.sh" || stop "a damaged script replaced a good one"
receipt=$(find "$box/receipts" -name 'observer-start.*.txt')
grep -q STARTED "$receipt" || stop "no receipt"
echo "  the rendered script arrives whole, a damaged one is refused, and a receipt is kept"

echo "4 of 5 | status and stop, and a host that reports a problem"
answer Success 0 "HEALTHY"
remote status --allow-aws && says "HEALTHY" || { cat "$box/out"; stop "status failed"; }
grep -q "observer-host.sh status $bucket" "$cloud/sent.json" || stop "status was not sent"
answer Success 0 "STOPPED. The key was removed from the host."
remote stop --allow-aws && says "STOPPED" || { cat "$box/out"; stop "stop failed"; }
grep -q "observer-host.sh stop $bucket" "$cloud/sent.json" || stop "stop was not sent"
answer Failed 1 "  desk-observer missing"$'\n'"NOT HEALTHY"
if remote status --allow-aws; then stop "a host problem was reported as success"; fi
says "NOT HEALTHY"
says "the host reported Failed"
echo "  each action sent as asked, and a failure on the host is a failure here"

echo "5 of 5 | the snapshot is copied down only when it is live"
for file in pauli/coinbase-accounts.json pauli/coinbase-marks.json \
    pauli/coinbase-history.json riskrt/crypto-exposure.json; do
    mkdir -p "$(dirname "$cloud/s3/snapshot/$file")"
    echo "stand-in $file" > "$cloud/s3/snapshot/$file"
done
echo "ferrumdesk-snapshot-v1 paper" > "$cloud/s3/snapshot/DESK_SNAPSHOT"
refused "a snapshot that is not marked live" "no live snapshot" sync --allow-aws
[[ ! -e $box/desk ]] || stop "a refused copy wrote files"
echo "ferrumdesk-snapshot-v1 live" > "$cloud/s3/snapshot/DESK_SNAPSHOT"
remote sync --allow-aws || { cat "$box/out"; stop "the copy failed"; }
says "SYNCED to $box/desk"
diff -r "$cloud/s3/snapshot" "$box/desk" > /dev/null || stop "the copy is not the snapshot"
[[ $(stat -c %a "$box/desk") == 700 ]] || stop "the copy is not private"
echo "ferrumdesk-snapshot-v1 paper" > "$box/desk/DESK_SNAPSHOT"
refused "a folder that holds a paper snapshot" "not a live snapshot directory" sync --allow-aws
[[ $(calls 'ssm send-command') == 4 ]] || stop "unexpected number of commands sent"
echo "  copied when live, refused when not, and never into a paper folder"
echo "PASS the operator command against a stand-in. AWS was not contacted."
