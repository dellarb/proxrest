# Changelog

## Unreleased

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
