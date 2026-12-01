# LXC backup benchmark (approach A, the TAR control)

Reproducible scenarios for the LXC backup path. Everything runs against a **disposable** PVE host
(`/etc/pve-restic-disposable` must exist; `tests/integration/lib.sh` refuses to run otherwise) using a dedicated,
initially empty restic storage. Live repositories are never touched.

## Files

| File | Runs on | Purpose |
|---|---|---|
| `bench-lxc.sh` | PVE host, as root | Builds the fixture in guest 9950, runs each scenario through `vzdump --mode snapshot`, records JSON lines |
| `bench-matrix.sh` | PVE host | A/B matrix: baseline vs sorted plugin, 3 repeats on fresh repositories, then cross-version restores |
| `make-variants.sh` | workstation | Builds the `baseline` and `sorted` plugin variants from a git ref |
| `run-remote.sh` | workstation | Copies the scripts to the host, starts the run detached, fetches `bench.jsonl` |
| `summarize.py` | workstation | Renders `lxc-benchmark.jsonl` as Markdown tables (results live outside the repo, see below) |

Reserved VMIDs: 9950 (benchmark guest), 9951 (restore target), 9952 (clone for L11). `lib.sh` only allows 9900–9999.

Raw results are project state, so they are kept **outside** the repository. Set `PROXREST_RESULTS` to the
project's top-level `docs/results` directory (default: four levels up from this file, i.e. `<project>/docs/results`).

## Procedure

```sh
# access: SSH key only (PVE_KEY, default ~/.ssh/pve-dev-bench). No password is used anywhere, and
# scripts refuse to run under shell tracing (bash -x / set -x) so arguments cannot be echoed.
# A/B matrix prerequisites: six empty storages rb-{baseline,sorted}-{1,2,3} (one repository each, same password),
# and the plugin variants built from a git ref:
#   tests/benchmarks/lxc/make-variants.sh HEAD /tmp/variants
VARIANTS=/tmp/variants tests/benchmarks/lxc/run-remote.sh push
tests/benchmarks/lxc/run-remote.sh start restic-bench            # one storage, all scenarios
tests/benchmarks/lxc/run-remote.sh matrix                        # A/B: baseline vs sorted, 3 repeats
tests/benchmarks/lxc/run-remote.sh status                        # poll
tests/benchmarks/lxc/run-remote.sh fetch "$PROXREST_RESULTS/lxc-benchmark.jsonl"
python3 tests/benchmarks/lxc/summarize.py
```

Scenarios run in sequence; the guest is recreated by L01. `L02w` is the warm-cache repeat of `L02`.

## Fixture (L01)

About 262 MiB logical, 222.4 MiB allocated, in `/fixture/bench`:

- `app/compressible.txt` (64 MiB, highly compressible text)
- `app/incompressible.bin` (64 MiB, deterministic AES-CTR output)
- `app/payload-10m.bin` (10 MiB, rewritten by L04)
- `db/records.db` (64 MiB, target of L10 and the L12 writer)
- `small/d00..d49` (5,000 × 2 KiB incompressible files)
- `meta/`: hardlink, symlink, FIFO, 50 MiB sparse file (40 MiB offset), setuid, mode 600, uid 1000 file,
  xattr, POSIX ACL

Deterministic inputs use fixed `openssl` keys so the payload is reproducible. L12 writes urandom data, so its
payload is not bit-reproducible.

## Measurements

Each `backup` line reports:

- `submitted_bytes`: restic restore-size of all snapshots this run created (the TAR stream and the
  config/component snapshots). This is the data handed to restic.
- `raw_growth`: change in `restic stats --mode raw-data` total_size. This is the unique data stored in packs.
- `disk_growth`: change in apparent size of the repository directory. This is the actual physical growth,
  including index, snapshot and tree objects.
- `wall_s`, `user_s`, `sys_s`, `peak_rss_kib`: `/usr/bin/time` around `vzdump`. `user_s`/`sys_s` include waited-for
  descendants (restic, tar). `peak_rss_kib` is the largest single process in the tree (`ru_maxrss`), not the sum.

`source` lines give logical (apparent) and allocated bytes of the fixture at snapshot time.

Not measured by this harness:

- **Source reads**: `tar` reads the whole stream, so the source read is the submitted TAR minus headers. Not counted
  separately.
- **Network bytes**: local repository only. The `network` field says so explicitly.
- **Verification duration, HTTP and append-only**: not in this run (see the spike report).
- **L15** (fresh-host restore): needs a second clean host.

## Restore checks (L13)

`restore_check` restores the recovery point of L01 and L10 into VMID 9951 with `pct restore --unprivileged 1`, takes
the same manifest (`meta`, `sums`, `xattr`, `acl`, `hardlinks`) and compares it with the manifest taken before the backup.
It then starts the container and reads a file.

## Limitations

- One sample per scenario (no median of three). The host has 1 vCPU and 3 GiB RAM, so each run is slow and
  low-variance results are not claimed.
- Fixture sizes are scaled down (262 MiB base, 256 MiB added in L05 instead of 1 GiB) because the dev host has about
  2.9 GiB free on `/` and 2.6 GiB on the repository mount.
