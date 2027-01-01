# Changelog

## 0.1.0~beta22

- The repository usage cache is no longer written into the directory that holds the validation cache's one entry per
  recovery point; it lives beside that directory.

## 0.1.0~beta21

- A backup job now prunes the repository once, after its last guest, instead of after every guest's retention.
  Nothing is pruned when nothing was removed. A prune that fails or is skipped stays queued for a later job.

## 0.1.0~beta20

- A backup job now sends a Proxmox notification when the repository holds damaged or unfinished backups that the
  **Backups** view hides. Each set is reported once; browsing never notifies.

## 0.1.0~beta19

- A backup waits up to 5 minutes for another client's repository lock instead of failing at once. **Remove** and
  metadata edits wait within their existing 50-second limit.
- Retention problems no longer mark a finished backup as failed; the task ends with a warning.
- Retention now runs `restic prune` after every run in which all selected removals were verified, so space is
  reclaimed without a separate schedule. It skips this when a snapshot is unreadable or the storage is append-only.
- Dead repository locks are removed automatically only when this node provably took them, now also on REST,
  append-only and shared storage. ProxRest no longer runs `restic unlock` by itself. Locks left by beta18 or
  earlier need `proxrest unlock <storage>`.
- Saving a wrong repository password or REST credential is refused. An unreachable repository can still be saved.

## 0.1.0~beta18

- The storage status now reports the Restic repository's stored bytes as used. A local repository counts the
  repository's own files (not the logical guest sizes or symlink targets); a REST repository sums the object
  sizes from a REST v2 listing, with no packs downloaded. Usage is cached for five minutes and is informational
  only: a failed or unsupported scan leaves a reachable storage active with zero used.

- Restore a VM without choosing a target storage ("From backup configuration" in the restore dialog). The
  provider blanked the storage recorded for each disk, which makes Proxmox use the storage named `local`, so
  the restore failed on any node whose `local` holds no disk images. Each disk now returns to the storage it
  was backed up from, as with Proxmox's own backups.
- `proxrest cleanup` refuses to run when Restic could not read every snapshot. An unreadable commit made a
  complete backup look uncommitted, so its data could be selected for deletion. Browsing warns instead.
- **Remove** in the Backups view now fails when the backup was not removed or that could not be verified.
  The task used to end with OK. The log names the reason, such as another client's lock, which was left empty.
- The backup job repair re-reads `jobs.cfg` under Proxmox's lock, so it can no longer undo a job saved at the
  same moment, and it reports a lock it could not take. The repair service no longer ends in a failed state
  because a job names no storage.
- REST servers addressed by IPv6 literal work, and a certificate issued for an IP address is checked against
  that address.
- An interrupted component upload is no longer reported as published.

## 0.1.0~beta17

- Explain a scheduled VM backup that fails with `cannot setup backup access without fleecing` while manual
  backups work. Two job settings do that, and the package handled only the first: `proxrest fleecing jobs
  --fix` (and its five-minute timer) clears a `fleecing 0` override written by Proxmox's own job dialog, but
  a job that sets **no storage at all** was never noticed. Proxmox merges `/etc/vzdump.conf` for every key a
  job leaves undefined, so such a job backs up to whatever node storage the default names - or, with no
  default, to a node storage at all - and never to the restic storage. `proxrest fleecing jobs` now reports
  it (exit 1) and `--fix` deliberately leaves it alone, since only the operator knows which storage the job
  meant; set the storage in the job, Datacenter → Backup. The provider also names the responsible job in its
  non-blocking warning: `backup_init` now reads `/etc/pve/jobs.cfg` through `PVE::VZDump::JobBase` and, for
  QEMU only, warns which jobs that would start for this guest pin fleecing off (`fleecing 0`), with the
  `proxrest fleecing jobs --fix` repair, in addition to its existing warning about a node-wide default that
  enables no storage. It still never rejects, and an unreadable job file simply means no such hint.
  The package's postinst also runs that repair service once at install or upgrade
  (non-blocking, best effort), so an apt/dpkg upgrade - which, unlike the installer, has
  had no other chance to clear a pinned-off override - does not wait for the timer's
  first tick while a scheduled backup fails. No repository, storage or credential change.
- Bump to `0.1.0~beta17`.

