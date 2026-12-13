#!/bin/bash
# Run 'preflight' on a fresh standalone PVE install with this package and the
# checked-in fixtures. Attach restic-dr via the native UI, then run 'restore'.
# Use the same RESULTS directory for both commands.
. "$(dirname "$0")/lib.sh"
S=$FRESH_STORAGE
VM_TARGET=9961
CT_TARGET=9962
BOOT_TIMEOUT=${PROXREST_BOOT_TIMEOUT:-400}
SOURCE=pve-dev
REPO=$FRESH_REPO
# Leave these empty to let the drill restore the newest point of each guest type it finds, which is what an
# operator does in practice; set them to pin a specific pair through local.conf.
VM_UUID=$FRESH_VM_UUID
CT_UUID=$FRESH_CT_UUID
PROOF=$RESULTS/fresh-host-preflight
CASE=fresh-host-prerequisites
RUNNING_VM=0
RUNNING_CT=0
fail() { echo "$*" >&2; exit 1; }
finish() {
  local status=$?
  if (( RUNNING_VM )); then qm stop "$VM_TARGET" >/dev/null || status=1; fi
  if (( RUNNING_CT )); then pct stop "$CT_TARGET" >/dev/null || status=1; fi
  if (( status )); then record "$CASE" FAIL "see $RESULTS and terminal output"; fi
  exit "$status"
}
trap finish EXIT
[[ "$BOOT_TIMEOUT" =~ ^[1-9][0-9]{0,3}$ ]] || fail "invalid boot timeout"

for f in vm-scsi1.sha256 ct.meta ct.sums ct.xattr ct.acl ct.hardlinks; do
  [ -s "$FIX/$f" ] || fail "baseline missing: $FIX/$f"
done
NODE=$(hostname -s)
[ "$NODE" != "$SOURCE" ] || fail "fresh host must have a different hostname from $SOURCE"
[ ! -e /etc/pve/corosync.conf ] || fail "fresh host must be standalone"
[ -z "$(find /etc/pve/nodes -type f \( -path '*/qemu-server/*.conf' -o -path '*/lxc/*.conf' \))" ] \
  || fail "guest definitions already exist"
[ "$(qm list | awk 'NR>1')" = "" ] && [ "$(pct list | awk 'NR>1')" = "" ] || fail "guests already exist"
pvesm status --storage local-lvm | awk '$1=="local-lvm" && $3=="active"{ok=1} END{exit !ok}'
BOOT=$(cat /proc/sys/kernel/random/boot_id)
case "${1:-}" in
  preflight)
    # a real absence check: the file must exist and be readable, and contain no Restic section
    [ -r /etc/pve/storage.cfg ] || fail "cannot read /etc/pve/storage.cfg"
    if assert_grep '^restic:' /etc/pve/storage.cfg; then fail "Restic storage definitions already exist"; fi
    if [ -d /etc/pve/priv/storage ]; then
      [ -z "$(find /etc/pve/priv/storage -type f \( -name '*.restic-pw' -o -name '*.rest-pw' \))" ] \
        || fail "Restic storage credentials already exist"
    fi
    for dir in /var/cache/pve-restic /root/.cache/restic /run/pve-restic; do
      [ ! -d "$dir" ] || [ -z "$(find "$dir" -mindepth 1 -print -quit)" ] || fail "existing Restic state: $dir"
    done
    printf '%s %s\n' "$NODE" "$BOOT" > "$PROOF"
    record "$CASE" PASS "$NODE: standalone, no guest definitions, Restic configuration, credentials or cache"
    exit 0
    ;;
  restore)
    [ -f "$PROOF" ] && [ "$(cat "$PROOF")" = "$NODE $BOOT" ] || fail "preflight required on this boot"
    ;;
  *) fail "usage: $0 preflight|restore" ;;
esac

CASE=fresh-host-attach
[ "$(awk '/^restic:/ {print $2}' /etc/pve/storage.cfg)" = "$S" ] || fail "expected only $S attached"
restic_env "$S"
[ "$RESTIC_REPOSITORY" = "$REPO" ] || fail "unexpected recovery repository"
proxrest status "$S" > "$RESULTS/fresh-host-status.txt"
grep -qx 'state: ok' "$RESULTS/fresh-host-status.txt"
# The pre-rename CLI name remains as a compatibility alias and must behave identically.
[ "$(readlink /usr/sbin/pve-restic)" = proxrest ] || fail "pve-restic is not the compatibility symlink"
pve-restic status "$S" > "$RESULTS/fresh-host-status-alias.txt"
cmp "$RESULTS/fresh-host-status.txt" "$RESULTS/fresh-host-status-alias.txt"
record "$CASE" PASS "existing spike repository attached successfully"

