# pve-restic

Back up Proxmox VMs and unprivileged containers to Restic from the Proxmox web UI.

## Quick start

Run as root on each Proxmox node that will use the storage. Tested on Proxmox VE 9.3.1.

```sh
curl -fsSL https://raw.githubusercontent.com/dellarb/proxrest/main/install.sh | sh
```

The installer verifies the latest published package (including betas) and installs it with its dependencies through APT.

1. Open **Datacenter → Storage → Add → Custom Plugins → Restic**.
2. Enter your repository path or REST URL and password. Set **Is Mountpoint** for mounted storage. Choose **initialize** for a new repository or **attach** for an existing one.
3. Use **Datacenter → Backup → Add** to schedule backups. Enable **Fleecing** on local storage for VM backups. Run a backup and test a restore to an unused VMID.

## Advanced installation

- **Specific release** — Download `pve-restic.deb` and `SHA256SUMS` from the same [release](https://github.com/dellarb/proxrest/releases). Run `sha256sum -c SHA256SUMS && apt install ./pve-restic.deb` as root.
- **Build from source** — Run `packaging/build-deb.sh` from a checkout on Debian. Copy the resulting `.deb` from `build/` to the PVE node and install it with `apt install ./pve-restic_VERSION_all.deb`.
- **Release builds** — Pushing an approved tag such as `v1.2.3` or `v1.2.3-beta1` builds a draft GitHub release for review.

[Recovery](docs/recovery.md) · [Repository format](docs/repository-format.md) · [Changelog](CHANGELOG.md) · [AGPL-3.0](LICENSE)
