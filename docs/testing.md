# Testing assurance

What ProxRest has been shown to do, in which scenario, against which check, and how often — so you can judge how far
to rely on it before you point it at guests that matter. This is an assurance summary, not a test log: every row is a
behaviour that was exercised on real Proxmox and verified by a check that cannot pass by accident (a checksum, a
metadata comparison, a boot, or a refusal with nothing published).

## How the checking is layered

Each layer answers a question the one below it cannot.

| Layer | Answers | Runs on |
|---|---|---|
| Offline unit suite | Does the logic hold for every branch, including hostile and malformed input? | Any machine, Perl only, ~2 s |
| Integration suite | Does a real backup and restore through Proxmox produce exactly the data that went in? | A disposable PVE node, as root |
| Native web UI tests | Does it work from the screens a Proxmox operator actually uses? | A real browser against that node |
| Benchmarks | How does it behave as guest size, change size and network distance grow? | A disposable node plus a repository |
| Packaging and lifecycle | Can it be installed, upgraded and removed without losing anything? | A disposable node, with real `.deb` files |
| Recovery drills | Can an operator recover from a bare node knowing only the repository location and password? | A scrubbed disposable node |

Layers are additive: nothing in a lower layer is assumed by a higher one, and a claim is only published at the
level where it was actually exercised.

## Assurance matrix

Every row states the behaviour, the scenario that exercises it, the check that decides pass or fail, and how many
times it has been repeated in a full pass. "Every full pass" means the behaviour is
re-run by the whole integration matrix (`tests/integration/run-all.sh`) on the exact package being qualified, not
once during development.

### Data integrity and round trip

| Behaviour assured | Scenario exercised | How it is checked | Repeat |
|---|---|---|---|
| A VM round trips through the native backup path | Stopped and running VM, `snapshot` mode, local, local REST and append-only REST repositories | Restored data disk matches the fixture checksum byte for byte; the restored guest reaches a login prompt | Every full pass, all three backends |
| An unprivileged container round trips completely | Container with mount points, ACLs, xattrs and hardlinks | Rootfs and every mount point compared against the baseline: contents, mode, ownership, ACLs, xattrs, hardlinks; the container starts | Every full pass, all three backends |
| A restore puts disks where the operator asked | VM and container restored to a chosen target storage and an unused VMID | Every disk line in the restored config names `vm-<target>-disk-*`, those volumes exist, nothing names the source guest's volumes, and the source guest's disks are byte-identical afterwards | Every full pass, VM and container |
| Restore variants behave | Cross-storage restore, restore to the source storage without naming one, stop-mode backup, overwrite guard, identity guard | Each variant restores correctly, or is refused with a reason | Every full pass |
| Firmware and excluded disks are handled | VM with EFI disk, TPM state and an excluded disk | EFI and TPM state archived and restored (hashes match); the excluded disk stays out of the point; the guest boots | Every full pass |
| Large disks stream without staging | 16 GiB logical disk | No staging file is created; restored checksum matches and the restore is thin-allocated | Every full pass |
| Privileged containers are refused rather than half-backed-up | Privileged container backup attempt | Refused at backup time with an explanation, and the published snapshot set is unchanged | Every full pass |
| The repository is readable without ProxRest | Any point, read with stock restic only | Data extracted with plain `restic dump` matches the guest; no ProxRest code involved | Every full pass |
| A copied repository is still a repository | Repository copied with stock restic to a new location | ProxRest discovers the copy and restores from it byte for byte | Every full pass |

### Failure and interruption

