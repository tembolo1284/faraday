# Engineering decisions

[Home](../README.md)

## Purpose

This document records important architectural decisions,
their rationale and their consequences.

Implemented decisions are distinguished from proposed
infrastructure decisions.

Revisit decisions when requirements or measured evidence
change.

## ADR-001: Separate application and infrastructure repositories

Status: Accepted

Decision:

Maintain Planck, Maxwell and Faraday as separate
repositories.

Rationale:

Matching, market-data reconstruction and infrastructure
have different responsibilities and development lifecycles.

Consequences:

- Applications remain independently buildable.
- Infrastructure can pin compatible revisions.
- Integration testing belongs in Faraday.
- Cross-repository compatibility must be managed explicitly.

## ADR-002: C++23 matching engine

Status: Accepted

Decision:

Implement Planck in C++23.

Rationale:

C++ provides explicit control over memory layout,
allocation, concurrency and performance-sensitive
execution.

Consequences:

- Matching implementation can use specialized data
  structures and bounded resources.
- Ownership and lifetime correctness require careful
  engineering.
- Compiler, sanitizer and performance validation remain
  important.

## ADR-003: Rust market-data platform

Status: Accepted

Decision:

Implement Maxwell in Rust using the 2024 edition.

Rationale:

Rust provides strong ownership and memory-safety
guarantees while retaining systems-level performance
and explicit resource management.

Consequences:

- Feed processing and recovery use explicit state
  transitions and error handling.
- Wire compatibility with Planck must be maintained.
- Rust does not eliminate the need for protocol,
  concurrency or performance testing.

## ADR-004: Planck owns authoritative trading state

Status: Accepted

Decision:

Treat Planck as authoritative and Maxwell as a derived
market-data consumer.

Rationale:

Matching and order-book reconstruction are distinct
responsibilities.

Consequences:

- Maxwell cannot invent missing upstream events.
- Recovery must reconstruct state from authoritative
  information.
- Internal consistency is insufficient to prove
  equality with Planck.
- Independent book comparisons are required.

## ADR-005: Explicit sequence ownership

Status: Accepted

Decision:

Use upstream sequence numbers to validate event
continuity.

Rationale:

Transport delivery alone cannot establish market-data
completeness.

Consequences:

- Gaps are detected explicitly.
- Duplicate events can be identified.
- Recovery operates on sequence ranges.
- Upstream sequence and downstream publication progress
  remain separate concepts.

## ADR-006: UDP live market data

Status: Accepted

Decision:

Use UDP for live market-data distribution.

Rationale:

UDP provides message-oriented delivery without
transport-level retransmission and head-of-line blocking.

Consequences:

- Packet loss, duplication and reordering must be
  handled at the application level.
- Sequence validation is mandatory.
- Recovery is an explicit subsystem.
- UDP does not itself guarantee lower end-to-end latency.

## ADR-007: Prefer UDP retransmission

Status: Accepted

Decision:

Recover ordinary sequence gaps through bounded UDP
retransmission before invoking TCP fallback.

Rationale:

Small recoverable gaps do not require rebuilding the
entire derived book.

Consequences:

- Recovery is constrained by retained event history.
- Request batching and recovery policy must be bounded.
- Unavailable history requires another recovery path.
- TCP fallback must not interfere with successful
  UDP recovery.

The UDP-preferred integration test validates this
behavior.

## ADR-008: TCP snapshot and replay fallback

Status: Accepted

Decision:

Provide optional TCP recovery when ordinary UDP
recovery cannot establish continuity.

Rationale:

A late-starting or disconnected consumer may require
state beyond retained UDP history.

Consequences:

- Planck maintains a recovery-side representation
  of market state.
- Maxwell stages a candidate snapshot.
- Buffered live events and TCP replay reconcile
  post-snapshot activity.
- Recovery requires additional bounded memory.
- Recovery deadlines and capacity failures are explicit.

The forced replay and concurrent-book tests validate
both reconciliation paths.

## ADR-009: Fail closed on unavailable required recovery

Status: Accepted

Decision:

Stop Maxwell when required recovery cannot establish
a valid synchronized state.

Rationale:

Silently publishing incomplete market state is more
dangerous than explicitly reporting unavailability.

Consequences:

- A consumer may become unavailable during a
  recovery failure.
- Operators must distinguish recovery failure from
  ordinary process health.
- Planck should continue trading when an isolated
  Maxwell recovery operation fails.

The unavailable-endpoint integration test validates
this isolation for the tested scenario.

## ADR-010: Separate recovery from live publication

Status: Accepted

Decision:

Apply recovered events to reconstruct state without
republishing them as ordinary live events.

Rationale:

Historical reconstruction and new downstream activity
have different semantics.

Consequences:

- The downstream publication watermark is independent
  of the upstream sequence cursor.
- Snapshot recovery can advance upstream sequence
  without equivalent live consumption counts.
- Monitoring and assertions must be recovery-aware.
- Downstream client recovery requires its own
  explicit design and validation.

## ADR-011: Bounded resources

Status: Accepted

Decision:

Use explicit capacity limits for event history,
order books, recovery buffering and related resources.

Rationale:

Unbounded resource growth is undesirable in
latency-sensitive infrastructure.

Consequences:

- Capacity exhaustion requires explicit handling.
- Configuration affects supported workloads.
- Temporary snapshot staging requires additional
  memory.
- Tests must cover both successful recovery and
  unavailable capacity.

## ADR-012: Reproducible container builds

Status: Accepted

Decision:

Build applications from pinned Git revisions using
Docker.

Rationale:

