# Compatibility and verification status

## Supported by package metadata

| Component | Minimum / policy | Evidence |
|---|---|---|
| Proxmox VE | `pve-manager >= 9.3.1`, `libpve-storage-perl >= 9.1.24` | Package dependency floor. PVE 9.3.1 tested. |
| Debian | Debian 13 / Trixie through the supported PVE release | Tested on Debian 13.5. |
| Restic | `>= 0.18.0` | Debian Restic 0.18.0 tested. |
| Local filesystem repository | Mounted local filesystem | Native VM and LXC round trips recorded. |
| REST repository | HTTP and HTTPS; TLS certificate validation or configured fingerprint pin | HTTP, pinned HTTPS and append-only cases recorded on pve-dev. |
| Guest types | QEMU VM and LXC container | Both native backup and restore paths tested on PVE 9.3.1. |

PVE 8.x is unsupported. Later PVE versions are a policy target, not a verified compatibility claim. API compatibility warnings may be emitted by PVE even when the plugin works on the tested release.

## Current candidate verification

The `0.1.0~spike27` candidate package is `build/pve-restic_0.1.0~spike27_all.deb`, SHA-256 `a1c5f16e496afcba3539cfeb4a0a104bfee6512a27071a569d6808f269c8156e`. Two consecutive builds produced identical checksums using the builder's fixed `SOURCE_DATE_EPOCH`. The exact package installed as an upgrade on pve-dev. VM backup/restore passed with matching disks and a boot; LXC backup/restore passed with matching data, metadata, xattrs, ACLs and hardlinks and the container started. Both used the local test repository. PVE emitted its older storage API advisory.

At repository commit `542edfe`, the offline suite passed 42 cases and 148 assertions; runner self-test passed 69 checks. On the disposable host, the Phase 4 spike19 full regression recorded 47 passes and one failure. The firmware test passed when run alone after correcting its image path, but the full suite was not rerun. Therefore the previous full-regression result remains failed.

Recorded pve-dev evidence includes local, HTTP, append-only and pinned HTTPS round trips, failure injection, package lifecycle, manual extraction, streaming and deduplication measurements. The latest evidence predates this release candidate package build.

## Open release verification items

- Phase 4 is not passed. The full failure matrix has gaps, including the commit-response network loss test being offline-only and several host-loss, cross-host and privilege checks not rerun on current code.
- The fresh-host HTTPS recovery drill is blocked because the former `pve-dr` host is unavailable. The accessible pve-dev has existing fixtures and is not a clean host.
- The exact candidate package has not yet been installed and exercised on a clean replacement host.
- Only PVE 9.3.1 / Debian 13 / Restic 0.18.0 has current environment-level compatibility evidence. Other PVE, Restic and storage combinations are unvalidated.

Do not treat these gaps as passed. Before a public beta, rerun the complete regression with the candidate package, complete a clean-host recovery drill, and close the remaining Phase 4 checklist in the project-level progress report.