| Behaviour assured | Scenario exercised | How it is checked | Repeat |
|---|---|---|---|
| Failures fail cleanly and publish nothing | A killed backup, a killed container producer, a wrong password, an unreachable endpoint, a missing mount | Each fails with a clear error and leaves the published snapshot set unchanged | Every full pass |
| Losing a mount mid-backup does not write to the detached path | Local repository unmounted while a backup runs, with an explicit **Is Mountpoint** and with only the automatic mount binding | The operation fails, nothing is written under the no-longer-mounted directory, no commit is published, and the storage recovers on remount. A repository on a plain directory that is not a mount point is not refused | Every full pass |
| Cancelling a task cleans up | Native task cancellation mid-backup | The task ends, earlier points remain, fleecing volumes and the writer are released | Every full pass |
| Interruptions leave no stale locks | Interrupted backups; genuine stale locks planted deliberately | Only genuinely stale locks are removed; active ones are kept | Every full pass |
| Gaps recover on retry | Network dropped before commit, repository full, interrupted restore, restore destination full, interrupted deletion | Prior points stay intact; the retry succeeds; the reported state is truthful | Every full pass, five cases |
| Hostile payloads cannot become a restore | Symlinks, directories and FIFOs offered as disk payloads | Restore refuses each one before touching the target | Every full pass |
| A failed disk does not hold its fleecing blocks | Truncated disk stream in both verification modes | The already-exported blocks stay allocated so the export can be retried; they are never released on a failed stream | Every full pass (offline) |
| Fleecing blocks are released after each disk | Running VM with two disks and fleecing on a thin pool | The task log records one block release per disk between its stream and the next disk's stream; no fleecing volume remains after the backup | Every full pass |

### Trust, secrets and hostile input

| Behaviour assured | Scenario exercised | How it is checked | Repeat |
|---|---|---|---|
| Untrusted endpoints are refused, visibly | HTTPS endpoint with an unpinned certificate | Refused, and the observed fingerprint is printed so it can be pinned deliberately | Every full pass |
| The certificate pin lifecycle is complete | Wrong pin, malformed pin, unrelated storage edit, bad rotation, missing certificate, verified rotation, export and reattach | The pin survives unrelated edits, fails closed on a missing or replaced certificate, and a verified rotation replaces it at mode 0600 | Every full pass |
| Secrets never reach a log | Success and failure paths, with all notification channels enabled | Task logs, the journal, notification bodies and artefacts scanned for credentials: never present | Every full pass |
| Backup notes and protection are metadata, not guest configuration | Point created with a note template and the protected flag, edited from the inventory, then restored to a second VMID | Note and flag survive the restore and stay editable, are never written into the restored guest configuration, hold the point out of retention and native removal until cleared, and the restored guest owns its own volumes | Every full pass |
| Host configuration capture withholds key material | Host-config capture, plus recovery export | PVE secrets and keys are excluded; the export is 0600 and omits secrets unless explicitly requested | Every full pass |
| Malformed and hostile metadata is rejected, not trusted | Unit cases plus a real point edited to be inconsistent (bad schema, duplicate components, unresolvable tags, missing component, hostile paths) | Each is rejected with a reason and never listed as restorable | Every full pass (offline) |

### Retention and deletion

| Behaviour assured | Scenario exercised | How it is checked | Repeat |
|---|---|---|---|
| A preview changes nothing | Native retention dry run and `proxrest prune` preview | The repository is identical before and after | Every full pass |
| Retention deletes exactly the selection | Native retention with keep policies; `proxrest forget` | Only the selected points and their components are removed; the native task summary counts exactly what went | Every full pass |
| A failed deletion is reported as a failure | Deletion that cannot complete | The point is not counted as deleted and the outcome says so | Every full pass |
| Orphan cleanup stays in scope | Orphaned component groups, with and without an age threshold, while a writer holds a lock, on append-only storage | Previews first; respects the age threshold; refuses on append-only and while a writer holds a lock; removes only in scope | Every full pass |
| Append-only storage is honoured | Deletion and destructive maintenance against an append-only repository | Refused through the plugin, nothing removed | Every full pass |

### Scale and responsiveness

