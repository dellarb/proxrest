# ProxRest

ProxRest backs up Proxmox VMs and unprivileged containers to ordinary Restic repositories, local or over HTTP(S). It
plugs into the standard Proxmox screens — no extra tooling, setup pages, or config files.

## Quick start

Run as root on each Proxmox node that will use the storage. Tested on Proxmox VE 9.3.1.

```sh
curl -fsSL https://raw.githubusercontent.com/dellarb/proxrest/main/install.sh | sh
```

The installer verifies the latest published package (including betas) and installs it with its dependencies through APT.

If the node has no VM backup fleecing storage configured, the installer asks for one, such as `local-lvm`. It lists the
eligible storages with their free space and saves the choice as the node default for all VM backups. Choose
**Leave unchanged** to keep the current setting. Unattended installs skip the prompt.

1. Open **Datacenter → Storage → Add → Custom Plugins → ProxRest- Backup to Restic**.
2. Enter the repository path or REST URL and password. Set **Is Mountpoint** for mounted storage. Choose
   **initialize** for an empty destination or **attach** to an existing repository.
3. Run **VM → Backup → Backup now** and restore the result to an unused VMID to confirm. For scheduled backups, use
   **Datacenter → Backup → Add**.

Notes and **Protected** set in Proxmox are stored with the backup and can be changed later from the storage's
**Backups** view.

VM backups use fleecing by default. The node-wide default lives in `/etc/vzdump.conf` as
`fleecing: enabled=1,storage=local-lvm`, with `local-lvm` replaced by a suitable VM storage. Individual jobs can pick
their own **Fleecing Storage** under **Advanced**.

## Advanced installation

- **Specific release** — Download `pve-restic.deb` and `SHA256SUMS` from the same [release](https://github.com/dellarb/proxrest/releases). Run `sha256sum -c SHA256SUMS && apt install ./pve-restic.deb` as root.
- **Build from source** — Run `packaging/build-deb.sh` from a checkout on Debian. Copy the resulting `.deb` from `build/` to the PVE node and install it with `apt install ./pve-restic_VERSION_all.deb`.
- **Release builds** — Pushing an approved tag such as `v1.2.3` or `v1.2.3-beta1` builds a draft GitHub release for review.

[Recovery](docs/recovery.md) · [Repository format](docs/repository-format.md) · [Changelog](CHANGELOG.md) · [AGPL-3.0](LICENSE)
