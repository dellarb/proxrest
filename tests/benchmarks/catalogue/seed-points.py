#!/usr/bin/env python3
"""Create N synthetic-but-format-exact pve-restic recovery points in a restic repository.

Each point is three tiny snapshots (config, one disk, commit with manifest) carrying exactly the tags
the provider publishes, so the plugin's catalogue validation does the same work as for real backups
(snapshot listing, grouping, manifest and guest-config read-back). Synthetic points are used only to
populate benchmarks quickly; every correctness test uses real native backups.

usage: seed-points.py COUNT [--first N] [--guests G] [--jobs J] [--bad N]
env:   RESTIC_REPOSITORY, RESTIC_PASSWORD_FILE (and RESTIC_REST_USERNAME/PASSWORD for REST)
"""
import json, os, subprocess, sys, uuid, hashlib
from concurrent.futures import ThreadPoolExecutor

def restic(args, data):
    r = subprocess.run(['restic'] + args, input=data, capture_output=True)
    if r.returncode != 0:
        sys.exit('restic %s failed: %s' % (args[0], r.stderr.decode()[-500:]))
    for line in r.stdout.decode().splitlines():
        try:
            j = json.loads(line)
        except ValueError:
            continue
        if j.get('message_type') == 'summary':
            return j['snapshot_id'], j['total_bytes_processed']
    sys.exit('no restic summary')

def make(i, guests, bad=0):
    vmid = 9800 + (i % guests)
    u = str(uuid.UUID(hashlib.md5(b'bench-%d' % i).hexdigest()))
    guest = str(uuid.UUID(hashlib.md5(b'guest-%d' % vmid).hexdigest()))
    t = 1700000000 + i * 60
    base = ['pve-restic', 'schema:1', 'ns:pve-dev', 'type:qemu', 'vmid:%d' % vmid, 'guest:' + guest,
            'backup:' + u, 'name:bench-vm']
    def tags(*extra):
        return sum((['--tag', x] for x in base + list(extra)), [])
    config = ('name: bench-vm\nmemory: 128\nscsi0: local-lvm:vm-%d-disk-0,size=4M\n'
              '#qmdump#map:scsi0:drive-scsi0:local-lvm:raw:\n' % vmid).encode()
    disk = (b'bench-disk-%d\n' % i) * 100
    comps = []
    for name, fname, data, role in (('config', 'qemu-server.conf', config, 'config'),
                                    ('disk-drive-scsi0', 'drive-scsi0.raw', disk, 'disk')):
        sid, size = restic(['backup', '--stdin', '--stdin-filename', fname, '--json', '--host', 'pve-dev']
                           + tags('component:' + name), data)
        c = {'name': name, 'file': '/' + fname, 'snapshot_id': sid, 'size': size, 'role': role}
        if role == 'disk':
            c['device'] = 'drive-scsi0'
        comps.append(c)
    mvmid = vmid + 1 if bad and i % bad == 0 else vmid   # --bad N: every Nth manifest disagrees with its commit
    manifest = {'application': 'pve-restic', 'schema': 1, 'provider_version': 'bench', 'backup_uuid': u,
                'type': 'qemu', 'vmid': mvmid, 'name': 'bench-vm', 'source_node': 'pve-dev',
                'namespace': 'pve-dev', 'guest_id': guest, 'guest_id_source': 'smbios1-uuid',
                'backup_time': t, 'consistency': 'pve-snapshot-access', 'components': comps,
                'exclusions': []}
    restic(['backup', '--stdin', '--stdin-filename', 'manifest.json', '--json', '--host', 'pve-dev']
           + tags('component:commit', 'time:%d' % t, 'parts:' + '+'.join(c['name'] for c in comps)),
           json.dumps(manifest, sort_keys=True, indent=3).encode())

def main():
    a = sys.argv[1:]
    count = int(a[0]); first = 1; guests = 10; jobs = 4; bad = 0
    for k in range(1, len(a), 2):
        if a[k] == '--first': first = int(a[k + 1])
        elif a[k] == '--guests': guests = int(a[k + 1])
        elif a[k] == '--jobs': jobs = int(a[k + 1])
        elif a[k] == '--bad': bad = int(a[k + 1])
        else: sys.exit('bad option ' + a[k])
    with ThreadPoolExecutor(jobs) as ex:
        list(ex.map(lambda i: make(i, guests, bad), range(first, first + count)))

main()
