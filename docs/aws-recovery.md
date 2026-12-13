# Distributed AWS Recovery

## 1. Purpose

Faraday validates distributed exchange execution,
market-data recovery and order-book consistency
using Planck, Maxwell and Ferrumdesk.

The AWS recovery scenario extends the validated
local gated TCP replay test to three private
EC2 instances.

The test deliberately suppresses one market-data
event while Maxwell is recovering an authoritative
TCP snapshot. Maxwell must recover the missing
event through TCP replay and reconstruct the
correct final order book.

## 2. Validation status

| Scenario | Local | AWS |
| --- | --- | --- |
| Live execution | Passed | Passed |
| Late-start UDP recovery | Passed | Pending |
| TCP snapshot fallback | Passed | Pending |
| Gated TCP replay | Passed | Pending |
| Standalone recovery integration | Passed | Pending |

The standalone local recovery stack passed four
consecutive real application integration runs.

Each run demonstrated:

- One authoritative snapshot.
- One suppressed market-data event.
- One TCP replay request.
- One replayed market-data event.
- Matching expected, Planck and Maxwell books.
- Successful Ferrumdesk execution accounting.
- Successful independent gate verification.

The AWS preparation and execution-client supervisor
are under development. AWS gated recovery is not
yet an operationally validated scenario.

## 3. Deployment topology

The distributed test uses three EC2 instances
within the Faraday development VPC.

### Planck host

Responsibilities:

- Order entry.
- Matching and execution.
- UDP market-data publication.
- TCP snapshot and replay service.
- Authoritative order-book export.

### Maxwell host

Responsibilities:

- UDP market-data ingestion.
- Sequence validation.
- TCP snapshot recovery.
- TCP replay recovery.
- Reconstructed order-book export.

### Execution-client host

Responsibilities:

- Ferrumdesk execution test.
- Recovery gate.
- Recovery controller.
- Keepalive order-entry session.
- Independent evidence verification.
- Execution-client process supervision.

The gate, controller and Ferrumdesk remain on
the same host to avoid distributed filesystem
coordination or SSM latency in the recovery
timing window.

## 4. Network flows

All application traffic uses private addresses.

| Source | Destination | Protocol | Port |
| --- | --- | --- | --- |
| Execution client | Planck | TCP | 9000 |
| Planck | Execution client | UDP | 39100 |
| Execution client | Maxwell | UDP | 9100 |
| Maxwell | Execution client | TCP | 39102 |
| Execution client | Planck | TCP | 30002 |

The recovery gate receives Planck market data
on UDP port 39100.

The gate forwards eligible datagrams to Maxwell
on UDP port 9100.

Maxwell sends TCP recovery requests to the gate
on port 39102.

The gate proxies those requests to Planck
on TCP port 30002.

Security groups must authorize the required
flows using security group references.

No public application ingress is required.

The existing direct UDP retransmission path
remains available for the separate late-start
UDP recovery scenario.

## 5. Components

### aws-execution-test.py

Existing AWS execution runner.

Provides:

- AWS account validation.
- EC2 discovery.
- SSM connectivity checks.
- Remote command execution.
- Live execution and recovery modes.

### aws-recovery-test.py

Distributed recovery preparation.

Provides:

- Digest-pinned image validation.
- Host topology validation.
- Run-specific remote directories.
- Source staging.
- SHA-256 verification.
- Offline deployment planning.
- Scoped preparation cleanup.

Distributed workload orchestration is implemented.
Remote integration validation remains pending.

### aws-recovery-client.py

Execution-client workload supervisor.

Provides:

- Recovery gate lifecycle.
- Ferrumdesk container lifecycle.
- Keepalive order-entry session.
- Recovery controller lifecycle.
- Readiness and completion markers.
- Independent gate verification.
- Execution-client evidence.

Remote execution and lifecycle regression
coverage remain pending.

### recovery-protocol.py

Binary recovery protocol parsing and strict
Planck wire validation.

### recovery-gate.py

