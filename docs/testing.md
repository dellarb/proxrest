# Testing

What ProxRest is tested against, what the tests show, and how to run them. The scope is the current codebase; the
test suite in `tests/` is the source of truth, and every claim below names the script or suite that shows it.

## Test levels

| Level | Where it runs | What it needs |
|---|---|---|
| Offline unit suite (`tests/run.sh`) | Any machine | Perl only |
| Integration suite (`tests/integration/*.sh`) | A disposable Proxmox VE node, as root | PVE 9.3.1, restic, fuse3, libnbd-bin, a repository |
| GUI tests (`tests/gui/*.js`) | From a workstation against a node's web UI | Playwright/Chromium |
| Benchmarks (`tests/integration/97-*`, `tests/benchmarks/`) | A disposable node plus a repository | as integration |

## Offline unit suite

`tests/run.sh` runs 99 cases and 438 assertions in about two seconds, with no Proxmox installation. It uses stand-in
modules under `tests/support/shim/` so the provider code can be exercised without PVE loaded. Coverage:

| Area | Test file | What it pins down |
|---|---|---|
| Catalogue and manifest validation | `tests/unit/catalogue.t` (25 cases) | Complete points are listed; uncommitted, missing-component, duplicate-component and duplicate-commit groups are rejected; unknown schema versions and malformed tags are refused |
| Provider behaviour | `tests/unit/provider.t` (13) | Restore configuration handling, including that a VM restore carries its disk map but never the source storage, and that a container keeps its rootfs map |
| Safety | `tests/unit/safety.t` (7) | Path validation, hostile manifest components, role checks |
| Retention and deletion | `tests/unit/retention.t` (10) | Deletion order, verification that a commit is gone before components are removed, truthful outcomes |
| Locks | `tests/unit/locks.t` (9) | Stale-lock rules: only known-stale holders are removed, active locks are kept |
| TLS | `tests/unit/tls.t` (10) | Fingerprint parsing, pin merge on update, fail-closed on a missing or mismatched pin |
| Validation cache | `tests/unit/validation-cache.t` (18) | Cache population, loss tolerance, malformed entries, repository changes |
| Release packaging | `tests/unit/release.t` (5) | Tag to Debian version mapping, changelog gate, version stamping |
| Installer | `tests/unit/installer.t` (2) | Install script behaviour |

The runner and the assertion helpers are themselves tested: `tests/selftest-runner.sh` (69 checks) and
`tests/selftest-assertions.sh` (18 checks) prove that a failing fixture fails and that a missing test record is an
error rather than a silent pass.

## Integration suite

Run on the disposable node as root. `tests/integration/run-all.sh` runs the whole set; individual scripts run alone.
The harness refuses to run without the `/etc/pve-restic-disposable` marker, so it cannot be pointed at a production
host by accident. All detail lands in `build/test-runs/` (gitignored).

### Correctness

| What is shown | Script |
|---|---|
| A VM backs up and restores through the native UI path, with the restored data disk matching the fixture checksum and the guest reaching a login prompt | `10-vm-roundtrip.sh` |
| An unprivileged container round trips with rootfs and mount-point contents, mode, ownership, ACLs, xattrs and hardlinks matching the baseline, and the container starts | `20-ct-roundtrip.sh` |
| A VM restore places its disks on the requested target storage and allocates the target VMID's own volumes | `10-vm-roundtrip.sh`, `50-restore-variants.sh` |
| Cross-storage restore, stop-mode backup, and the overwrite and identity guards | `50-restore-variants.sh` |
| EFI and TPM state are archived and restored, an excluded disk stays out of the point, and the guest boots | `85-vm-firmware.sh` |
| A 16 GiB logical disk streams with no staging file, restoring with matching checksum and thin allocation | `60-staging.sh` |
| A privileged container is refused at backup time with an explanation and nothing is published | `90-privileged-ct.sh` |
| A backup can be read with stock restic alone, without any ProxRest code | `70-manual-extract.sh` |
| A repository copied with stock restic is discovered and restores byte-for-byte | `86-repository-copy.sh` |
| Restore rejects symlinks, directories and FIFOs offered as disk payloads | `92-hostile-restore-paths.sh` |

