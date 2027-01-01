# Managed BTC-USD paper integration

**Gate 4 is open.** See [the evidence record](integration_evidence.md) for
Gates 1 through 3 and the latest local runs. [Gate 4B](gate4b.md) requires a
fresh receiver and feed endpoint per generation. Keep wire v4 for this
coordinated drill. An epoch change alone cannot establish continuity.

Faraday owns the pins, runs, failure injection and evidence. Dirac owns
proposal reproduction, riskrt owns approvals and holds, Pauli owns claims
and transport, and Planck owns venue history and matching. Maxwell owns
feed validity and book recovery. This run uses synthetic paper orders.
It makes no claim about two-leg execution or verified Pauli claims.

## Gate 2 decisions under integration design 0.5

This record applies to the managed BTC-USD experiment. The ten-project plan of
24 December 2026 remains the baseline. Gate 1 passed all 66 tests, formatting,
strict Clippy and the five external refusal checks. Gate 3 stays separate.

| Decision | Gate 2 implementation |
| --- | --- |
| D1 and D2 | Reproduce both external DAY v2 exports and pin a dedicated single-symbol catalog. |
| D3 | Faraday freezes five commits and builds their trees as siblings. The coordinator stays in riskrt through Gate 3. |
| D4 | Use the managed history, client and venue order for economic evidence. Include match ID for fills and outcome for terminals. Existing scopes keep their old IDs. |
| D5 | The runner checks Planck's startup identity and stopped journal audit. Both Pauli logins must agree with the observed epoch. No cross-epoch recovery is authorized. |
| D6 | The runner requires Rust and Cargo 1.97.0. Source repositories may be linked into the sibling directory. |

### Dependency table amendment

| Crate | Additional development dependency |
| --- | --- |
| riskrt-planck | dirac-planck-intake, for the request fingerprint bound to Pauli's durable registration |

Dirac owns proposal reproduction. Pauli owns allocation, claims and transport.
riskrt owns the hold and portfolio postings. Planck owns matching and history.
The observed login epoch remains part of the admission binding. No wire,
ledger or journal format changes. The managed scope prefix is `managed-v1-`.

Use `scripts/paper_spot_recovery.sh pin ROOT PINS` once for a reviewed set of
commits and `scripts/paper_spot_recovery.sh run ROOT PINS` for a fresh paper
experiment. A failure leaves evidence in place. Never retry a send or infer
a cancellation from a disconnect. No live trading or venue restart is enabled.

## Gate 4 local paper operations

From the repository root, `./faraday verify` reads the published 4E and
4F evidence under ~/faraday-evidence. Each recorded manifest must match
exactly one folder. Keep the original journals and full Git history.

For a fresh run use `./faraday test` on a clean checkout. It runs 4D,
4E and 4F in sequence, including local process kills. Use the pinned
sibling sources, cached Rust 1.97 dependencies, C++ toolchain, local
Linux Docker and Gate 4C Ferrumlog archive. PLANCK_REPO can override
the Planck cache. See gate4d.md, gate4e.md and gate4f.md for prerequisites.
Record the printed run name and SHA-256 separately for future verification.
Each paper.* directory contains native, docker and raft evidence.

Keep deployment separate from failure injection. Remote identity,
single-writer protection, AWS recovery and replacement-host restore
remain open. Before retiring a worktree, check for unmerged changes,
back up ignored evidence and verify the copy. Review removal separately.

## Gate 4 distributed acceptance

Gates 1 through 3 passed for the pinned local BTC-USD paper path.
The managed restart, Maxwell feed recovery and Ferrumlog publication
checks remain separate. Reconcile the AWS execution, late UDP, late TCP
and gated TCP scenarios with the pinned images. Add the managed BTC
case, feed and log recovery, and S3 restore on a replacement host.
The supervised remote Ferrumdesk workflow belongs to Gate 5.

### Gate 4G.1 local ownership handoff

Use `./faraday fence RUN SHA256` with a trusted paper run and the digest
printed by `./faraday test`. Keep the original evidence. The command
verifies the package, uses its Planck binaries and creates separate
loopback histories. Each trial sends one synthetic one-lot BTC-USD IOC
into an empty book. The replacement only reads reports.

Pause the writer and require a rival to fail on the same journal.
Wait for confirmed exit before rotating the disposable client token.
Check the stopped audits, session exclusivity, replay and command count.
Save the printed fence name and digest for `./faraday verify RUN SHA256`.

