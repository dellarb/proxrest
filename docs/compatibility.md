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

The current package is `0.1.0~spike28`, `build/pve-restic_0.1.0~spike28_all.deb`, SHA-256 `0e48962741ca4b0b39c9a30e1e635850269b4f6a2b56e1581143a84e292242e5`. It was installed over spike27 on the disposable pve-dev host. Native local VM and LXC round trips passed with matching payloads; the VM booted, and the container started. PVE emitted its older storage API advisory.

The offline suite passed 42 cases and 148 assertions after the spike28 restore-read hardening. On the disposable host, the first spike28 full regression recorded 43 passes and 7 failure records. The firmware guest did not reach the serial login prompt after restore. The rate/compression and secret-notification tests used an unactivated disk path; they passed when rerun against the valid performance VM after adding an LVM activation and block-device guard. The compression fixture now fills the full disk. The network-drop test initially exposed cleanup-order and trap-state bugs; after fixing those, the backup failed without changing visible points and the retry added one point. A separate privileged-LXC test confirmed that PVE 9.3.1 refuses privileged restores from external backup-provider storage. The full suite has not been rerun after these test fixes, and the firmware boot timeout remains unresolved.

Recorded pve-dev evidence includes local, HTTP, append-only and pinned HTTPS round trips, package installation, failure injection, manual extraction, streaming and deduplication measurements. Most evidence is from a populated test host, not a clean recovery node.

## Open release verification items

- Phase 4 is not passed. The current full regression remains incomplete after test-fixture corrections; the firmware guest's post-restore serial login was not confirmed, and a clean second-host and version-matrix run remain outstanding.
- The fresh-host HTTPS recovery drill is blocked because the former `pve-dr` host is unavailable. The accessible pve-dev has existing fixtures and is not a clean host.
- The exact candidate package has not yet been installed and exercised on a clean replacement host.
- Only PVE 9.3.1 / Debian 13 / Restic 0.18.0 has current environment-level compatibility evidence. Other PVE, Restic and storage combinations are unvalidated.

Do not treat these gaps as passed. Before a public beta, rerun the complete regression with the candidate package, complete a clean-host recovery drill, and close the remaining Phase 4 checklist in the project-level progress report.

## Storage API advisory

PVE prints "Plugin ... is implementing an older storage API" because the plugin declares `api() = 14` and libpve-storage-perl 9.1.26 has `APIVER 17`. Plugins are accepted from `APIVER - APIAGE` (9 on 9.1.26) up to `APIVER`. On that host the only version gates in PVE's code that touch a plugin are at 10, 13 and 17. The one at 17 changes the volume type returned for guest volumes. This plugin provides no volumes, only backup-provider storage. The advisory is therefore cosmetic.

The plugin stays at 14 on purpose. A plugin that declares a newer API than the host's `APIVER` is rejected outright, and `APIVER` on libpve-storage-perl 9.1.24 (the minimum) was not verified. Raising it needs a test on every supported libpve-storage-perl. Re-evaluate when PVE raises `APIVER` past 22, which makes version 14 too old to load.
