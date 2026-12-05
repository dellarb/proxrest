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
2. For a local repository, mount the intended filesystem first. Enter the repository path or REST URL and password.
3. Click **Add**. ProxRest opens an existing repository with the supplied password or creates one at a new destination.

ProxRest remembers the mount and repository for local backups. If the mount or repository is unavailable, ProxRest refuses access. A repository on the root filesystem uses the same free space as the host system.

## Back up and restore

1. Run **VM → Backup → Backup now**.
2. Restore the result to an unused VMID to confirm the backup works.
3. For scheduled backups, use **Datacenter → Backup → Add**.

Notes and **Protected** set in Proxmox are stored with the backup and can be changed later from the storage's
**Backups** view.

## Performance

ProxRest reads the whole guest on every backup and lets restic deduplicate, so a repeat backup takes about as long as
a full one but adds little or nothing to the repository. **Dedupe** is deduplication efficiency, 0% to 100%, over the
data a step had to consider; content the repository has never held is *new* data, which counts neither for nor
against the score and is shown beside it.

### Virtual machines

| Guest | Change since the last backup | Time | Stored | New data | Dedupe |
|---|---|---:|---:|---:|---:|
| 512 MiB disk | first backup | 16 s | 512 MiB | 512 MiB | n.a. |
| 512 MiB disk | nothing | 10 s | ~0 MiB | 0 MiB | **100%** |
| 512 MiB disk | 64 MiB | 9 s | ~71 MiB | ~71 MiB | n.a. |
| 4 GiB disk | first backup | 95 s | 4096 MiB | 4096 MiB | n.a. |
| 4 GiB disk | nothing | 36 s | ~0 MiB | 0 MiB | **100%** |
| 4 GiB disk | 1 GiB | 51 s | ~1026 MiB | ~1026 MiB | ~75% |
| 8 GiB disk | first backup | 158 s | 8192 MiB | 8192 MiB | n.a. |
| 8 GiB disk | nothing | 68 s | ~0.3 MiB | 0 MiB | **100%** |
| 8 GiB disk | 4 GiB | 114 s | 4099 MiB | 4099 MiB | n.a. |
| 8 GiB disk, realistic filesystem | first backup | 109 s | ~6203 MiB | ~6200 MiB | n.a. |
| 8 GiB disk, realistic filesystem | nothing | 42 s | ~0.8 MiB | 0 MiB | **100%** |
| 8 GiB disk, realistic filesystem | 4 GiB | 70 s | ~2318 MiB | ~2318 MiB | **76%** |

The first backup of each guest stores its whole disk and is listed for comparison; it has nothing to deduplicate
against, so its dedupe is n.a.

### Containers

One 231 MiB container, local repository.

| Change since the last backup | Time | Stored | Dedupe |
|---|---:|---:|---:|
| Nothing changed (the container restarted) | 11 s | ~1.8 MiB | n.a. |
| One 10 MiB file rewritten | 10.8 s | ~13.3 MiB | n.a. |
| 256 MiB file added | 15.3 s | ~259.3 MiB | n.a. |
| That file deleted | 10.6 s | ~2.4 MiB | n.a. |
| Files renamed and moved, contents unchanged | 10.7 s | ~9.1 MiB | n.a. |
| 200 small files added and ~200 removed | 10.9 s | ~11.4 MiB | n.a. |
| Permissions and one xattr changed on 800 files | 10.8 s | ~2.2 MiB | n.a. |
| 16 small writes scattered through a 64 MiB database file | 10.8 s | ~14.3 MiB | n.a. |

These are medians of repeats on small, shared virtual machines with repositories on spinning disks: behaviour, not
guaranteed throughput. How each figure is measured, what it means and where it comes from is set out in
[reporting performance and deduplication](docs/performance-reporting.md); the assurance behind it is in the
[testing guide](docs/testing.md#benchmarks).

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

[Recovery](docs/recovery.md) · [RESTIC repository format](docs/repository-format.md) · [Testing assurance](docs/testing.md) · [Performance reporting](docs/performance-reporting.md) · [Changelog](CHANGELOG.md) · [AGPL-3.0](LICENSE)
