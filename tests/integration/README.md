# Integration harness (maintainers)

For offline verification, run `tests/run.sh`, `tests/selftest-runner.sh`, and
`tests/selftest-assertions.sh` from the repository root. For suite failures, read
`build/test-runs/latest/failures.txt` and the corresponding detail logs.

These scripts run only as root on a **disposable** Proxmox VE host marked with `/etc/pve-restic-disposable`.
They create and destroy guests, storages and repositories. Never run them on a production node.

* `run-all.sh` runs the whole matrix: `RESULTS=/root/results bash tests/integration/run-all.sh`.
  Fixture baselines are validated before any backup or restore test starts. Each case appends one
  record (`PASS`, `FAIL`, `INFO`) to `$RESULTS/results.jsonl`.
* `98-catalogue-benchmark.sh` and `tests/benchmarks/catalogue/` measure inventory listing speed.
* `80-fresh-host.sh preflight|restore` drives the scripted clean-host recovery drill. Run `preflight` on a
  clean standalone node before attaching anything, attach the repository through the native Add Storage
  wizard (Playwright helper: `tests/gui/setup.js` with `FRESH_HOST=1`), then run `restore` in the same
  boot and with the same `RESULTS` directory. Repository location and credentials are supplied through the
  environment or the harness's local, untracked configuration; they are never stored in this repository.
  See the [operator procedure](../../docs/recovery.md#restore-on-a-replacement-host).
* Use only repositories you can afford to fill. Deletion and retention tests must target local or
  private REST repositories, never an append-only production repository.
