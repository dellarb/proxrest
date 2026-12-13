> [!WARNING]
> **In development — do not use yet.** ProxRest is not released. This README describes work in progress: the
> package, the install command and every other instruction below may change or break without notice, and no
> backup made with it should be relied on. Wait for a release announcement before using ProxRest for anything.

# ProxRest

ProxRest backs up Proxmox VMs and containers to ordinary Restic repositories, on local filesystem or to a Restic HTTP(S) server. **Use the standard Proxmox web interface to configure backup jobs, schedule backups and restore guests** — no separate management interface or configuration files. The Restic repositories used are 100% vanilla Restic and support all the usual Restic tools to browse and manage.

## Why ProxRest?

| | Ease | Storage efficiency | Backup speed | Infra | Approach |
|---|:---:|:---:|:---:|:---:|---|
| Traditional Proxmox backups | 🟢 | 🔴 | 🔴 | 🟢 | Simple to set up, but read the whole guest and write a new full backup file every time. |
| **ProxRest** | 🟢 | 🟢 | 🟡 | 🟢 | **Deduplicated backups to standard Restic repositories local or http.** |
| Proxmox Backup Server (PBS) | 🟡 | 🟢 | 🟢 | 🔴 | Efficient, deduplicated backups but requires running a dedicated backup service. |

Use a local disk, mounted NAS share, existing HTTP Restic server or even a Raspberry Pi with an external hard drive.

Your Restic server or repository can also serve your other Restic backup clients — less infrastructure to run and maintain.

<img src="docs/assets/the-deal.png" alt="Proxmox VMs and containers backed up through ProxRest into a Restic backup host; Restic de-duplicates the backups so only unique data is stored." width="880">

## Install

Run as root on each Proxmox node that will use the storage. Tested on Proxmox VE 9.3.1.

```sh
curl -fsSL https://raw.githubusercontent.com/dellarb/proxrest/main/install.sh | sh
```

