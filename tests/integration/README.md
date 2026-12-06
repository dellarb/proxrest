# Integration harness (maintainers)

For offline verification, run `tests/run.sh`, `tests/selftest-runner.sh`, and
`tests/selftest-assertions.sh` from the repository root. For suite failures, read
`build/test-runs/latest/failures.txt` and the corresponding detail logs.

These scripts run only as root on a **disposable** Proxmox VE host marked with `/etc/pve-restic-disposable`.
They create and destroy guests, storages and repositories. Never run them on a production node.

Host-specific coordinates — repository endpoints, storage names, the backends the matrix drives — live in an
untracked `tests/integration/local.conf`, created by copying `local.conf.example`. Every key has a built-in
default equal to what the harness used before, so a checkout without one behaves unchanged. Credentials never go
in that file: repository passwords stay in `/etc/pve/priv/storage/<storage>.*-pw` on the host, where `restic_env`
reads them. `MATRIX_BACKENDS` selects which storages `run-all.sh` drives, so a qualification can target a single
endpoint; cases that need a mountable or deletable repository are then simply not covered, and the run must be
reported as the smaller scope it is.

* `run-all.sh` runs the whole matrix:
  `RESULTS=/root/results PROXREST_DEB=/root/pve-restic_<version>_all.deb bash tests/integration/run-all.sh`.
  Fixture baselines are validated before any backup or restore test starts. Each case appends one
  record (`PASS`, `FAIL`, `INFO`) to `$RESULTS/results.jsonl`; `INFO` is never a pass. `43-installer-fleecing.sh`
  reinstalls the package the host runs, so it is only run when `PROXREST_DEB` names the candidate's own `.deb`.
* Numbering leaves gaps on purpose (40, 41, 42, 45, 46, 50, 60, 70, 80…): a new case takes the next free number in
  its group rather than renumbering cases whose ids appear in earlier evidence.
* `98-catalogue-benchmark.sh` and `tests/benchmarks/catalogue/` measure inventory listing speed. They are
  benchmarks, not part of `run-all.sh`, and are run at each release qualification.
* `tests/gui/run-all.sh` drives the native web UI in a headless browser from this workstation
  (`PVE_URL`, `PVE_PASS`, a storage holding one VM and one CT point). It is a separate release-qualification step,
  kept out of `run-all.sh` so the matrix needs no browser and no UI password.
* `80-fresh-host.sh preflight|restore` drives the scripted clean-host recovery drill. Run `preflight` on a
  clean standalone node before attaching anything, attach the repository through the native Add Storage
  wizard (Playwright helper: `tests/gui/setup.js` with `FRESH_HOST=1`), then run `restore` in the same
  boot and with the same `RESULTS` directory. The repository location comes from `FRESH_REPO` in
  `local.conf`; credentials stay on the host. See the
  [operator procedure](../../docs/recovery.md#restore-on-a-replacement-host).
* Use only repositories you can afford to fill. Deletion and retention tests must target local or
  private REST repositories, never an append-only production repository.
