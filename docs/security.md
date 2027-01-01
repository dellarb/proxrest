# Security

What ProxRest trusts, what it protects, and what it cannot protect you from. It is deliberately short: the procedure
for recovery and maintenance is in [Recovery](recovery.md), and the tests behind these statements are in [Testing
assurance](testing.md).

## What ProxRest trusts

| Component | What it can do |
|---|---|
| **The Proxmox node** | Runs as root and holds the repository password. A compromised node can read and write every backup that node can reach. |
| **The REST endpoint** | Serves the repository. A malicious operator can withhold, corrupt or replace data, and ProxRest cannot detect a server that answers consistently with what it fabricates. |
| **The repository password** | Decrypts every guest in that repository and permits writing new recovery points. Anyone holding it can make a point that looks genuine. |
| **Other writers** | Every host and job sharing a repository is equally trusted. There is no per-writer isolation inside one repository. |

The practical consequence: **a single repository is a single trust domain.** If two hosts, teams or tenants must not be
able to read or forge each other's backups, give them separate repositories and separate passwords. Treat guest
configuration restored from a shared repository as trusted only when you trust every writer to it.

## Append-only: what it does and does not do

Append-only storage is a real safeguard — deletion, retention pruning and orphan cleanup are refused at the plugin
level, and the server should enforce append-only independently of ProxRest.

It is not ransomware protection on its own. Do not assume a UI toggle creates one:

- An append-only repository still accepts new snapshots from anyone with the password, including an attacker, and
  those snapshots are indistinguishable from legitimate ones.
- Retention decisions read timestamps and snapshot metadata that a writer controls. A hostile writer can influence what
  a retention policy keeps — or deletes — by setting them.
- ProxRest refuses destructive maintenance through the plugin, but it cannot vouch for what a different client with the
  same credentials does to the repository.

With a retention policy on a storage that may delete, the Proxmox node itself removes old recovery points and prunes
the repository. If backup clients must not be able to delete, use an append-only server and run retention and prune
from a trusted maintenance machine.

## Credentials

| What | Where it lives |
|---|---|
| Repository password, REST username and password | `/etc/pve/priv/storage/`, root-only, mode `0600`, created exclusively |
| Certificate pin, where one is configured | `/etc/pve/priv/storage/`, mode `0600`; the pin fails closed if the certificate is missing or replaced |
| Ephemeral mount and working files | A private `0700` directory under `/run/proxrest`, torn down after use |

ProxRest never inherits a `RESTIC_PASSWORD` from the environment, never passes credentials on a command line, and keeps
them out of task logs, notification bodies and exported reports. A recovery export omits secrets unless you explicitly
ask for them, and the file it writes is mode `0600`.

Host-configuration capture is limited to an explicit inclusion list. Proxmox secrets and key material — `/etc/pve/priv`,
node SSL keys — are excluded. Review an export before applying it to a replacement host.

## Known limits

- **No encryption of its own.** ProxRest relies on Restic's encryption. If the repository password is weak or leaked,
  the backups are readable.
- **No per-tenant or per-host cryptographic isolation.** Isolation comes from separate repositories, not from ProxRest.
- **No defence against a compromised node.** A root-level compromise on the backup host means the password is available
  to the attacker.
- **No defence against a malicious REST operator** beyond HTTPS verification and certificate pinning.
- **TLS is verified by default.** An unpinned certificate is refused and the observed fingerprint is printed so it can
  be pinned deliberately.

## Where to look next

- [Recovery](recovery.md) — restore, repository health, retention and deletion, shared repositories.
- [Testing assurance](testing.md) — the checks that exercise each statement above.
- [Third-party components](thirdparties.md) — what ProxRest depends on and under which licences.
