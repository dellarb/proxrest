# Security model and limitations

## Trust boundaries

The PVE node, repository password, REST credentials, TLS trust configuration and repository contents are security-sensitive. A repository writer can publish arbitrary data and tags; append-only access prevents deletion but does not prove that a backup is authentic or correct. Anyone with the repository password can read guest data and may be able to create misleading recovery points.

The plugin invokes Restic and helper programs with argument arrays rather than a shell. Repository passwords and REST credentials are passed through process environments or root-readable PVE secret files and are redacted from task output. Configure the storage through the native PVE UI so PVE manages its secret files.

All writers to one repository share a single trust boundary. Every writer holds the repository password, so each can read all guests' data and publish recovery points that look genuine for any guest or namespace; without server-side append-only enforcement each can also delete them. Tags and namespaces organise recovery points but provide no isolation. Use a separate repository and password for every party that must not trust the others.

## Reading the storage status

For a REST repository the native **active** indicator only means that a TCP connection to the server succeeded. It does not show that REST credentials, the repository password, the certificate trust or the repository's integrity are valid. Use `pve-restic status <storage>` for an authenticated probe and `pve-restic check <storage>` for an integrity check.

## Append-only and destructive maintenance

Append-only mode is only meaningful when the server independently enforces it. The plugin refuses retention deletion, orphan cleanup and prune for append-only storage. For writable repositories, native retention targets exact committed recovery points. Repository-wide prune and external maintenance can affect unrelated snapshots and namespaces.

Before repository-wide destructive maintenance, restrict access to one maintenance operator, stop all writers and restores, and keep that exclusive window for the whole operation. Restic locks cover individual commands, not the entire multi-command backup transaction. An empty lock list or orphan age alone cannot prove that another client is idle. See the [recovery runbook](recovery.md#d-shared-repository-maintenance).

## Catalogue validation cache

For routine inventory browsing the plugin remembers, per recovery point, that validation already succeeded. Each entry is a small JSON file under `/var/cache/pve-restic/<storage>/catalogue/` (directory 0700, files 0600, root-owned, written atomically) that names the repository ID and snapshot IDs only: no credentials and no guest configuration. The cache cannot make a recovery point appear that restic does not list, and it is ignored for restore, deletion and retention. A missing, corrupt, foreign-owned or wrongly-permitted entry is treated as absent. Anyone who can already write as root on the node can forge entries, but could equally replace the plugin itself; the cache widens no boundary. Deleting the directory has no consequence other than a slower next listing.

A cold listing reads the same files through one read-only `restic mount` created for the duration of the listing in a root-only (0700) directory under `/run/pve-restic`; it is not exported to other users (no `allow_other`), uses the same repository credentials as every other restic call (passed through the environment), is never used for restore, deletion or retention, falls back to `restic dump` on any problem, and is removed when the listing ends or is cancelled (stale ones left by a killed worker are removed by the next listing).

## Data exposure and recovery

Guest backups contain guest configuration and disk or filesystem contents. Protect repository access and exports accordingly. Host-config backup uses an explicit inclusion list: selected `/etc/pve` storage, user, job and firewall configuration, node configuration, and selected network files. It excludes `/etc/pve/priv`, node private directories, PVE SSL private keys and certificates, `*.key`, `*.pem`, `*.crt`, password files, `authkey*`, `shadow.cfg`, `tfa.cfg`, and `token.cfg`. `/etc/ssh` and `/root/.ssh` are not included. Host-config capture is not a point-in-time snapshot and may still contain sensitive settings; inspect it before recovery. Never blindly restore networking, cluster or security configuration onto a replacement host.

Recovery does not restore external passthrough devices, bind mounts excluded from PVE backup, or infrastructure outside the backed-up guest payload. Verify bridge, storage, identity and mount mappings before starting a restored guest. A successful repository check does not prove that a guest boots.

## Known limitations

- A compromised writer can exhaust repository capacity or publish fake metadata; append-only is not an authenticity mechanism.
- Privileged LXC containers are not supported and their backups are refused (fail closed). PVE 9.3.1 refuses native restore of privileged container backups from external backup-provider storage (API guard and archive-reader guard in pve-container), so a backup that could not be recovered through PVE is never created. Convert the container to unprivileged or back it up elsewhere.
- Guest configuration and firewall dumps are limited to 1 MiB using snapshot metadata and bounded capture. PVE 9.3.1 buffers output by line before invoking callbacks, so a malformed oversized single-line dump can temporarily exceed the capture limit.
- Local repository safety depends on the configured mountpoint being the intended mounted filesystem.
- Host-config capture reads live PVE configuration and is not atomic.
- See [compatibility and verification status](compatibility.md) for what has and has not been verified. This is a beta candidate: do not rely on it as the only copy of production data.

## Restore-side review (code reading plus unit tests)

- Component paths are matched against `^/[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`, snapshot ids must be hex, symlinks and non-regular files are refused, and the mount must sit under the root-only `/run/pve-restic` directory (unit test `restore-rejects-hostile-manifest-paths-and-roles`).
- Only components with the `disk` role can supply a disk, whatever device name they carry.
- All restic calls use argument lists. Secrets travel in the environment only.
- The plugin does no permission checks of its own. PVE's API enforces the restore privileges before it calls the provider.
- Not closed: a manifest-controlled guest config is returned verbatim, so a holder of the restic password can write config keys that PVE then handles under its own restore rules. A single oversized output line can exceed the capture limit briefly. Both need the restic password, which is root-equivalent on restore.
