#!/bin/bash
# Manual disaster-recovery extraction with STOCK restic only (no plugin code):
# discover commits by tag, read manifest, extract config + disk + CT tar, verify.
. "$(dirname "$0")/lib.sh"
STORAGE=${1:-restic-remote}
W=$(mktemp -d /var/tmp/manual-extract.XXXX)
(
  restic_env "$STORAGE"
  set -e
  # 1. find newest committed VM recovery point for VMID 9901
  restic snapshots --json --tag pve-restic,component:commit,type:qemu,vmid:$VM_SRC > "$W/commits.json"
  COMMIT=$(python3 -c 'import json,sys;print(sorted(json.load(open(sys.argv[1])),key=lambda s:s["time"])[-1]["id"])' "$W/commits.json")
  # 2. manifest
  restic dump "$COMMIT" /manifest.json > "$W/manifest.json"
  UUID=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["backup_uuid"])' "$W/manifest.json")
  # 3. components by tag (snapshot IDs in the manifest may change under restic copy)
  for comp in config disk-drive-scsi1; do
    restic snapshots --json --tag "pve-restic,backup:$UUID,component:$comp" > "$W/$comp.json"
  done
  CFG=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))[0]["id"])' "$W/config.json")
  D1=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))[0]["id"])' "$W/disk-drive-scsi1.json")
  restic dump "$CFG" /qemu-server.conf > "$W/qemu-server.conf"
  restic dump "$D1" /drive-scsi1.raw | sha256sum | cut -d' ' -f1 > "$W/scsi1.sha256"
  # 4. container: rootfs tar extract to a scratch dir (as root, numeric owner)
  CTC=$(restic snapshots --json --tag pve-restic,component:commit,type:lxc,vmid:$CT_SRC | python3 -c 'import json,sys;print(sorted(json.load(sys.stdin),key=lambda s:s["time"])[-1]["id"])')
  CTU=$(restic dump "$CTC" /manifest.json | python3 -c 'import json,sys;print(json.load(sys.stdin)["backup_uuid"])')
  RF=$(restic snapshots --json --tag "pve-restic,backup:$CTU,component:rootfs" | python3 -c 'import json,sys;print(json.load(sys.stdin)[0]["id"])')
  mkdir "$W/ct"; restic dump "$RF" /rootfs.tar | tar -x --numeric-owner --xattrs --xattrs-include='user.*' --acls -C "$W/ct" ./fixture
)
OK=1; D=""
grep -q '^#qmdump#map:scsi1:drive-scsi1:' "$W/qemu-server.conf" && D="config ok" || { OK=0; D="config missing map"; }
[ "$(cat "$W/scsi1.sha256")" = "$(cat "$FIX/vm-scsi1.sha256")" ] && D="$D; scsi1 raw == fixture" || { OK=0; D="$D; scsi1 MISMATCH"; }
[ "$(cd "$W/ct" && sha256sum fixture/random.bin | cut -d' ' -f1)" = "$(grep 'fixture/random.bin' "$FIX/ct.sums" | cut -d' ' -f1)" ] && D="$D; CT file == fixture" || { OK=0; D="$D; CT file MISMATCH"; }
[ "$(stat -c %u "$W/ct/fixture/user-file")" = 1000 ] && D="$D; CT numeric owner 1000 preserved" || { OK=0; D="$D; owner wrong"; }
[ "$(getfattr -n user.pverestic --only-values "$W/ct/fixture/hello.txt" 2>/dev/null)" = fixture-xattr ] && D="$D; xattr ok" || { OK=0; D="$D; xattr missing"; }
cp "$W/manifest.json" "$RESULTS/sample-manifest-qemu.json"
rm -rf "$W"
[ $OK = 1 ] && record manual-extract-stock-restic PASS "$STORAGE: $D" || record manual-extract-stock-restic FAIL "$STORAGE: $D"
