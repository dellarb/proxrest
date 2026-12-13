# Changelog

## Unreleased

- Explain the **Shared storage** checkbox where it is set. The storage option now has a label and help text in
  the Proxmox dialog saying what it actually does: it does not move or change backups, it withdraws automatic
  stale-restic-lock cleanup because a lock the plugin cannot see may belong to a node that is still backing up.
  `docs/recovery.md` states the same rule next to `proxrest unlock` and under *Shared repositories*.
  No configuration, storage or on-repository format change; storages already marked shared behave as before.
- Trim the README back to a one-line install and no fleecing section. Fleecing is Proxmox's own setting in the
  backup job's **Advanced** options, enforced by Proxmox in `archive_external`, with Proxmox's error when it is
  missing; the provider never refuses and only logs a non-blocking warning naming
  `proxrest fleecing list` and `proxrest fleecing configure`, so the README no longer restates any of it. The
  unprivileged-container limitation stays, since ProxRest itself refuses those. Documentation only.

## 0.1.0~beta10

- Rename the Debian package and CLI from `pve-restic` to `proxrest`, matching the ProxRest product name.
  The package is now `proxrest` (documents under `/usr/share/doc/proxrest`), the CLI is `/usr/sbin/proxrest`
  with its fleecing helper at `/usr/lib/proxrest/fleecing`, and release assets are `proxrest.deb` plus
  `SHA256SUMS`. Installer, CLI help and operator-facing messages use the new name throughout.
- Upgrading from a `pve-restic` package (up to `0.1.0~beta9`) replaces it rather than sitting beside it:
  `proxrest` declares `Replaces: pve-restic` and `Breaks: pve-restic (<< <version>)`, so APT/dpkg remove the
  old package cleanly — including its `/usr/share/doc/pve-restic` files and former CLI file — while files the
  new package also ships (the Perl plugin, the compatibility symlink) are overwritten in place. A lightweight
  `/usr/sbin/pve-restic` symlink to `proxrest` remains, so existing scripts and automation keep working.
  Storage definitions, credentials, fleecing settings, repositories and recovery points are untouched.
- Deliberately unchanged: the Perl namespaces (`PVE::Storage::Custom::ResticPlugin`), the Proxmox storage
  type (`restic`), credential locations, and the runtime paths (`/var/cache/pve-restic`, `/run/pve-restic`).
  The on-repository format is unchanged too — recovery points keep their `pve-restic` snapshot tags and the
  manifest `application` value, so backups made by earlier releases remain discoverable and restorable with
  no migration. The beta10 release assets must be published together with this installer change, so the
  quick-install command keeps finding a `proxrest.deb` release.

## 0.1.0~beta9

- Simplify fleecing by relying on Proxmox's native enforcement instead of duplicating it in the provider.
  Proxmox already merges the node-wide default in `/etc/vzdump.conf` with any per-job override (the job's
  **Fleecing Storage**, or `--fleecing`) and refuses an external VM backup before any data is streamed when
  the effective settings do not enable a fleecing storage, so the provider's `require_fleecing()` guard, its
  effective-settings parser and the speculative fourth `backup_init` argument are gone and `backup_init` is
  back to its native signature. What remains is a non-blocking warning when the node-wide default alone does
  not enable fleecing — read with PVE's own parser (`PVE::VZDump::read_vzdump_defaults`) — which acknowledges
  that per-job overrides are supported and may still apply. Installer and CLI messages no longer imply a
  node-wide default is mandatory. The improved installer, its unattended behaviour and APT lock handling,
  and the `pve-restic fleecing list|configure` commands are unchanged. `0.1.0~beta9` supersedes the
  unpublished `0.1.0~beta8` candidate, whose provider guard this removes.

## 0.1.0~beta8

- Stop asking the fleecing question inside the package installation. The `postinst` asked it as a debconf
  dialog at `high` priority, so it was displayed on any install that had a terminal — including the quick
  install, which is piped to `sh`. A dialog left unanswered when its terminal disappeared kept `apt-get`
  inside the transaction, holding `/var/lib/dpkg/lock-frontend`, so every later `apt-get` on the node waited
  behind it. The package now ships no debconf template and its `postinst` neither prompts nor talks to
  debconf. Fleecing is chosen afterwards, with no lock held: `install.sh` offers the eligible storages once
  the install has finished, and `pve-restic fleecing list|configure <storage>` sets the node-wide default at
  any later time. `install.sh` honours `DEBIAN_FRONTEND=noninteractive` throughout — package install and
  fleecing question alike, even when a terminal exists — reports an already-effective fleecing setting
  instead of mistaking it for "no eligible storage", and refuses a latest-published package that predates
  the installer rather than installing a mismatched pair (the matching `0.1.0~beta9` package must be
  published before the updated quick-install flow is exposed).
