#!/usr/bin/env python3
"""Summarise the catalogue benchmark index written by 98-catalogue-benchmark.sh.

Index lines (tab separated):
  <tag>\t<wall_s>\t<restic_calls>\t<cmd=n ...>\t<caller_cpu_s>\t<caller_rss_kb>\t<restic_s>\t<restic_rss_kb>
  <tag>\tbroken-points\tlisted=<n>\trejected=<n>
"""
import statistics
import sys
from collections import defaultdict

FIELDS = ("wall_s", "restic_calls", "cpu_s", "rss_mb", "restic_s", "restic_rss_mb")


def load(path):
    rows, broken = [], []
    with open(path) as fh:
        for line in fh:
            parts = line.rstrip("\n").split("\t")
            if len(parts) < 2:
                continue
            if parts[1] == "broken-points":
                broken.append((parts[0], parts[2], parts[3]))
                continue
            if len(parts) < 8:
                continue
            tag, wall, calls, bycmd, cpu, rss, restic_s, restic_rss = parts[:8]
            rows.append({
                "tag": tag, "wall_s": float(wall), "restic_calls": int(calls),
                "by_cmd": bycmd.strip(), "cpu_s": float(cpu), "rss_mb": round(int(rss) / 1024, 1),
                "restic_s": float(restic_s), "restic_rss_mb": round(int(restic_rss) / 1024, 1),
            })
    return rows, broken


def series(tag):
    # <kind>[-wan]-<size>-r<rep>-<cold|warm>-<command>
    parts = tag.split("-")
    if "wan" in parts:
        kind = "rest-wan"
        rest = parts[2:]
    else:
        kind = parts[0]
        rest = parts[1:]
    size = rest[0]
    cache = rest[2] if len(rest) > 2 else "?"
    command = rest[3] if len(rest) > 3 else "?"
    return kind, int(size), cache, command


def main(path):
    rows, broken = load(path)
    groups = defaultdict(list)
    for row in rows:
        groups[series(row["tag"])].append(row)

    print("Catalogue listing benchmark (median of repeats unless stated)")
    print()
    header = ("backend", "points", "cache", "command", "wall s", "restic calls", "cpu s",
              "peak RSS MiB", "restic s", "restic peak RSS MiB")
    print("| " + " | ".join(header) + " |")
    print("|" + "|".join(["---"] * len(header)) + "|")
    for key in sorted(groups, key=lambda k: (k[0], k[1], k[2], k[3])):
        kind, size, cache, command = key
        values = groups[key]
        med = {}
        for f in FIELDS:
            med[f] = statistics.median([v[f] for v in values])
        calls = sorted({v["by_cmd"].strip() for v in values if v["by_cmd"].strip()})[0] if any(v["by_cmd"].strip() for v in values) else ""
        print("| %s | %d | %s | %s | %.2f | %d (%s) | %.2f | %.1f | %.2f | %.1f |" % (
            kind, size, cache, command, med["wall_s"], int(med["restic_calls"]),
            calls or "-", med["cpu_s"], med["rss_mb"], med["restic_s"], med["restic_rss_mb"]))

    if broken:
        print()
        print("Behaviour with one recovery point that cannot be validated:")
        for tag, listed, rejected in broken:
            print("- %s: %s, %s (the point is reported as rejected, not listed)" % (tag, listed, rejected))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: 98-summarise.py <index.tsv>")
    main(sys.argv[1])
