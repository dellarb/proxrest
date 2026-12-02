# Compatibility and verification status

## Supported by package metadata

| Component | Minimum / policy | Evidence |
|---|---|---|
| Proxmox VE | `pve-manager >= 9.3.1`, `libpve-storage-perl >= 9.1.24` | Package dependency floor. PVE 9.3.1 tested. |
| Debian | Debian 13 / Trixie through the supported PVE release | Tested on Debian 13.5. |
| Restic | `>= 0.18.0` | Debian Restic 0.18.0 tested. |
| Local filesystem repository | Mounted local filesystem | Native VM and LXC round trips recorded. |
| REST repository | HTTP and HTTPS; TLS certificate validation or configured fingerprint pin | HTTP, pinned HTTPS and append-only cases recorded on the disposable PVE 9.3.1 test host. |
| Guest types | QEMU VM and unprivileged LXC container | Both native backup and restore paths tested on PVE 9.3.1. Privileged LXC backup is refused. |

PVE 8.x is unsupported. Later PVE versions are a policy target, not a verified compatibility claim. API compatibility warnings may be emitted by PVE even when the plugin works on the tested release.

## Current verification status

Previous builds have been tested on a disposable PVE 9.3.1 host, including local, HTTP, pinned HTTPS and append-only repositories. These results do not qualify a later package. The current release candidate requires a complete regression and a clean single-host cold recovery drill using the same package. See the project-level release qualification report for the exact build and results.

Only PVE 9.3.1 / Debian 13 / Restic 0.18.0 has environment-level evidence. Other PVE, Restic and storage combinations are unvalidated. Privileged LXC containers and PVE 8.x are unsupported.

## Storage API advisory

PVE prints "Plugin ... is implementing an older storage API" because the plugin declares `api() = 14` and libpve-storage-perl 9.1.26 has `APIVER 17`. Plugins are accepted from `APIVER - APIAGE` (9 on 9.1.26) up to `APIVER`. On that host the only version gates in PVE's code that touch a plugin are at 10, 13 and 17. The one at 17 changes the volume type returned for guest volumes. This plugin provides no volumes, only backup-provider storage. The advisory is therefore cosmetic.

The plugin stays at 14 on purpose. A plugin that declares a newer API than the host's `APIVER` is rejected outright, and `APIVER` on libpve-storage-perl 9.1.24 (the minimum) was not verified. Raising it needs a test on every supported libpve-storage-perl. Re-evaluate when PVE raises `APIVER` past 22, which makes version 14 too old to load.