CASE=fresh-host-discovery
proxrest list "$S" --json > "$RESULTS/fresh-host-points.json"
pvesm list "$S" --vmid "$VM_SRC" > "$RESULTS/fresh-host-native-vm.txt"
pvesm list "$S" --vmid "$CT_SRC" > "$RESULTS/fresh-host-native-ct.txt"
python3 - "$RESULTS" "$S" "$SOURCE" "$VM_SRC" "$CT_SRC" "$VM_UUID" "$CT_UUID" <<'PY' > "$RESULTS/fresh-host-selection"
import json, sys
from pathlib import Path
results, storage, namespace, vmid, ctid, vuuid, cuuid = sys.argv[1:]
results = Path(results)
points = json.loads((results / 'fresh-host-points.json').read_text())['points']
for tag, gtype, gid, uuid in [('vm', 'qemu', vmid, vuuid), ('ct', 'lxc', ctid, cuuid)]:
    if uuid:
        point, = [p for p in points if p['uuid'] == uuid]
    else:
        # Not pinned: take the newest complete point of this guest type, as an operator would.
        candidates = [p for p in points if p['type'] == gtype and p['vmid'] == int(gid)]
        point = sorted(candidates, key=lambda p: p['ctime'])[-1]
    assert (point['type'], point['vmid'], point['ns'], point['node']) == (gtype, int(gid), namespace, namespace), point
    expected = {'config', 'disk-drive-scsi0', 'disk-drive-scsi1'} if tag == 'vm' else {'config', 'rootfs'}
    assert set(point['components']) == expected, point
    vol = storage + ':' + point['volname']
    native = {l.split()[0] for l in (results / f'fresh-host-native-{tag}.txt').read_text().splitlines() if l.strip()}
    assert vol in native, (vol, native)
    print(vol)
    if tag == 'vm':
        print(point['components']['disk-drive-scsi0'])
PY
mapfile -t selection < "$RESULTS/fresh-host-selection"
[ "${#selection[@]}" = 3 ]
VVOL=${selection[0]}
BOOT_DISK=${selection[1]}
CVOL=${selection[2]}
record "$CASE" PASS "native inventory exposed both $([ -n "$VM_UUID" ] && [ -n "$CT_UUID" ] && echo pinned || echo newest) recovery points for absent $SOURCE guests"

CASE=fresh-host-vm-restore
qmrestore "$VVOL" "$VM_TARGET" --storage local-lvm > "$RESULTS/fresh-vm-restore.log" 2>&1
E0=$(restic dump --no-lock "$BOOT_DISK" /drive-scsi0.raw | sha256sum | cut -d' ' -f1)
[ "$(vm_disk_sum "$VM_TARGET" scsi0)" = "$E0" ] || fail "VM boot disk differs from backup"
[ "$(vm_disk_sum "$VM_TARGET" scsi1)" = "$(cat "$FIX/vm-scsi1.sha256")" ] || fail "VM data disk differs from fixture"
RUNNING_VM=1
qm start "$VM_TARGET"
wait_boot "$VM_TARGET" "$BOOT_TIMEOUT" 'login:'
qm status "$VM_TARGET" | grep -qx 'status: running'
qm stop "$VM_TARGET"
RUNNING_VM=0
record "$CASE" PASS "both disks verified and guest reached its serial login prompt"

CASE=fresh-host-ct-restore
pct restore "$CT_TARGET" "$CVOL" --storage local-lvm --unprivileged 1 > "$RESULTS/fresh-ct-restore.log" 2>&1
pct config "$CT_TARGET" > "$RESULTS/fresh-ct-config.txt"
grep -q '^mp0:' "$RESULTS/fresh-ct-config.txt"
grep -qx 'unprivileged: 1' "$RESULTS/fresh-ct-config.txt"
ct_manifest "$CT_TARGET" "$RESULTS/fresh-ct"
for k in meta sums xattr acl hardlinks; do
  diff -u "$FIX/ct.$k" "$RESULTS/fresh-ct.$k" > "$RESULTS/fresh-ct.diff.$k"
done
RUNNING_CT=1
pct start "$CT_TARGET"
pct status "$CT_TARGET" | grep -qx 'status: running'
pct exec "$CT_TARGET" -- sh -c 'cat /fixture/hello.txt /data/fixture/mp-file' > "$RESULTS/fresh-ct-live.txt"
printf 'hello from pve-restic\non mount point\n' | diff -u - "$RESULTS/fresh-ct-live.txt"
pct stop "$CT_TARGET"
RUNNING_CT=0
record "$CASE" PASS "guest started and rootfs plus mount-point data and metadata match"
