#!/usr/bin/env python3
# Summarise 97-performance-matrix.sh output. usage: 97-summarise.py <results-dir | perf-dir>
# Accepts either the results directory (then reads <dir>/perf) or the matrix directory itself (what SCALE
# produces, e.g. <dir>/perf-4g). Reads index.tsv and the per-step vzdump logs; prints a Markdown table of
# medians over repeats and writes summary.jsonl next to the index.
import json, re, statistics, sys
from pathlib import Path

arg = Path(sys.argv[1])
root = arg if (arg / "index.tsv").exists() else arg / "perf"
lines = [l.rstrip("\n") for l in (root / "index.tsv").read_text().splitlines() if l]
meta = {l[1:].split("\t", 1)[0]: l.split("\t", 1)[1]
        for l in lines if l.startswith("#") and "\t" in l}
rows = [l.split("\t") for l in lines if not l.startswith("#")]
DISK_MIB = int(meta.get("disk_mib", 0))
CHG_MIB = int(meta.get("chg_mib", 0))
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
    # A local directory can be measured directly; a remote repository is shared and append-only, so its
    # growth is unknown rather than zero.
    growth = int(after) - int(before) if ok and (int(after) or int(before)) else None
    rec = dict(mode=mode, backend=backend, rep=int(rep), step=name, ok=ok, wall_s=wall,
               source_bytes=src, new_data_bytes=new, verify_s=verify, repo_growth_bytes=growth)
    samples.setdefault((mode, backend, name), []).append(rec)

def med(vals):
    vals = [v for v in vals if v is not None]
    return statistics.median(vals) if vals else None

# Bytes the guest actually held, per step: the disk is reset to DISK_MIB of pseudo-random data before
# 'initial', left alone for 'unchanged', and CHG_MIB is rewritten in place for 'changed'. The plugin reads
# the whole virtual disk every time, so source_bytes is the disk size; dedupe and throughput are reported
# against the guest data (what was written), which is what the README describes.
WRITTEN = {"initial": DISK_MIB, "unchanged": DISK_MIB, "changed": DISK_MIB}

out = []
print("| verify | backend | step | runs ok | wall s (median) | guest data | disk read | new data added | dedupe % | repo growth | verify s (median) |")
print("|---|---|---|---|---|---|---|---|---|---|---|")
for key in sorted(samples, key=lambda k: (k[0], k[1], ["initial", "unchanged", "changed"].index(k[2]))):
    recs = samples[key]
    ok = [r for r in recs if r["ok"]]
    s = dict(mode=key[0], backend=key[1], step=key[2], runs=len(recs), ok=len(ok),
             wall_s=med([r["wall_s"] for r in ok]), source_bytes=med([r["source_bytes"] for r in ok]),
             new_data_bytes=med([r["new_data_bytes"] for r in ok]),
             repo_growth_bytes=med([r["repo_growth_bytes"] for r in ok]),
             verify_s=med([r["verify_s"] for r in ok]),
             guest_bytes=(WRITTEN.get(key[2], 0) << 20) or None)
    out.append(s)
    f = lambda v: "-" if v is None else (f"{v/2**20:.1f} MiB" if isinstance(v, (int, float)) and v > 4096 else str(v))
    # dedupe and throughput are against the guest data, not the virtual disk size: the plugin reads the
    # whole disk but only the written bytes are new-or-not data
    basis = s["guest_bytes"] or s["source_bytes"]
    dedupe = "-"
    if basis and s["new_data_bytes"] is not None:
        share = 100.0 * (1 - min(s["new_data_bytes"], basis) / basis)
        dedupe = f"{share:.0f}%"
    print(f"| {s['mode']} | {s['backend']} | {s['step']} | {s['ok']}/{s['runs']} | {s['wall_s']} | "
          f"{f(s['guest_bytes'])} | {f(s['source_bytes'])} | {f(s['new_data_bytes'])} | {dedupe} | "
          f"{f(s['repo_growth_bytes'])} | {s['verify_s']} |")
with open(root / "summary.jsonl", "w") as fh:
    for s in out:
        fh.write(json.dumps(s) + "\n")