UDP relay and TCP recovery proxy.

Supports controlled snapshot holding,
market-data suppression and replay forwarding.

### recovery-controller.py

Coordinates the gated Ferrumdesk fill,
heartbeat observation, snapshot release and
replay completion.

### verify-recovery-gate.py

Independently verifies recovery evidence.

### tcp-recovery-stack-test.sh

Validated local integration reference.

Uses the actual Planck, Maxwell and Ferrumdesk
applications with the standalone recovery
components.

## 6. Recovery sequence

The intended distributed orchestration is:

1. Discover the three private EC2 hosts.
2. Validate image digests and source files.
3. Stage and verify recovery components.
4. Start the execution-client supervisor.
5. Wait for the recovery gate to become ready.
6. Start Planck with its redirected UDP feed.
7. Generate historical traffic exceeding the
   UDP retransmission history capacity.
8. Verify historical workload convergence.
9. Authorize the execution-client workload.
10. Establish the Ferrumdesk initial resting
    order and keepalive session.
11. Start the recovery controller.
12. Wait for execution-client readiness.
13. Start Maxwell.
14. Capture and hold the authoritative snapshot.
15. Authorize the gated Ferrumdesk fill.
16. Suppress the post-snapshot market-data event.
17. Observe the advanced heartbeat watermark.
18. Release the snapshot.
19. Forward the TCP replay response.
20. Verify Maxwell convergence.
21. Stop Maxwell and export its book.
22. Stop Planck and export its book.
23. Verify Ferrumdesk execution accounting.
24. Verify independent gate evidence.
25. Collect and compare all order books.
26. Clean up run-owned resources.

Steps 14 through 19 must not require SSM
round trips.

## 7. Execution-client markers

The supervisor exposes run-specific filesystem
markers.

| Marker | Meaning |
| --- | --- |
| gate-ready | Recovery proxy is listening |
| start-client | Historical workload completed |
| ready | Ferrumdesk and controller are ready |
| recovery-complete | Gated replay completed |
| passed | Final verification and cleanup passed |

The outer orchestrator creates start-client.

The supervisor creates the remaining markers.

The recovery-complete marker is not sufficient
to declare the entire test successful.

The final passed marker requires successful
venue shutdown, Ferrumdesk completion,
independent gate verification and container
cleanup.

The outer orchestrator must additionally
verify the exported Planck and Maxwell books.

## 8. Sequence invariants

Let C denote the authoritative snapshot
checkpoint.

The expected recovery sequence is:

- Snapshot checkpoint: C.
- Suppressed market-data event: C + 1.
- Final published event: C + 1.
- Heartbeat watermark: C + 2.
- Maxwell next expected sequence: C + 2.

The absolute checkpoint can vary between
executions because of historical workload
behavior.

Acceptance must depend on the observed
checkpoint and relative sequence invariants,
not a hardcoded historical event count.

## 9. Book invariants

The initial resting order is:

- Instrument: 1.
- Side: SELL.
- Price ticks: 10004.
- Remaining quantity: 6.

After the gated fill:

- Instrument: 1.
- Side: SELL.
- Price ticks: 10004.
- Remaining quantity: 4.

The resting order ID must remain unchanged
across the gated fill.

Expected, Planck and Maxwell CSV exports
must contain identical order-book records.

Ferrumdesk must complete its execution
accounting assertions successfully.

## 10. Recovery acceptance criteria

| Metric | Expected |
| --- | --- |
| Snapshot rows | 1 |
| Snapshots held | 1 |
| Snapshots released | 1 |
| Suppressed events | 1 |
| Forwarded post-snapshot events | 0 |
| TCP replay requests | 1 |
| TCP replayed events | 1 |
| Remaining resting orders | 1 |
| Remaining quantity | 4 |
| Book discrepancies | 0 |
| Gate worker errors | 0 |
| Ferrumdesk test failures | 0 |

Additional Planck and Maxwell shutdown
statistics must be checked by the outer
orchestrator.

