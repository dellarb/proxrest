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

This section separates **measured** results (what was run and what it printed) from **hypotheses** (explanations
that have not been tested). Raw data: `tests/benchmarks/catalogue/` holds the scripts; the result table comes from
`bench.sh` run on the disposable host.

### What the Backups view costs

Listing a storage's recovery points (`pvesm list`, which the native **Backups** view calls through the API)
asks restic for the snapshot list and then validates every recovery point by reading its manifest and its guest
configuration from the repository. Without a cache that is two `restic dump` invocations per point.

Since 0.1.0~beta2 a successful validation is remembered in a disposable per-point cache (see the
[security model](security.md#catalogue-validation-cache) and [recovery runbook](recovery.md#inventory-listing-speed)).
Membership is always read fresh from restic; restore, deletion and retention never use the cache.

### Method (measured)

- Host: disposable PVE 9.3.1, 3 vCPU, about 3.9 GiB RAM, Debian restic 0.18.0, a loop-mounted ext4 file for the
  local repository, a plain `restic-rest-server` on `127.0.0.1` for REST. The host also runs other services; there
  was no isolation from them.
- WAN simulation: `tc netem delay 25ms` on the loopback interface, which delays each direction, so about 50 ms
  round trip. It was applied to listings only, not while seeding.
- Recovery points: 10, 50, 100 and 300, seeded cumulatively into one repository per backend. Each is exactly the
  structure the provider publishes (a config snapshot, a small disk snapshot, a commit snapshot with manifest) but
  created by a script with tiny payloads (`seed-points.py`) because creating 460 real backups per backend would take
  hours. Listing cost does not depend on payload size, but these numbers do not include any effect of large real
  disks. Real native backups are used in the correctness tests (`99-validation-cache.sh`).
- **Cold** = the validation cache removed, restic's own metadata cache kept: this is the behaviour before the cache
  existed. **Warm** = the validation cache populated, median of 3 repeats. **First-ever** = both caches removed
  (measured up to 100 points only). Each cell is one run unless stated.

### Results (measured)

| Backend | Points | Warm listing (s, median of 3) | Cold listing (s) | First-ever listing (s) | 3 parallel dumps, prototype (s) | One restic mount, prototype (s) |
|---|---:|---:|---:|---:|---:|---:|
| local | 10 | 1.52 | 11.4 | 11.4 | 3.6 | 0.53 |
| local | 50 | 1.58 | 52.0 | 52.1 | 18.0 | 0.71 |
| local | 100 | 1.61 | 105.2 | 105.4 | 37.8 | 0.90 |
| local | 300 | 1.70 | 324.0 | n/a | 115.2 | 0.99 |
| REST | 10 | 1.53 | 11.7 | 11.7 | 3.7 | 0.54 |
| REST | 50 | 1.56 | 53.9 | 54.1 | 18.4 | 0.65 |
| REST | 100 | 1.57 | 104.0 | 104.4 | 36.6 | 0.73 |
| REST | 300 | 1.66 | 317.1 | n/a | 115.8 | 1.08 |
| REST, 25 ms each way | 10 | 2.11 | 20.8 | 20.8 | 6.0 | 1.94 |
| REST, 25 ms each way | 50 | 2.13 | 94.2 | 95.7 | 29.4 | 4.03 |
| REST, 25 ms each way | 100 | 2.16 | 182.0 | 190.1 | 58.5 | 6.69 |
| REST, 25 ms each way | 300 | 2.31 | 590.7 | n/a | 191.2 | 17.17 |

What the table shows:

- **Warm listings meet the target.** 300 points list in 1.7 s locally, 1.7 s over a LAN REST server and 2.3 s with a
  50 ms round trip, against a goal of under 5 s. The growth is about 0.6 to 0.7 ms per additional point.
- **Cold listings are unchanged by the cache and unacceptable on their own.** About 1.05 s per point on a local or
  LAN repository (324 s for 300 points) and about 2.0 s per point at 50 ms round trip (591 s). Removing restic's own
  cache as well made no measurable difference (11.4 s against 11.4 s at 10 points, 105.4 s against 105.2 s at 100).
- **Local and REST repositories behave the same at LAN speed** (within about 3 %). Only latency separates them.
- Measured single-command costs on a 10-point local repository: each of `restic cat config`, `restic snapshots` and
  `restic dump` takes about 0.5 s wall time, almost all of it CPU (0.47 s user).
- Restic invocations per listing (counted with `strace` in `99-validation-cache.sh`): warm = one `snapshots` and one
  `cat config`, no `dump`; cold = those plus two `dump` per point.
- The previous (pre-cache) measurements of roughly 1 s per point (11.0 s, 51.1 s and 102.2 s for 10, 50 and 100
  points on a local repository) are reproduced by the cold column. The earlier statement that local and REST
  performance were measured identical was based on a single local series and was premature; the REST and
  simulated-WAN series above are the actual measurements.

### Cold-cache acceleration: investigation (prototypes, not shipped)

`batch-read.py` reads the same two files for every point outside the plugin, so only the read mechanism differs:

| Mechanism | 100 points, local | 300 points, local | 300 points, REST 25 ms each way |
|---|---:|---:|---:|
| One `restic dump` per file (what the plugin does) | 104.6 s | not run | not run |
| Three concurrent `restic dump` processes | 37.8 s | 115.2 s | 191.2 s |
| One `restic mount`, then file reads | 0.90 s | 0.99 s | 17.17 s |

Measured: the serial prototype reproduces the plugin's cost, so the validation logic itself is not the bottleneck;
three concurrent processes give about 2.8 times the speed, which is all that three vCPUs allow; a single mount
serves every file in about a second on a LAN, over 100 times faster than serial reads, and about 35 times faster
at 50 ms round trip.

Hypotheses (not tested): the per-invocation cost is dominated by opening the repository (key derivation and index
load), which one mount pays once; mount latency over a WAN grows because blob reads are still sequential round
trips. Not evaluated: running a FUSE mount inside the PVE daemon's request, its failure modes (a killed worker could
leave a mount behind), short-snapshot-ID collisions under `ids/`, and behaviour where FUSE is unavailable. **The mount
approach was not implemented.** It is the evident next step if the cold case matters, and it needs owner approval
because it adds process and mount lifecycle management to the listing path.

### The native web UI (measured in a real browser)

Playwright/Chromium against the PVE web UI, 300 recovery points in a local repository
(`tests/gui/inventory-timing.js`; raw logs `gui-warm.log` and `gui-cold-attempts.log` are kept with the qualification evidence):

| Case | Result |
|---|---|
| Warm cache: Backups view of 300 points | storage content request 1.18 to 1.19 s, first row visible 1.48 to 1.50 s, search over the loaded rows 76 to 85 ms, sort 76 to 86 ms (3 runs) |
| Cold cache: first attempt | **The browser abandons the request after 30 s** (`net::ERR_ABORTED`) and the grid stays empty. |
| Cold cache: following attempts | The server keeps validating after the browser gives up, and every validated point is stored. Entries after successive 30 s attempts: 27, 58, 88, 120, 147, 175, 202, 230, 258, 285, 300. The 11th attempt showed all 300 rows. |

So browsing is responsive once warm, but a large repository that has never been listed on this node (a fresh
attach, or the cache directory deleted) needs repeated reloads of the Backups view: about 27 points per 30 s attempt
at 1 s per point. Before the cache existed such a listing never completed in the web UI at all, because no progress
survived the abort. Warm the cache once from a terminal instead: `pve-restic list <storage> --cached > /dev/null`
runs to completion without the browser's 30 s limit (about 324 s for 300 points on this host).

### One unvalidatable point (measured earlier, unchanged)

One point that cannot be validated is reported as rejected and the rest stay listed; a single damaged point cannot
block the inventory. Rejections and transient read failures are never cached. This is covered by unit tests
(`rejections-and-transient-failures-are-never-cached`) and by the native test `99-validation-cache.sh`.

### Not re-measured

CPU time and peak memory of the listing were measured before the cache (about 114 to 116 MiB peak RSS and CPU time
equal to wall time) and were not repeated. Large real disks, repositories on spinning disks and slower or
loss-prone links were not tested.
