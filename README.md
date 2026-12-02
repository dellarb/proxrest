# pve-restic

**Back up Proxmox VMs and unprivileged containers to Restic.**

Add storage, schedule backups, and restore guests in the Proxmox web UI. Use a mounted filesystem or a Restic REST server.

## Quick start

**Requires** `pve-manager ≥ 9.3.1`, `libpve-storage-perl ≥ 9.1.24`, and Restic ≥ 0.18.0. Tested on Proxmox VE 9.3.1 with Debian 13 and Restic 0.18.0.

1. Download the `.deb` from [Releases](https://github.com/dellarb/proxrest/releases), or run `packaging/build-deb.sh` from a checkout and take the package from `build/`.
2. Copy it to each Proxmox node that will use the storage. Install it as root:

   ```sh
   apt install ./pve-restic_<version>_all.deb
   ```

   Replace `<version>` with the version in your downloaded filename.

3. Open **Datacenter → Storage → Add → Custom Plugins → Restic**. Click **Next**.
4. Enter a storage ID and the **Repository password**. For **Repository URL or path**, use one of these:
   - **Local** — Enter a path such as `/mnt/backup/restic`. Set **Is Mountpoint** to the mounted filesystem, for example `/mnt/backup`.
   - **REST** — Enter a URL such as `https://backup.example.net/repo`. Add the server username and password if required. HTTPS uses the node’s trusted CAs or the **Server certificate fingerprint** you verify separately. Enable **Append-only server** only if the server enforces it.
5. Under **Repository setup**, choose **attach** for an existing repository or **initialize** for an empty destination.
6. Click **Next**, review **Backup Retention**, and click **Add**.
7. Open **Datacenter → Backup → Add** and select the Restic storage. For VMs, enable **Fleecing** in the job’s advanced options and choose local storage for it.
8. Run the job once. Open the storage’s **Backups** view and restore a test guest to an unused VMID.

## Docs

[Recovery and maintenance](docs/recovery.md) · [Repository format and stock-Restic recovery](docs/repository-format.md) · [Changelog](CHANGELOG.md) · [AGPL-3.0](LICENSE)
