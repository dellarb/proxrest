# Recovery and maintenance

## Restore on a replacement host

Have the repository location and Restic password ready. For REST, also have the endpoint credentials and HTTPS trust details.

1. Install the package and follow [Set up storage](../README.md#set-up-storage) to add it. Verify the location points to the existing repository before clicking **Add**.
2. Open the storage’s **Backups** view. It shows all namespaces by default. Use **Browse namespace** in the storage settings to narrow the list. The write namespace defaults to the node name.
3. Select a recovery point and click **Restore**. Choose a target **Storage** if the replacement host has no storage with the original name; the default, **From backup configuration**, puts each disk back on the storage it came from. For a drill, use a spare node and an unused VMID. Restore one VM and one container if you back up both.
4. Check the guest’s identity, storage, bridges, and mount mappings before booting it. Keep drill guests isolated from the production network. Confirm they boot and check their data.

Reconnect external passthrough devices and any bind mounts or other resources excluded from the backup separately. For recovery with stock Restic, use the [manual extraction procedure](repository-format.md#manual-extraction-with-stock-restic).

## Check repository health

The **active** indicator reports TCP reachability for REST storage. For local storage, ProxRest checks the mount and repository config. If a disk is disconnected, reconnect it at its original mount point before retrying. A backup whose final commit was interrupted may already be listed. Check the **Backups** view before retrying.

Local storage added before automatic protection keeps its explicit **Is Mountpoint** guard. To record its repository identity, confirm the intended filesystem is mounted, then edit the storage in Proxmox and re-enter its repository password. To use a deliberately different repository, remove the storage definition and add it again with the intended filesystem mounted.

- `proxrest status <storage>` authenticates to the repository and reports `ok`, `absent`, `wrong-password`, `locked`, or `unavailable`.
- `proxrest check <storage>` checks the whole repository. Add `--read-data-subset=N%` to verify a sample of the stored data. Use a restore drill to verify that a guest boots.
- `proxrest list <storage> [--json] [--cached]` lists recovery points and reports rejected or incomplete groups. Use `--cached` to browse the same way as the **Backups** view.
- `proxrest unlock <storage>` removes this node's dead locks, then runs `restic unlock`, which also removes **any** host's lock older than 30 minutes. Run it only after confirming no client is using the repository.

Run maintenance commands as root on a node with the storage configured.

Saving a changed password in the storage editor checks it against the repository. A password that is definitely wrong is refused and the previous settings stay. If the repository cannot be reached, the change is saved unverified and only the system log says so.

## Damaged backup notifications

Backups that are damaged or never finished are not listed in the **Backups** view. At the end of a backup job, ProxRest checks the storage and sends a Proxmox notification (severity `warning`, type `proxrest-damaged`) through your existing **Datacenter → Notifications** matchers and targets. Run `proxrest list <storage>` for details.

- A backup is reported once, and again only if it recovers and then fails again. Nodes that share a repository each report it once.
- An unfinished backup is reported once it is 24 hours old and no client holds a repository lock, so running backups are left alone.
- The check runs only from backup jobs, not while you browse, and not when a job cannot reach the repository or is cancelled. A failed check or notification does not fail the job; a failed check is noted in the task log.
- This is not an integrity check. A backup that validated earlier is not read again, so use `proxrest check` and restore drills to find damaged data.

## Repository locks

A backup that finds the repository locked by another client waits up to 5 minutes, then fails and names the holder. **Remove** and notes or protection edits have a 50-second limit, so they wait for less.

Restic leaves its lock behind when it is killed. ProxRest removes such a lock automatically only when it can prove this node took it and the process is gone, including after a reboot. This also applies to REST, append-only and shared storage. Any other lock is left in place and the task log says so: another host's, one from ProxRest beta18 or earlier, one from a manual `restic` command, or one whose process ID is in use again. Once you have confirmed that nothing is using the repository, run `proxrest unlock <storage>`. It removes a fresh lock only if it was taken under this node's plain hostname and its process is gone; other unproven locks must be at least 30 minutes old.

## Retention and deletion

A verified removal queues one `restic prune` for the repository, which frees the space of snapshots no longer in it. It never removes data that a remaining snapshot of any client or namespace uses.

- **Backup job:** the prune runs once, after the last guest and its retention, and before a `job-end` hook script. Your hook scripts are not changed. A job that removed nothing queues nothing.
- **Prune** in the web UI or `pvesm prune-backups`: the prune runs at the end of that operation.
- **Remove** or `proxrest forget`: the prune waits for the next backup job on this storage.

The queued prune is kept in `/var/lib/proxrest` on the node that made the removal until a prune succeeds or `proxrest prune <storage> --apply --yes` runs. A later backup job on that storage retries it, if at least one guest is backed up and the job is not cancelled.

Retention runs inside the backup task, so a problem there does not fail a finished backup. The task ends with a warning instead:

- A snapshot could not be read: nothing is removed or pruned.
- A backup could not be removed, for example because another client holds the repository: that job does not prune.
- Prune failed or was refused: the removals stand and the prune stays queued.
- Append-only storage: nothing is removed or pruned.

A prune message from the end of a job is in the job's task log, not in a guest's log.

Nodes do not coordinate. A job scheduled on all nodes runs once on each, so each node that removed backups prunes once. Prune locks the whole repository while it runs. Other nodes wait up to 5 minutes for it, so stagger schedules if your prunes take longer.

| Operation | When it deletes | Scope |
|---|---|---|
| **Remove** in **Backups** or `proxrest forget <volid>` | Immediately on execution | One recovery point |
| Native retention | When the policy runs. Use the PVE prune dry run first. | Recovery points for the guest, according to the keep policy; unused data repository-wide when the job or operation ends |
| `proxrest cleanup <storage> [--min-age-hours N]` | Preview by default. Use `--apply --yes` to delete. | Uncommitted groups whose snapshots all meet the age threshold. Default 24 hours, minimum 1. |
| `proxrest prune <storage>` | Preview by default. Use `--apply --yes` to prune. | The whole repository, including unrelated snapshots and namespaces |

Append-only storage disables deletion and destructive maintenance through the plugin. The REST server must enforce append-only access. Keep privileged maintenance credentials off backup clients.

### Shared repositories

Every writer with the repository password can read all guest data and publish recovery points that look genuine. Use separate repositories and passwords for hosts or tenants that need isolation. Treat restored guest configuration from shared repositories as trusted only when you trust every writer.

Use an exclusive access window for orphan cleanup and external destructive maintenance. A Restic lock covers one command, and a guest backup spans several. An empty lock list and old orphans can coexist with an active backup.

Nodes may back up to one repository with retention enabled. Lock handling does not depend on the **Shared storage** setting.

1. Pause all backup schedules and manual writers. Finish or cancel active jobs and let restores finish.
2. Restrict repository access to the maintenance operator for the entire operation.
3. Review the dry run and its scope across all namespaces before applying changes.
4. Re-enable access and schedules when finished.

## Host configuration and connection details

- `proxrest host-config <storage> --preview` shows the selected host files. Omit `--preview` to capture them in a separate `type:host-config` snapshot. The capture reads live files and excludes PVE secrets and key material. Recover selected files with `restic restore --include <path> --target <dir>`. Review the export before applying networking, cluster, or security settings.
- `proxrest export <storage> <new-file>` exports connection details, including a configured certificate fingerprint, to a new file with mode 0600. Add `--include-secrets --yes` only when you need passwords in the export, and protect the resulting file.

## Uninstall

Remove the storage in **Datacenter → Storage**, then run `apt remove proxrest` on each node. Package removal leaves repository data, storage definitions, and secret files in place.
