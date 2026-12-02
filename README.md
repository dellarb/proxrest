# pve-restic

`pve-restic` is a native Proxmox VE custom storage plugin that stores VM and unprivileged LXC recovery points in ordinary Restic repositories. Backups are created by PVE's normal `vzdump` jobs and appear in the native Backups view. VM disks stream directly between PVE and Restic; the plugin does not stage full disk images on local storage.

The project is independent and is not affiliated with or endorsed by Proxmox or Restic. This is an unqualified release candidate for owner review, not a public release. See [known compatibility and verification limits](docs/compatibility.md) before relying on it.

## Requirements

- Proxmox VE with `pve-manager >= 9.3.1` and `libpve-storage-perl >= 9.1.24`.
- Debian Restic package `>= 0.18.0`, FUSE 3, `libnbd` and tar. The package declares these dependencies.
- A local filesystem repository or a Restic REST server. PVE VM backup jobs require Fleecing with a suitable local storage.
- Repository password and, for authenticated REST, endpoint credentials. Keep them in the native PVE storage configuration; do not put secrets in shell history.

Privileged LXC containers are unsupported and their backups are refused. The tested baseline is PVE 9.3.1 on Debian 13 with Restic 0.18.0. Later PVE releases are unvalidated; PVE 8.x is unsupported.

## Install and configure

Install the `.deb` on each PVE node that will use the storage:

```sh
apt install ./pve-restic_<version>_all.deb
```

Configure the storage entirely in the Proxmox web UI:

1. Go to **Datacenter → Storage → Add → Custom Plugins → Restic**.
2. Enter a storage ID, repository location, repository password, and REST username/password if needed.
3. Choose **initialize** only for an empty repository. Use **attach** for an existing one.
4. Enable **Append-only server** only when the REST server enforces append-only access.
5. For a local repository, set **Is Mountpoint** to the already-mounted filesystem path.
6. Add the storage. Proxmox checks the repository before saving it.

The **active** indicator for a REST storage only shows that the server accepted a TCP connection; it does not prove that credentials or the repository password are valid. Run `pve-restic status <storage>` for an authenticated check (see the [recovery runbook](docs/recovery.md#checking-repository-health)).

For a REST repository, use a Restic URL such as `rest:https://backup.example.net/repository`; configure the server CA or the storage's certificate fingerprint pin in the wizard. Do not disable TLS verification.

Create scheduled jobs at **Datacenter → Backup → Add**, select this storage, and enable Fleecing for VM jobs. Start with a small disposable VM and container and perform a restore before adding production guests.

## Operate and recover

Browse recovery points in the storage's native **Backups** view. Use **Browse namespace** to filter the list. The write namespace defaults to the source node name. Native retention applies to complete logical recovery points. Deletion, orphan cleanup and prune are unavailable for append-only storage.

Deleting recovery points is immediate for **Remove** and native retention, whereas `pve-restic cleanup` and `prune` preview by default; the [runbook](docs/recovery.md#which-operation-deletes-what) lists exactly what each operation does. Browsing a large inventory is accelerated by a disposable cache that can be deleted at any time.

The detailed [recovery runbook](docs/recovery.md) covers reconnecting a new host, native restore, stock-Restic extraction, repository maintenance, host-config export and limitations. The [repository format](docs/repository-format.md) documents the schema and manual extraction format.

Quick recovery on a replacement host:

1. Install the package and open **Datacenter → Storage → Add → Custom Plugins → Restic**.
2. Attach the existing repository with its repository password and REST access details or trusted certificate.
3. Browse the required namespace and restore the VM or container through the native PVE interface.
4. Check storage, bridges, identity and external mount mappings before starting the restored guest.

The repository and native Restic are sufficient for recovery; the original PVE storage configuration, plugin cache and source guest definitions are not required.

## Build and verify

Build a Debian package from this checkout (replace the version on each build; the build is reproducible, so identical sources and version give an identical checksum):

```sh
packaging/build-deb.sh 0.1.0~beta2
sha256sum build/pve-restic_0.1.0~beta2_all.deb
```

The package installs this README, the changelog and the operator documents (recovery runbook, repository format, security model, compatibility, benchmarks and release notes) under `/usr/share/doc/pve-restic/`.

To remove the plugin, first remove the Restic storage in **Datacenter → Storage**, then run `apt remove pve-restic` on each node. Package removal leaves repository data and PVE storage definitions or secret files untouched; export the connection details if needed before removal and remove stale storage definitions explicitly in the UI.

Run the offline suite from the repository root:

```sh
tests/run.sh
tests/selftest-runner.sh
tests/selftest-assertions.sh
```

The native integration harness runs only as root on the marked disposable PVE host:

```sh
RESULTS=/root/results bash tests/integration/run-all.sh
```

Read `build/test-runs/latest/failures.txt` and the corresponding detail logs after an offline test run; do not rerun solely to obtain more output. Integration setup and destructive-test safeguards are described in `tests/integration/` and the project-level runbook.

## Project documents

- [Compatibility and current verification status](docs/compatibility.md)
- [Security model and limitations](docs/security.md)
- [Performance measurements](docs/benchmarks.md)
- [Recovery runbook](docs/recovery.md)
- [Repository format](docs/repository-format.md)
- [Proposed release notes](docs/release-notes.md)
- [Changelog](CHANGELOG.md)