| Behaviour assured | Scenario exercised | How it is checked | Repeat |
|---|---|---|---|
| Large inventories stay usable | Inventories up to 100 points, cold and warm, local and over a 25 ms round-trip network, opened in a real browser | Listing time measured, and results compared with serial validation for equality | Benchmarked at each release qualification (not part of the regression matrix) |
| Cold browsing is fast without weakening validation | Cold cache, three or more points needing validation | One read-only mount serves all reads; results identical to serial validation, including malformed and missing components | Every full pass |
| A mount problem never decides a rejection | Mount unavailable, mount killed, backend disappearing mid-listing, worker killed with SIGKILL | Falls back to `restic dump` per file; nothing left mounted, no stray processes, and no transient error cached as a rejection | Every full pass |
| The validation cache is never authoritative | Cache deleted, corrupted, stale after a repository change, and a transient failure mid-listing | Recovers by revalidating; never caches a transient failure; restore and deletion never consult it | Every full pass |
| Namespace filtering does not change what is written | Two namespaces in one repository, browsed with a filter, cleared, and with a filter that matches nothing | The list shows exactly the selected namespace, clearing restores the identical full listing, a non-matching filter lists nothing, and the raw snapshot set and the write namespace are unchanged throughout | Every full pass |

### Native web UI

| Behaviour assured | Scenario exercised | How it is checked | Repeat |
|---|---|---|---|
| Storage can be added entirely in the Proxmox UI | Add → ProxRest, for a new repository, an existing repository, and with wrong credentials | The storage appears, its credentials stay masked, and the error cases report the real reason | Every release qualification (`tests/gui/run-all.sh`) |
| Restore works from the **Restore** button | VM and container selected in the storage's **Backups** view | Native task reaches OK, the VM boots and the container starts, payloads equal the baselines | Every release qualification (`tests/gui/run-all.sh`) |
| The inventory behaves like a native storage | Large inventory opened in the real PVE grid | Rows populate, search and sort work, and timings are recorded | Every release qualification (`tests/gui/run-all.sh`) |

### Packaging and lifecycle

| Behaviour assured | Scenario exercised | How it is checked | Repeat |
|---|---|---|---|
| A package upgrade loses nothing | Real Debian upgrade from the previous release to the candidate | Snapshot sets, native inventory and storage definition identical before and after; PVE daemons active; operator documents installed | Every release qualification |
| Removal and reinstall preserve data | `apt remove` then reinstall | Repository data, storage definitions and secret files remain in place | Every release qualification |
| The package installation itself never prompts, and fleecing is offered with its recommendation pre-selected | Reinstall the candidate and inspect its `postinst` and control files; run the installer on a terminal (pressing Enter, then choosing another storage) and unattended | No debconf template ships and the package install leaves `/etc/vzdump.conf` untouched, so nothing can hold the dpkg frontend lock on a dialog; the fleecing step after APT lists the eligible local storages with the one holding the most free space marked `[X]`, and Enter accepts it in one keystroke, while a number or id picks another; unattended installs take the same recommendation without a menu (`setup --auto`), and an existing effective setting is preserved; re-running it over a newer installed package refuses to downgrade instead of letting APT install the older published one | Every release qualification (needs the candidate `.deb`); all modes also covered by `tests/unit/installer.t` and `tests/unit/fleecing.t` |
| Proxmox refuses a VM backup without effective fleecing, and ProxRest only warns | Back up running and stopped VMs with no `fleecing:` entry, and again with `enabled=0`; also with a per-job fleecing storage that does not exist | Proxmox's own check fails the task before any data is streamed (`cannot setup backup access without fleecing`, or the unavailable storage named), no recovery point is published, and the provider's non-blocking warning names `proxrest fleecing list` and `configure <storage>` and acknowledges per-job overrides — the provider itself never rejects | Every release qualification (needs the candidate `.deb`) |
| A per-job fleecing setting works with no node default, and containers need no fleecing | Back up running and stopped VMs with `--fleecing enabled=1,storage=<id>` and no `fleecing:` entry; back up a container likewise with no fleecing setting | The VM backups succeed using the job's fleecing storage and the container backup succeeds unaffected | Every release qualification (needs the candidate `.deb`) |
| A backup job saved in the Proxmox UI neither breaks itself nor the schedule, and a job that sets no storage is reported rather than repaired | Create a job in the dialog leaving Fleecing unticked (it submits `fleecing: 0`, which Proxmox refuses for every VM), and a second job with no storage at all; run the audit, the installer's repair, and the packaged repair service | `proxrest fleecing jobs` reports both jobs and exits 1; `--fix` clears only the fleecing override, leaving every other stanza byte-identical and non-restic jobs untouched, so that job inherits the node-wide default; a storage-less job is named and left unmodified (only the operator knows its storage) and keeps the exit at 1 until it is fixed in the UI; a second run and the packaged `proxrest-jobs-repair.timer` change nothing; the repaired job's VMs then back up, and the provider's warning names the job that pins fleecing off | Every release qualification (needs the candidate `.deb`); audit and repair also covered by `tests/unit/fleecing.t`, the provider warning by `tests/unit/provider.t` |
| `proxrest fleecing configure` sets and changes a working default | Run the command, back up a VM that names no fleecing storage, then reconfigure (refused without `--yes`, accepted with it) and back up again | `/etc/vzdump.conf` gains `fleecing: enabled=1,storage=<id>`; the refused change leaves it untouched, `--yes` replaces the single line; backups succeed using each default | Every release qualification (needs the candidate `.deb`) |
| A fresh node can attach an existing repository | Clean disposable node, credentials entered by hand in the wizard | The existing points are discoverable and guest data recovers | Every release qualification |
| The package builds reproducibly | Build in the checkout, in a fresh clone elsewhere, and at the final commit | Byte-identical `.deb`; installed file checksum matches; `dpkg -V` clean after upgrade | Every release qualification |

