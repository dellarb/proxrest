# Changelog

## 0.1.0-beta.1 — candidate for qualification

- Native Proxmox VE storage configuration and backup/restore workflows for QEMU VMs and unprivileged LXC containers, using local or Restic REST repositories.
- Added compatibility, security, recovery and benchmark documentation, and a reproducible Debian package build.
- Privileged LXC backups are refused because PVE cannot natively restore them from external backup-provider storage.

This candidate has not completed release qualification. Consult the compatibility and security documentation and the project-level release qualification report before use.
