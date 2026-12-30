#!/usr/bin/env bash
# Offline checks of the dev Terraform, with the desk observer in view.
# Needs no AWS credentials and reads no state. It never plans or applies.
set -euo pipefail
cd "$(dirname "$0")/.."
stop() { echo "STOP - $*"; exit 1; }
tf=terraform/environments/dev
command -v terraform > /dev/null || stop "terraform not found"
git diff --quiet -- "$tf" || stop "unstaged Terraform changes"
export TF_IN_AUTOMATION=1 CHECKPOINT_DISABLE=1
unset TF_WORKSPACE TF_CLI_ARGS TF_CLI_ARGS_init TF_CLI_ARGS_validate TF_DATA_DIR
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
git ls-files -z -- "$tf" | xargs -0 cp -t "$work"
[[ -f $work/observer.tf && -f $work/.terraform.lock.hcl ]] || stop "tracked files missing"
terraform version | head -n 1

echo "1 of 4 | format"
terraform fmt -check -diff "$work" || stop "terraform fmt would change a file"

echo "2 of 4 | the observer is off by default"
python3 -IB - "$work/observer.tf" <<'PY' || stop "observer.tf is not fully behind its flag"
import re, sys
text = open(sys.argv[1]).read()
flag = re.search(r'^variable "enable_desk_observer" \{\n(.*?)^\}', text, re.M | re.S)
assert flag and re.search(r"^  default\s+= false$", flag.group(1), re.M), "flag default"
assert "desk_observer     = var.enable_desk_observer ? 1 : 0" in text, "count local"
gates = ("  count = local.desk_observer\n", "  for_each = local.desk_repositories\n")
blocks = re.findall(r'^(resource|data|module) "?(\w+)"?(?: "(\w+)")? \{\n(.*?)^\}', text,
                    re.M | re.S)
assert blocks and all(kind == "resource" for kind, *_ in blocks), "unexpected block kind"
loose = [f"{t}.{n}" for _, t, n, body in blocks if not body.startswith(gates)]
assert not loose, f"not behind the flag: {loose}"
assert "aws_instance" not in text, "no host belongs in this file yet"
assert "aws_secretsmanager_secret_version" not in text, "Terraform must never hold the key"
print(f"   {len(blocks)} resource blocks, every one behind enable_desk_observer")
PY

echo "3 of 4 | init a scratch copy with no backend"
plugins="$PWD/$tf/.terraform/providers"
init=(terraform -chdir="$work" init -backend=false -input=false -lockfile=readonly -no-color)
if [[ -d $plugins ]] && "${init[@]}" -plugin-dir="$plugins" > "$work/init.log" 2>&1; then
    echo "   providers taken from $tf/.terraform/providers, no network used"
elif "${init[@]}" > "$work/init.log" 2>&1; then
    echo "   providers fetched from the registry"
else
    cat "$work/init.log"
    stop "terraform init failed"
fi

echo "4 of 4 | validate"
terraform -chdir="$work" validate -no-color || stop "terraform validate failed"
echo "PASS dev Terraform is formatted and valid, and the observer is off by default."
echo "No AWS credentials were used. Nothing was planned or applied."