This drill covers a local cooperating lock and token rotation on restart.
It grants no Pauli claim or riskrt approval. A copied journal on another
host has a separate lock. Keep remote admission blocked until the old
writer can be fenced at the point of acceptance, the new venue identity
and continuation are verified and outstanding claims are reconciled.
Decide wire v5 before distributed tests. Gate 4 stays open.

### Gate 4G.2 | Copied journals and order admission

Keep v4 for coordinated local paper. Require a distinct v5 order-entry
profile before distributed writes. Remote admission remains disabled.

Run `./faraday fork RUN SHA256` with a verified paper package. This negative
control creates an empty disposable history, stops it and resumes two
copies on loopback. Pause A after login and queue a synthetic IOC on its
open socket. Let B accept the identical IOC, then resume A while B is up.
Expect identical history, generation, client and order IDs, distinct epochs
and two independently valid journals. Each copy cancels one lot unfilled.
The driver deliberately duplicates the request without Pauli or riskrt.
A successful reproduction establishes the hazard. Gate 4 stays open.
Keep the printed digest for `./faraday verify fork.NAME SHA256`.
Never adopt either branch or use an operational journal for this test.

#### Admission contract for the next experiment

1. Bind the authenticated peer and a fresh challenge to the expected
   venue, history, generation, epoch, catalog digest, committed journal
   position and prefix digest, writer term and writer instance. Pauli
   checks the binding against an independent ownership record before
   sending. Refuse unknown identity, stale proofs and v4 fallback.
   Bind reports to that session and the committed command position.
   Keep feed recovery versioning separate from order entry.
2. Serialize ownership changes and command commits in one authoritative
   log. Each new order and cancel binds its session, writer term, instance,
   durable request ID and payload. Atomically compare the current owner
   and append once per logical request across terms. Reject conflicting
   reuse. A login check followed by a private journal append can race.
3. Only committed commands may change order IDs, matching state or
   externally visible reports. Include disconnect and restart cancels.
   If authority is unavailable, stop writes. A replacement must recover
   the complete committed prefix and reconcile outstanding claims and
   holds before reopening. A partitioned writer must lose admission even
   on an existing socket. The current Ferrumlog audit follows execution.
4. Preserve the riskrt reservation and Pauli claim if the outcome is
   unknown. Reconcile against the original binding and authoritative
   terminal evidence. Never resend or release on a timeout or epoch change.

Test both orderings. If A commits first and loses its reply, B must recover
that command exactly once. If transfer commits first, A must have zero
effects, including on queued commands. Require refusal during loss of
authority. This drill implements neither v5 nor distributed ownership.

### Gate 4G.2 | Ownership record and settlement

Decision of 20261228 for paper. Detect and void before prevention.
A session is valid only if its login names the current owner in an
independent record. Reports from any other session are void. A claim
sent on a void session stays unknown. Keep the hold and never resend.
Items 2 and 3 of the admission contract stay as written. Never rely
on this rule for unattended failover.

Run `./faraday settle FORK SHA256` on a verified fork. It starts no
process and opens no socket. It builds a local record of numbered
terms and judges both recorded sessions twice, once per owner.
Each term binds history, generation, epoch, writer, the seed journal
digest and the previous entry. A hard link publishes it, so a second
grant of the same term fails. Expect one admitted session per
ordering and one void. Expect refusals before transfer and for a
superseded seed, foreign history, repeated generation, reused epoch,
skipped term, lost race and damaged record.

The record is granted after the fact, so nothing was prevented.
Wire v4 carries only the epoch. History and generation came from the
startup log, which a remote client cannot read. Planck v5 must put
history, generation and writer term in the login acceptance and let
feed packets name the generation. Planck is not changed here.
Keep the printed digest for `./faraday verify settle.NAME SHA256`.
Gate 4 stays open.

### Gate 4G.2 | Client guard on two live copies

Run `./faraday guard RUN SHA256` with a verified paper package. It
repeats the copied-journal setup on loopback with the same binaries.
Both copies stay up and both accept the login. The driver stands in
for Pauli and applies the admission rule before any send. Before a
grant it sends nothing. After term 2 is granted to one copy it sends
one synthetic IOC there and nothing to the other. Run both orderings.

Expect one order on the owner and none on the stale copy. The stale
journal holds only the two startup closes and no reports. Expect
refusals before transfer, for the rival grant and for the stale
login. Keep the printed digest for `./faraday verify guard.NAME SHA256`.

