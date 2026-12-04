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

## Limitations

**VM backups need fleecing storage.** Proxmox’s external backup API requires temporary storage to preserve the old
contents of disk blocks the VM overwrites before they’ve been backed up. On thin-provisioned storage, space is
allocated as needed rather than reserving the full VM disk size up front. Leave headroom for busy VMs and slow
backups. Non-thin storage can reserve the full disk size up front.

**Container backups and restores are limited to unprivileged containers.** Proxmox’s external backup API doesn’t
allow privileged containers to be restored from plugin storage, so ProxRest refuses to back them up rather than
create backups that can’t be restored through Proxmox. Use a standard Proxmox backup destination for privileged
containers.

## Advanced

### Fleecing

See [Limitations](#limitations) for the fleecing storage requirement and sizing.

During installation ProxRest offers suitable storages (for example `local-lvm`) and saves the chosen one as the
node-wide default in `/etc/vzdump.conf` as `fleecing: enabled=1,storage=local-lvm`. The question appears only on a node
that has no fleecing setting yet, so an existing configuration is never overwritten; unattended installs skip the prompt.
Individual jobs can pick their own **Fleecing Storage** under **Advanced**.

### Other installation methods

- **Specific release** — Download `pve-restic.deb` and `SHA256SUMS` from the same [release](https://github.com/dellarb/proxrest/releases). Run `sha256sum -c SHA256SUMS && apt install ./pve-restic.deb` as root.
- **Build from source** — Builds the newest commit and installs the package on this node:

  ```sh
  git clone --depth 1 https://github.com/dellarb/proxrest.git /tmp/proxrest &&
  cd /tmp/proxrest &&
  packaging/build-deb.sh &&
  apt install ./build/pve-restic_*_all.deb
  ```

  To build on another Debian machine instead, run `packaging/build-deb.sh` from a checkout and copy the resulting
  `.deb` from `build/` to the PVE node.
- **Upgrade** — Re-run the install command, or install a newer `.deb` over the existing package. Storage definitions and repository data are left in place.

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

## Acknowledgements

ProxRest builds on the work of others. Thank you to:

- **[Proxmox VE](https://www.proxmox.com/)** — for the storage plugin API (`PVE::Storage::Plugin`,
  `PVE::Storage::Common`, `PVE::Tools`) that this plugin implements, and for a community whose plugins and forum
  threads documented the hard parts long before we got there.
- **[restic](https://restic.net/)** (BSD-2-Clause) — for the backup engine that does the actual work: `init`, `backup`,
  `snapshots`, `cat`, `list`, `unlock` and `mount`. ProxRest is a front end for restic, not a fork of it.
- **[FUSE](https://github.com/libfuse/libfuse)** and **[libnbd](https://libguestfs.org/)** — for reading repository
  contents and guest disks at restore time.
- **[Debian](https://www.debian.org/)** — for the packaging tools and the dependency packaging that make a single
  `.deb` enough to install.

ProxRest is an independent project. It is not affiliated with, endorsed by or supported by Proxmox Server Solutions
GmbH or the restic project. Please file ProxRest issues [here](https://github.com/dellarb/proxrest/issues) rather than
with them. None of the projects above are bundled in this package: they are installed separately by APT and stay under
their own licences.

ProxRest itself is licensed [AGPL-3.0](LICENSE); the complete corresponding source is
[github.com/dellarb/proxrest](https://github.com/dellarb/proxrest).

[Recovery](docs/recovery.md) · [Repository format](docs/repository-format.md) · [Changelog](CHANGELOG.md) · [AGPL-3.0](LICENSE)