The installer verifies the latest published package (including betas), refuses a published package that does not
match the installer, and installs it with its dependencies through APT. Installation is noninteractive by default
and asks no questions, terminal or not: it never modifies `/etc/vzdump.conf`. When it finishes it directs you to
**Datacenter → Storage → Add → Restic** in the Proxmox web interface, and notes that VM backup jobs require
fleecing to be enabled under **Advanced** (see [Fleecing](#fleecing)).

## Set up storage

1. Open **Datacenter → Storage → Add → Custom Plugins → ProxRest- Backup to Restic**.
2. For a local repository, mount the intended filesystem first. Enter the repository path or REST URL and password.
3. Click **Add**. ProxRest opens an existing repository with the supplied password or creates one at a new destination.

## Back up and restore

1. Run **VM → Backup → Backup now**.
2. Restore the result to an unused VMID to confirm the backup works.
3. For scheduled backups, use **Datacenter → Backup → Add**.

## Performance

ProxRest reads the whole guest on every backup and lets Restic do the deduplication: Restic recognises sectors it
already holds, skips storing them, and repeat backups are faster and add little or nothing to the repository. 

### Virtual machines

| Guest | Change since the last backup | Time | Stored | New data | Dedupe |
|---|---|---:|---:|---:|---:|
| 512 MiB disk | first backup | 16 s | 512 MiB | 512 MiB | n.a. |
| 512 MiB disk | nothing | 10 s | ~0 MiB | 0 MiB | **100%** |
| 512 MiB disk | 64 MiB | 9 s | ~71 MiB | ~71 MiB | n.a. |
| 4 GiB disk | first backup | 95 s | 4096 MiB | 4096 MiB | n.a. |
| 4 GiB disk | nothing | 36 s | ~0 MiB | 0 MiB | **100%** |
| 4 GiB disk | 1 GiB | 51 s | ~1026 MiB | ~1026 MiB | ~75% |
| 8 GiB disk | first backup | 109 s | ~6203 MiB | ~6200 MiB | n.a. |
| 8 GiB disk | nothing | 42 s | ~0.8 MiB | 0 MiB | **100%** |
| 8 GiB disk | 4 GiB | 70 s | ~2318 MiB | ~2318 MiB | **76%** |

**Dedupe** is deduplication efficiency, 0% (poor) to 100% (perfect).
The test system was a modest consumer PC running Proxmox so absolute times will change depending on your hardware - relative times show the performance of Restic.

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
[benchmarks](docs/benchmarks.md); the assurance behind it is in the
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

Installation asks no fleecing question and never modifies `/etc/vzdump.conf`. VM backup jobs require fleecing
to be enabled under **Advanced** — the job's **Fleecing Storage** setting (or `--fleecing` on the CLI) — unless
a node-wide default enables it. You can optionally set that node-wide default
(`fleecing: enabled=1,storage=local-lvm` in `/etc/vzdump.conf`), or change it, from a terminal on the node —
changing an existing default takes an explicit `--yes`:

```sh
proxrest fleecing list
proxrest fleecing configure <storage1>          # first time
proxrest fleecing configure <storage2> --yes    # change it later
```

Enforcement is Proxmox's, not ProxRest's. What counts is the *effective* fleecing setting: fleecing enabled with a
storage named, whether from the node-wide default in `/etc/vzdump.conf` (set by hand or through Proxmox just as
well as by these commands) or from the job itself. Proxmox merges the two and, when the effective settings do not
enable fleecing — no setting, or `enabled=0` — refuses the VM backup before any data is streamed. ProxRest does
not re-check this: it only logs a warning, naming the two commands above, when the node-wide default alone does
not enable fleecing, and that warning never blocks a backup. The node-wide default is a convenience, not a
requirement — individual jobs can pick their own **Fleecing Storage** under **Advanced** (or `--fleecing` on the
CLI), and a per-job choice works with no node-wide default at all. Container backups are unaffected.

### Other installation methods

- **Specific release** — Download `proxrest.deb` and `SHA256SUMS` from the same [release](https://github.com/dellarb/proxrest/releases). Run `sha256sum -c SHA256SUMS && apt install ./proxrest.deb` as root.
- **Build from source** — Builds the newest commit and installs the package on this node:

  ```sh
  git clone --depth 1 https://github.com/dellarb/proxrest.git /tmp/proxrest &&
  cd /tmp/proxrest &&
  packaging/build-deb.sh &&
  apt install ./build/proxrest_*_all.deb
  ```

  To build on another Debian machine instead, run `packaging/build-deb.sh` from a checkout and copy the resulting
  `.deb` from `build/` to the PVE node.
- **Upgrade** — Re-run the install command, or install a newer `.deb` over the existing package. Storage definitions and repository data are left in place. Upgrading from a pre-rename `pve-restic` package removes that package and installs `proxrest` in its place; the `pve-restic` command name remains as a compatibility alias, so existing scripts keep working.

## Acknowledgements

ProxRest builds on the work of others. Thank you to:

- **[Proxmox VE](https://www.proxmox.com/)** — for the storage plugin API (`PVE::Storage::Plugin`,
  `PVE::Storage::Common`, `PVE::Tools`) that this plugin implements, and for a community whose plugins and forum
  threads documented the hard parts long before we got there.
- **[restic](https://restic.net/)** (BSD-2-Clause) — for the backup engine that does the actual work: `init`, `backup`,
  `snapshots`, `cat`, `list`, `unlock` and `mount`. ProxRest is a front end for Restic, not a fork of it.
- **[FUSE](https://github.com/libfuse/libfuse)** and **[libnbd](https://libguestfs.org/)** — for reading repository
  contents and guest disks at restore time.
- **[Debian](https://www.debian.org/)** — for the packaging tools and the dependency packaging that make a single
  `.deb` enough to install.

ProxRest is an independent project. It is not affiliated with, endorsed by or supported by Proxmox Server Solutions
GmbH or the Restic project. Please file ProxRest issues [here](https://github.com/dellarb/proxrest/issues) rather than
with them. None of the projects above are bundled in this package: they are installed separately by APT and stay under
their own licences.

ProxRest itself is licensed [AGPL-3.0](LICENSE); the complete corresponding source is
[github.com/dellarb/proxrest](https://github.com/dellarb/proxrest).

[Recovery](docs/recovery.md) · [RESTIC repository format](docs/repository-format.md) · [Testing assurance](docs/testing.md) · [Benchmarks](docs/benchmarks.md) · [Security](docs/security.md) · [Third-party components](docs/thirdparties.md) · [Changelog](CHANGELOG.md) · [AGPL-3.0](LICENSE)