This fence is the client's. The venue cannot tell that it is stale
and would still accept. A command already queued on the old owner's
socket is not covered. That case needs a successor that resumes from
the old owner's journal, a void session and reconciliation against
the new owner. Pauli and riskrt are not in the path. Gate 4 stays open.

### Gate 4G.2 | Handoff with a command in flight

Run `./faraday handoff RUN SHA256` with a verified paper package. The
original copy owns term 2 and the client is admitted there. Ownership
then moves to a successor that resumes from a copy of the original's
journal as generation 3 and is granted term 3. The grant names the
digest of the journal at handoff. The successor's journal must extend
those bytes. A copy of the seed does not and is refused.

Commit first. The original accepts client order 1 and is killed. The
driver records the reply and treats it as lost. The successor replays
the same two reports once. The claim is terminal on the owner.

Transfer first. The original is paused with client order 1 queued on
its socket. After the transfer it resumes and still accepts the order.
Its session is no longer the owner's, so those reports are void. The
successor's login shows no client order and its journal holds none.
The claim is void on the stale writer and absent on the owner. Nothing
is resent. Releasing a hold on that evidence is left to Pauli and
riskrt and is not exercised here.

The stale writer was not stopped. Its journal holds one void order,
which is the residue that items 2 and 3 of the admission contract
would prevent. The record does not check the journal digest. The
granter must. Keep the printed digest for
`./faraday verify handoff.NAME SHA256`. Gate 4 stays open.

### Gate 5A remote | Desk watchers in containers

Run `bash scripts/check_desk.sh`. It archives Pauli, riskrt and
Planck's planck-wire crate at the revisions in `fixtures/desk.pins`.
It builds Pauli's `desk_observation` and riskrt's `desk_exposure`
examples offline with Rust 1.97.0. Each binary is staged with its
loader and libraries into an image with no base image, built without
network. `compose.desk.yaml` runs both with no network, a read-only
root, no capabilities and the caller's user id. Only the snapshot
directory is writable.

The check runs Pauli's fictional fixture and then riskrt's exposure
summary, natively and in the containers. Expect identical files,
modes and owner, a snapshot marked paper and a refused live action.
Keep the printed digest for `./faraday verify desk.NAME SHA256`.

This is a paper fixture only. No credentials, no Coinbase read and no
AWS host are involved. These pins are separate from
`fixtures/gate4d.pins`, which is unchanged. The watchers are still
Cargo examples in their own repositories.

### Gate 5A remote | One live read through the containers

Run `bash scripts/check_desk_live.sh DESK_RUN SHA256` with a verified
`scripts/check_desk.sh` run. It reuses that run's two images and
refuses any other. `compose.desk.live.yaml` is an overlay. It gives
the observer the default bridge network and mounts the View-only key
file read-only. The exposure summary keeps no network and no key.

The check reads Coinbase once, publishes the exposure summary and
verifies all four files in the containers. Expect a snapshot marked
live, four files refreshed by this run, your ownership, private Pauli
files and no key material in the snapshot or the evidence. The
evidence holds counts only. Balances stay in the snapshot directory,
`~/desk-snapshots/container-live` by default. Keep the printed digest
for `./faraday verify desklive.NAME SHA256`.

This is one supervised read on the local machine. No order authority,
no long-running service and no AWS host are involved.

### Gate 4G.2 | Twin venues on wire v5

Run `bash scripts/check_v5.sh`. It builds `planckd`,
`planck-state-audit` and `planck-replay` from the Planck revision in
`fixtures/v5.pins` and repeats the copied-journal setup on loopback.
`fixtures/gate4d.pins` and the packaged paper run stay on wire v4
until Maxwell and Pauli speak v5.

Both twins resume as generation 2 under different epochs. Term 2 is
granted to one. A client that follows the record sends the owner's
history, generation and epoch at login. Expect the other twin to
refuse it as a twin venue and warn its operator once. Expect it to
refuse a later generation and another history as well. Expect the
owner to accept, name all three values in its answer and take one
synthetic IOC. Run both orderings.

A client that knows nothing is accepted by both twins. Its hang-up
leaves one journal entry on each and no order. The record is what
makes a client informed. Neither venue knows by itself which twin it
is. Keep the printed digest for `./faraday verify v5.NAME SHA256`.
Gate 4 stays open.

