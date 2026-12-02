# pve-restic repository format (schema 1)

An ordinary restic repository. pve-restic adds only standard snapshots and tags. Unrelated snapshots
can live in the same repository and are ignored.

## Logical recovery point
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
stock Restic copy or rewrite operations. Native Restic copy portability still needs integration testing.

## Tags
```
pve-restic  schema:1  ns:<namespace>  type:qemu|lxc  vmid:<id>  guest:<identity>  backup:<uuid>
component:<name>  [name:<guest name>]  [extra tags]
commit only:  time:<epoch>  parts:<c1>+<c2>+...
```
Values: `[A-Za-z0-9][A-Za-z0-9._-]{0,127}`; no escaping is needed because nothing else is accepted.

## Manifest (example)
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

## Manual extraction with stock restic (no plugin)
```sh
export RESTIC_REPOSITORY=... RESTIC_PASSWORD_FILE=...      # REST: also RESTIC_REST_USERNAME / RESTIC_REST_PASSWORD
restic snapshots --tag pve-restic,component:commit                    # all recovery points
restic snapshots --tag pve-restic,component:commit,type:qemu,vmid:101 # one guest
restic dump <commit-id> /manifest.json                                # what belongs to it
restic snapshots --tag pve-restic,backup:<uuid>                       # its components
restic dump <config-id> /qemu-server.conf > 101.conf
restic dump <disk-id> /drive-scsi0.raw > /dev/<target-volume>         # or: qemu-img convert from a `restic mount` path
restic dump <rootfs-id> /rootfs.tar | tar -x --numeric-owner --xattrs --xattrs-include='user.*' --acls -C <dir>
```
Verified in `tests/integration/70-manual-extract.sh` (result: PASS).

## Local state that is not part of the format
Nothing outside the repository is needed to read it. The plugin keeps only disposable local caches under
`/var/cache/pve-restic/<storage>/`: restic's own metadata cache and a catalogue validation cache (one JSON file per
validated recovery point, named by a hash of repository ID, validation schema version, commit snapshot ID and the
exact component snapshot IDs). Removing either loses no data and changes no result, only the speed of the next listing.
