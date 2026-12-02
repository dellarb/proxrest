# Proposed release notes: 0.1.0-beta.1

This candidate provides a native Proxmox VE backup provider for QEMU VMs and unprivileged LXC containers, storing recovery points in ordinary Restic repositories. Configure storage through Datacenter → Storage → Add → Custom Plugins → Restic, and use native backup and restore workflows. Local and authenticated REST repositories are supported; HTTPS should be used on untrusted networks. A server must enforce append-only access independently.

The tested baseline is PVE 9.3.1 on Debian 13 with Restic 0.18.0. PVE 8.x and privileged LXC containers are unsupported; later versions have not been qualified. Read the [compatibility matrix](compatibility.md), [security model](security.md), and [recovery runbook](recovery.md) before testing. Repository writers can influence restored configuration, and shared-repository destructive maintenance requires an exclusive access window.

This is a proposed private candidate, not a public release. The final GUI restore, clean single-host cold-recovery drill and other release gates remain incomplete; see the project-level release qualification report. No production durability claim is made.
