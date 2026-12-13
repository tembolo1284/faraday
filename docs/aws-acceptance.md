# Faraday AWS Acceptance

## 1. Purpose

The AWS acceptance suite validates the distributed execution
and market-data recovery architecture across three private
EC2 hosts.

The suite integrates:

- Planck matching engine.
- Maxwell market-data reconstruction and recovery.
- Ferrumdesk execution accounting.
- Faraday infrastructure and lifecycle orchestration.

The acceptance suite is not a production trading deployment.

## 2. Infrastructure topology

The deployment uses three private application hosts:

| Host | Responsibility |
| --- | --- |
| Planck | Order entry, matching and recovery |
| Maxwell | Feed ingestion and book reconstruction |
| Execution client | Ferrumdesk, recovery gate and controller |

All application hosts are deployed within the development VPC
in us-east-1.

Remote management uses AWS Systems Manager.

Application hosts do not require public IP addresses.

## 3. Application network flows

| Source | Destination | Protocol | Port |
| --- | --- | --- | --- |
| Execution client | Planck | TCP | 9000 |
| Planck | Maxwell | UDP | 9100 |
| Maxwell | Planck | UDP | 30000 |
| Maxwell | Planck | TCP | 30002 |
| Planck | Execution client | UDP | 39100 |
| Execution client | Maxwell | UDP | 9100 |
| Maxwell | Execution client | TCP | 39102 |
| Execution client | Planck | TCP | 30002 |

The last four flows support the distributed recovery gate.

Security group rules use security group references rather
than unrestricted application ingress.

## 4. Acceptance scenarios

### 4.1 Live execution

Ferrumdesk submits orders to Planck while Maxwell consumes
the live market-data feed.

Acceptance requires:

- Successful order entry and execution.
- Consistent execution accounting.
- Synchronized Maxwell state.
- Identical expected and reconstructed order books.
- Remaining sell quantity of six at price 10004.
- Successful container shutdown and cleanup.

### 4.2 Late-start UDP recovery

Planck processes the initial execution workload before
Maxwell starts.

Maxwell detects the missing history and recovers it using
UDP retransmission.

Acceptance requires:

- Positive retransmission request counts.
- Successful recovery of missing market-data events.
- Synchronized Maxwell state.
- Identical final order books.

### 4.3 Late-start TCP recovery

UDP recovery is deliberately unavailable to Maxwell.

Maxwell obtains an authoritative snapshot using the
TCP recovery service.

Acceptance requires:

- Successful authoritative snapshot recovery.
- Synchronized Maxwell state.
- Consistent order books.
- No successful UDP retransmission.

### 4.4 Gated TCP replay

The execution client generates 100000 historical orders.

The resulting event history exceeds the bounded replay
history capacity.

Ferrumdesk then creates the initial resting sell order
with a remaining quantity of six.

Maxwell starts and requests an authoritative snapshot.

The recovery gate holds the snapshot while the controller
authorizes an additional Ferrumdesk fill.

The additional fill reduces the resting quantity to four.

The gate suppresses the corresponding UDP event and
observes the subsequent heartbeat watermark.

The snapshot is released.

Maxwell recovers the missing event through TCP replay.

Acceptance requires:

- Exactly one authoritative snapshot held and released.
- Exactly one suppressed post-snapshot event.
- Exactly one TCP replay request.
- Exactly one replayed event.
- No recovery gate errors.
- No unexpected recovery protocol errors.
- Identical expected, Planck and Maxwell order books.
- Remaining sell quantity of four at price 10004.
- Successful execution-client shutdown.
- Successful independent evidence verification.

## 5. Sequence invariants

Let H be the number of historical market-data events.

The initial Ferrumdesk execution contributes two events.

The snapshot checkpoint is:

    C = H + 2

The gated fill contributes one additional event.

The final published event count is:

    F = C + 1

The final next-expected sequence is:

    N = C + 2

The acceptance verifier checks these relationships using
the actual checkpoint rather than assuming a fixed
historical event count.

## 6. Local prerequisites

Before provisioning AWS infrastructure:

1. Verify that all repositories are clean.
2. Confirm the intended Planck and Maxwell revisions.
3. Build the current Ferrumdesk execution-test binary.
4. Validate the execution-client image.
5. Run the offline regression suites.
6. Run the local AWS supervisor integration test.
7. Review the Terraform configuration and planned changes.

The execution-client binary must support:

    PLANCK_TEST_FILL_GATE

The local image builder verifies that the executable
inside the image matches the supplied binary.

The presence of the environment variable marker is a
packaging safeguard, not a substitute for behavioral
integration testing.

## 7. Local image validation

From the Faraday repository:

    ./scripts/publish-execution-images.sh \
        --validate-only \
        "$HOME/rust-workspace/ferrumdesk/target/faraday/planck-live-linux-amd64"

This operation does not contact AWS.

The local recovery integration test permits an immutable
Docker image ID only through explicit local authorization.

The normal AWS execution path requires an ECR repository
digest.

Mutable image tags are not accepted by the recovery
supervisor.

## 8. Offline regression suite