A controlled build environment reduces dependency
and toolchain variability.

Consequences:

- Faraday maintains a source revision manifest.
- Build inputs must be reviewed when pins change.
- Local image tags are mutable and must not be
  mistaken for immutable build identities.
- Containerization does not guarantee bit-for-bit
  reproducibility.

## ADR-013: Internal local Docker network

Status: Accepted

Decision:

Use an internal Docker bridge with explicit service
addresses for local integration testing.

Rationale:

Predictable addressing simplifies workload coordination,
recovery configuration and diagnostic tests.

Consequences:

- Application ports are not published to the host.
- Tests depend on compatible Docker networking.
- Host-side verification requires bridge reachability.
- Concurrent stacks require isolation from fixed
  addresses and harness ports.

## ADR-014: Independent nonempty book verification

Status: Accepted

Decision:

Compare actual exported resting orders against an
independently constructed expected book.

Rationale:

Matching sequence counters and internal consistency
checks do not prove equivalent market state.

Consequences:

- Tests preserve deterministic resting orders.
- Book exports occur outside normal hot-path activity.
- Comparisons cover orders, active instruments,
  derived levels, depth and best bid and offer.
- FIFO priority and internal level structures are
  not independently verified by these comparisons.

## ADR-015: Controlled recovery harness

Status: Accepted

Decision:

Use deterministic snapshot coordination and selective
event delivery to exercise specific recovery branches.

Rationale:

Random packet impairment does not guarantee that
TCP replay or buffered-event reconciliation occurs.

Consequences:

- Recovery tests can assert exact replay activity.
- Expected final book state remains independently
  verifiable.
- The harness introduces additional socket and
  lifecycle dependencies.
- Fixed harness ports can cause transient bind
  conflicts.

Future work should improve port allocation and
immediate consecutive execution.

## ADR-016: Separate correctness and performance evidence

Status: Accepted

Decision:

Maintain functional, recovery, impairment and
performance tests as distinct scenarios.

Rationale:

A fast system is not necessarily correct, and a
correct system is not necessarily fast.

Consequences:

- Recovery assertions focus on state and sequence
  integrity.
- Benchmarks record achieved workload performance.
- Historical performance results must identify their
  application revisions and environment.
- Local measurements do not establish AWS performance.

## ADR-017: Explicit application restart coordination

Status: Accepted

Decision:

Do not automatically restart Planck independently
of Maxwell.

Rationale:

Planck can reset upstream sequence numbers across
process restarts.

Consequences:

- Clean restarts require coordinated lifecycle
  management.
- Persistent restart recovery remains future work.
- Automatic restart policies must respect sequence
  ownership.
- High availability is not yet established.

## ADR-018: Terraform for AWS infrastructure

Status: Proposed

Decision:

Manage AWS infrastructure declaratively using Terraform.

Rationale:

Infrastructure definitions should be versioned,
reviewable and reproducible.

Consequences:

- Infrastructure changes require plan review.
- State storage and access require explicit management.
- Terraform provisions infrastructure but does not
  establish application correctness.
- Application integration tests remain necessary.

## ADR-019: Separate AWS application instances

Status: Proposed

Decision:

Initially deploy Planck and Maxwell on separate
EC2 instances in the same Availability Zone.

Rationale:

Independent instances allow cross-instance networking,
resource isolation and distributed benchmarking.

Consequences:

- Private networking and security groups are required.
- Network latency becomes part of the measured system.
- Instance selection affects cost and performance.
- A dedicated load-generator instance is desirable
  for controlled benchmarking.

## ADR-020: Private AWS networking

Status: Proposed

Decision:

Keep application instances private and use restricted
security groups and Systems Manager administration.

Rationale:

The trading protocols should not be exposed directly
to the public Internet.

Consequences:

- Private AWS service connectivity must be designed.
- Administrative access uses IAM-controlled mechanisms.
- Bootstrap and image retrieval require an explicit
  network path.
- Endpoint and NAT costs must be evaluated.

## ADR-021: External cloud observability

Status: Proposed

Decision:

Use external agents and AWS services for centralized
logs, metrics and artifact storage.

Rationale:

Operational telemetry should not introduce unnecessary
work into latency-sensitive application paths.

Consequences:

- Monitoring agents consume measurable resources.
- Log retention and ingestion incur costs.
- Application counters require recovery-aware
  interpretation.
- Monitoring overhead must be included in performance
  evaluation.

## ADR-022: Immutable cloud deployments

Status: Proposed

Decision:

Publish revision-specific container images to ECR
and deploy approved immutable image identities.

Rationale:

A deployment should identify precisely which
application build is running.

Consequences:

- CI/CD must record source and image provenance.
- Registry retention must preserve required rollback
  images.
- Infrastructure configuration references approved
  application versions.
- Rollback must account for protocol compatibility
  and sequence lifecycle.

## Outstanding engineering work

| Area | Remaining work |
|---|---|
| Recovery | Persistent restart recovery and epoch detection |
| Correctness | Independent FIFO priority verification |
| Capacity | Exact history boundary testing |
| Concurrency | Multi-shard and multi-stream validation |
| Downstream | Client recovery and continuity |
| Testing | Recovery harness socket lifecycle hardening |
| Performance | Final-pin benchmark reruns |
| Endurance | Longer time-based soak testing |
| Infrastructure | Terraform and AWS deployment |
| Security | Cloud access and protocol exposure review |
| Observability | CloudWatch and durable artifact collection |
| Automation | CI/CD and deployment validation |
| Availability | Durable state, redundancy and failover |

These items represent future engineering work rather
than guarantees of existing functionality.
