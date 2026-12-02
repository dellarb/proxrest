# Proposed release notes: 0.1.0~beta3

This candidate provides a native Proxmox VE backup provider for QEMU VMs and unprivileged LXC containers, storing recovery points in ordinary Restic repositories. Configure storage through Datacenter → Storage → Add → Custom Plugins → Restic, and use native backup and restore workflows. Local and authenticated REST repositories are supported; HTTPS should be used on untrusted networks. A server must enforce append-only access independently.

The tested baseline is PVE 9.3.1 on Debian 13 with Restic 0.18.0. PVE 8.x and privileged LXC containers are unsupported; later versions have not been qualified. Read the [compatibility matrix](compatibility.md), [security model](security.md), and [recovery runbook](recovery.md) before testing. Repository writers can influence restored configuration, and shared-repository destructive maintenance requires an exclusive access window.

New since beta1: browsing a large inventory is fast thanks to a disposable validation cache, and the first listing of a large repository is now fast too because it validates through a single read-only restic mount (see [benchmarks](benchmarks.md) for measured numbers), certificate-pin handling and retention reporting were corrected, and the operator documentation ships in the package.

This is a proposed private candidate, not a public release. Release qualification is recorded in the project-level qualification report. No production durability claim is made.
