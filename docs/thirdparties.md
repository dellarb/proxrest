# Third-party components

ProxRest contains no third-party source code. Everything it uses is either part of the Perl core, supplied by Proxmox
VE, or installed separately by APT as a runtime dependency under its own licence.

## Runtime dependencies

| Component | Licence |
|---|---|
| Proxmox VE (`pve-manager`, `libpve-storage-perl`) | AGPL-3.0 |
| `restic` | BSD-2-Clause |
| `libnbd` (`libnbd-bin`) | LGPL-2.1-or-later |
| FUSE (`fuse3`) | LGPL-2.1-or-later |
| GNU `tar` | GPL-3.0-or-later |
| `qemu-img`, supplied by Proxmox VE | AGPL-3.0 (as part of Proxmox VE) |

The exact package names and minimum versions are the `Depends:` line in the package control data, which is the
authoritative list; it is not repeated here so the two cannot drift apart. Every remaining Perl module ProxRest loads
is either in Perl's core or provided by `libpve-storage-perl`.

## Licences in full

The authoritative licence text for each component ships with the component itself, in
`/usr/share/doc/<package>/copyright` on an installed system. The ProxRest package's own copyright file records ProxRest's licence and lists the runtime
dependencies without bundling them.

## ProxRest's own licence

ProxRest is licensed AGPL-3.0-or-later. The complete corresponding source is at
[github.com/dellarb/proxrest](https://github.com/dellarb/proxrest).
