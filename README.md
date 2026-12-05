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

ProxRest reads the whole guest on every backup and lets restic deduplicate. A repeat backup takes about as long as
a full one but adds little or nothing to the repository. Speed depends on guest size and CPU, not on how much
changed.

Figures come from a small, shared test host (1 vCPU, about 2 GiB RAM). Treat the times as behavior, not guaranteed
throughput.

### Virtual machines

Median of three runs, fresh repository each time. Both guests are a single incompressible disk, so the figures
below are the worst case for deduplication and compression.

512 MiB disk, 64 MiB changed between runs.

| Run | Time | Added to repository | Dedupe |
|---|---:|---:|---:|
| First backup | 16 s | 512 MiB | — |
| Repeat, nothing changed | 10 s | 0 MiB | 100% |
| Repeat, 64 MiB changed | 9 s | ~67 MiB | ~87% |

4 GiB disk, 1 GiB changed between runs.

| Run | Time | Added to repository | Dedupe |
|---|---:|---:|---:|
| First backup | 95 s | 4096 MiB | — |
| Repeat, nothing changed | 36 s | 0 MiB | 100% |
| Repeat, 1 GiB changed | 51 s | ~1026 MiB | ~75% |

8 GiB disk, 4 GiB changed between runs, repository over the network.

| Run | Time | Added to repository | Dedupe |
|---|---:|---:|---:|
| First backup | 158 s | 8192 MiB | — |
| Repeat, nothing changed | 68 s | ~0.3 MiB | 100% |
| Repeat, 4 GiB changed | 114 s | ~4099 MiB | 50% |

The three tables above use a single incompressible blob, the worst case for deduplication. A guest with the file mix a
real system has — many small files, several large media files, database-style files and append-only logs —
deduplicates far better and backs up faster, because the unchanged majority of the filesystem is skipped cheaply.
8 GiB disk, 4 GiB rewritten between runs:

| Run | Time | Added to repository | Dedupe |
|---|---:|---:|---:|
| First backup | 109 s | ~6203 MiB | 24% |
| Repeat, nothing changed | 42 s | ~0.8 MiB | 100% |
| Repeat, 4 GiB changed | 70 s | ~2318 MiB | 72% |

### Containers

262 MiB container, local repository, single run per scenario.

| Change between backups | Time | Added to repository | Dedupe |
|---|---:|---:|---:|
| First backup | 13 s | 153 MiB | — |
| Nothing changed | 10.7 s | 0.3 MiB | 99.9% |
| One 10 MiB file rewritten | 10.9 s | 11.6 MiB | 95% |
| 256 MiB file added | 16 s | 259 MiB | — |
| File deleted | 11 s | 1.4 MiB | 99.4% |
| Permissions or xattrs changed | 10.7 s | 2.0 MiB | 99.1% |
| Small scattered edits | 10.8 s | 13–14 MiB | ~94% |
| Files renamed or moved | 11.2 s | 10 MiB | ~96% |

Dedupe is the share of data that already existed in the repository and was not stored again. Rows marked — add
data the repository never held, so there is nothing to deduplicate.

### What to expect

- Time follows guest size, not change rate. An unchanged guest takes about as long as a lightly changed one.
- Unchanged data adds nothing to the repository, and changed data adds about its own size.
- A 1 GiB change on a 4 GiB disk adds about its own size (75% dedupe) and costs roughly 15 s more than an
  unchanged repeat, so the larger the guest, the smaller the share spent on reading it again.
- New data is stored once, at full size. Adding a 256 MiB file to a container adds about that much to the
  repository.
- Small scattered edits in containers cost roughly 1 MiB each, more than the bytes edited.
- A realistic mixed filesystem deduplicates better than a solid blob: the same 4 GiB change that adds 4 GiB to a
  solid disk added 2.3 GiB (72% dedupe) to a guest with many small files, large media files, databases and logs, and
  took 70 s instead of 114 s. Expect real guests to behave closer to the mixed figures.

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

[Recovery](docs/recovery.md) · [Repository format](docs/repository-format.md) · [Testing](docs/testing.md) · [Changelog](CHANGELOG.md) · [AGPL-3.0](LICENSE)