These include synchronization, book
consistency, retransmission behavior,
recovery errors and disconnect cancellations.

## 11. Evidence

Expected local orchestration evidence:

- recovery-plan.json
- topology.json
- recovery-preparation.json
- SSM command invocation records

Expected execution-client evidence:

- client-result.json
- gate/gate-final.json
- gate-verified.json
- controller/controller.json
- expected.csv
- ferrumdesk.log
- controller.log
- gate.log
- verifier.log

Expected final distributed evidence:

- planck.csv
- maxwell.csv
- planck.log
- maxwell.log
- results.env

Remote artifact collection is pending.

Artifacts should be retained after failed
runs whenever possible.

## 12. Offline development

From the Faraday repository root:

    python3 -m py_compile scripts/aws-recovery-test.py
    python3 -m py_compile scripts/aws-recovery-client.py

    python3 scripts/test-aws-execution.py -q
    python3 scripts/test-aws-recovery.py -q
    python3 scripts/test-recovery-protocol.py -q
    python3 scripts/test-recovery-gate.py -q
    python3 scripts/test-recovery-controller.py -q
    python3 scripts/test-recovery-stack.py -q

Offline planning:

    run_dir="artifacts/aws-recovery-plan/$(date -u +%Y%m%dT%H%M%SZ)-$$"

    ./scripts/aws-recovery-test.py \
        artifacts/aws-execution-images.json \
        "$run_dir" \
        --action plan

Offline planning must not contact AWS.

Remote preparation requires explicit
authorization through --allow-aws.

Do not execute remote preparation until the
deployment review has been completed.

## 13. Resource lifecycle

AWS resources are temporary integration
infrastructure.

The intended deployment sequence is:

1. Review Terraform configuration.
2. Review the Terraform plan.
3. Estimate expected infrastructure costs.
4. Obtain deployment approval.
5. Provision the development environment.
6. Scope SSM permissions to the new instances.
7. Publish or validate required image digests.
8. Execute all four AWS integration scenarios.
9. Collect evidence.
10. Destroy temporary development resources.
11. Verify that temporary resources are absent.

The separate Terraform state bucket remains
outside the temporary development lifecycle.

No infrastructure should be provisioned
during offline development.

## 14. Security and cleanup

Recovery runs use unique run identifiers.

Remote staging directories and containers
must be scoped to their owning run.

Cleanup must verify ownership before removing
files or containers.

Container execution uses:

- Host networking for application connectivity.
- Dropped Linux capabilities.
- No new privileges.
- Bounded Docker log rotation.
- Digest-pinned images.

The execution-client exchange directory must
be writable by the non-root Ferrumdesk
container user.

The recovery supervisor currently runs as a
host process in the temporary test environment.

This is a test orchestration design, not a
production deployment security model.

## 15. Remaining implementation

Before AWS deployment:

- Stage the execution-client supervisor.
- Stage the existing book workload helper.
- Add permanent supervisor regression tests.
- Implement remote historical workload execution.
- Implement distributed service startup.
- Implement bounded remote readiness polling.
- Implement convergence assertions.
- Implement remote artifact collection.
- Implement failure-safe process cleanup.
- Review Terraform security group rules.
- Validate the execution image entrypoint.
- Validate SSM payload and output limits.
- Run the complete offline regression suite.

After the distributed recovery tests pass,
Faraday can proceed to Ferrumlog integration,
followed by Ferrumquant and RiskRT.

## 16. Distributed command generation

The recovery preparation runner now generates
distributed service commands.

The generated commands are retained in:

    distributed-commands.json

The command plan includes:

- Run-specific Planck container name.
- Run-specific Maxwell container name.
- Planck startup arguments.
- Maxwell startup arguments.
- Execution-client supervisor arguments.
- Transient systemd service startup.
- Client readiness polling.
- Historical workload authorization.
- Ownership-checked service shutdown.
- Ownership-checked container cleanup.

Command generation is separate from workload
execution.

The runner supports a separate run action for
the distributed workload. Remote execution
requires deployment approval.

