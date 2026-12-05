# Reporting performance and deduplication

How ProxRest measures and states deduplication, for anyone writing a benchmark, a report, a changelog entry or a
message about this project. The rules are binding: a figure that does not follow them is not a ProxRest figure.

## Definition

**Dedupe is deduplication efficiency, reported from 0% to 100%.**

- **100%** — every byte that could be deduplicated was already in the repository.
- **0%** — none of the deduplicable data was found in the repository.
- **New data** — bytes the repository has never held — counts neither for nor against dedupe, and always gets its own
  column.

For one backup step that rewrote `R` bytes and stored `S` bytes to the repository, of which `N` were genuinely new:

```
dedupe = 1 - (S - N) / (R - N)
```

When `R - N` is zero the step has nothing to deduplicate. Report it as **—**, never as a percentage.

## Terms and columns

| Term | Means |
|---|---|
| **Guest data** | The guest's virtual disk or filesystem size — what was read, not what was stored |
| **Stored** | Bytes the backup actually added to the repository |
| **New data** | Bytes of those that the repository had never held before |
| **Dedupe** | Deduplication efficiency over the data the step had to consider (the definition above) |
| **Time** | Wall-clock seconds for the backup, excluding verification, which is reported separately |
| **Repository growth** | Change in repository size on disk, where the backend allows measuring it |

Worked example. An 8 GiB guest with 4 GiB of its disk rewritten stores 2318 MiB, and every one of those bytes is
content the guest never held before: `R = 4096 MiB`, `S = 2318 MiB`, `N = 2318 MiB`. All of the rewritten data was
new, so `R - N = 0` and the step has nothing to deduplicate — it is reported as **—** with 2318 MiB under New data,
not as 0%. When the same step also rewrites content the guest already holds, `N` is smaller than `R`, the difference
is scored, and Stored and New data are published beside the percentage so the reader can see which case they have.

## Rules for figures

1. **Never measure against the whole guest or the whole repository.** The denominator is the bytes this step rewrote,
   minus the bytes that were new. A 64 MiB change is scored out of 64 MiB, not out of a 512 MiB disk.
2. **New data never lowers a score.** If a backup stores 4 GiB of genuinely fresh content, dedupe is not applicable to
   that step, not 0%. Report — and show the 4 GiB under **New data**.
3. **Unchanged data never raises a score.** Data that was neither rewritten nor re-stored is not a deduplication win
   and appears on neither side of the formula.
4. **— means not applicable.** Use it only where there is no earlier state to deduplicate against (a first backup) or
   no deduplicable data (all-new content). Never use it in place of a measured 0%.
5. **Always publish Stored and New data next to the percentage.** A percentage alone hides the actual cost; a reader
   must be able to see the megabytes.
6. **State the denominator wherever a percentage appears.** It means "of the data this step had to consider". If a
   comparison mixes different denominators, say so explicitly.
7. **Do not re-score figures from earlier releases.** Older reports computed dedupe against the whole disk. Do not
   silently restate them; omit them or label them as superseded.

## Rules for the workload

A score is only as meaningful as the data that produced it.

8. **A change must contain data the repository already holds.** A benchmark that rewrites with fresh random data has
   nothing to deduplicate, so no dedupe score from it means anything. Changes must model real guest behaviour:
   rewriting existing content, editing in place, shifting blocks, appending to logs.
9. **Include some genuinely new data** — currently about 20% of the changed region — so a score shows that restic
   separates new from existing content, instead of demonstrating a trivially perfect 100%.
10. **Do not compare scores across workloads as if they measured the same thing.** A solid-disk change and a
    realistic-filesystem change answer different questions.
11. **Isolate every run.** A score is valid only when the run started from a fresh baseline with no data shared from
    another run. Reused filenames or a reused data seed make a later run deduplicate against an earlier one and
    silently inflate the result.

## Checks before publishing

12. A change that is almost entirely existing content must score **near 100%**.
13. A delete, rename or permission-only change must score **near 100%** with near-zero Stored.
14. Adding a file the repository has never seen must show **—**, with Stored ≈ New data ≈ the file size.
15. If a check fails, report the failure and stop. Do not adjust the formula to make the number look right.

## Wording

16. Say **dedupe** or **deduplication efficiency**. Do not call it "savings" or "compression"; restic compression is a
    separate effect and would need its own figures.
17. Never write "87% dedupe" for a change whose data was all new. Write "new data, stored in full".
18. Timings and dedupe answer different questions. Keep them in separate columns and never imply one from the other.

## Where the figures come from

| Measurement | Harness | Raw output (project archive, never in the package) |
|---|---|---|
| VM steps: first, unchanged, changed | `tests/integration/97-performance-matrix.sh` | per-run logs, `index.tsv`, `summary.md` |
| Container change scenarios | `tests/benchmarks/lxc/bench-lxc.sh` | `lxc-benchmark.jsonl` |
| Inventory listing times | `tests/integration/98-catalogue-benchmark.sh`, `tests/benchmarks/catalogue/` | catalogue result directories |

A figure published in the README or this document is always a median of repeats taken from those files; the raw
logs stay in the project's evidence archive so a figure can be re-derived without re-running the benchmark.

## Checks in force

The workload rules above are not aspirational — these are the measured behaviours they were set from:

- A mixed-filesystem first backup deduplicates 24% against itself (unused blocks read as zeros, shared database page
  structure), which is why a first-backup score is published with New data rather than assumed to be 0%.
- An unchanged repeat stores under 1 MiB of a multi-gigabyte guest and scores 100%.
- A change built from genuinely new content reports **—** with Stored ≈ New data ≈ the change size, rather than a low
  percentage.
- Deleting, renaming and re-permissioning files stays near 100% with near-zero Stored.

## Figures that are not published

- **Changes rewritten with fresh random data.** Those rows have nothing to deduplicate (rules 8 and 9), so they carry
  no score. Their times and stored sizes are still reported, labelled as all-new content, because they show the cost
  of storing genuinely new data in full — this is the case for the solid-disk VM changes and for the container
  rewrite and file-addition scenarios.
- **Container metadata-only changes.** A container is archived as a tar stream, so changing an inode's permissions or
  an xattr changes a header in the middle of the stream. The bytes are new and they shift what follows, so the step is
  reported with its Stored and New data and **—** for dedupe rather than a score that would mostly measure the
  archive layout.
- **Multi-gigabyte container additions.** A 1 GiB and a 4 GiB addition need a container filesystem larger than the
  test host's root filesystem allows. They are left out — not shown as 0% and not estimated — until a host with room
  for them is used.

## Where this applies

The README's [performance section](../README.md#performance) follows these rules, as do
[the testing assurance summary](testing.md) and any release note, changelog entry or report that quotes a figure.
