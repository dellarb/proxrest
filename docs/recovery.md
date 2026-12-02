# Recovery runbook

## A. Fresh or replacement PVE host

Needs only: the repository location, the restic repository password, and the REST credentials (if any).
It does **not** need the original host's `/etc/pve`, storage config, cache or guest definitions.

```sh
# Package minimums are pve-manager 9.3.1 and libpve-storage-perl 9.1.24
apt install ./pve-restic_<version>_all.deb
```

1. Sign in to the node's Proxmox web UI with permission to add storage.
2. Open **Datacenter → Storage → Add**, select **Restic** under
   **Custom Plugins**, and click **Next**.
3. Enter the storage ID, repository location and **Repository password**. For
   an authenticated REST endpoint, also fill **Username** and **Password**. For a
   local repository, enter the directory path and set **Is Mountpoint** to the
   path where the backup filesystem is already mounted on this node.
4. Keep **Repository setup** at **attach** for an existing repository. For an
   empty destination, choose **initialize**. Only select **Append-only server**
   when the REST server enforces append-only access.
5. Click **Next**, review **Backup Retention**, and click **Add**. Proxmox
   checks the repository before saving. Select the storage's **Backups** view
   to browse and restore.

To schedule backups, go to **Datacenter → Backup → Add** and select the new
storage. For VM backups, enable **Fleecing** in the job's advanced options
and select a suitable local storage for the write cache.

The write namespace defaults to this host's name. The **Backups** view
includes all namespaces by default. Set **Browse namespace** to restrict the native list without
changing the write namespace. Restored guests keep their identity. Check the
bridges and storage referenced in the guest configuration before starting it.

## B. Without the plugin (stock restic only)
See `repository-format.md` → "Manual extraction". Disks are plain raw images. Configs are plain PVE config
files (`#qmdump#map` lines name the original drives). CT payloads are standard tar archives.
VM import example:
```sh
restic dump <config-id> /qemu-server.conf > /tmp/101.conf      # edit storage names, then:
qm create 101 ...  # or copy the edited config to /etc/pve/qemu-server/101.conf
restic mount /mnt/r &   # then:
qm importdisk 101 /mnt/r/ids/<disk-snapshot-short-id>/drive-scsi0.raw local-lvm
```

## C. Recovery drill on a spare node

Rehearse recovery before you need it. On a clean standalone PVE node (not the production node), install the
package and follow section A to attach the repository exactly as a replacement host would: repository location,
repository password and REST access only. Then, in the native web UI:

1. Confirm that the **Backups** view lists the recovery points of the original guests. A repository this node has
   never listed is validated through one read-only mount of the repository and normally appears in one go
   (300 points took 13 seconds at 50 ms round trip; see "Inventory listing speed").
2. Restore one VM and one container to unused VMIDs and, if needed, to different storage.
3. Before starting a restored guest, check its network bridge, storage and mount mappings, and keep it
   isolated from the production network until you have done so.
4. Compare file or disk contents against what you expect, and confirm that the guest boots.

A successful drill proves the repository, the password and the procedure, not the original node. The maintainers'
scripted drill (`tests/integration/80-fresh-host.sh`) is described in `tests/integration/README.md`.

### Inventory listing speed

The native **Backups** view validates each recovery point by reading its manifest and guest configuration from
the repository. When many points need validating (a repository this node has not listed before, or a deleted cache)
the plugin mounts the repository read-only once, in a private root-only directory under `/run/pve-restic`, and reads
all of them from that mount; if the mount is unavailable it falls back to reading them one at a time, which is slower
(about one second per point). To keep routine browsing fast the plugin also keeps a disposable validation cache in
`/var/cache/pve-restic/<storage>/catalogue/` (one small root-only JSON file per validated point). Neither ever
decides what exists: the repository always supplies the current list of snapshots, and a point is shown from the
cache only if it was previously validated with exactly the same snapshots. Restore, deletion and retention ignore the
cache and the batch mount and validate afresh. You may delete the cache directory at any time. If a worker is killed
while a batch mount is active, the next listing removes the stale mount (deleting `/run/pve-restic/cat-*` after
`fusermount3 -uz` on its `m` subdirectory is also safe). See [benchmarks](benchmarks.md) for measured timings: 300
recovery points list in under 2.5 seconds warm and in 3 to 13 seconds cold (13 seconds with a 50 ms round trip to the
server).

## D. Shared-repository maintenance

