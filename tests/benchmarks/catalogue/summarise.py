#!/usr/bin/env python3
"""Turn bench.sh's results.tsv into the markdown tables used by docs/benchmarks.md.
usage: summarise.py results.tsv"""
import sys, statistics, collections
rows = collections.defaultdict(lambda: collections.defaultdict(list))
for line in open(sys.argv[1]):
    f = line.rstrip('\n').split('\t')
    if len(f) < 4: continue
    backend, points, mode, val = f[0], int(f[1]), f[2], f[3]
    try: rows[(backend, points)][mode].append(float(val))
    except ValueError: pass
def cell(d, m, fmt='%.1f'):
    return (fmt % statistics.median(d[m])) if d.get(m) else 'n/a'
print('| Backend | Points | Warm listing (s, median of 3) | Cold listing (s) | First-ever listing (s) | Prototype: 3 parallel dumps (s) | Prototype: one mount (s) |')
print('|---|---:|---:|---:|---:|---:|---:|')
for (b, n) in sorted(rows, key=lambda k: (['local', 'rest', 'rest-wan'].index(k[0]), k[1])):
    d = rows[(b, n)]
    print('| %s | %d | %s | %s | %s | %s | %s |' % (b, n, cell(d, 'native-warm', '%.2f'), cell(d, 'native-cold'),
          cell(d, 'native-cold-all'), cell(d, 'proto-parallel:3'), cell(d, 'proto-mount', '%.2f')))
