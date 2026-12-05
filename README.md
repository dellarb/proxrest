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

Figures come from a shared test host (1 vCPU, about 2 GiB RAM). Treat the times as behavior, not guaranteed
throughput.

**Dedupe** is deduplication efficiency, from 0% to 100%. **100%** means every byte that could be deduplicated was;
**0%** means none was. Data the repository has never held is *new*: it counts neither for nor against dedupe, and is
shown beside the score so the real cost stays visible. How every figure here is measured is set out in
[reporting performance and deduplication](docs/performance-reporting.md); the assurance behind it is in the
[testing guide](docs/testing.md#benchmarks).

Median of three runs. Every run starts from a fresh repository and the same baseline disk; a change rewrites part of
the disk with content the guest already holds, plus some new content. The first backup of each guest stores its whole
disk, read at roughly the same speed as a repeat.

### Virtual machines

| Guest | Change since the last backup | Time | Stored | New data | Dedupe |
|---|---|---:|---:|---:|---:|
| 512 MiB disk, local | nothing | 10 s | ~0 MiB | 0 MiB | **100%** |
| 512 MiB disk, local | 64 MiB | 9 s | ~71 MiB | ~71 MiB | — (all new) |
| 4 GiB disk, local | nothing | 36 s | ~0 MiB | 0 MiB | **100%** |
| 4 GiB disk, local | 1 GiB | 51 s | ~1026 MiB | ~1026 MiB | ~75% |
| 8 GiB disk, network | nothing | 68 s | ~0.3 MiB | 0 MiB | **100%** |
| 8 GiB disk, network | 4 GiB | 114 s | 4099 MiB | 4099 MiB | — (all new) |
| 8 GiB disk, realistic filesystem, network | nothing | 42 s | ~0.8 MiB | 0 MiB | **100%** |
| 8 GiB disk, realistic filesystem, network | 4 GiB | 70 s | ~2318 MiB | ~2318 MiB | **76%** |

The first backups behind these repeats stored the whole guest: 512 MiB in 16 s, 4 GiB in 95 s, and 8 GiB over the
network in 158 s (solid disk) and 109 s (realistic filesystem), storing 8192 MiB and 6203 MiB respectively.

A dash means the change was all new content, so there was nothing to deduplicate. The realistic-filesystem guest has
many small files, several large media files, database-style files and append-only logs, which behaves more like a real
system than a single solid disk; its change stores less than the 4 GiB rewritten because much of what the change step
writes repeats content the repository already holds.

### Containers

One 231 MiB container, local repository.

| Change since the last backup | Time | Stored | Dedupe |
|---|---:|---:|---:|
| Nothing changed (the container restarted) | 11 s | ~1.8 MiB | — |
| One 10 MiB file rewritten | 10.8 s | ~13.3 MiB | — |
| 256 MiB file added | 15.3 s | ~259.3 MiB | — |
| That file deleted | 10.6 s | ~2.4 MiB | — |
| Files renamed and moved, contents unchanged | 10.7 s | ~9.1 MiB | — |
| 200 small files added and ~200 removed | 10.9 s | ~11.4 MiB | — |
| Permissions and one xattr changed on 800 files | 10.8 s | ~2.2 MiB | — |
| 16 small writes scattered through a 64 MiB database file | 10.8 s | ~14.3 MiB | — |

The first backup stored 152.6 MiB of the container in 12.8 s.

Container rows carry no dedupe score. Each of these steps rewrites content the container did not hold in that form — a
changed file, a changed header, a reordered archive — so the bytes are genuinely new to the repository. A container is
archived as a tar stream, and any change that alters one file's length or moves it shifts everything after it, which
is why renaming a file (9.1 MiB) can cost more than deleting a 256 MiB one (2.4 MiB). The figures above are the stored
size of each step; the change sizes they are measured against are listed in the container benchmark notes.

### What to expect

- Time follows guest size, not change rate. An unchanged guest takes about as long as a lightly changed one, because
  the whole guest is read every run.
- Dedupe stays high when a guest changes by editing, moving or rewriting content it already holds, which is what most
  guests do most of the time.
- Genuinely new content is stored once at full size and reported as **New data**; it is not a dedupe failure.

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
