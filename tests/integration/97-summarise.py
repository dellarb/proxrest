#!/usr/bin/env python3
# Summarise 97-performance-matrix.sh output. usage: 97-summarise.py <results-dir>
# Reads <dir>/perf/index.tsv and the per-step vzdump logs; prints a Markdown table of medians
# over repeats and writes <dir>/perf/summary.jsonl. Times are wall-clock on a shared 1-vCPU host.
import json, re, statistics, sys
from pathlib import Path

root = Path(sys.argv[1]) / "perf"
rows = [l.rstrip("\n").split("\t") for l in (root / "index.tsv").read_text().splitlines() if l]
wall_re = re.compile(r"Finished Backup of VM \d+ \((\d+):(\d+):(\d+)\)")
comp_re = re.compile(r"component \S+?: (\d+) bytes, (\d+) new data added")
enh_re = re.compile(r"enhanced verification of \d+ components ok \((\d+)s\)")
bas_re = re.compile(r"basic component summary and inventory checks: ([\d.]+)s")

samples = {}
for tag, mode, backend, rep, name, before, after, rc, log in rows:
    lp = root / Path(log).name
    text = lp.read_text(errors="replace") if lp.exists() else ""
    ok = int(rc) == 0 and "Backup job finished successfully" in text
    w = wall_re.search(text)
    wall = int(w[1]) * 3600 + int(w[2]) * 60 + int(w[3]) if w else None
    comps = comp_re.findall(text)
    src = sum(int(b) for b, _ in comps) if comps else None
    new = sum(int(a) for _, a in comps) if comps else None
    m = enh_re.search(text) or bas_re.search(text)
    verify = float(m[1]) if m else None
    growth = int(after) - int(before) if ok else None
    rec = dict(mode=mode, backend=backend, rep=int(rep), step=name, ok=ok, wall_s=wall,
               source_bytes=src, new_data_bytes=new, verify_s=verify, repo_growth_bytes=growth)
    samples.setdefault((mode, backend, name), []).append(rec)

def med(vals):
    vals = [v for v in vals if v is not None]
    return statistics.median(vals) if vals else None

out = []
print("| verify | backend | step | runs ok | wall s (median) | source bytes | new data added | repo growth (median) | verify s (median) |")
print("|---|---|---|---|---|---|---|---|---|")
for key in sorted(samples, key=lambda k: (k[0], k[1], ["initial", "unchanged", "changed"].index(k[2]))):
    recs = samples[key]
    ok = [r for r in recs if r["ok"]]
    s = dict(mode=key[0], backend=key[1], step=key[2], runs=len(recs), ok=len(ok),
             wall_s=med([r["wall_s"] for r in ok]), source_bytes=med([r["source_bytes"] for r in ok]),
             new_data_bytes=med([r["new_data_bytes"] for r in ok]),
             repo_growth_bytes=med([r["repo_growth_bytes"] for r in ok]),
             verify_s=med([r["verify_s"] for r in ok]))
    out.append(s)
    f = lambda v: "-" if v is None else (f"{v/2**20:.1f} MiB" if isinstance(v, (int, float)) and v > 4096 else str(v))
    print(f"| {s['mode']} | {s['backend']} | {s['step']} | {s['ok']}/{s['runs']} | {s['wall_s']} | "
          f"{f(s['source_bytes'])} | {f(s['new_data_bytes'])} | {f(s['repo_growth_bytes'])} | {s['verify_s']} |")
with open(root / "summary.jsonl", "w") as fh:
    for s in out:
        fh.write(json.dumps(s) + "\n")
