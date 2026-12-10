# Operations

[Home](../README.md)

## Operational principles

Planck is the authoritative matching engine.

Maxwell maintains derived market state and must not silently
continue with an invalid or incomplete book.

Faraday coordinates application lifecycle, configuration,
testing and evidence collection.

Operational procedures should preserve:

- Sequence integrity.
- Explicit synchronization state.
- Predictable application lifecycle.
- Reproducible configuration.
- Diagnostic evidence.

## Preflight checks

Before starting a deployment:

```bash
docker info
docker compose version
docker compose config --quiet
docker compose ps -a
```

Confirm that:

- Required images are available locally.
- Application revisions match the intended deployment.
- The configured subnet does not conflict with another network.
- No previous test owns the Compose project.
- Shared market configuration agrees across services.
- Sufficient memory, CPU and disk space are available.

Inspect image identifiers:

```bash
docker image inspect planck:dev \
    --format '{{.Id}}'

docker image inspect maxwell:dev \
    --format '{{.Id}}'
```

## Normal startup

For a clean live session, start Maxwell first:

```bash
docker compose up -d maxwell
docker compose logs --tail=30 maxwell
```

Wait for its listening message.

Start Planck:

```bash
docker compose up -d planck
docker compose logs --tail=30 planck
```

Wait for Planck to report `ready`.

Verify both containers:

```bash
docker compose ps
```

Container startup alone does not establish application
readiness or market-data synchronization.

## Recovery-enabled startup

Use the TCP recovery overlay consistently:

```bash
docker compose \
    -f compose.yaml \
    -f compose.recovery.yaml \
    up -d maxwell
```

Wait for Maxwell readiness before starting Planck:

```bash
docker compose \
    -f compose.yaml \
    -f compose.recovery.yaml \
    up -d planck
```

The recovery overlay replaces service command lists.

Do not accidentally recreate a recovery-enabled service
using only the base Compose configuration.

## Runtime health

Inspect application logs:

```bash
docker compose logs --tail=50 planck maxwell
```

Inspect resource usage:

```bash
docker stats --no-stream
```

A healthy converged live workload should exhibit:

- Expected accepted-order count.
- Continuing market-data publication.
- Expected upstream sequence progression.
- Synchronized Maxwell state.
- Internally consistent Maxwell books.
- No unexplained protocol errors.
- No unexplained engine stalls.
- No unexpected application exits.

Recovery counters can legitimately increase during
transport impairment.

Interpret counters relative to the workload phase.

## Graceful shutdown

Stop new workload submissions and allow outstanding
activity to converge.

For ordinary completed workloads:

```bash
docker compose stop maxwell
docker compose stop planck
```

Collect diagnostic evidence before removing containers:

```bash
mkdir -p artifacts/manual

docker compose logs --no-color planck \
    > artifacts/manual/planck.log

docker compose logs --no-color maxwell \
    > artifacts/manual/maxwell.log

docker compose ps -a \
    > artifacts/manual/containers.txt

docker compose config \
    > artifacts/manual/compose.resolved.yaml
```

Use a unique artifact directory for each operational run
when historical evidence must be retained.

Remove the stack:

```bash
docker compose --profile tools down --remove-orphans
```

For a recovery-enabled deployment, use both Compose files
for shutdown and cleanup.

## Nonempty book shutdown

Independent book tests deliberately preserve resting orders.

Keep the order-entry client connected until the required
book exports are complete.

Disconnecting the client prematurely can cause Planck to
cancel its resting orders.

Stop Maxwell before Planck and collect both exports from
the stopped containers.

Use the dedicated book test scripts rather than manually
reproducing their shutdown coordination.

## Restart policy

Automatic container restarts are disabled deliberately.

A Planck restart can reset its upstream sequence.

Maxwell does not yet establish restart epoch detection
or durable cross-session recovery.

For a clean restart:

1. Stop workload submissions.
2. Preserve application logs and relevant artifacts.
3. Stop Maxwell.
4. Stop Planck.
5. Remove the previous stack.
6. Start Maxwell.
7. Start Planck.
8. Verify a fresh synchronized session.

Do not assume restarting Planck alone is safe.

Restarting Maxwell against a running Planck may be
recoverable through UDP or TCP, depending on configuration,
history availability and recovery limits.

Use the tested recovery procedures.

## Troubleshooting

### Containers fail to start

```bash
docker compose ps -a
docker compose logs --tail=100 planck maxwell
docker compose config
```

Check image availability, configuration, memory limits,
network conflicts and application exit codes.

### Maxwell does not synchronize

Inspect:

- Planck published sequence.
- Maxwell next expected sequence.
- UDP retransmission requests.
- Refused recovery requests.
- TCP snapshot and replay activity.
- Rejected and foreign datagrams.
- Recovery deadlines.

A running process is not necessarily synchronized.

### UDP recovery is unavailable

Determine whether the requested range exceeds retained
history or Maxwell's recovery policy.

If TCP fallback is configured, inspect the recovery
endpoint and Planck recovery counters.

Without a usable recovery path, Maxwell is expected to
fail closed.

### TCP recovery fails

Check:

- Whether the recovery overlay is active.
- The configured recovery address and port.
- Network reachability.
- Snapshot and replay capacity.
- Recovery protocol errors.
- Timeouts and overruns.
- Recovery mirror event loss.

Preserve logs before attempting another recovery.

### Book comparison fails

Preserve all three CSV files:

```text
expected.csv
planck.csv
maxwell.csv
```

Determine whether the difference originates in the
workload, authoritative state, snapshot, replay or
live-event reconciliation.

Do not discard the evidence by immediately rerunning
the test.

### Harness reports address already in use