### Gate 4G.2 | Handoff and lineage on wire v5

Run `bash scripts/check_v5.sh handoff`. It uses the same pinned
Planck tools as the twin drill and runs two cases.

Stale. The original owns term 2 and is paused with client order 1
queued on its socket. A successor resumes from a copy of its journal
as generation 3 and is granted term 3. The original wakes and still
takes the queued order, which is void. A client that has seen
generation 3 then logs in to the original. Expect a stale venue
refusal and one warning to the original's operator. The void order
is the same residue as on wire v4. Wire v5 tells the old owner at
the next login. It does not stop the order already on its socket.

Lineage. A replacement restored from the original's journal owns
term 3 at generation 3. The original is then started twice more and
reaches generation 4. A client that follows generations alone is
accepted by the stale original, and the rightful replacement refuses
it as a stale venue and warns its own operator. A client that
follows the record reaches the replacement and sends one IOC. The
stale original also accepts that client, since it sees an earlier
generation, and only the record makes the client hang up. Generation
order names the wrong venue here. Neither venue can tell. This is
the case a grant at start would stop, Planck's open decision D-23.

Keep the printed digest for `./faraday verify v5.NAME SHA256`.
Gate 4 stays open.

### Gate 5A remote | Desk watchers as services

`scripts/desk_service.sh` runs the two packaged watchers until told
to stop. It takes the name and digest of a verified `desk.*` run and
uses exactly those images.

    bash scripts/desk_service.sh up DESK_RUN SHA256
    bash scripts/desk_service.sh status
    bash scripts/desk_service.sh down

`compose.desk.service.yaml` adds two things to the live overlay. An
init process, so a stop is prompt. A restart policy of five retries
after a crash and then nothing, so a broken setup cannot loop against
the venue. A failed read is not a crash. The watchers report it, keep
the previous file and try again, and the desk shows the rows as stale.

`status` prints which watchers run, how often each restarted and how
old each snapshot file is. It prints no balance. It fails when a
watcher is down or a file is older than three watch intervals.

`check DESK_RUN SHA256` starts the services, waits for two full
refreshes, verifies the four files, stops the services and confirms
the snapshot is still there. Evidence is `deskservice.NAME`, counts
only. Point the desk at the same directory:

    cargo run -p ferrumdesk -- --ledger ~/desk-snapshots/container-live --env live

Local only. Nothing here runs on AWS, and no trading authority exists
in either image.

The desk pins moved riskrt to de32d76 on 20261230. That revision
values ADA, XRP and LINK. The earlier pin refused a limits file that
names one of them. The exposure file then stopped refreshing while
the Pauli files went on, which `status` reports as not healthy.

### Gate 5A remote | Observer infrastructure, off by default

`terraform/environments/dev/observer.tf` describes what a view-only
desk observer needs on AWS. All of it sits behind
`enable_desk_observer`, which is false, so a plan of the dev
environment is unchanged until someone turns it on.

With the flag on it adds 23 resources:

- a private subnet whose only way out is a NAT gateway, in the same
  zone as the application subnet
- a security group with one rule, outbound HTTPS, and no inbound rule
- two registry repositories for the watcher images
- a private, encrypted bucket for the snapshot, emptied on teardown
- a Secrets Manager name for the Coinbase View-only key
- a role that can read that secret, write that bucket and pull those
  images

Terraform never holds the key. The secret is created empty and the
value is put there by hand, so it is in no plan and no state file.
There is no host yet. The NAT gateway bills by the hour while it
exists, so the flag stays off outside a planned window.

Run `bash scripts/check_observer_tf.sh`. It copies the tracked files
to a scratch directory, checks the format, confirms every block in
`observer.tf` is behind the flag, and runs `terraform validate` with
no backend. It needs no AWS credentials and it never plans or applies.

No AWS deployment authority is granted. Turning the flag on is a
later, separate decision.

### Gate 5A remote | Six products and the portfolio value in the service

The live overlay and both live scripts now watch six products by
default: BTC, ETH, SOL, ADA, XRP and LINK against USD. That matches
a limits file that names all six, so the exposure summary has a
price for each and can state a total. `DESK_MARKS` still overrides
the list.

`DESK_PORTFOLIO=1` adds `compose.desk.portfolio.yaml`, which passes
`--portfolio` to the exposure watcher. The file then also states
what the holdings and the cash are worth. It is off by default,
because a desk that predates that section refuses a file that
carries it.

    DESK_PORTFOLIO=1 bash scripts/desk_service.sh up DESK_RUN SHA256