Run:

    for test in \
        test-aws-execution.py \
        test-aws-recovery.py \
        test-aws-recovery-client.py \
        test-aws-recovery-artifacts.py \
        test-aws-recovery-lifecycle.py \
        test-recovery-protocol.py \
        test-recovery-gate.py \
        test-recovery-controller.py \
        test-recovery-stack.py
    do
        python3 "scripts/$test" -q || exit 1
    done

Validate the shell entrypoints:

    bash -n scripts/build-execution-client.sh
    bash -n scripts/publish-execution-images.sh
    bash -n scripts/local-aws-recovery-test.sh
    bash -n scripts/aws-acceptance-test.sh

Run the real local integration:

    sudo ./scripts/local-aws-recovery-test.sh

No AWS infrastructure is required.

## 9. AWS identity and permissions

The development deployment uses:

    Account: 602530655537
    Region: us-east-1
    Deployment profile: faraday-deploy

Verify the active identity before performing any deployment
or publication operations.

The deployment role requires the appropriate Terraform,
ECR, EC2 discovery and Systems Manager permissions.

Systems Manager command permissions must be scoped to the
current development instances.

Permissions referring to terminated instances must not be
assumed to authorize newly created instances.

## 10. Terraform review

The development environment is located at:

    terraform/environments/dev

Before applying infrastructure changes:

- Format and validate the configuration.
- Confirm the configured remote-state backend.
- Verify the AWS identity and region.
- Generate a saved Terraform plan.
- Review all resources and security group changes.
- Review instance types and estimated operating costs.
- Confirm the intended resource lifecycle.

Do not apply a plan until its contents have been reviewed.

The acceptance runner never applies Terraform automatically.

## 11. Image publication

After the infrastructure has been explicitly approved and
the required ECR repositories exist, publish the images:

    AWS_PROFILE=faraday-deploy \
        ./scripts/publish-execution-images.sh \
        --allow-aws \
        "$HOME/rust-workspace/ferrumdesk/target/faraday/planck-live-linux-amd64" \
        artifacts/aws-execution-images.json

The publication script verifies:

- Expected AWS account.
- Required ECR repositories.
- Linux AMD64 image architecture.
- Immutable local image IDs.
- Gated-fill executable marker.
- Packaged executable equality.
- Remote image configuration digest.

The output manifest contains the three immutable ECR
image references.

A separate provenance document records image identities,
source revisions and the execution binary checksum.

## 12. Acceptance planning

Validate the acceptance plan:

    ./scripts/aws-acceptance-test.sh \
        --plan \
        artifacts/aws-execution-images.json

Planning mode validates the manifest without contacting AWS.

## 13. Execute acceptance

After infrastructure readiness, image publication and
permission checks have completed:

    ./scripts/aws-acceptance-test.sh \
        --allow-aws \
        --profile faraday-deploy \
        artifacts/aws-execution-images.json

The scenarios execute sequentially.

The runner stops on the first failure.

Each scenario must produce passing evidence.

The runner does not create or destroy infrastructure.

## 14. Evidence layout

Acceptance artifacts are stored under:

    artifacts/aws-acceptance/<timestamp>-<run-id>/

The expected structure is:

    images.json
    scenarios.tsv
    results.env
    live.log
    live/
    late-start-udp.log
    late-start-udp/
    late-start-tcp.log
    late-start-tcp/
    gated-tcp-replay.log
    gated-tcp-replay/

Individual scenario directories contain the corresponding
execution logs and verification evidence.

The gated recovery scenario additionally records controller,
gate, client and distributed orchestration results.

## 15. Failure handling

A failed scenario must not be reported as successful.

Investigate the first failing scenario using its retained
evidence.

The distributed recovery runner attempts to clean up its
run-owned containers and supervisor processes.

Failed-run remote evidence may be retained for investigation.

Do not delete retained evidence before reviewing it.

Do not increase recovery timeouts merely to suppress a
failure.

Do not rerun the entire acceptance suite until the cause
of the failing scenario is understood.

## 16. Infrastructure teardown

Infrastructure teardown is an explicit operational step.

After acceptance:

1. Confirm that evidence has been retrieved.
2. Review any cleanup errors.
3. Generate and review a Terraform destroy plan.
4. Apply the approved destroy plan.
5. Verify that the development Terraform state is empty.
6. Verify the absence of development EC2 instances.
7. Verify the absence of development EBS volumes.
8. Verify the absence of development VPC endpoints.
9. Verify the expected ECR repository and image cleanup.

The separate Terraform state bootstrap bucket is retained.

Do not destroy the bootstrap state infrastructure as part
of normal development teardown.

## 17. Completion criteria

The AWS acceptance milestone is complete when:

- All four scenarios pass on the private AWS hosts.
- Every scenario has retained verification evidence.
- No unexplained container or supervisor cleanup failures
  remain.
- The final order books agree.
- The development infrastructure is destroyed.
- The final resource inventory has been reviewed.

Local integration success alone does not satisfy the AWS
acceptance milestone.

## 18. Subsequent development

After distributed AWS acceptance, the next integration
phase introduces Ferrumlog for structured event collection
and operational observability.

Ferrumquant and RiskRT follow once the execution and
market-data infrastructure is stable.

The Dirac strategy engine and Pauli execution gateway
belong to subsequent closed-loop trading integration.

The current acceptance suite remains independent of these
future components.