## 17. Supervisor lifecycle

The execution-client supervisor is intended
to run as a transient systemd service.

The service name includes the recovery run ID.

The service configuration includes:

- Type=exec.
- RuntimeMaxSec=900.
- TimeoutStopSec=30.
- KillMode=control-group.
- UMask=0022.

The supervisor maintains local coordination
between the recovery gate, Ferrumdesk and
recovery controller.

SSM is used for coarse-grained lifecycle
operations rather than individual recovery
events.

The supervisor must be stopped before its
run directory is removed.

A failed supervisor must not be treated as
a successful recovery run.

Systemd process termination does not replace
ownership-checked Docker container cleanup.

## 18. Source staging

The execution-client host receives seven
Python source files:

- recovery-protocol.py
- recovery-gate.py
- recovery-controller.py
- verify-recovery-gate.py
- aws-recovery-client.py
- book-workload.py
- aws-recovery-artifacts.py

Every source file is compiled locally before
staging.

The remote staging process verifies the
SHA-256 checksum of every source file.

Remote compilation and command-line help
checks are performed before execution.

The remote directory is scoped to a unique
recovery run identifier.

## 19. Bounded evidence retrieval

SSM command output has finite size limits.

Large evidence files must not be retrieved
using an unbounded cat command.

The artifact retrieval module transfers
files using bounded base64-encoded chunks.

Current limits:

- Raw chunk size: 8192 bytes.
- Maximum individual file: 16777216 bytes.
- SHA-256 digest verification.
- Exact decoded chunk-length verification.
- Remote metadata verification before and
  after transfer.

Files are initially written using a partial
filename.

A file is published under its final name
only after its size and SHA-256 digest
have been verified.

Partial files may be retained after failed
retrieval for diagnostic purposes.

Artifacts must be collected after the
corresponding writers have completed.

Large logs should be filtered or bounded
before transfer when appropriate.

## 20. Recovery security group additions

Four new application flows support the
distributed recovery proxy.

| Source | Destination | Protocol | Port |
| --- | --- | --- | --- |
| Planck | Execution client | UDP | 39100 |
| Execution client | Maxwell | UDP | 9100 |
| Maxwell | Execution client | TCP | 39102 |
| Execution client | Planck | TCP | 30002 |

Each flow creates one ingress rule and one
egress rule.

The existing direct application flows
remain unchanged.

No public CIDR-based application ingress
is introduced.

The security group configuration can be
formatted and validated offline.

The infrastructure must not be applied
until the complete deployment review.

## 21. Supervisor regression tests

Run:

    python3 scripts/test-aws-recovery-client.py -q

The suite covers:

- Endpoint validation.
- Digest-pinned image validation.
- Initial and final order-book validation.
- Docker command construction.
- Gate and controller command construction.
- Readiness marker behavior.
- Timeout and interruption handling.
- Premature process termination.
- Gate failure propagation.
- Ownership-scoped container cleanup.
- Success and failure evidence.
- Real local subprocess termination.

These tests do not require AWS resources.

They do not replace a real Docker-based
supervisor integration test.

## 22. Remaining deployment gates

Before enabling distributed execution:

1. Validate the historical workload command
   against the published Planck image.
2. Integrate the workload lifecycle into
   the outer AWS runner.
3. Add permanent distributed command and
   artifact retrieval regression tests.
4. Validate shared-directory permissions
   with the actual Ferrumdesk container.
5. Verify source staging payload sizes.
6. Implement bounded convergence polling.
7. Verify complete shutdown statistics.
8. Collect all evidence before cleanup.
9. Implement failure-safe supervisor and
   container cleanup.
10. Review Terraform resource changes and
    estimated deployment costs.

The four local standalone gated replay
integration runs remain the validated
behavioral reference.

AWS gated replay remains pending until
the distributed test has actually passed.

## 23. Distributed execution runner

The AWS recovery runner supports four actions:

