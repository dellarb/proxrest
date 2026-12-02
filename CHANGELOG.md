# Changelog

Package versions use Debian notation (`0.1.0~beta3`); the same string appears in the package, the manifest `provider_version` field, this changelog and the release notes.

## 0.1.0~beta3 — candidate for qualification

- Cold catalogue discovery is now usable in the native web UI: when several recovery points need validation, one read-only `restic mount` serves all manifest and guest-configuration reads (with a few concurrent helper readers and 16 REST connections for read-only catalogue commands), instead of two `restic dump` processes per point. The validation rules are unchanged, and any mount problem falls back to `restic dump` per file, so a rejection is never decided from a mount fault. Only inventory browsing uses it; restore, deletion and retention validate exactly as before. The mount is private (root-only directory under `/run/pve-restic`) and is removed on success, failure, cancellation and timeout; leftovers of a killed worker are swept by the next listing.

## 0.1.0~beta2 — earlier candidate

- Added a disposable catalogue validation cache: routine inventory listing no longer re-reads every recovery point's manifest and guest configuration. One root-only JSON file per validated point under `/var/cache/pve-restic/<storage>/catalogue/`, keyed by repository ID, validation schema version, commit snapshot ID and exact component snapshot IDs. The repository stays authoritative for membership; restore, deletion and retention never use the cache; losing it only slows the next listing. `pve-restic list --cached` browses like the web UI.
- Certificate fingerprint trust now survives ordinary storage edits, supports verified rotation, fails closed when trust material is missing or mismatched, keeps the working pin if a rotation fails, and is included in recovery exports.
- Native retention and `forget` report truthful outcomes (deleted, partial, preserved, uncertain); unsuccessful deletion is never counted as pruning.
- Integration assertions are explicit and self-tested; fixture baselines are validated before backup and restore tests.
- Operator documentation (runbook, repository format, security model, compatibility, benchmarks, release notes) is bundled in the package; lab-specific references were removed; destructive operations, repository-health checks and the shared-writer trust boundary are documented.

## 0.1.0~beta1 — earlier candidate

- Native Proxmox VE storage configuration and backup/restore workflows for QEMU VMs and unprivileged LXC containers, using local or Restic REST repositories.
- Added compatibility, security, recovery and benchmark documentation, and a reproducible Debian package build.
- Privileged LXC backups are refused because PVE cannot natively restore them from external backup-provider storage.