### Recovery drills

| Behaviour assured | Scenario exercised | How it is checked | Repeat |
|---|---|---|---|
| Recovery from a bare node works | Host scrubbed (guests, volumes, storage definitions, credentials, pins, package and caches removed, then rebooted), exact package reinstalled, repository attached by location and password only | Preflight proves nothing was retained; VM, container and EFI/TPM VM restored to new IDs with hashes and metadata equal to independent baselines; both VMs reach login; the container starts | Each qualification |
| Recovery without ProxRest works | Any point, extracted with stock restic on a separate machine | Extracted payload matches the independent baseline | Every full pass |

## Why the checks can be trusted

The checks are themselves checked, and the harness is built so it cannot quietly pass:

- **The runner and assertions are tested.** `tests/selftest-runner.sh` (69 checks) and `tests/selftest-assertions.sh`
  (18 checks) prove that a failing fixture fails, that a missing test record is an error rather than a silent pass,
  and that a crashed case cannot be reported as ok. Every case that is skipped is recorded as `INFO`, which never
  counts as a pass.
- **Fixtures are validated before anything runs.** Guest baselines (checksums, xattrs, ACLs, hardlinks) are verified
  at the start of the integration run, so a corrupted fixture stops the run instead of producing a false pass.
- **The suites cannot touch a production host.** Integration scripts refuse to run unless the disposable-node
  marker file is present.
- **Capacity is checked up front.** The benchmark refuses to start when the repository or guest would not fit,
  because an out-of-space failure mid-run otherwise reads as an ordinary slow failure.
- **Every case records its own verdict.** Each integration case appends a `PASS`, `FAIL` or `INFO` record; the run
  exits non-zero if any case failed, and `INFO` never counts as a pass.
- **Offline failures are readable, not re-run.** A failing offline run writes its failures with test id and source
  line to a run directory, so a diagnosis never depends on catching a flaky rerun.

## What has been tested

A functional summary of the testing carried out across the project, grouped by capability rather than by date. This
is not a test log: the raw runs, fixtures, screenshots and per-release reports are kept in the private project
archive outside this repository, and this section only states what each piece of that work demonstrates.

### What each harness exercises

| Layer | Harness | Functional areas exercised |
|---|---|---|
| Offline unit suite | `tests/unit/` — 13 files, 164 cases, 756 assertions | Manifest and catalogue validation, retention and deletion outcomes, lock classification, TLS pin lifecycle, validation cache, safety and path guards, storage plugin schema, installer parsing including the post-install check on the storage registry, release tooling |
| Real-restic fixtures | `tests/lab/locks-prune-credentials.pl` | Lock waiting, stale-lock ownership, one prune per multi-guest job, queued-prune retry, prune failure reporting, saved-password checks, against restic 0.18 and an append-only REST server without a PVE host |
| Integration suite | `tests/integration/` — 37 scripts | Guest round trips, failure injection, mount loss, cancellation, stale locks, retention, restore variants, firmware, hostile input, TLS, secrets, interruption gaps, packaging lifecycle, recovery drills, benchmarks |
| Native web UI | `tests/gui/` — 4 helpers | Storage wizard (initialise, attach, error paths), VM and container restore from the **Restore** button, inventory grid and timing |
| Harness self-tests | `tests/selftest-runner.sh`, `tests/selftest-assertions.sh` | That a failing fixture fails, that a missing record is an error, and that a crashed case cannot be reported as ok |
| Benchmarks | `tests/benchmarks/`, `97-performance-matrix.sh`, `98-catalogue-benchmark.sh` | Inventory listing latency at scale, and per-workload timing and deduplication |

