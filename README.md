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

The installer verifies the latest published package (including betas) and installs it with its dependencies through APT. The package installation itself never asks a question, so it cannot hold the APT/dpkg lock on a dialog. It then checks that Proxmox actually registered the storage plugin, and stops with the reason Proxmox gave if it did not — an installed package alone is not a working storage type. Afterwards, in a terminal, it offers the local storages eligible for VM fleecing (with their free space) as the node-wide default in `/etc/vzdump.conf` — with one eligible storage, that storage is offered as the recommended default and still needs your confirmation. An existing effective fleecing setting is reported and left alone, and an unattended install (`DEBIAN_FRONTEND=noninteractive`, or no terminal) never prompts: the completion summary prints the command to choose later. Skipping is allowed, but manual VM backups then fail without fleecing (see [Fleecing](#fleecing)).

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

**VM backups need fleecing storage.** Fleecing is temporary local storage Proxmox requires for VM backups: it preserves disk blocks a VM overwrites before they have been backed up. Proxmox refuses an external VM backup (`cannot setup backup access without fleecing`) when neither the node-wide default nor a per-job override enables it. The standard manual **Backup now** workflow supplies no per-job override, so it needs the node-wide default — which the installer offers above, and which also applies to other VM backup destinations unless a job overrides it. Container backups do not use fleecing.

**Container backups and restores are limited to unprivileged containers.** Proxmox’s external backup API doesn’t
allow privileged containers to be restored from plugin storage, so ProxRest refuses to back them up rather than
create backups that can’t be restored through Proxmox. Use a standard Proxmox backup destination for privileged
containers.

## Advanced

### Fleecing

See [Limitations](#limitations) for why VM backups need it. `proxrest fleecing setup` replays the installer's interactive choice in a terminal (SSH) at any time — this is also the command the installer prints when fleecing setup is skipped or unattended. Or set the node-wide default (`fleecing: enabled=1,storage=local-lvm` in `/etc/vzdump.conf`) directly, from a terminal on the node — changing an existing default takes an explicit `--yes`:

```sh
proxrest fleecing list
proxrest fleecing configure <storage>          # first time
proxrest fleecing configure <storage> --yes    # change it later
```

Enforcement is Proxmox's, not ProxRest's. What counts is the *effective* fleecing setting: fleecing enabled with a storage named, whether from the node-wide default in `/etc/vzdump.conf` (set by hand or through Proxmox just as well as by these commands) or from the job itself. Proxmox merges the two and, when the effective settings do not enable fleecing — no setting, or `enabled=0` — refuses the VM backup before any data is streamed. ProxRest does not re-check this: it only logs a warning, naming the two commands above, when the node-wide default alone does not enable fleecing, and that warning never blocks a backup. The node-wide default matters for the manual **Backup now** workflow, which has no per-job override; scheduled jobs can pick their own **Fleecing Storage** under **Advanced** (or `--fleecing` on the CLI), and a per-job choice works with no node-wide default at all. Container backups are unaffected.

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
- **Upgrade** — Re-run the install command, or install a newer `.deb` over the existing package. Storage definitions and repository data are left in place.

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