### Failure handling

| What is shown | Script |
|---|---|
| A killed backup, a killed container producer, a wrong password, an unreachable endpoint and a missing mount all fail cleanly with no published point | `30-failures.sh` |
| Losing a local mount mid-backup fails the operation and writes nothing to the detached path | `35-mount-loss.sh` |
| Interrupted backups leave no stale locks, and only genuinely stale locks are removed | `36-stale-locks.sh` |
| Native cancellation ends the task, keeps prior commits, and cleans up fleecing volumes and the writer | `37-native-cancel.sh` |
| Network drops, a full repository, an interrupted restore, a full restore destination and an interrupted deletion all leave prior points intact and recover on retry | `96-failure-gaps.sh` |

### Storage, trust and retention

| What is shown | Script |
|---|---|
| Verification modes (basic and enhanced) both publish discoverable points | `88-verification-modes.sh` |
| Structural, sample and full checks work, and a corrupt pack is detected | `87-check-modes.sh` |
| Untrusted TLS endpoints are refused and print the observed fingerprint | `84-tls-rejection.sh` |
| The full pin lifecycle: refuse untrusted, wrong or malformed pin, keep on unrelated edit, refuse a bad rotation, fail closed on a missing cert, accept a verified rotation, export and reattach | `93-tls-pinning.sh` |
| Retention previews without changing anything, prunes exactly the selected points, and reports truthfully when a deletion did not happen | `40-retention.sh` |
| Orphan cleanup previews, respects the age threshold, refuses on append-only, refuses while a writer holds a lock, and removes only in scope | `89-orphan-cleanup.sh` |
| Bandwidth limits and compression are passed through to restic | `94-rate-compression.sh` |
| Secrets never appear in task logs, the journal, notification bodies or artefacts, on success or failure | `95-secrets-notification.sh` |
| Host-config capture excludes key material, and the recovery export is `0600` and omits secrets unless asked | `91-host-config-export.sh` |
| Package upgrade, removal and reinstallation keep the repository, inventory and storage definition intact | `82-package-upgrade.sh` |
| A fresh standalone install attaches an existing repository with manually entered credentials and recovers data | `80-fresh-host.sh`, `83-package-lifecycle.sh` |

### Catalogue

| What is shown | Script |
|---|---|
| Listing large inventories stays responsive, and a malformed point is rejected without blocking the list | `98-catalogue-benchmark.sh` |
| Cold listings validate through a single read-only mount, with per-file fallback, and clean up after shutdown, a killed worker or a backend outage | `98-batch-mount.sh` |
| The validation cache survives loss, never caches a transient failure, and never affects restore or deletion | `99-validation-cache.sh` |
| Namespace browsing filters the inventory without changing what is written | `92-namespace-browse.sh` |

### Native web UI

`tests/gui/*.js` drive a real browser against the node: the storage wizard adds a storage (including the credential
fields), the inventory lists points, and a VM and a container are restored from the **Restore** button. Each restore
is checked against the fixture baselines and the guest is started.

## Benchmarks

`tests/integration/97-performance-matrix.sh` measures three steps for each combination: a first backup, a repeat with
nothing changed, and a repeat after a large change. Each run resets the guest to the same baseline, so the three
steps are the only source of deduplication. `97-summarise.py` prints the medians.

The matrix runs against a **local** repository, a **loopback HTTP** repository, or a **remote** repository over the
network:

```sh
# local and loopback HTTP (default)
DISK_MIB=8192 CHG_MIB=4096 CHG_OFFSET=2048 SCALE=4g REPEATS=3 97-performance-matrix.sh

# a real repository over the network; each run uses its own namespace and its own data seed
PERF_REMOTE_REPO=rest:https://host/path PERF_REMOTE_PW_ENV=RESTIC_PW BACKEND=remote \
  DISK_MIB=8192 CHG_MIB=4096 CHG_OFFSET=2048 SCALE=4g REPEATS=3 DATA_SALT=$RUN_ID 97-performance-matrix.sh

# the same, with the realistic file mix instead of one solid blob
PERF_REMOTE_REPO=rest:https://host/path PERF_REMOTE_PW_ENV=RESTIC_PW BACKEND=remote WORKLOAD=mixed \
  DISK_MIB=8192 CHG_MIB=4096 SCALE=4g-mixed REPEATS=3 DATA_SALT=$RUN_ID 97-performance-matrix.sh
```

