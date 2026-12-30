#!/usr/bin/env bash
# Offline checks of the dev and observer Terraform roots.
# Needs no AWS credentials and reads no state. It never plans or applies.
set -euo pipefail
cd "$(dirname "$0")/.."
stop() { echo "STOP - $*"; exit 1; }
roots=(terraform/environments/dev terraform/environments/observer)
command -v terraform > /dev/null || stop "terraform not found"
git diff --quiet -- "${roots[@]}" || stop "unstaged Terraform changes"
export TF_IN_AUTOMATION=1 CHECKPOINT_DISABLE=1
unset TF_WORKSPACE TF_CLI_ARGS TF_CLI_ARGS_init TF_CLI_ARGS_validate TF_DATA_DIR
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
terraform version | head -n 1

echo "1 of 3 | the observer root asks for nothing it should not have"
python3 -IB - terraform/environments/observer terraform/environments/dev <<'PY' \
    || stop "the observer root is not as reviewed"
import re, sys
from pathlib import Path
observer, dev = (Path(p) for p in sys.argv[1:])
text = "".join(p.read_text() for p in sorted(observer.glob("*.tf")))
blocks = re.findall(r'^resource "(\w+)" "(\w+)" \{$', text, re.M)
kinds = [kind for kind, _ in blocks]
assert "aws_secretsmanager_secret_version" not in text, "Terraform must never hold the key"
assert not [k for k in kinds if "ingress" in k] and "ingress {" not in text, "inbound rule"
assert kinds.count("aws_vpc_security_group_egress_rule") == 1, "exactly one outbound rule"
assert kinds.count("aws_security_group") == 1 and "egress {" not in text, "security groups"
assert kinds.count("aws_instance") == 1, "one host"
assert "associate_public_ip_address = false" in text, "the host has no public address"
assert not re.search(r"map_public_ip_on_launch\s*=\s*true", text), "no public subnet hosts"
assert re.search(r'http_tokens\s+= "required"', text), "instance metadata v2 only"
assert re.search(r"http_put_response_hop_limit = 1\b", text), "metadata hop limit"
assert 'key          = "observer/terraform.tfstate"' in text, "its own state object"
dev_text = "".join(p.read_text() for p in sorted(dev.glob("*.tf")))
assert "observer" not in dev_text, "the dev root still mentions the observer"
assert (observer / ".terraform.lock.hcl").read_bytes() == \
    (dev / ".terraform.lock.hcl").read_bytes(), "provider lock files differ"
print(f"   {len(blocks)} resource blocks, one outbound rule, nothing inbound, no key")
PY

step=2
for root in "${roots[@]}"; do
    name=$(basename "$root")
    echo "$step of 3 | $name: format, init with no backend, validate"
    mkdir "$work/$name"
    git ls-files -z -- "$root" | xargs -0 cp -t "$work/$name"
    terraform fmt -check -diff "$work/$name" || stop "terraform fmt would change a file in $name"
    # Both roots lock the same provider, so the dev copy serves either.
    plugins="$PWD/terraform/environments/dev/.terraform/providers"
    init=(terraform -chdir="$work/$name" init -backend=false -input=false
        -lockfile=readonly -no-color)
    if [[ -d $plugins ]] && "${init[@]}" -plugin-dir="$plugins" > "$work/init.log" 2>&1; then
        echo "   providers taken from the local dev copy, no network used"
    elif "${init[@]}" > "$work/init.log" 2>&1; then
        echo "   providers fetched from the registry"
    else
        cat "$work/init.log"
        stop "terraform init failed in $name"
    fi
    terraform -chdir="$work/$name" validate -no-color || stop "terraform validate failed in $name"
    step=$((step + 1))
done
echo "PASS both Terraform roots are formatted and valid. The observer has a root of its own."
echo "No AWS credentials were used. Nothing was planned or applied."
