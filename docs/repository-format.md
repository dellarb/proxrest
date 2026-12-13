# RESTIC repository format (schema 1)

An ordinary Restic repository. ProxRest adds only standard snapshots and tags, so a stock `restic` binary can list,
copy, check and extract everything it writes. Unrelated snapshots can live in the same repository and are ignored.

The snapshot tag prefix and manifest `application` value remain `pve-restic` (the pre-rename package name):
repositories written by earlier releases use it to recognise their recovery points, so the rename to `proxrest`
does not change the on-repository format and no migration is needed.

## Recovery point layout

One backup = N **component** snapshots + 1 **commit** snapshot, all sharing `backup:<uuid>`.

| component | file in snapshot | content |
|---|---|---|
| `disk-<device>` (e.g. `disk-drive-scsi0`) | `/<device>.raw` | raw disk image, exact virtual size |
| `rootfs` (CT) | `/rootfs.tar` | vzdump-compatible tar (GNU, `--numeric-owner --xattrs --acls --sparse`), container-perspective IDs, includes mount points with `backup=1` |
| `config` | `/qemu-server.conf` or `/pct.conf` | guest config as captured by vzdump (VM: includes `#qmdump#map` lines) |
| `firewall` (optional) | `/firewall.conf` | guest firewall config |
| `commit` | `/manifest.json` | completion manifest (below) |

A point is **valid** when exactly one supported commit exists and its inventory exactly matches the
group. The component schema and identity tags and source hostname must agree with the commit.
The manifest must agree with the commit identity and recovery time. Each component has a fixed role
and filename, and its declared size must match the snapshot summary when available. QEMU requires
config and all drives in the archived `#qmdump#map` inventory. LXC requires config and a container-ID
tar payload. The firewall snapshot is optional. Groups without a commit are hidden, and inconsistent
commits are rejected with a reason.

Discovery resolves physical snapshot IDs from the validated tags. This permits IDs to change during
stock Restic copy or rewrite operations.

## Backup metadata

Proxmox stores notes and the protected flag together in encrypted `/metadata.json` snapshots tagged
`pve-restic,metadata-for:<backup-uuid>,metadata-revision:<number>`. Each record includes
`schema` (currently 1), `backup_uuid`, `revision`, `notes` (string or null), and `protected` (0 or 1).
The highest revision is current. Each change appends a complete new record, including on append-only
repositories. Older backups start unprotected and fall back to the existing `/notes.json` revisions
until their first metadata edit.

Protection blocks ProxRest deletion and retention. Keep metadata edits and deletion for a backup
within one Proxmox cluster, where they share a lock. Upgrade every node that can delete those backups
before relying on protection. Direct Restic commands can bypass it. ProxRest removes the metadata
and legacy notes revisions when it deletes an unprotected backup.

When copying a single recovery point with Restic, use separate tag filters for
`pve-restic,backup:<backup-uuid>`, `pve-restic,metadata-for:<backup-uuid>`, and
`pve-restic,notes-for:<backup-uuid>` to carry all its records.

## Tags

```
pve-restic  schema:1  ns:<namespace>  type:qemu|lxc  vmid:<id>  guest:<identity>  backup:<uuid>
component:<name>  [name:<guest name>]  [extra tags]
commit only:  time:<epoch>  parts:<c1>+<c2>+...
```
Values: `[A-Za-z0-9][A-Za-z0-9._-]{0,127}`; no escaping is needed because nothing else is accepted.

## Manifest example

```json
{
  "application": "pve-restic", "schema": 1, "provider_version": "0.1.0~beta3",
  "backup_uuid": "ca09f099-b832-4d05-a439-3aae4bd681a4", "backup_time": 1796052083,
  "type": "qemu", "vmid": 101, "name": "web-vm", "source_node": "pve1", "namespace": "pve1",
  "guest_id": "6c19ceeb-a513-4e9b-a252-ba76976b4a5a", "guest_id_source": "smbios1-uuid",
  "consistency": "pve-snapshot-access", "exclusions": [],
  "components": [
    {"name": "disk-drive-scsi0", "role": "disk", "device": "drive-scsi0", "file": "/drive-scsi0.raw",
     "size": 117440512, "snapshot_id": "e6bf..."},
    {"name": "config", "role": "config", "file": "/qemu-server.conf", "size": 476, "snapshot_id": "603b..."}
  ]
}
```
No credentials are ever stored in manifests or tags.

## PVE volume ID

`<storage>:backup/<type>/<vmid>/<YYYY-MM-DDTHH:MM:SSZ>/<backup-uuid>`, derived from the commit's tags.

## Manual extraction with stock Restic

1. Set `RESTIC_REPOSITORY` (use `rest:https://…` for a REST endpoint) and `RESTIC_PASSWORD_FILE`. For authenticated REST, also set `RESTIC_REST_USERNAME` and `RESTIC_REST_PASSWORD`.
2. Find the recovery point and read its manifest. This example selects a VM with ID 101. For a container, use `type:lxc`.

   ```sh
   restic snapshots --tag pve-restic,component:commit,type:qemu,vmid:101
   restic dump COMMIT_ID /manifest.json
   restic snapshots --tag pve-restic,backup:BACKUP_UUID
   ```

   Use the manifest’s `backup_uuid` to list the components. Match each component by its tag and use the current snapshot IDs from that listing. Replace the uppercase placeholders in the examples with those values.
3. Extract the guest config and payload into a fresh working directory. For a VM, repeat the disk command for each disk in the manifest.

   ```sh
   restic dump CONFIG_ID /qemu-server.conf > qemu-server.conf
   restic dump DISK_ID /drive-scsi0.raw > drive-scsi0.raw
   ```

   For a container, save the config and extract the root filesystem as root to preserve numeric ownership.

   ```sh
   restic dump CONFIG_ID /pct.conf > pct.conf
   restic dump ROOTFS_ID /rootfs.tar > rootfs.tar
   mkdir rootfs
   tar -xf rootfs.tar --numeric-owner --xattrs --xattrs-include='user.*' --acls -C rootfs
   ```

   If the manifest includes a firewall component, extract `/firewall.conf` from that snapshot too. Verify the output before using it. On Proxmox, import VM disk images with `qm importdisk` and use the archived `#qmdump#map` entries to match drives.