Two properties of the remote mode matter for reading the results. An append-only rest-server exposes only the
repository paths that already exist, so every run shares one repository and isolates itself with a namespace; and
because such a repository is never deleted, each run mixes a salt into its data so that its first backup is a true
first backup rather than a deduplication hit against an earlier run.

`WORKLOAD=mixed` formats the guest disk and fills it with a realistic file mix instead of one solid stream: about 55%
in ~16k small files, 30% in a few large media-like files, 10% in b-tree-like database files with fixed-size pages, and
5% in append-only logs. The change step rewrites small files, replaces one large file, overwrites scattered database
pages and appends to the logs. This is the more representative workload; `WORKLOAD=raw` (the default) stays
reproducible against the earlier published figures.

### Measured results

Reported according to [reporting performance and deduplication](performance-reporting.md): **Dedupe** is the share of
the data this step had to consider that was already in the repository, and data the repository has never held counts
neither for nor against it.

The changed-step figures below predate that definition. The matrix at the time rewrote the changed region with fresh
random data, which has nothing to deduplicate, so **those rows carry no dedupe score and are not published**. Their
timings and stored sizes are still real: they show the cost of storing genuinely new content in full.

| Workload | Disk / change | Step | Time | Stored | Dedupe |
|---|---|---|---:|---:|---:|
| solid disk | 8 GiB / 4 GiB | first backup | 158 s | 8192 MiB | — |
| solid disk | 8 GiB / 4 GiB | nothing changed | 68 s | 0.3 MiB | 100% |
| solid disk | 8 GiB / 4 GiB | 4 GiB changed | 114 s | 4099 MiB | — (all new) |
| mixed files | 8 GiB / 4 GiB | first backup | 109 s | 6203 MiB | — |
| mixed files | 8 GiB / 4 GiB | nothing changed | 42 s | 0.8 MiB | 100% |
| mixed files | 8 GiB / 4 GiB | 4 GiB changed | 70 s | 2318 MiB | *pending re-measurement* |

Two results look surprising and are expected:

- The first backup of the mixed filesystem stores 6203 MiB of an 8 GiB disk. The gap is not deduplication against an
  earlier backup — there is none — but repeated content inside the single backup: unused ext4 blocks read as zeros,
  and the database pages share a header, a constant free-space pattern and a per-page footer.
- The mixed changed run stores less than the 4 GiB rewritten, because much of what the change step writes repeats
  content the repository already holds: the database rewrite changes only a few hundred bytes inside each touched page,
  and the log append repeats the same line layout. Scoring that run needs a change built to the rules above, which is
  why the cell is pending.

Enhanced verification adds about 2 s to a run on these guests. The published figures are in the
[performance section of the README](../README.md#performance).

## What is not covered

These are scope limits, not open defects:

- **One node.** Cross-host maintenance, two writers sharing a repository, clock skew and remote-lock staleness are not
  exercised. The exclusive-access contract in [recovery](recovery.md) applies instead.
- **PVE 9.3.1 only.** PVE 8.x and Debian 12 are not supported by the package.
- **Privileged containers.** Backup is refused and native restore is blocked upstream, so privileged containers are
  out of scope.
- **mTLS client certificates.** System CAs and fingerprint pinning are supported; client certificates are not.
- **Hypervisor rollback.** Recovery drills use a scrubbed host. Rolling a whole hypervisor back to a snapshot while
  keeping the package is not exercised.
- **Benchmark realism.** The guests are synthetic (a solid blob or a scripted file mix), on a shared, low-core host with
  a fast local network. Treat the times as behaviour, not guaranteed throughput.
