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
- `proxrest unlock <storage>` removes stale locks only. Automatic cleanup during a backup covers only a local, non-append-only repository whose locks are all known stale; ProxRest never clears locks on `rest:` (network) or append-only repositories, and never when the storage has **Shared storage** set. Leftover locks are reported and left for you: run `proxrest unlock <storage>` once you have confirmed no backup is running.

Run maintenance commands as root on a node with the storage configured.

## Retention and deletion

Retention and **Remove** delete recovery points but do not free repository space. Run `proxrest prune <storage> --apply --yes` in a maintenance window to reclaim it, and watch free space: ProxRest does not schedule this.

| Operation | When it deletes | Scope |
|---|---|---|
| **Remove** in **Backups** or `proxrest forget <volid>` | Immediately on execution | One recovery point |
| Native retention | When the policy runs. Use the PVE prune dry run first. | Recovery points for the guest, according to the keep policy |
| `proxrest cleanup <storage> [--min-age-hours N]` | Preview by default. Use `--apply --yes` to delete. | Uncommitted groups whose snapshots all meet the age threshold. Default 24 hours, minimum 1. |
| `proxrest prune <storage>` | Preview by default. Use `--apply --yes` to prune. | The whole repository, including unrelated snapshots and namespaces |

Append-only storage disables deletion and destructive maintenance through the plugin. The REST server must enforce append-only access. Keep privileged maintenance credentials off backup clients.

### Shared repositories

Every writer with the repository password can read all guest data and publish recovery points that look genuine. Use separate repositories and passwords for hosts or tenants that need isolation. Treat restored guest configuration from shared repositories as trusted only when you trust every writer.

Use an exclusive access window for orphan cleanup, repository-wide prune, and external destructive maintenance. A Restic lock covers one command, and a guest backup spans several. An empty lock list and old orphans can coexist with an active backup.

Set **Shared storage** on every storage whose repository another Proxmox node or cluster can reach. It does not change what ProxRest stores; it withdraws automatic stale-lock cleanup, because a lock the plugin cannot see may belong to a node that is still backing up. Leave it empty when this node is the only writer.

1. Pause all backup schedules and manual writers. Finish or cancel active jobs and let restores finish.
2. Restrict repository access to the maintenance operator for the entire operation.
3. Review the dry run and its scope across all namespaces before applying changes.
4. Re-enable access and schedules when finished.

## Host configuration and connection details

- `proxrest host-config <storage> --preview` shows the selected host files. Omit `--preview` to capture them in a separate `type:host-config` snapshot. The capture reads live files and excludes PVE secrets and key material. Recover selected files with `restic restore --include <path> --target <dir>`. Review the export before applying networking, cluster, or security settings.
- `proxrest export <storage> <new-file>` exports connection details, including a configured certificate fingerprint, to a new file with mode 0600. Add `--include-secrets --yes` only when you need passwords in the export, and protect the resulting file.

## Uninstall

Remove the storage in **Datacenter → Storage**, then run `apt remove proxrest` on each node. Package removal leaves repository data, storage definitions, and secret files in place.
