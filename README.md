# ProxRest

ProxRest backs up Proxmox VMs and unprivileged containers to ordinary Restic repositories, local or over HTTP(S). It
plugs into the standard Proxmox screens — no extra tooling, setup pages, or config files.

## Install

Run as root on each Proxmox node that will use the storage. Tested on Proxmox VE 9.3.1.

```sh
curl -fsSL https://raw.githubusercontent.com/dellarb/proxrest/main/install.sh | sh
```

The installer verifies the latest published package (including betas) and installs it with its dependencies through APT.

## Set up storage

1. Open **Datacenter → Storage → Add → Custom Plugins → ProxRest- Backup to Restic**.
2. Enter the repository path or REST URL and password.
3. Choose **initialize** for an empty destination or **attach** to an existing repository. Set **Is Mountpoint** for
   mounted storage.

## Back up and restore

1. Run **VM → Backup → Backup now**.
2. Restore the result to an unused VMID to confirm the backup works.
3. For scheduled backups, use **Datacenter → Backup → Add**.

Notes and **Protected** set in Proxmox are stored with the backup and can be changed later from the storage's
**Backups** view.

## Advanced

### Fleecing

VM backups use fleecing by default. The fleecing storage is only a temporary staging area for the duration of a backup:
it holds the small, changing portion of a running VM's disk — the blocks the VM writes while the backup is read — not a
copy of the whole disk, and the space is released again once the backup finishes. Pick a storage with free space without
worrying about guest disk sizes.

During installation ProxRest offers suitable storages (for example `local-lvm`) and saves the chosen one as the
node-wide default in `/etc/vzdump.conf` as `fleecing: enabled=1,storage=local-lvm`. The question appears only on a node
that has no fleecing setting yet, so an existing configuration is never overwritten; unattended installs skip the prompt.
Individual jobs can pick their own **Fleecing Storage** under **Advanced**.

### Other installation methods

- **Specific release** — Download `pve-restic.deb` and `SHA256SUMS` from the same [release](https://github.com/dellarb/proxrest/releases). Run `sha256sum -c SHA256SUMS && apt install ./pve-restic.deb` as root.
- **Build from source** — Run `packaging/build-deb.sh` from a checkout on Debian. Copy the resulting `.deb` from `build/` to the PVE node and install it with `apt install ./pve-restic_VERSION_all.deb`.
- **Upgrade** — Re-run the install command, or install a newer `.deb` over the existing package. Storage definitions and repository data are left in place.

[Recovery](docs/recovery.md) · [Repository format](docs/repository-format.md) · [Changelog](CHANGELOG.md) · [AGPL-3.0](LICENSE)

## Releasing

Pushing a tag builds the Debian package and publishes it as a GitHub release. Add the release notes to
`CHANGELOG.md` first (under `## <version>`, e.g. `## 0.1.0~beta1`); the release build fails without them.

```sh
git tag v0.1.0-beta1 && git push origin v0.1.0-beta1   # prerelease: builds 0.1.0~beta1
git tag v0.1.0 && git push origin v0.1.0               # release: builds 0.1.0
```

A tag `vX.Y.Z-betaN` becomes the Debian version `X.Y.Z~betaN`, so betas sort before `X.Y.Z` in APT. The workflow runs
the unit suite, builds and verifies `pve-restic.deb`, and attaches it with `SHA256SUMS` and the changelog notes.
`install.sh` picks the newest published release that has both assets.