### Coverage by capability

| Capability | Exercised against | Verified by |
|---|---|---|
| VM round trip — running and stopped, snapshot and stop mode | Local, local REST and append-only REST repositories | Restored disk matches the fixture checksum byte for byte; the guest boots |
| Unprivileged container round trip | The same three backends | Contents, mode, ownership, ACLs, xattrs and hardlinks compared to baseline; the container starts |
| Restore to an operator-chosen target storage and guest ID | Local filesystem, LVM thin | Target volumes are allocated under the target guest, and the source guest is unchanged |
| EFI, TPM and excluded disks | Local | Firmware and disk hashes match after restore; the guest boots |
| 16 GiB disk streaming without staging | Local | Restored checksum matches and allocation is thin |
| Failures leave nothing published | All backends | The published point set is identical before and after |
| Mount loss, task cancellation and stale locks | Local | Nothing is written to the detached path; earlier points remain; cleanup completes |
| Retention, deletion and orphan scope | REST, local and append-only | The exact point and component delta; append-only is refused |
| TLS trust and certificate pinning | HTTPS, self-signed, pinned | Fails closed on a missing or replaced certificate; a verified rotation replaces the pin |
| Credentials never reach a log | Native notifications, journal, task logs | Every channel scanned for the password and secrets |
| Recovering without ProxRest | Stock restic only | Extracted payload matches the independent baseline |
| Recovery from a bare node | Append-only REST | A scrubbed node attaches by location and password and restores hashes equal to baseline |
| Package upgrade, removal and reinstall | Real `.deb` files | Snapshot set, inventory and storage definition unchanged; `dpkg -V` clean |
| Inventory of up to 100 points | Real browser, LAN and high-latency links | All rows in one request, timings recorded |

The campaign is qualified through the beta3 candidate; work on later candidates is tracked privately and is added
here once the same checks have passed on the packaged build.

## Benchmarks

Behaviour under load is measured by three repeating steps — a first backup, a repeat with nothing changed, and a
repeat after a large change — each from the same guest baseline and, for network runs, from a fresh namespace so no
run benefits from an earlier one. Workloads are a solid disk and a realistic mixed filesystem (many small files,
large media files, database-style pages, append-only logs).

How dedupe and timings are measured and stated is defined in
[benchmarks](benchmarks.md); the resulting figures are in the
[performance summary](../README.md#performance). How to re-run the matrix is documented alongside the harness in
`tests/integration/README.md`.

## What this assurance does not cover

These are scope limits, stated so they are not mistaken for guarantees:

- **One node.** Two real nodes sharing a repository, cross-host maintenance and clock skew are not exercised. Lock
  contention and foreign locks are simulated on one machine by `tests/lab/`.
- **PVE 9.3.1 only.** Proxmox VE 8.x and Debian 12 are not supported by the package.
- **Privileged containers.** Backup is refused and native restore is blocked upstream, so privileged containers are
  out of scope.
- **mTLS client certificates.** System CAs and fingerprint pinning are supported; client certificates are not.
- **Hypervisor rollback.** Recovery drills use a scrubbed host. Rolling a whole hypervisor back to a snapshot while
  keeping the package is reserved for a stable release.
- **Benchmark realism.** Guests are synthetic and the host is small and shared with a fast local network. Treat the
  times as behaviour, not guaranteed throughput.
- **Container change scenarios at multi-gigabyte scale.** Container benchmarks cover a ~256 MiB filesystem and its
  change patterns; the multi-gigabyte change rows are measured on VMs.
