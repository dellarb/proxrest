# Recovery runbook

## A. Fresh or replacement PVE host

Needs only: the repository location, the restic repository password, and the REST credentials (if any).
It does **not** need the original host's `/etc/pve`, storage config, cache or guest definitions.

```sh
# Install on the Proxmox node
apt install ./pve-restic_<version>_all.deb
```

1. Sign in to the node's Proxmox web UI with permission to add storage.
2. On the same host and port, open `https://<pve-host>:8006/pve-docs/pve-restic.html`.
3. Enter a storage ID, repository location and passwords. For a REST endpoint,
   enter its HTTP(S) URL. For a local repository, give the repository path and
   the path where the backup filesystem is mounted on this node.
4. Click **Check and add storage**, then open **Datacenter → Storage** in
   Proxmox. Select the storage's **Backups** view to browse and restore.

To schedule backups, go to **Datacenter → Backup → Add** and select the new
storage. For VM backups, enable **Fleecing** in the job's advanced options
and select a suitable local storage for the write cache.

Setup checks the repository before saving and attaches to it by default.
For an empty destination, explicitly select **Initialize a new repository**
under **Repository options**. Only select **Server enforces append-only access**
when the REST server is configured to enforce it.

On PVE 9.2.2, the setup page opens at a direct URL on Proxmox's HTTPS port.
The installed PVE version has a fixed list of storage types in its Add menu.
On builds with native custom storage forms, open **Datacenter → Storage → Add**
and select **Restic** under **Custom Plugins**. Choose **attach** or
**initialize** in the **Repository setup** field to check the repository
before saving.

### Command-line reference

```sh
# Attach the existing repository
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
