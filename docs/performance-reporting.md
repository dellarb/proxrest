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

## Where this applies

The README's [performance section](../README.md#performance) follows these rules, as do
[the testing guide](testing.md) and any release note, changelog entry or report that quotes a figure.