- A VM backup whose effective fleecing settings do not enable a storage fails before any data is streamed:
  Proxmox enforces the effective settings itself (the node-wide default in `/etc/vzdump.conf`, set by hand
  or through Proxmox just as well as by `pve-restic fleecing configure`, replaced wholesale by a per-job
  fleecing setting — the job's **Fleecing Storage**, or `--fleecing` on the CLI — when one is given), and
  the provider, which `backup_init` does not inform about job options, warns early with the commands that
  set a node-wide default and never rejects. Container backups are unaffected, since fleecing is a QEMU
  feature. (The provider-side guard this section described for `0.1.0~beta8` was removed again in
  `0.1.0~beta9` above, before `beta8` was published.)
- `pve-restic fleecing configure` can now change an existing node-wide default: without `--yes` it refuses
  and leaves `/etc/vzdump.conf` untouched, with `--yes` it replaces the fleecing line. `fleecing list`
  always shows the eligible storages, configured or not.
- `install.sh` now waits up to two minutes for a held APT lock (`DPkg::Lock::Timeout=120`) instead of failing, and
  says so plainly when APT still cannot run, confirming that re-running the installer is safe.

## 0.1.0~beta7

- First release candidate qualification build. Repackages the `0.1.0~beta6` source with the documentation updates
  merged since that build: the README explains why ProxRest exists and how it compares with other backup approaches,
  states the native Proxmox storage-plugin workflow, and clarifies the Restic server requirement. No runtime change.

## 0.1.0~beta6

- Packaging only: rebuilds the same source as `0.1.0~beta5` so that the candidate carries the two inventory-scope
  corrections to the packaged documentation. No runtime change. `docs/testing.md` and `docs/benchmarks.md` now
  describe the inventory claim as what was actually measured, **up to 100 recovery points**, instead of the
  900-point figure left over from an earlier campaign, and state that no larger measurement exists or is gated.

## 0.1.0~beta5

- Add the in-development warning and the repository illustration to the README.
- Summarise the functional testing campaign in `docs/testing.md` and restrict the inventory claim to the sizes that
  were measured, so that no published row claims more coverage than the recorded results support.

## 0.1.0~beta4

- Add `docs/security.md`, a short statement of what ProxRest trusts, what append-only storage does and does not
  protect against, where credentials live and which limits stand, and `docs/thirdparties.md`, listing the runtime
  dependencies and their licences; the package now installs both. Rename `docs/performance-reporting.md` to
  `docs/benchmarks.md`, retitled **Benchmarks**; the rules inside it are unchanged.

- Condense the README performance section to a short lead, the VM and container tables, and a pointer to the detailed
  reports. The measurement condition and the container change explanation are now stated in
  `docs/performance-reporting.md`; the VM table keeps a first-backup row for each guest, so a full first backup can be
  compared with the repeats beside it.

- Report each benchmark row on one line: the guest no longer carries a local or network label, a step with nothing to
  deduplicate reads **n.a.** instead of a dash, and the test conditions (small shared virtual machines, repositories on
  spinning disks) are stated once below the table.
- Add `docs/testing.md`, an assurance summary of the scenarios ProxRest has been validated under and the check that
  decided each one, and `docs/performance-reporting.md`, the binding rules for how deduplication and timings are
  measured and stated.
- Report each repeat run of a VM benchmark as its own row: guest, change since the last backup, time, stored
  size, new data and deduplication efficiency, with the first backups summarised in a sentence.
- Retitle the repository format guide as the RESTIC repository format and state that a stock `restic` binary reads
  everything ProxRest writes.
- Report deduplication as an efficiency score, 0% to 100%, over the data that could be deduplicated. Data the
  repository has never held counts neither for nor against it and is reported separately, so a backup that adds
  genuinely new content no longer looks like a deduplication failure.
- Measure an 8 GiB VM with a 4 GiB change against a repository on the network, and a realistic mixed filesystem
  as well as a solid disk. The benchmark harness can target a remote repository and a mixed file workload. Both a
  1 GiB and a 4 GiB change now report deduplication efficiency over the data the step had to consider.

- Automatically protect local repositories against mount loss and repository swaps. Add local storage without setting **Is Mountpoint**.

- Document a copy-paste build-from-source install that builds the newest commit and installs it on the node.
- Describe the projects ProxRest builds on, and state that it is independent of Proxmox and restic, in a new
  Acknowledgements section; the shipped `copyright` file now follows the machine-readable DEP-5 format and names the
  runtime dependency licences.

- Fix restore of VM backups made by older releases: PVE no longer refuses them with "Content type 'images' is not available on storage" when the VM was backed up from a storage such as `local` that does not allow images. VM restores now place the disks like a native backup, whatever the source storage allowed. A restore also always allocates new disk volumes for the restored guest instead of pointing it at the source guest's disks.
- Backups keep the notes and protected flag set in Proxmox, and both can be edited from the storage's **Backups** view.
- Offer a node-wide VM backup fleecing storage choice during interactive installation; the question explains that fleecing stores only temporary, changing disk blocks rather than whole guest disks, and no longer offers a no-op "leave unchanged" choice.
- Release each VM disk's temporary fleecing blocks after Restic successfully saves that disk.
- Shortened the install guide and consolidated the packaged docs into recovery and repository format guides.

## 0.1.0~beta3

- First-time browsing of large backup inventories is faster in the Proxmox web UI.

## 0.1.0~beta2

- Added a local validation cache for repeat browsing.
- Fixed certificate pin handling during storage edits and rotation.
- Improved reporting for retention and manual deletion.

## 0.1.0~beta1

- Added native Proxmox backup and restore for VMs and unprivileged containers, using local and Restic REST repositories.