#!/usr/bin/env python3
"""Summarise tests/results/lxc-benchmark.jsonl as Markdown tables (stdout).

usage: summarize.py [path/to/lxc-benchmark.jsonl]
Only prints what the JSONL contains; no estimates.
"""
import json
import sys
from pathlib import Path

path = Path(sys.argv[1] if len(sys.argv) > 1 else
            Path(__file__).resolve().parents[2] / "results" / "lxc-benchmark.jsonl")
rows = [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def mib(n):
    return "-" if n is None else f"{n / 2**20:,.1f}"


def num(n, fmt="{}"):
    return "-" if n is None else fmt.format(n)


backups = [r for r in rows if r.get("kind") == "backup"]
print("| Scenario | Cache | Submitted (MiB) | Raw repo growth (MiB) | Physical growth (MiB) | New snapshots | Wall (s) | User (s) | Sys (s) | Peak RSS (MiB) | rc |")
print("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
for r in backups:
    print(f"| {r['scenario']} | {r['cache']} | {mib(r.get('submitted_bytes'))} | {mib(r.get('raw_growth'))} "
          f"| {mib(r.get('disk_growth'))} | {num(r.get('new_snapshots'))} | {num(r.get('wall_s'))} "
          f"| {num(r.get('user_s'))} | {num(r.get('sys_s'))} | {num(r.get('peak_rss_kib', 0) / 1024, '{:.1f}')} "
          f"| {num(r.get('vzdump_rc'))} |")

print()
print("| Scenario | Kind | Status / result |")
print("|---|---|---|")
for r in rows:
    if r.get("kind") == "source":
        print(f"| {r['scenario']} | source | logical {mib(r['source_logical_bytes'])} MiB, allocated {mib(r['source_allocated_bytes'])} MiB |")
    elif r.get("kind") == "restore":
        print(f"| {r['scenario']} | restore | {r.get('status')} (restore {num(r.get('restore_s'))} s, "
              f"differing manifests: {r.get('fidelity_differs', '-')}, starts: {r.get('starts', '-')}) |")
    elif r.get("kind") == "interrupt":
        print(f"| {r['scenario']} | interrupt | snapshots {r['snapshots_before']} -> {r['snapshots_after']}, "
              f"committed: {r['committed_after_interrupt']} |")
