# pve-restic

**Back up Proxmox VMs and unprivileged containers to Restic.**

Add storage, schedule backups, and restore guests in the Proxmox web UI. Use a mounted filesystem or a Restic REST server.

## Quick start

**Requires** `pve-manager ≥ 9.3.1`, `libpve-storage-perl ≥ 9.1.24`, and Restic ≥ 0.18.0. Tested on Proxmox VE 9.3.1 with Debian 13 and Restic 0.18.0.

1. Run this as root on each Proxmox node that will use the storage. It uses `curl` to install the newest published release with a package and checksum, including beta releases.

   ```sh
   ( installer=$(mktemp) && trap 'rm -f "$installer"' EXIT && curl -fsSL -o "$installer" https://raw.githubusercontent.com/dellarb/proxrest/main/packaging/install.sh && sh "$installer" )
   ```

2. Open **Datacenter → Storage → Add → Custom Plugins → Restic**. Click **Next**.
3. Enter a storage ID and the **Repository password**. For **Repository URL or path**, use one of these:
   - **Local** — Enter a path such as `/mnt/backup/restic`. Set **Is Mountpoint** to the mounted filesystem, for example `/mnt/backup`.
   - **REST** — Enter a URL such as `https://backup.example.net/repo`. Add the server username and password if required. HTTPS uses the node’s trusted CAs or the **Server certificate fingerprint** you verify separately. Enable **Append-only server** only if the server enforces it.
4. Under **Repository setup**, choose **attach** for an existing repository or **initialize** for an empty destination.
5. Click **Next**, review **Backup Retention**, and click **Add**.
6. Open **Datacenter → Backup → Add** and select the Restic storage. For VMs, enable **Fleecing** in the job’s advanced options and choose local storage for it.
7. Run the job once. Open the storage’s **Backups** view and restore a test guest to an unused VMID.

## Advanced installation

### Download a specific version

Download `pve-restic.deb` and `SHA256SUMS` from the same [GitHub release](https://github.com/dellarb/proxrest/releases) and copy both files to the node. Run `sha256sum --check --strict SHA256SUMS && apt install ./pve-restic.deb` as root from that directory. APT needs access to any missing dependencies.

### Build from source

On Debian, check out the source revision you want and run `packaging/build-deb.sh` from the repository root. To set the Debian package version explicitly, use a command such as `packaging/build-deb.sh 1.2.3~beta1`. Copy the `.deb` from `build/` and install it as root on the PVE node with `apt install ./<filename>.deb`, substituting the actual filename.

### Prepare a release

Push an approved version tag such as `v1.2.3` or `v1.2.3-beta1`. GitHub Actions runs the tests and builds the tagged source into a Debian package. Review the draft release and its package and checksum before publishing it.

## Docs

[Recovery and maintenance](docs/recovery.md) · [Repository format and stock-Restic recovery](docs/repository-format.md) · [Changelog](CHANGELOG.md) · [AGPL-3.0](LICENSE)
