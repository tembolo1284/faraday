# Deployment

[Home](../README.md)

## Deployment status

| Capability | Status |
|---|---|
| Local Docker images | Implemented |
| Docker Compose orchestration | Implemented |
| Pinned application revisions | Implemented |
| Local integration testing | Validated |
| Local performance testing | Validated |
| Local recovery testing | Validated |
| Terraform infrastructure | Planned |
| AWS deployment | Planned |
| Cloud observability | Planned |
| CI/CD | Planned |
| Cross-instance benchmarking | Planned |

The AWS architecture described below is a proposed design.

It has not yet been provisioned or validated.

## Local deployment

Faraday builds and runs Planck and Maxwell using pinned
application revisions.

```bash
./scripts/bootstrap.sh
./scripts/build.sh
./scripts/smoke-test.sh
```

The base deployment uses `compose.yaml`.

The recovery-enabled deployment additionally uses
`compose.recovery.yaml`.

See [Quick start](quick_start.md).

## AWS deployment objectives

The first cloud deployment should establish:

- Reproducible infrastructure.
- Private application networking.
- Immutable container image selection.
- Restricted administrative access.
- Independent application lifecycle management.
- Centralized operational evidence.
- Cross-instance performance measurements.
- Predictable infrastructure teardown.

The initial objective is an experimental trading
infrastructure, not a production exchange.

## Proposed AWS architecture

```mermaid
flowchart TD
    DEV[Developer or CI/CD] --> ECR[Amazon ECR]
    DEV --> TF[Terraform]
    TF --> VPC

    subgraph VPC[AWS VPC]
        subgraph AZ[Single Availability Zone]
            subgraph PRIVATE[Private application subnet]
                P[EC2 Planck]
                M[EC2 Maxwell]
                L[Optional EC2 load generator]

                L -->|TCP 9000| P
                P -->|UDP 9100| M
                M -->|UDP 30000| P
                M <-->|TCP 30002| P
            end
        end
    end

    ECR -. Container images .-> P
    ECR -. Container images .-> M

    P --> CW[CloudWatch]
    M --> CW
    L --> S3[S3 test artifacts]

    SSM[Systems Manager] -. Administration .-> P
    SSM -. Administration .-> M
    SSM -. Administration .-> L
```

## Compute strategy

### Planck instance

Dedicated EC2 instance for:

- Matching engine.
- TCP order entry.
- UDP market-data publication.
- UDP retransmission service.
- Optional TCP recovery service.

Prefer compute-optimized x86-64 instances initially.

The existing container images target linux/amd64.

ARM-based instances require compatible builds and
separate performance validation.

### Maxwell instance

Dedicated EC2 instance for:

- UDP market-data ingestion.
- Sequence validation.
- Order-book reconstruction.
- Recovery coordination.
- Downstream publication where configured.

Separate compute resources allow independent
measurement of application and network behavior.

### Load generator

Initially, the load generator may run on a controlled
host with private network access.

For meaningful distributed benchmarks, use a dedicated
EC2 load-generator instance.

This avoids consuming Planck or Maxwell CPU resources
with workload generation.

The load-generator instance can be provisioned only
when required.

## Network design

The initial deployment should place application
instances in the same Availability Zone.

This reduces network variability and avoids unnecessary
cross-AZ traffic during baseline experiments.

Use a private VPC subnet and private IPv4 addresses.

Do not assign public IP addresses to application
instances.

AWS deployment should use unicast market data.

Do not assume ordinary VPC networking supports the
same multicast behavior as a local network.

## Security groups

Proposed application traffic:

| Source | Destination | Protocol | Port |
|---|---|---|---:|
| Load generator | Planck | TCP | 9000 |
| Planck | Maxwell | UDP | 9100 |
| Maxwell | Planck | UDP | 30000 |
| Maxwell | Planck | TCP | 30002 |

UDP retransmission responses must also be permitted
to the Maxwell receiving endpoint.

The TCP recovery rule is required only when that
service is enabled.

Use security-group references where practical rather
than broad CIDR ranges.

Administrative access should use Systems Manager
Session Manager rather than public SSH.

No public application ingress is required.

## Private service connectivity

Private instances need connectivity to AWS services
used for:

- Container image retrieval.
- Systems Manager.
- CloudWatch Logs and Metrics.
- Artifact storage.

Possible implementations include:

- VPC interface endpoints.
- An S3 gateway endpoint.
- Controlled NAT-based outbound access.

The final selection should account for cost, required
services, regional support and operational complexity.

Private instances must have an explicitly designed
bootstrap and package-installation path.

Do not assume an isolated subnet can reach public
package repositories.

## Container registry

Use Amazon Elastic Container Registry.

Proposed repositories:

```text
faraday/planck
faraday/maxwell
```

Container images should include:

- Application source revision.
- Build metadata.
- Target architecture.
- Reproducible build configuration.

Deploy using immutable image digests or appropriately
protected revision-specific tags.

Do not use a mutable `latest` tag as the deployment
source of truth.

Registry lifecycle policies should limit accumulation
of obsolete images.

## IAM

Use dedicated instance roles with least-privilege
permissions.