`check` confirms the option did what was asked. With it on, the
verified counts line ends in a word about the value. With it off,
that word must be absent.

### Gate 5A remote | The observer gets a Terraform root of its own

This replaces the flag of the previous section. A flag inside the dev
root was the wrong place. Turning it on would have created the whole
paper stack beside the observer, and tearing the paper stack down
would have taken the observer with it. The observer is meant to run
for long stretches while the paper stack comes and goes.

`terraform/environments/observer` is now a separate root with its own
state object, `observer/terraform.tfstate`, in the same state bucket.
The dev root is back to what it was before the flag. Nothing in
either root has been applied.

The observer root describes 25 resources:

- its own network, 10.43.0.0/16, with one private subnet whose only
  way out is a NAT gateway, and an S3 gateway endpoint so package,
  image and snapshot traffic stays off that gateway
- a security group with one rule, outbound HTTPS, and no inbound rule
- two registry repositories for the watcher images
- a private, encrypted bucket, emptied on teardown. The role may read
  `config/` and write `snapshot/` and nothing else
- a Secrets Manager name for the Coinbase View-only key. Terraform
  never holds the value
- one small host with no public address, reached through SSM only.
  It is a bare Docker host, as the dev hosts are. Its metadata
  service answers one hop, so a container cannot take the role's
  credentials

Run `bash scripts/check_observer_tf.sh`. It checks both roots: the
format, a list of things the observer root must not contain, and
`terraform validate` with no backend. It needs no AWS credentials
and it never plans or applies.

No AWS deployment authority is granted. The NAT gateway and the host
bill by the hour once they exist, so this root is applied only for a
planned window and destroyed after it.

### Gate 5A remote | A watcher is given the View-only key and nothing else

The live scripts used to default to `~/rust-workspace/pauli/.env_dev`.
That file also holds a trading key, so a container with network
access could read a secret it has no use for. Nothing leaked. Every
check scanned the snapshot, the logs and the evidence for key
material and found none. But the watcher was handed more than it
needs, and that default was wrong.

`scripts/desk_credentials.py check FILE` now runs before any live
read. It accepts a file only if it is private to its owner and holds
exactly `COINBASE_API_KEY_NAME` and `COINBASE_API_SECRET`, in the
Ed25519 shape Pauli signs with. Any other variable is refused by
name, and no value is ever printed.

`scripts/desk_credentials.py split SOURCE TARGET` copies those two
lines, byte for byte, out of a larger file into a private one. The
live scripts now default to the result:

    python3 -IB scripts/desk_credentials.py split \
        ~/rust-workspace/pauli/.env_dev ~/desk-credentials/coinbase-view.env

The AWS observer uses a third key of its own, `pauli-ro-aws`, kept in
`~/desk-credentials/coinbase-aws-observer.env`. It passes the same
check. It is separate so that it can be revoked alone and, once the
observer's outbound address exists, limited to that address.

Pauli itself is the second line of defence. On every read it asks
Coinbase what the key may do and refuses one that can trade or
transfer.

The desk pins moved riskrt to 73f3d61 on 20270101. That revision
reads `cash_at_par` in the limits file. The earlier pin refused a
file that carries it, which is the right behaviour for a field it
does not know. The limits file is shared with the native desk
launcher, which follows riskrt's main, so the pinned images have to
move whenever the file's format does.

### Gate 5A remote | Loading the observer is one command that only plans

`scripts/observer_load.sh DESK_RUN SHA256` puts what the AWS observer
needs in place: the two watcher images, the limits file and the
View-only key. It creates, starts and destroys nothing.

Without `--allow-aws` it checks the local side and prints a plan. It
does not call AWS at all. The local checks are the ones that have
stopped batches before:

- the images are those of the named run, built from the current pins
- the key file holds one View-only key, and not the local desk's key
- the exposure image accepts the limits file, tried once on the paper
  fixture with no network

With `--allow-aws` it first reads. If the repositories, the bucket or
the secret are missing it stops, and nothing was changed. Then:

- Each image is pushed under the run's name as its tag. Tags in those
  repositories cannot be replaced, so a tag that already holds another
  image stops the load. A tag that holds the same image is left alone.
- The limits file goes to `config/exposure-policy.json` and is read
  back and compared.
