#!/usr/bin/env python3
"""Prototype cold-cache read-back strategies, measured OUTSIDE the plugin.

Reads /manifest.json of every commit snapshot and the guest config of every config snapshot (the two
reads the plugin's per-point validation makes) using one of:
  serial      one `restic dump` per file (what the plugin does today)
  parallel:N  N concurrent `restic dump` processes
  mount       ONE `restic mount --no-lock`, then ordinary file reads under ids/<short id>/
Prints: mode, files read, seconds. Env: RESTIC_REPOSITORY, RESTIC_PASSWORD_FILE (+ REST credentials).
"""
import json, os, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor

def wanted():
    out = subprocess.run(['restic', 'snapshots', '--json', '--no-lock', '--tag', 'pve-restic'],
                         capture_output=True, check=True).stdout
    todo = []
    for s in json.loads(out):
        comp = [t[10:] for t in s['tags'] if t.startswith('component:')][0]
        if comp == 'commit':
            todo.append((s['id'], 'manifest.json'))
        elif comp == 'config':
            todo.append((s['id'], 'qemu-server.conf'))
    return todo

def dump(item):
    r = subprocess.run(['restic', 'dump', '--no-lock', item[0], '/' + item[1]], capture_output=True)
    if r.returncode: sys.exit('dump failed: ' + r.stderr.decode()[-300:])
    return len(r.stdout)

def main():
    mode = sys.argv[1]
    todo = wanted()
    t0 = time.time()
    if mode == 'serial':
        n = sum(1 for i in todo if dump(i))
    elif mode.startswith('parallel:'):
        with ThreadPoolExecutor(int(mode.split(':')[1])) as ex:
            n = sum(1 for r in ex.map(dump, todo) if r)
    elif mode == 'mount':
        mnt = tempfile.mkdtemp(prefix='cat-mnt-', dir='/root')
        p = subprocess.Popen(['restic', 'mount', '--no-lock', mnt], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            for _ in range(600):
                if os.path.isdir(mnt + '/ids') and os.listdir(mnt + '/ids'): break
                time.sleep(0.05)
            ready = time.time() - t0
            n = 0
            for sid, f in todo:
                with open('%s/ids/%s/%s' % (mnt, sid[:8], f), 'rb') as fh:
                    if fh.read(): n += 1
        finally:
            subprocess.run(['fusermount3', '-u', mnt])
            p.wait(); os.rmdir(mnt)
    else:
        sys.exit('bad mode')
    print('%s\t%d\t%.2f' % (mode, n, time.time() - t0))

main()