| Action | Purpose |
| --- | --- |
| plan | Offline source and image validation |
| prepare | Remote source staging and verification |
| run | Complete distributed recovery workflow |
| cleanup | Remove a staged run directory |

Remote actions require explicit --allow-aws
authorization.

The run action is implemented but has not yet
passed AWS integration validation.

Do not execute it before the deployment review.

## 24. Historical workload

The historical workload uses the existing
digest-pinned Planck image.

The image entrypoint is overridden with:

    /usr/local/bin/planck-loadgen

Workload parameters:

| Parameter | Value |
| --- | --- |
| Orders | 100000 |
| Warmup | 0 |
| Sessions | 1 |
| Window | 32 |
| Client ID | 1999 |
| Cross | 20 |
| Depth | 1000 |
| Symbols | 8 |
| Band low | 0 |
| Band ticks | 65536 |

The historical workload runs on the
execution-client host.

No fourth EC2 instance or additional ECR
repository is required.

Planck must converge to 100000 accepted
orders, zero resting orders and zero active
sessions before Ferrumdesk starts.

Published market-data events must exceed
the UDP retransmission history capacity.

The recovery mirror must agree with the
published event count.

## 25. Distributed convergence

Let H denote the observed historical event
count.

The expected snapshot checkpoint is H + 2.

The gated Ferrumdesk fill publishes one
additional market-data event.

Expected final invariants:

| Counter | Expected |
| --- | --- |
| Accepted orders | 100003 |
| Snapshot checkpoint | H + 2 |
| Final published events | H + 3 |
| Maxwell next expected sequence | H + 4 |
| Resting orders | 1 |
| Remaining quantity | 4 |
| TCP snapshots | 1 |
| TCP replay requests | 1 |
| TCP replayed events | 1 |

The absolute historical event count is
observed rather than hardcoded.

Planck convergence requires three stable
observations.

Final shutdown statistics are verified
independently of readiness markers.

## 26. Shutdown and evidence

The runner stops Maxwell before Planck.

This preserves the final reconstructed
Maxwell book while allowing Planck shutdown
to close the Ferrumdesk order sessions.

The supervisor must report successful
Ferrumdesk execution and independent gate
verification.

The outer runner retrieves client artifacts
using bounded, checksum-verified transfers.

Expected, Planck and Maxwell order books
are independently reconciled.

Successful execution is recorded in:

    distributed-result.json
    results.env
    gate-verified.json

A successful results.env is not written
when cleanup fails.

## 27. Failure behavior

The distributed runner attempts to stop
run-owned services and remove run-owned
containers after failure.

Failed-run remote directories are retained
for investigation.

Successful-run remote directories are
removed after evidence collection and
successful cleanup.

Cleanup failures are retained in
distributed-result.json.

Remote evidence must be collected before
destroying the AWS development environment.

The standalone cleanup action only removes
a staged directory. It is not a replacement
for distributed process cleanup.

## 28. Additional regression tests

Run:

    python3 scripts/test-aws-recovery.py -q
    python3 scripts/test-aws-recovery-client.py -q
    python3 scripts/test-aws-recovery-artifacts.py -q

The artifact tests execute actual shell
commands against temporary local files.

They verify:

- Single and multiple chunk retrieval.
- Exact chunk boundaries.
- Binary and empty files.
- SHA-256 integrity.
- Truncation detection.
- Corruption detection.
- Remote metadata changes.
- Invalid paths and chunk ranges.
- Existing destination protection.
- Symlink rejection.
- Nested evidence collection.

These tests do not contact AWS.

## 29. Deployment review checklist

Before applying Terraform:

- Complete all offline regression tests.
- Verify historical loadgen image contents.
- Verify the supervisor with real Docker.
- Verify source upload payload limits.
- Review remote command timeout budgets.
- Review cleanup after partial startup.
- Review security group changes.
- Review the Terraform plan and costs.
- Confirm the deployment profile.
- Confirm SSM permissions for new instances.

The first AWS deployment should validate
all four scenarios before teardown.

AWS acceptance remains pending.