- `config/observer-release.json` names both images by digest, with
  the pins and the limits file's digest. The host will start from
  that file and from nothing typed by hand.
- The key is loaded last, by naming the file. Its value is never
  printed and never in the bucket. A secret that already holds a key
  is left alone unless `--replace-key` is given. The deploy role
  cannot read the key back, which is intended.

The registry token lasts twelve hours and is kept in a directory
that is removed when the command ends, not in the Docker settings.

`scripts/check_observer_load.sh` runs the loader against stand-ins
for AWS and the registry, with the real local images and files. It
shows the plan calls nothing, a missing stack changes nothing, a
second load repeats nothing, and bad inputs stop before AWS is read.
It cannot show how the real registry answers. That is first seen in
an apply window.

### Gate 5A remote | The host runs what the compose files define

The observer host has Docker and no compose. Writing its two
`docker run` commands by hand would state every container property a
second time, and the two statements could drift apart.

`scripts/observer_host.py render SERVICE CONTAINER [IMAGE]` reads the
composed services and prints the arguments for plain `docker`. It
states the user, the network, the read-only root, the dropped
capabilities, the restart limit, the logging limits, the mounts and
the command. A compose property it does not know stops the
rendering, so a later change to the compose files cannot be dropped
in silence. On the host the image is the digest from the release
file.

`scripts/check_observer_host.sh` creates each container twice with
the local images: once from the rendered arguments and once through
compose, under a project name of its own. Nothing is started. It
then compares what Docker recorded for the two, property by
property, and shows that a copy without the read-only root is told
apart.

Short-lived working folders now sit under `~/faraday-evidence/work`
and publication receipts under `~/faraday-evidence/receipts`.
Nothing new is created directly in the home directory.

### Gate 5A remote | The script the host runs

`scripts/observer_host_script.sh` is what runs on the observer host,
as root, with `start`, `status`, `stop` or `upload` and the bucket's
name. It is a template. `scripts/observer_host.sh render` fills in
seven values from the composed services: the folder, the user, the
watch interval, and the options and command of each watcher. The
host gets nothing about a container that the compose files do not
say.

`start` works in this order and removes what it did if any step
fails:

1. It refuses if the watchers already exist.
2. It reads the release file and the limits file from `config/` and
   checks the limits file against the digest the release names.
3. It pulls both images by the digests in the release, from the
   account's own registry only, and drops the registry token.
4. It reads the key and writes it byte for byte to a file only the
   observer's user can read. A secret that is not exactly one
   View-only key is refused.
5. It starts the two watchers and then the uploader.

The uploader copies each snapshot file to `snapshot/` in the bucket
when it changes. The host's role may read `config/` and put to
`snapshot/`, and nothing else in the bucket. `stop` removes the
watchers, the uploader and the key file, and keeps the snapshot.

`scripts/check_observer_script.sh` runs the rendered script on the
operator's machine in a folder that plays the host, against
stand-ins for AWS, Docker and systemd that record what they are
asked. The stand-in for AWS enforces the host role's two
permissions on the bucket. No real key is involved. It cannot show
how Amazon Linux, SSM or systemd behave. That is first seen in an
apply window.

### Gate 5A remote | Operating the host is one command that only plans

`scripts/observer_remote.sh start|status|stop|sync` is the operator's
side. Without `--allow-aws` it renders the host script, prints what
it would do and does not call AWS.

With `--allow-aws`, `start`, `status` and `stop` find the one running
host tagged for the observer, check that it answers through SSM, and
send it the rendered script with the action. `start` also requires
that something is loaded. The script travels whole inside the
command. On arrival it is checked against its digest before it
replaces the copy on the host, so a damaged script never runs. The
command waits for the host's answer, prints it, keeps it as a receipt
under `~/faraday-evidence/receipts`, and fails if the host failed.

`sync` copies the snapshot from the bucket to
`~/desk-snapshots/aws-live`, once or every few seconds with
`--watch`. It copies only a snapshot marked live, and never into a
folder that holds anything else. The desk then opens that folder as
it opens the local one.

`scripts/check_observer_remote.sh` runs the command against a
stand-in for AWS. It shows the plans call nothing, nothing is sent
to a host that is missing, not ready or not loaded, the script that
arrives is the rendered one, a damaged one is refused, and a failure
on the host is a failure for the operator. It cannot show how SSM
itself behaves. That is first seen in an apply window.