The controlled recovery harness uses:

| Port | Protocol |
|---|---|
| 39100 | UDP |
| 39102 | TCP |

Inspect the harness log and local socket state:

```bash
sudo ss -lntup | grep -E '39100|39102'
```

Also inspect TCP sockets that may remain in TIME-WAIT:

```bash
ss -tan | grep ':39102'
```

Check for leftover containers:

```bash
docker compose ps -a
```

A transient bind failure occurred when the replay and
concurrent-book tests were executed consecutively.

The concurrent-book test subsequently passed without
application modifications.

The exact socket lifecycle cause was not established.

Run the tests sequentially and allow the previous
harness to release its sockets.

Do not terminate unrelated processes or modify system-wide
TCP settings merely to make a test pass.

Future harness improvements should consider dynamically
allocated ports and explicit socket lifecycle management.

### Network fault tests fail

Verify local kernel support:

```bash
command -v tc
command -v nsenter
command -v ip
```

Inspect netem availability and sudo permissions.

Confirm that the Docker daemon is local and that the
target process belongs to the intended container.

Never apply namespace fault injection to an unverified
process or remote Docker host.

## Artifact retention

Artifacts are generated locally and excluded from Git.

Retain important runs with:

- Application revisions.
- Image identifiers.
- Resolved configuration.
- Application logs.
- Workload parameters.
- Benchmark statistics.
- Recovery counters.
- Independent verification results.

Logs are subject to rotation.

Collect them before removing containers.

## Operational security

The local reference deployment uses an internal Docker
bridge and does not publish service ports.

The application protocols should not be exposed directly
to the public Internet.

The AWS dev deployment uses private networking, restricted security
groups, and IAM-based administration through Systems Manager.

Do not commit credentials, private keys, Terraform state
or generated environment secrets.

See [Deployment](deployment.md) for the AWS setup and smoke-test results.

## AWS Terraform operations

See [Deployment](deployment.md) for first-time setup and the separate bootstrap procedure.

From the repository root, renew an expired dev session and verify the account and role:

```bash
aws sso login --profile faraday-dev --use-device-code --no-browser
aws sts get-caller-identity --profile faraday-dev --no-cli-pager
```

Use the dev profile for routine plans:

```bash
AWS_PROFILE=faraday-dev terraform -chdir=terraform/environments/dev plan
```

Review the plan against the change you intended. With an empty state and the dev configuration in place, expect Terraform to propose creating the stack. After a successful apply, an unchanged stack should normally produce `No changes`.

| Symptom | What to check |
|---|---|
| SSO session expired or missing | Run `aws sso login` and verify the account and role with STS. |
| `AccessDenied` during backend initialization or state reads | Verify the bucket, region, state key, and role. Check `s3:ListBucket` on the bucket and `s3:GetObject` on the state object. |
| `AccessDenied` acquiring or releasing the lock | Check `s3:GetObject`, `s3:PutObject`, and `s3:DeleteObject` on `dev/terraform.tfstate.tflock`. |
| Terraform reports an existing lock | Check for an active run with the operator identified in the error. Wait for that run to finish. If your own lock remains after a failed run, verify the run has stopped before using `terraform force-unlock` with the reported lock ID in the dev root. |
| Terraform reports a backend change | Verify the intended bucket and state key before reinitializing. Use `init -migrate-state` when intentionally moving existing state. |

### State and recovery

The dev root stores its state at `dev/terraform.tfstate` in the bucket configured in `terraform/environments/dev/backend.tf`. If state is missing or damaged, pause applies and coordinate recovery from an S3 object version with the state owner. Review the resulting plan before resuming changes.

The bootstrap root uses local state. The bootstrap operator should keep a private backup of `terraform/bootstrap/terraform.tfstate` and tell the team who can retrieve it. If the local copy is lost, recover the backup before working on the bucket again. Running bootstrap from an empty state can create a second bucket.

Commit the provider lockfiles. Keep `.terraform/`, state files and backups, saved plans, and credentials out of Git.

### Pause the AWS dev stack

Stop the two dev instances from the EC2 console in N. Virginia or with
`aws ec2 stop-instances` using the deployment profile. Verify both show
`stopped`. Stopping saves EC2 compute charges. Interface endpoints, EBS
volumes, and ECR image storage can continue to incur charges.

### Tear down the AWS dev stack

1. Capture logs, test results, application revisions, and image digests.
2. In ECR in N. Virginia, empty `faraday/planck` and `faraday/maxwell`
   using an identity with `ecr:BatchDeleteImage` on those repositories.
   Leave the repositories for Terraform to remove. Deleting the images
   removes the published copies. Rebuild them from the pinned revisions
   for the next deployment.
3. From the Faraday repository root, save and review the destroy plan:

   ```bash
   AWS_PROFILE=faraday-deploy \
     terraform -chdir=terraform/environments/dev plan -destroy -out=dev-destroy.tfplan
   ```

4. After review, apply the saved plan and confirm the dev state is empty.
   Applying a saved plan proceeds without another confirmation prompt.

   ```bash
   AWS_PROFILE=faraday-deploy \
     terraform -chdir=terraform/environments/dev apply dev-destroy.tfplan &&
   AWS_PROFILE=faraday-deploy \
     terraform -chdir=terraform/environments/dev state list
   ```

5. Verify the Faraday instances, root volumes, and interface endpoints
   are gone in the N. Virginia console. The separate bootstrap S3 state
   bucket remains and may incur storage and request charges.

If the apply reports `RepositoryNotEmptyException`, check both repositories
for remaining images. Terraform may already have removed the other dev
resources. After emptying the repositories, generate a fresh destroy plan
and review the remaining actions before applying.
