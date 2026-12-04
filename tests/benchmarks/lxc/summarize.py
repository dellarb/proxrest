#!/usr/bin/env python3
"""Summarise results/lxc-benchmark.jsonl as Markdown.

Backup records are grouped by (implementation, scenario); numeric metrics are reported as the
median over repeats (rep field). Records without an implementation label (single runs) are
grouped under 'A-tar'. Only values present in the JSONL are printed; nothing is estimated.

usage: summarize.py [path/to/lxc-benchmark.jsonl]
"""
import json
import os
import statistics
import sys
from collections import defaultdict
from pathlib import Path

# Raw benchmark results are project state and are kept outside the repo, in the project's
# top-level docs/ directory. Pass the file explicitly, or point PROXREST_RESULTS at that directory.
_default = Path(os.environ.get("PROXREST_RESULTS",
                               Path(__file__).resolve().parents[4] / "docs" / "results"))
path = Path(sys.argv[1] if len(sys.argv) > 1 else _default / "lxc-benchmark.jsonl")
rows = [json.loads(line) for line in path.read_text().splitlines() if line.strip()]

SCEN_ORDER = ["L01", "L02", "L02w", "L03", "L04", "L05", "L06", "L07", "L08", "L09", "L10", "L11", "L12",
              "L15", "L16", "L17"]
METRICS = ["submitted_bytes", "raw_growth", "disk_growth", "wall_s", "user_s", "sys_s", "peak_rss_kib"]


def mib(n):
    return f"{n / 2**20:,.1f}"


def med(values):
    values = [v for v in values if v is not None]
    return statistics.median(values) if values else None


backups = [r for r in rows if r.get("kind") == "backup"]
groups = defaultdict(list)
for r in backups:
    groups[(r.get("impl", "A-tar"), r["scenario"])].append(r)
impls = sorted({k[0] for k in groups})

print("## Backup metrics (median over repeats)\n")
print("| Scenario | Implementation | n | Submitted (MiB) | Raw growth (MiB) | Wall (s) | User (s) | Sys (s) | Peak RSS (MiB) | rc ok |")
print("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|")
for scn in SCEN_ORDER:
    for impl in impls:
        g = groups.get((impl, scn))
        if not g:
            continue
        m = {k: med([r.get(k) for r in g]) for k in METRICS}
        rc_ok = sum(1 for r in g if r.get("vzdump_rc") == 0)
        print(f"| {scn} | {impl} | {len(g)} | {mib(m['submitted_bytes'])} | {mib(m['raw_growth'])} "
              f"| {m['wall_s']:.2f} | {m['user_s']:.2f} | {m['sys_s']:.2f} | {m['peak_rss_kib'] / 1024:.1f} "
              f"| {rc_ok}/{len(g)} |")

if len(impls) == 2:
    a, b = impls
    print(f"\n## Change, {b} vs {a} (median raw growth and wall time)\n")
    print("| Scenario | Raw growth (MiB) " + f"{a} → {b}" + " | Δ raw | Wall (s) " + f"{a} → {b}" + " | Δ wall |")
    print("|---|---|---:|---|---:|")
    for scn in SCEN_ORDER:
        ga, gb = groups.get((a, scn)), groups.get((b, scn))
        if not ga or not gb:
            continue
        ra, rb = med([r["raw_growth"] for r in ga]), med([r["raw_growth"] for r in gb])
        wa, wb = med([r["wall_s"] for r in ga]), med([r["wall_s"] for r in gb])
        dr = (rb - ra) / ra * 100 if ra else float("nan")
        dw = (wb - wa) / wa * 100 if wa else float("nan")
        print(f"| {scn} | {mib(ra)} → {mib(rb)} | {dr:+.0f}% | {wa:.2f} → {wb:.2f} | {dw:+.0f}% |")

print("\n## Source fixture, restores, interrupts and verification\n")
print("| Scenario | Kind | Result |")
print("|---|---|---|")
seen = set()
for r in rows:
    key = (r.get("kind"), r.get("scenario"), r.get("impl"), r.get("rep"), r.get("status"))
    if r.get("kind") == "source":
        if r["scenario"] in seen:
            continue
        seen.add(r["scenario"])
        print(f"| {r['scenario']} | source | logical {mib(r['source_logical_bytes'])} MiB, "
              f"allocated {mib(r['source_allocated_bytes'])} MiB |")
    elif r.get("kind") == "restore":
        print(f"| {r['scenario']} | restore ({r.get('impl', 'A-tar')} r{r.get('rep', '-')}) | "
              f"{r.get('status')}, {r.get('restore_s', '-')} s, differing: {r.get('fidelity_differs', '-')}, "
              f"starts: {r.get('starts', '-')} |")
    elif r.get("kind") == "interrupt":
        print(f"| {r['scenario']} | interrupt ({r.get('impl', 'A-tar')} r{r.get('rep', '-')}) | "
              f"snapshots {r['snapshots_before']} → {r['snapshots_after']}, "
              f"committed: {r['committed_after_interrupt']} |")
    elif r.get("kind") == "verify":
        print(f"| {r['scenario']} | verify | {r['result']} ({r['wall_s']} s) |")
