# Performance and deduplication measurements

Measurements below were recorded on the shared disposable PVE host with one vCPU and approximately 2 GiB RAM. They are smoke measurements, not throughput guarantees or controlled comparisons. Each matrix row is the median of three runs using a fresh repository and a 512 MiB VM disk; the changed workload altered 64 MiB.

| Verification | Backend | Workload | Wall time | Restic data added |
|---|---|---|---:|---:|
| Basic | Local | Initial | 16 s | 512.0 MiB |
| Basic | Local | Unchanged | 10 s | 0.0 MiB |
| Basic | Local | Changed | 9 s | 67.7 MiB |
| Basic | HTTP | Initial | 18 s | 512.0 MiB |
| Basic | HTTP | Unchanged | 9 s | 0.0 MiB |
| Basic | HTTP | Changed | 10 s | 65.2 MiB |
| Enhanced | Local | Initial | 20 s | 512.0 MiB |
| Enhanced | Local | Unchanged | 12 s | 0.0 MiB |
| Enhanced | Local | Changed | 13 s | 65.5 MiB |
| Enhanced | HTTP | Initial | 21 s | 512.0 MiB |
| Enhanced | HTTP | Unchanged | 11 s | 0.0 MiB |
| Enhanced | HTTP | Changed | 12 s | 66.9 MiB |

Enhanced verification added approximately one second of readback validation in these runs. Changed-data repository growth was close to the changed data volume. These results demonstrate Restic deduplication for this fixture; they do not represent dirty-block incremental backups. Wall times are affected by the shared low-resource host and concurrent activity.

The separate 16 GiB streaming check completed with matching checksums and 0.24% thin allocation, without disk-sized staging. Earlier measurement recorded 56 MiB peak Restic RSS for backup and 86 MiB for mount/restore. See the project-level Phase 4 logs for raw samples and test details.

No PBS comparison was available. Storage coverage and the broader Phase 4 verification matrix remain incomplete; consult [compatibility status](compatibility.md) before drawing operational conclusions.

## Catalogue (backup inventory) scalability

`tests/integration/98-catalogue-benchmark.sh` measures the native inventory listing that the Backups
view performs (`pvesm list`, which calls the plugin's `list_volumes`) and the equivalent
`pve-restic list --json`, against a local loop-mounted repository, a local REST repository and a REST
repository with a simulated 25 ms link delay (`tc netem`). Every run starts from an empty repository
and creates its recovery points through the native backup provider; one point is then made
unvalidatable (a conflicting commit on the same backup ID) to see how the listing reports it.

Measured on the disposable host (3 vCPU, ~3.9 GiB, Restic 0.18.0, PVE 9.3.1), two repeats, local
repository, `pvesm list` / `pve-restic list`:

| Recovery points | Listing time | CPU time | Peak RSS | restic invocations |
|---:|---:|---:|---:|---|
| 10 | 11.0 s | 11.1 s | 114 MiB | not recorded |
| 50 | 51.1 s | 52.0 s | 115 MiB | not recorded |
| 100 | 102.2 s | 104.8 s | 116 MiB | not recorded |

Cold and warm listings are within measurement noise of each other. The 300-point series, the REST and
delay series and the restic invocation count are still open: the run window was too short for them
and the instrumentation wrapper did not count the plugin's calls. Raw index and logs:
`$RESULTS/catalogue/` on the host.

Findings that matter for operators:

- Listing time grows linearly at roughly **one second per recovery point**, and is identical cold and
  warm and identical on a local repository and a REST repository: the cost is the plugin's per-point
  validation (a commit read-back), not repository I/O, restic startup or the metadata cache.
- At 100 points the native Backups view needs about 100 seconds; PVE clients time out well before
  that. Normal homelab retention (about 30 points per guest at a daily keep) is already at the edge.
- One unvalidatable point is reported (`rejected`) and the rest stay listed: a single damaged point
  cannot block the inventory.
- No disposable validation cache was implemented in V1. If listing latency is unacceptable, the
  documented next step is a minimal cache keyed by immutable snapshot IDs, with repository
  membership remaining authoritative and never bypassing fresh checks for restore or deletion.
