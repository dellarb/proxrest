# Security model and limitations

## Trust boundaries

The PVE node, repository password, REST credentials, TLS trust configuration and repository contents are security-sensitive. A repository writer can publish arbitrary data and tags; append-only access prevents deletion but does not prove that a backup is authentic or correct. Anyone with the repository password can read guest data and may be able to create misleading recovery points.

The plugin invokes Restic and helper programs with argument arrays rather than a shell. Repository passwords and REST credentials are passed through process environments or root-readable PVE secret files and are redacted from task output. Configure the storage through the native PVE UI so PVE manages its secret files.

## Append-only and destructive maintenance

Append-only mode is only meaningful when the server independently enforces it. The plugin refuses retention deletion, orphan cleanup and prune for append-only storage. For writable repositories, native retention targets exact committed recovery points. Repository-wide prune and external maintenance can affect unrelated snapshots and namespaces.

Before repository-wide destructive maintenance, restrict access to one maintenance operator, stop all writers and restores, and keep that exclusive window for the whole operation. Restic locks cover individual commands, not the entire multi-command backup transaction. An empty lock list or orphan age alone cannot prove that another client is idle. See the [recovery runbook](recovery.md#d-shared-repository-maintenance).

## Data exposure and recovery

Guest backups contain guest configuration and disk or filesystem contents. Protect repository access and exports accordingly. Host-config backup uses an explicit inclusion list: selected `/etc/pve` storage, user, job and firewall configuration, node configuration, and selected network files. It excludes `/etc/pve/priv`, node private directories, PVE SSL private keys and certificates, `*.key`, `*.pem`, `*.crt`, password files, `authkey*`, `shadow.cfg`, `tfa.cfg`, and `token.cfg`. `/etc/ssh` and `/root/.ssh` are not included. Host-config capture is not a point-in-time snapshot and may still contain sensitive settings; inspect it before recovery. Never blindly restore networking, cluster or security configuration onto a replacement host.

Recovery does not restore external passthrough devices, bind mounts excluded from PVE backup, or infrastructure outside the backed-up guest payload. Verify bridge, storage, identity and mount mappings before starting a restored guest. A successful repository check does not prove that a guest boots.

## Known limitations

- A compromised writer can exhaust repository capacity or publish fake metadata; append-only is not an authenticity mechanism.
- Privileged LXC containers are not supported and their backups are refused (fail closed). PVE 9.3.1 refuses native restore of privileged container backups from external backup-provider storage (API guard and archive-reader guard in pve-container), so a backup that could not be recovered through PVE is never created. Convert the container to unprivileged or back it up elsewhere.
- Guest configuration and firewall dumps are limited to 1 MiB using snapshot metadata and bounded capture. PVE 9.3.1 buffers output by line before invoking callbacks, so a malformed oversized single-line dump can temporarily exceed the capture limit.
- Local repository safety depends on the configured mountpoint being the intended mounted filesystem.
- Host-config capture reads live PVE configuration and is not atomic.
- Current release-candidate security review is incomplete. See [compatibility and verification status](compatibility.md) for unresolved Phase 4 checks. Do not treat this candidate as having passed the release security gate.

## Restore-side review (code reading plus unit tests)

- Component paths are matched against `^/[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`, snapshot ids must be hex, symlinks and non-regular files are refused, and the mount must sit under the root-only `/run/pve-restic` directory (unit test `restore-rejects-hostile-manifest-paths-and-roles`).
- Only components with the `disk` role can supply a disk, whatever device name they carry.
- All restic calls use argument lists. Secrets travel in the environment only.
- The plugin does no permission checks of its own. PVE's API enforces the restore privileges before it calls the provider.
- Not closed: a manifest-controlled guest config is returned verbatim, so a holder of the restic password can write config keys that PVE then handles under its own restore rules. A single oversized output line can exceed the capture limit briefly. Both need the restic password, which is root-equivalent on restore.
