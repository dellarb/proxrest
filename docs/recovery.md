# Recovery runbook

## A. Fresh or replacement PVE host

Needs only: the repository location, the restic repository password, and the REST credentials (if any).
It does **not** need the original host's `/etc/pve`, storage config, cache or guest definitions.

```sh
# Install on a Proxmox VE 9.3.1 or newer node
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
includes all namespaces. Restored guests keep their identity. Check the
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

## C. Spike fresh-host test (pending owner rollback of pve-dev)
Data for this test lives on remote (`/backups/proxrest`, append-only, tags `spike` and
`spike-run-<id>`). Credentials are in `./secrets/test-repo.env` on the workstation
(not in Git). Baseline fixture checksums and metadata are in `tests/results/fixtures/`.
After rollback, run `tests/integration/80-fresh-host.sh` (see its header) on the clean host.