Instance permissions should be limited to required
operations such as:

- Pulling approved container images.
- Publishing application logs and metrics.
- Systems Manager connectivity.
- Writing authorized test artifacts.

Use temporary credentials through instance profiles.

Do not distribute long-lived AWS access keys to
application containers.

CI/CD should eventually authenticate using GitHub
Actions OIDC and a dedicated AWS role.

## Proposed Terraform layout

```text
faraday/
└── terraform/
    ├── bootstrap/
    ├── modules/
    │   ├── network/
    │   ├── registry/
    │   ├── iam/
    │   ├── compute/
    │   └── observability/
    └── environments/
        └── dev/
            ├── versions.tf
            ├── providers.tf
            ├── main.tf
            ├── variables.tf
            ├── outputs.tf
            └── terraform.tfvars.example
```

This structure is proposed and may be adjusted during
implementation.

The initial environment should remain small enough
to understand and operate without unnecessary
abstraction.

### Network module

Owns:

- VPC.
- Subnets.
- Route tables.
- Security groups.
- Required service connectivity.

### Registry module

Owns:

- ECR repositories.
- Image retention policies.
- Registry configuration.

### IAM module

Owns:

- Instance roles.
- Instance profiles.
- Required service permissions.

### Compute module

Owns:

- EC2 instances.
- Storage configuration.
- Bootstrap configuration.
- Application runtime configuration.

### Observability module

Owns:

- CloudWatch log groups.
- Retention policies.
- Metrics and alarms.
- Artifact storage where appropriate.

## Terraform state

Terraform state contains infrastructure metadata and
may contain sensitive values.

Use an encrypted remote state backend with appropriate
access control and locking.

A bootstrap configuration may be needed to provision
the state backend before deploying the main environment.

Do not commit:

```text
*.tfstate
*.tfstate.*
.terraform/
```

Commit `.terraform.lock.hcl` for reproducible provider
selection.

Never commit AWS credentials.

## Infrastructure workflow

The intended workflow is:

```bash
terraform fmt -recursive
terraform init
terraform validate
terraform plan -out=tfplan
terraform apply tfplan
```

These commands are illustrative until the Terraform
configuration exists.

Review every infrastructure plan before applying it.

A successful Terraform apply does not establish
application correctness.

Application readiness and integration tests remain
separate validation stages.

## Application deployment

The proposed deployment sequence is:

1. Build and validate pinned application images.
2. Publish images to ECR.
3. Provision infrastructure with Terraform.
4. Configure private application endpoints.
5. Pull the approved image revisions.
6. Start Maxwell.
7. Start Planck.
8. Verify readiness and synchronization.
9. Execute a controlled workload.
10. Collect operational evidence.

Application startup should be managed by a supervised
runtime such as systemd and Docker.

Automatic restart policies must account for the current
Planck sequence-reset limitation.

Do not independently restart Planck without coordinating
Maxwell's state.

## Observability

The proposed cloud observability design uses:

| AWS service | Responsibility |
|---|---|
| CloudWatch Logs | Application and bootstrap logs |
| CloudWatch Metrics | Health and resource measurements |
| CloudWatch Alarms | Operational notifications |
| S3 | Benchmark and verification artifacts |
| Systems Manager | Administrative access |

Keep log shipping and monitoring outside application
hot paths where practical.

See [Observability](observability.md).

## Cloud performance validation

Measure:

- Order-entry round-trip latency.
- Achieved order throughput.
- Cross-instance market-data convergence.
- Tail latency.
- Recovery duration.
- Network loss and retransmissions.
- CPU and memory usage.
- Infrastructure cost.

Use the existing local benchmark matrix as a
reference, not as an AWS performance guarantee.

Enhanced networking, placement groups, CPU affinity
and instance tuning may be evaluated after a
functional baseline is established.

## Cost management

AWS resources incur charges while provisioned or used.

Potential cost sources include:

- EC2 instances.
- EBS storage.
- ECR image storage.
- VPC endpoints.
- NAT gateways.
- CloudWatch ingestion and retention.
- S3 storage and requests.
- Data transfer.

Do not provision expensive instance types by default.

Begin with a small development environment.

Use consistent project and environment tags.

Configure a budget and cost notifications.

Destroy temporary compute infrastructure when it is
no longer required.

## Teardown

Before destroying infrastructure:

1. Stop workloads.
2. Preserve application logs.
3. Export benchmark and verification artifacts.
4. Confirm required evidence is stored durably.
5. Review the Terraform destruction plan.
6. Destroy temporary resources.

Do not unintentionally destroy shared state storage
or retained evidence.

Stopping EC2 instances does not eliminate every
associated infrastructure charge.

## Future deployment work

- Terraform implementation.
- Remote state bootstrap.
- ECR image publishing.
- EC2 bootstrap and service supervision.
- Systems Manager connectivity.
- CloudWatch integration.
- S3 artifact collection.
- AWS integration tests.
- GitHub Actions CI/CD.
- Distributed performance benchmarking.
- Security and cost review.

High availability, durable matching-engine recovery,
multi-region deployment and automatic failover are
outside the initial AWS scope.
