# proxrest

Proxmox VE storage plugin backing vzdump to restic repositories.

Committed documentation (product-facing):

* `docs/recovery.md` — fresh-host recovery and native PVE restore runbook
* `docs/repository-format.md` — repository schema, tags and manual extraction

Planning notes, progress logs, phase-gate reports, spike write-ups and screenshots are kept **outside** this
repository in the project's top-level `../docs/` directory, so they are not committed here.

## Supported versions

* Proxmox VE: the most recent stable release and later releases, from `pve-manager 9.3.1` and
  `libpve-storage-perl 9.1.24`. The package declares these as dependencies, so older PVE 9.x and all PVE 8.x
  releases are not supported.
* Tested: PVE 9.3.1 on Debian 13 with `libpve-storage-perl 9.1.26`.
* Restic: `0.18.0` or later (declared as a package dependency).

Later PVE releases are supported by policy but have not been tested; check the test results before relying on
them in production.

## Testing

| Suite | Where | Needs |
|---|---|---|
| Unit (`tests/unit/*.t`) | `tests/run.sh` | perl only; off-PVE stand-ins for `JSON`/`PVE::Tools` live in `tests/support/shim/` |
| Integration (`tests/integration/`) | `bash tests/integration/run-all.sh` **on the disposable PVE host** as root | `/etc/pve-restic-disposable`, `qm`/`pvesm`, fixtures from `01-fixtures.sh`; not run by `tests/run.sh` |

`tests/run.sh [filter]` runs the unit suite and prints a short summary. Everything else goes to a per-run folder
under `build/test-runs/<run-id>/` (gitignored, kept until pruned), `latest` links to the newest:

* `summary.txt` (also printed): PASS/FAIL/ERROR/CRASH counts, elapsed time, first failures, run path
* `failures.txt`: every failure with test id and `file:line`; a test that never reported is `ERROR` (with the
  engine's last frame), a whole-file load failure is `CRASH`; `COUNT MISMATCH` if records != declared tests
* `detail/<suite>/<test>.log`: that test's output and `note_t` diagnostics; `raw.log`: complete engine output
* `meta.txt`, `tests.txt` (per-test status), `history.tsv` (append-only ledger, also in the root of `build/test-runs/`)

**Never re-run to see more: read the run folder.** Flags: `--exact <id>`, `--last`, `--full <test>`,
`--prune --keep N`. Env: `PROXTEST_LOGS`, `PROXTEST_TIMEOUT` (seconds per test file, default 120).
`tests/selftest-runner.sh` verifies the runner offline against captured/synthetic logs.

Writing tests: `use ProxTest;` then `case 'literal-name' => sub { is($got, $want, 'msg'); note_t('detail') };`
(wraps Test::More; failures are reported at the caller's `file:line` with expected/got).
