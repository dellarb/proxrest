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
