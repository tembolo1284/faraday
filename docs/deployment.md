# Deployment

[Home](../README.md) · [Quick start](quick_start.md) · [Operations](operations.md)

## Current status

Local deployment uses pinned source builds, local images, a private Docker bridge, and Compose. The recovery overlay enables TCP fallback within that deployment. See [Quick start](quick_start.md) to run Planck and Maxwell locally.

The AWS dev stack passed its first cross-instance smoke test in `us-east-1` and was then torn down. The dev Terraform state is empty. The separately managed S3 state bucket remains available for the next deployment.

| Terraform directory | Responsibility | State |
|---|---|---|
| `terraform/bootstrap` | S3 bucket, public access block, encryption, and versioning | Local `terraform.tfstate` |
| `terraform/environments/dev` | Faraday dev infrastructure | S3 object `dev/terraform.tfstate`, with native S3 locking |
| `terraform/environments/observer` | View-only desk observer, not applied yet | S3 object `observer/terraform.tfstate`, with native S3 locking |

Terraform configuration describes the desired infrastructure. State records which actual AWS resources Terraform manages. Each directory above is a separate Terraform root with its own provider lockfile.

## Prerequisites

- A clone of Faraday and a Bash shell. The setup was verified on Ubuntu under WSL.
- Terraform `>= 1.10.0, < 2.0.0` and AWS CLI v2. The verified versions were Terraform `1.17.3` and AWS CLI `2.43.2`.
- Your own IAM Identity Center login and an assignment to the intended AWS account. Get the AWS access portal URL, Identity Center region, account ID, and permission set name from the account administrator.