## 0.1.0~beta16

- Offer the fleecing choice during installation again, with the recommended storage already selected so Enter
  is enough. `install.sh` used to offer a picker only on a terminal, so a noninteractive install ended with no
  fleecing setting at all and every manual VM **Backup now** was then refused by Proxmox. The helper's `setup`
  action (what the installer runs, and what `proxrest fleecing setup [--auto]` replays) now lists the eligible
  local storages with the one holding the most free space marked `[X]` - fleecing absorbs a guest's writes
  while its disks are read, so free space is what makes a storage suitable - and `Press Enter to use <storage>`
  accepts it with no second confirmation and no decision to make. A number or a storage id picks another one,
  an unknown answer is re-asked, and input that ends without an answer takes the recommendation, so a terminal
  that disappears cannot leave the node with no default. Unattended installs (no terminal, or
  `DEBIAN_FRONTEND=noninteractive`) take that same recommendation without a menu through `setup --auto`. There
  is no skip option: a node with no node-wide default cannot back up a VM, because Proxmox's own job dialog
  writes its own (disabled) fleecing override on every save. An effective setting is still preserved without
  asking, and an explicit choice is still available as `proxrest fleecing configure <storage> [--yes]`.
- Repair backup jobs that disable fleecing, and keep repairing them. Proxmox's own backup-job dialog shows a
  **Fleecing** checkbox that starts unticked and is submitted on every save (pve-manager's
  `BackupAdvancedOptions.js`, `value: 0`), so a job created *or edited* in the UI carries `fleecing: 0`.
  `PVE::VZDump` merges `/etc/vzdump.conf` only for keys the job leaves undefined, so that override beats the
  node-wide default, and Proxmox's `archive_external` then dies with `cannot setup backup access without
  fleecing` before the provider is asked for anything: such a job can never back up a VM, which is why
  scheduled VM backups failed while manual ones worked. New `proxrest fleecing jobs [--fix]` reads
  `/etc/pve/jobs.cfg`, reports (exit 1) every vzdump job on a restic storage whose fleecing override is
  ineffective, and with `--fix` **clears that override** so the job inherits the node-wide default
  (clearing, not pinning, so a later change to the default still reaches it). The installer runs the repair
  after APT, and the package now ships `proxrest-jobs-repair.timer` (enabled on install, every five minutes) so
  a later save in the UI heals itself instead of silently breaking the schedule. The edit deletes one property
  line inside a vzdump stanza under Proxmox's own `cfs_lock_file('jobs.cfg')` and never reserialises a stanza,
  so unknown job types and properties pass through byte for byte; jobs on other storages (PBS, dir) keep their
  own fleecing choice, since there disabling it is legitimate. No repository, storage or credential changes.
- Bump to `0.1.0~beta16`. `install.sh` now also requires the helper's `jobs` action before installing a published
  package: a package without it would leave every job saved in the UI broken.
- Refuse to downgrade when updating. Re-running the installer never compared versions, and APT installs an older
  local package over a newer one without complaint, so a node running a newer source-built proxrest would have
  been silently downgraded to the latest published release. `install.sh` now reads the installed and candidate
  versions before APT: a newer installed package is refused with both versions named, an older one is reported
  as `Updating proxrest <old> to <new>`, and re-running over the same version says so (and still verifies the
  plugin, decides fleecing and repairs backup jobs).
- Trim the README back to a one-line install again, dropping the fleecing Limitation and the
  Advanced → Fleecing section that crept back in with the restored installer picker. The installer
  verifies the plugin registered and now decides fleecing at runtime, printing the commands to list or set it,
  and the provider's warning still names them; the README no longer restates Proxmox's own fleecing
  enforcement. The unprivileged-container limitation stays, since ProxRest itself refuses those.
  Documentation only.

## 0.1.0~beta14

- Fix `proxrest fleecing storage-types` dying with `Undefined subroutine &PVE::Storage::Plugin::types`: that
  function does not exist in Proxmox. The helper now reads the registry from `PVE::Storage::Plugin->private()->{plugins}`,
  so the post-install check no longer blocks a correctly loaded plugin.

## 0.1.0~beta13

- Verify the plugin registration before claiming a successful install. APT installing the package does not mean
  Proxmox took the plugin up: beta11 installed cleanly and Proxmox then refused the plugin, so every `restic`
  section of `/etc/pve/storage.cfg` was skipped as an unsupported type and there was no storage in the UI. The
  installer now asks Proxmox's own storage registry, through the installed `proxrest` helper
  (`/usr/lib/proxrest/fleecing storage-types`), once APT has finished and before it offers fleecing; Proxmox
  registers a storage type only when the plugin actually loaded, so a refused plugin is simply absent from that
  list. It is a read-only check: no storage definition is created or changed and no repository is contacted, so it
  is identical on an upgrade and on a fresh node with no restic repository yet, and unattended installs are
  unaffected. If the type is missing, the installer prints the registered types, the newest
  `Error loading storage plugin ...` line from `/var/log/pveproxy/access.log` or `/var/log/syslog`, says that the
  package is installed but the plugin is not operational, offers no fleecing choice and exits nonzero: no
  successful installation is ever reported for a plugin Proxmox refused. The installer also refuses a published
  package whose helper has no such check, since it cannot verify what it installed.
## 0.1.0~beta12

- Fix the storage plugin failing to load on Proxmox VE 9.3.1 (`Error loading storage plugin
  "PVE::Storage::Custom::ResticPlugin": duplicate property 'shared' - already defined in '<base>'`). The
  beta11 build re-declared **Shared storage**, a property Proxmox already defines for every storage type, and
  Proxmox answers a re-declaration by refusing the whole plugin: every `restic` section of
  `/etc/pve/storage.cfg` was then skipped as an `unsupported type`, so the storage vanished from the UI and no
  backup could run. The plugin no longer declares it; Proxmox's own **Shared** label and help text are shown
  instead, and what the flag means for a restic repository (no automatic stale-lock cleanup) stays documented
  in `docs/recovery.md`. A unit case now fails if a plugin property ever repeats a base Proxmox property again.
- Fix the fleecing summary reporting a setting it had just written as ineffective. `packaging/fleecing` parsed
  `fleecing:` values with `PVE::JSONSchema::parse_property_string`, but Proxmox's own file reader never passes that
  function the raw config text: the `backup-fleecing` format is registered by `PVE::VZDump::Common`, which the
  helper never loaded, and the value it read still carried the space after `fleecing:` (` enabled=1,...`), which
  the parser rejects as an unknown property. Either way the parse failed, so every setting looked ineffective: a
  fresh install ended with `fleecing: enabled=1,storage=local-lvm` in `/etc/vzdump.conf` and the summary saying
  node-wide fleecing is not configured, and `proxrest fleecing setup` re-offered to replace a correct setting.
  The helper now loads that module and trims the value, and the unit fixture only accepts a value that is both
  registered and whitespace-free, as on a real node.
## 0.1.0~beta11

- Finish the `proxrest` naming throughout, with no compatibility shim for the former name. Snapshot tags, the
  manifest `application` value, the host-config tag, the guest-ID marker and the runtime paths
  (`/var/cache/proxrest`, `/run/proxrest`) now use the `proxrest` name, and the package carries no
  `Replaces:`/`Breaks:` relationship or CLI alias for a former name. The former name was never deployed, so
  no deployed repository, cache or recovery point can be stranded by the change; test repositories written
  under it are superseded. The schema, storage type and credential locations are unchanged.
- Explain the **Shared storage** checkbox where it is set. The storage option now has a label and help text in
  the Proxmox dialog saying what it actually does: it does not move or change backups, it withdraws automatic
  stale-restic-lock cleanup because a lock the plugin cannot see may belong to a node that is still backing up.
  `docs/recovery.md` states the same rule next to `proxrest unlock` and under *Shared repositories*.
  No configuration, storage or on-repository format change; storages already marked shared behave as before.
- Restore the interactive fleecing choice after installation. Removing it broke first-run usability: a fresh
  install succeeded, but the first manual VM **Backup now** then failed with Proxmox's `cannot setup backup
  access without fleecing`, and that workflow supplies no per-job fleecing override. `install.sh` again offers
  the eligible local storages (with free space) once the APT transaction has completed — never from the
  package's maintainer scripts and never while APT/dpkg locks are held — with a single eligible storage
  offered as the recommended default requiring confirmation. An existing effective node-wide setting is
  reported and preserved without prompting, an ineffective one is replaced only after a pick, unattended
  installs (`DEBIAN_FRONTEND=noninteractive` or no terminal) never prompt, and skipping explains that manual
  VM backups will fail without a node-wide default. The picker lives in the fleecing helper as
  `proxrest fleecing setup`, so the command the installer prints when setup is skipped or unattended replays
  it in a terminal (SSH); the completion summary confirms whether node-wide fleecing is configured and with
  which storage, gives `proxrest fleecing configure <storage>` when it is not, explains that fleecing is
  temporary local storage whose node-wide default also affects other destinations unless overridden, and
  ends with Datacenter → Storage → Add → Restic. The installer refuses a published package whose fleecing
  helper has no interactive setup, so this installer cannot be paired with an older package. Enforcement
  remains Proxmox's: no provider-side guard is reintroduced.
- Trim the README back to a one-line install. The unprivileged-container limitation stays, since ProxRest
  itself refuses those. Documentation only.
- The beta11 release assets must be published together with this installer change, so the quick-install
  command keeps finding a `proxrest.deb` release whose fleecing helper has the interactive setup the
  installer calls.

## 0.1.0~beta10

- The Debian package and CLI are `proxrest`, matching the ProxRest product name. The package ships its
  documents under `/usr/share/doc/proxrest`, the CLI is `/usr/sbin/proxrest` with its fleecing helper at
  `/usr/lib/proxrest/fleecing`, and release assets are `proxrest.deb` plus `SHA256SUMS`. Installer, CLI help
  and operator-facing messages use the name throughout.
- Naming throughout: the Perl namespaces (`PVE::Storage::Custom::ResticPlugin`), the Proxmox storage type
  (`restic`) and credential locations are as they were, while snapshot tags, the manifest `application`
  value and the runtime paths (`/var/cache/proxrest`, `/run/proxrest`) use the `proxrest` name.
  Storage definitions, credentials, fleecing settings and repositories are untouched by an upgrade.
- The beta10 release assets must be published together with this installer change, so the quick-install
  command keeps finding a `proxrest.deb` release.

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
  and the `proxrest fleecing list|configure` commands are unchanged. `0.1.0~beta9` supersedes the
  unpublished `0.1.0~beta8` candidate, whose provider guard this removes.

## 0.1.0~beta8

- Stop asking the fleecing question inside the package installation. The `postinst` asked it as a debconf
  dialog at `high` priority, so it was displayed on any install that had a terminal — including the quick
  install, which is piped to `sh`. A dialog left unanswered when its terminal disappeared kept `apt-get`
  inside the transaction, holding `/var/lib/dpkg/lock-frontend`, so every later `apt-get` on the node waited
  behind it. The package now ships no debconf template and its `postinst` neither prompts nor talks to
  debconf. Fleecing is chosen afterwards, with no lock held: `install.sh` offers the eligible storages once
  the install has finished, and `proxrest fleecing list|configure <storage>` sets the node-wide default at
  any later time. `install.sh` honours `DEBIAN_FRONTEND=noninteractive` throughout — package install and
  fleecing question alike, even when a terminal exists — reports an already-effective fleecing setting
  instead of mistaking it for "no eligible storage", and refuses a latest-published package that predates
  the installer rather than installing a mismatched pair (the matching `0.1.0~beta9` package must be
  published before the updated quick-install flow is exposed).
- A VM backup whose effective fleecing settings do not enable a storage fails before any data is streamed:
  Proxmox enforces the effective settings itself (the node-wide default in `/etc/vzdump.conf`, set by hand
  or through Proxmox just as well as by `proxrest fleecing configure`, replaced wholesale by a per-job
  fleecing setting — the job's **Fleecing Storage**, or `--fleecing` on the CLI — when one is given), and
  the provider, which `backup_init` does not inform about job options, warns early with the commands that
  set a node-wide default and never rejects. Container backups are unaffected, since fleecing is a QEMU
  feature. (The provider-side guard this section described for `0.1.0~beta8` was removed again in
  `0.1.0~beta9` above, before `beta8` was published.)
- `proxrest fleecing configure` can now change an existing node-wide default: without `--yes` it refuses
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