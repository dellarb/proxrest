# Recovery runbook

## A. Fresh / replaced PVE host (native restore through the plugin)

Needs only: the repository location, the restic repository password, and the REST credentials (if any).
It does **not** need the original host's `/etc/pve`, storage config, cache or guest definitions.

```sh
# 1. dependencies (PVE 9.x, Debian 13)
apt install restic fuse3 libnbd-bin
dpkg -i pve-restic_<version>_all.deb

# 2. attach the EXISTING repository (non-destructive; never initializes)
pvesm add restic restic-dr --restic-repo rest:http://<host>:<port>/<path> --username <rest-user> \
     --content backup [--restic-append-only 1] [--namespace <new-host-namespace>]
pve-restic set-secret restic-dr repo   # paste restic password, Enter
pve-restic set-secret restic-dr rest   # paste REST password, Enter
pve-restic status restic-dr            # expect: state: ok   (absent / wrong-password / unavailable are distinct)

# 3. discover: all namespaces, including guests that do not exist on this host
pve-restic list restic-dr
pvesm list restic-dr                   # same points as native PVE backup volumes (also in GUI: Storage > Backups)

# 4. restore natively (guest stays stopped)
qmrestore restic-dr:backup/qemu/<vmid>/<time>/<uuid> <new-vmid> --storage local-lvm
pct restore <new-ctid> restic-dr:backup/lxc/<vmid>/<time>/<uuid> --storage local-lvm --unprivileged 1
```
Notes:
* The write namespace defaults to this host's name. Discovery always shows **all** namespaces.
* VM backups need `--fleecing enabled=1,storage=<thin storage>` (or a job/storage default) for new
  backups; restores don't.
* Restored guests keep their identity (replacement semantics). Check bridges/storages referenced in the
  config before starting.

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

## C. Spike fresh-host test (pending owner rollback of pve-dev)
Data for this test lives on remote (`/backups/proxrest`, append-only, tags `spike` and
`spike-run-<id>`). Credentials are in `./secrets/test-repo.env` on the workstation
(not in Git). Baseline fixture checksums and metadata are in `tests/results/fixtures/`.
After rollback, run `tests/integration/80-fresh-host.sh` (see its header) on the clean host.