Install the tools using the [Terraform installation guide](https://developer.hashicorp.com/terraform/install) and the [AWS CLI installation guide](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html), then verify them:

```bash
terraform version
aws --version
```

Run the remaining commands from the Faraday repository root.

## Join the existing dev environment

### 1. Get an account assignment

Ask the account administrator for the Faraday dev permission set. It needs AWS read access for the resources being planned and access to the existing Terraform state and lock objects. The existing dev setup was verified using the local CLI profile `faraday-dev`. Use your own Identity Center username and MFA when signing in. The local profile name can be the same on each workstation.

### 2. Configure and verify the CLI profile

```bash
aws configure sso --profile faraday-dev --use-device-code --no-browser
aws sts get-caller-identity --profile faraday-dev --no-cli-pager
```

Give the wizard the AWS access portal URL and the Identity Center region from the administrator. For this setup, use `us-east-1` as the default client region and `json` as the output format. Open the verification URL in your browser, sign in, and approve the request. Select the intended account and dev permission set when the wizard resumes. Verify the account ID and assumed role in the STS output before running Terraform.

When an existing CLI session expires, renew it with:

```bash
aws sso login --profile faraday-dev --use-device-code --no-browser
```

### 3. Initialize and run a baseline plan

Confirm that `terraform/environments/dev/backend.tf` names the state bucket for the environment you are joining. On a fresh clone, use plain `init`:

```bash
export AWS_PROFILE=faraday-dev

terraform -chdir=terraform/environments/dev init &&
  terraform -chdir=terraform/environments/dev fmt -check -diff &&
  terraform -chdir=terraform/environments/dev validate &&
  terraform -chdir=terraform/environments/dev plan
```

With the dev stack torn down, expect a create plan. The first deployment used 38 Terraform resources. Review the resource list and use the count as a reference for that configuration. The `bootstrap` procedure below is for the administrator setting up a separate environment.

## Bootstrap a fresh AWS account

### 1. Set up the bootstrap role

An AWS administrator assigns the bootstrap operator a dedicated permission set, such as `FaradayStateBootstrap`, in the target account. The verified setup used AWS managed `ReadOnlyAccess` plus inline permission for `s3:CreateBucket`, `s3:PutBucketPublicAccessBlock`, `s3:PutBucketTagging`, `s3:TagResource`, `s3:PutBucketVersioning`, and `s3:PutEncryptionConfiguration` on `arn:aws:s3:::faraday-tfstate-*`.

Configure the profile and verify the target account and role:

```bash
aws configure sso --profile faraday-bootstrap --use-device-code --no-browser
aws sts get-caller-identity --profile faraday-bootstrap --no-cli-pager
```

### 2. Plan and create the bucket

```bash
AWS_PROFILE=faraday-bootstrap terraform -chdir=terraform/bootstrap init &&
  terraform -chdir=terraform/bootstrap validate &&
  AWS_PROFILE=faraday-bootstrap \
    terraform -chdir=terraform/bootstrap plan -out=bootstrap.tfplan
```

A fresh bootstrap should show `4 to add, 0 to change, 0 to destroy`. Review the plan and expected S3 storage and request charges before applying. The four Terraform resources represent one bucket plus its public access block, versioning, and SSE-S3 encryption settings.

Run the following only when ready to provision the bucket. Applying the saved plan proceeds immediately.

```bash
AWS_PROFILE=faraday-bootstrap \
  terraform -chdir=terraform/bootstrap apply bootstrap.tfplan

terraform -chdir=terraform/bootstrap output -raw state_bucket_name
```

Keep a private backup of the bootstrap state and record who maintains it. Keep state files, saved plans, and credentials out of Git. Commit both `.terraform.lock.hcl` files.

### 3. Connect dev to the new bucket

Update `terraform/environments/dev/backend.tf` for the fresh environment with the generated bucket name and its region. Keep `key = "dev/terraform.tfstate"`, `encrypt = true`, and `use_lockfile = true`.

Grant the dev role these S3 permissions for the new backend:

| Target | Required actions |
|---|---|
| State bucket | `s3:ListBucket` for the backend's state listing |
| `dev/terraform.tfstate` | `s3:GetObject`, `s3:PutObject` |
| `dev/terraform.tfstate.tflock` | `s3:GetObject`, `s3:PutObject`, `s3:DeleteObject` |

Run the dev initialization and baseline plan above. If this checkout already has local dev state that belongs to the new backend, first back it up and use `terraform init -migrate-state` in `terraform/environments/dev` to copy it. Review the source and destination before confirming a migration.

See the [Terraform S3 backend reference](https://developer.hashicorp.com/terraform/language/backend/s3) for backend permissions and locking.

## AWS dev deployment

The first deployment used two private `m7i.large` EC2 instances in the
same Availability Zone. Terraform provisioned the VPC, subnet, security
groups, S3 gateway endpoint, four interface endpoints for Systems Manager
and ECR, and two private ECR repositories.

The hosts ran Amazon Linux 2023. Docker installed through the S3 gateway
endpoint, and both hosts registered with Systems Manager. We built the
`linux/amd64` images from the revisions in `versions.env`, published them
under immutable revision tags, and pulled each image by manifest digest
from its EC2 host. The containers used host networking and EC2 private IPs.

### First cross-instance smoke test

| Check | Result |
|---|---:|
| Accepted orders, including warmup | 3,000 |
| Trades | 1,052 |
| Market-data events published by Planck | 5,327 |
| Market-data events received by Maxwell | 5,327 |
| Maxwell final sequence cursor | `next_expected=5328` |
| Maxwell final synchronization | `synchronized=true` |
| Maxwell duplicates, rejects, and retransmission requests | 0 each |
| Planck feed send failures | 0 |

The load generator used one session over loopback on the Planck host,
with 1,000 warmup orders and 2,000 timed orders. The market-data leg
crossed the VPC from Planck to Maxwell. The observed order-response
latencies were about 215 microseconds at p50 and 335 microseconds at p99
for that loopback workload.

### Repeat a dev deployment

1. Initialize the dev root against the existing S3 backend and review a
   saved plan with the `faraday-deploy` profile before applying.
2. Discover the new instance IDs and private IPs. Wait until both hosts
   are online in Systems Manager and verify cloud-init and Docker on each.
3. Build and publish the pinned images. Pull by digest on each host and
   start Maxwell before Planck using their current private addresses.
4. Run the smoke workload and compare Planck's published event count with
   Maxwell's received count and final sequence cursor.
5. Capture the command outputs and follow the
   [AWS teardown runbook](operations.md#tear-down-the-aws-dev-stack).

The next AWS checks are order entry from a separate load-generator host,
UDP retransmission after a controlled gap, and TCP snapshot and replay
with a final book comparison. Adapt the existing local test harnesses
for the EC2 network before running those checks.