**Exclusive repository-wide access is required before external destructive maintenance.** Restic
locks span individual commands. A PVE guest backup spans multiple commands, including intervals
between components and the completion snapshot. Orphan age and an empty Restic lock list cannot
prove the repository is idle.

1. Identify every PVE storage definition and other client using the repository. Disable their backup
   schedules and manual writers and finish or cancel every active job. Finish active restores before
   maintenance so their component snapshots remain available.
2. Restrict repository access to the maintenance operator for the entire operation. For REST, use
   server-side access control or an isolated maintenance endpoint with normal write access. For
   mounted repositories, detach other clients or revoke their access. Postpone maintenance if access
   cannot be restricted or a client cannot be accounted for.
3. Run native Restic checks and explicitly approved maintenance under normal Restic locking. Review
   the operation and its scope across all namespaces and unrelated snapshots. Leave uncommitted
   groups in place. The plugin has no automated orphan deletion or repository-wide prune.
4. Re-enable access and schedules after maintenance completes.

All writers that share a repository share one trust boundary: each holds the repository password, so each can
read every guest's data and can add, hide or (unless the server is append-only) remove recovery points of any
other writer. Give hosts or tenants that must not trust each other separate repositories with separate
passwords, not separate tags or namespaces.

Keep privileged maintenance credentials off append-only clients. Native PVE retention and deletion
are scoped to exact committed snapshots and are disabled for append-only storage.

## E. Maintenance, host configuration and export commands

All run as root on a PVE host with the storage configured.

### Which operation deletes what

| Operation | Takes effect | Preview first? | Scope |
|---|---|---|---|
| **Remove** in the native Backups view, `pve-restic forget <volid>` | **Immediately**, no confirmation beyond PVE's own prompt | No | One recovery point (its commit first, then its components) |
| Native retention (`prune-backups`, scheduled or after a backup job) | Immediately when it runs | Yes: use PVE's prune dry run for the storage before enabling | Complete recovery points of one guest, by the configured keep options |
| `pve-restic cleanup <storage>` | Only with `--apply --yes` | **Yes, previews by default** | Uncommitted (orphan) groups older than the minimum age |
| `pve-restic prune <storage>` | Only with `--apply --yes` | **Yes, dry run by default** | The **whole repository**, including other namespaces and unrelated snapshots |

Deletion is never available on append-only storage. `forget` and native retention report one of four outcomes
(deleted, partially deleted, preserved, uncertain) and never claim success unless the commit is verified gone.

### Checking repository health

* The storage's **active** indicator for a REST repository means only that a TCP connection to the server
  succeeded. It does **not** show that credentials are accepted, that the repository password is right, or that the
  repository is intact. For a local repository it shows that the mount guard passed.
* `pve-restic status <storage>` makes an authenticated request and reports one of `ok`, `absent`,
  `wrong-password`, `locked` or `unavailable`. Run it after changing credentials or the server.
* `pve-restic check <storage>` runs a native `restic check` of the whole repository; add `--read-data-subset=N%`
  for a sampled deep check. A clean check proves repository integrity, not that a guest boots.

### Other commands

* `pve-restic cleanup <storage> [--min-age-hours N]` lists uncommitted (orphan) groups. `--apply --yes` removes
  only groups whose every snapshot is at least N hours old (default 24, minimum 1), and refuses while any restic
  lock holder exists. Foreign and committed snapshots are never selected.
* `pve-restic prune <storage> [--apply --yes]` runs repository-wide `restic prune`. Requires the exclusive-access
  contract in section D.
* `pve-restic list <storage> [--json] [--cached]` lists recovery points, rejected and incomplete groups; it
  validates every point unless `--cached` is given.
* `pve-restic host-config <storage> [--preview]` backs up an explicit list of host configuration as a separate
  `type:host-config` snapshot. Secrets and key material are excluded (see `ResticPlugin.pm`
  `@HOST_CONFIG_EXCLUDES`). Recover manually with `restic restore --include <path> --target <dir>` and compare before
  copying anything; never overwrite networking, cluster or security configuration blindly. `/etc/pve` is read live,
  not as a point-in-time snapshot.
* `pve-restic export <storage> <new-file> [--include-secrets --yes]` writes connection details (including a pinned
  certificate fingerprint) with mode 0600 and refuses to overwrite. Without `--include-secrets` no password is
  written. Recovery never depends on this file: the repository URL, credentials and restic password entered in the
  native Add Storage wizard are sufficient.
* `pve-restic unlock <storage>` removes stale locks only.
