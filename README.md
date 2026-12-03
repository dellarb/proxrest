# ProxRest

ProxRest backs up Proxmox VMs and unprivileged containers to Restic repositories stored locally or accessed over HTTP(S).

## Quick start

Run as root on each Proxmox node that will use the storage. Tested on Proxmox VE 9.3.1.

```sh
curl -fsSL https://raw.githubusercontent.com/dellarb/proxrest/main/install.sh | sh
```

The installer verifies the latest published package (including betas) and installs it with its dependencies through APT.

When prompted, choose local fleecing storage for VM backups, such as `local-lvm`. The installer shows available space and saves the choice as the default for that node. Choose **Leave unchanged** to skip. Existing defaults are preserved, and unattended installs skip the prompt.

1. Open **Datacenter → Storage → Add → Custom Plugins → ProxRest**.
2. Enter your repository path or REST URL and password. Set **Is Mountpoint** for mounted storage. Choose **initialize** for a new repository or **attach** for an existing one.
3. Run **VM → Backup → Backup now** and test a restore to an unused VMID. To schedule backups, use **Datacenter → Backup → Add**, then enable **Fleecing** and select **Fleecing Storage** under **Advanced**.

Clear the **Notes** field in **Backup now** to avoid a warning when Proxmox tries to edit the completed Restic snapshot's metadata.

**Backup now** uses the fleecing default in `/etc/vzdump.conf`. If you skipped the prompt, an administrator can set `fleecing: enabled=1,storage=local-lvm`, replacing `local-lvm` with suitable VM storage. The default applies to all VM backup destinations on that node unless a job specifies its own setting.

## Advanced installation

- **Specific release** — Download `pve-restic.deb` and `SHA256SUMS` from the same [release](https://github.com/dellarb/proxrest/releases). Run `sha256sum -c SHA256SUMS && apt install ./pve-restic.deb` as root.
- **Build from source** — Run `packaging/build-deb.sh` from a checkout on Debian. Copy the resulting `.deb` from `build/` to the PVE node and install it with `apt install ./pve-restic_VERSION_all.deb`.
- **Release builds** — Pushing an approved tag such as `v1.2.3` or `v1.2.3-beta1` builds a draft GitHub release for review.

[Recovery](docs/recovery.md) · [Repository format](docs/repository-format.md) · [Changelog](CHANGELOG.md) · [AGPL-3.0](LICENSE)
