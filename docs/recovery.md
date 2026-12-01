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

## C. Fresh-host recovery drill

Install the package and test prerequisites on a clean standalone disposable PVE node with a different
hostname and an active `local-lvm` target. Set up the test marker `/etc/pve-restic-disposable`. Copy
the integration scripts and the checked-in fixture baselines into `$RESULTS/fixtures`.

Run `80-fresh-host.sh preflight` before attaching any Restic storage. Use the native storage wizard
in section A to attach the append-only Hermes spike repository as `restic-dr`. For Playwright automation use
`tests/gui/setup.js` with `FRESH_HOST=1 TEST_ID=restic-dr TEST_NODE=<target-node>` and the REST
connection variables defined by that script. Credentials come from
the disposable repository's `secrets/test-repo.env` on the workstation. Run `80-fresh-host.sh restore`
on the same boot and with the same results directory. The script checks native inventory for pinned
VM and CT recovery points for the old host, verifies both VM disks and CT fixture metadata and data,
and starts both restored guests.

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

Keep privileged maintenance credentials off append-only clients. Native PVE retention and deletion
are scoped to exact committed snapshots and are disabled for append-only storage.

## E. Maintenance, host configuration and export commands

All run as root on a PVE host with the storage configured. Destructive commands preview by default.

* `pve-restic cleanup <storage> [--min-age-hours N]` lists uncommitted (orphan) groups. `--apply --yes` removes
  only groups whose every snapshot is at least N hours old (default 24, minimum 1), and refuses while any restic
  lock holder exists. Foreign and committed snapshots are never selected. Disabled on append-only storages.
* `pve-restic prune <storage> [--apply --yes]` runs repository-wide `restic prune` (dry-run without `--apply`).
  Requires the exclusive-access contract in section D; disabled on append-only storages.
* `pve-restic host-config <storage> [--preview]` backs up an explicit list of host configuration as a separate
  `type:host-config` snapshot. Secrets and key material are excluded (see `ResticPlugin.pm`
  `@HOST_CONFIG_EXCLUDES`). Recover manually with `restic restore --include <path> --target <dir>` and compare before
  copying anything; never overwrite networking, cluster or security configuration blindly. `/etc/pve` is read live,
  not as a point-in-time snapshot.
* `pve-restic export <storage> <new-file> [--include-secrets --yes]` writes connection details with mode 0600 and
  refuses to overwrite. Without `--include-secrets` no password is written. Recovery never depends on this file:
  the repository URL, credentials and restic password entered in the native Add Storage wizard are sufficient.
