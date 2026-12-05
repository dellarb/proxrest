#!/bin/bash
# Exercise mount loss during a running Restic process on the disposable loopback mount.
. "$(dirname "$0")/lib.sh"
STORAGE=restic-mount-loss-$$
MOUNT=/mnt/restic-local
NAME=mount-loss-mid-backup
restic_env restic-local
[ "$RESTIC_REPOSITORY" = "$MOUNT/repo" ]
mountpoint -q "$MOUNT"
DEVICE=$(findmnt -n -o SOURCE --mountpoint "$MOUNT")
[[ "$DEVICE" =~ ^/dev/loop[0-9]+$ ]]
BACKING=$(losetup -ln -O BACK-FILE "$DEVICE")
[ -f "$BACKING" ]

remount() { mount -o loop "$BACKING" "$MOUNT"; }

finish() {
  local status=$?
  if [ -n "${BACKUP_PID:-}" ]; then wait "$BACKUP_PID" || true; fi
  if [ -n "${OVERMOUNT:-}" ]; then umount "$MOUNT" || status=1; fi
  mountpoint -q "$MOUNT" || remount || status=1
  if [ -n "${ADDED:-}" ]; then pvesm remove "$STORAGE" || status=1; fi
  if [ -n "${VM_STARTED:-}" ]; then qm stop "$VM_SRC" || status=1; fi
  if (( status )); then record "$NAME" FAIL "see $RESULTS/$NAME.log"; fi
  exit "$status"
}
trap finish EXIT
pvesm add restic "$STORAGE" --restic-repo "$RESTIC_REPOSITORY" --content backup --is_mountpoint "$MOUNT" \
  --restic-password "$(cat "$RESTIC_PASSWORD_FILE")"
ADDED=1

commit_ids() {
  restic snapshots --no-lock --json --tag pve-restic,component:commit |
    python3 -c 'import json,sys; print("\n".join(sorted(s["id"] for s in json.load(sys.stdin))))'
}

commit_ids > "$RESULTS/$NAME.before"
VOL=$(pvesm list "$STORAGE" | awk 'NR == 2 { print $1 }')
if ! qm status "$VM_SRC" | grep -qx 'status: running'; then
  qm start "$VM_SRC"
  VM_STARTED=1
fi
timeout 180 vzdump "$VM_SRC" --storage "$STORAGE" --mode snapshot --bwlimit 32768 \
  --fleecing enabled=1,storage=local-lvm > "$RESULTS/$NAME.log" 2>&1 &
BACKUP_PID=$!
for _ in $(seq 1 240); do
  if pgrep -f '^/usr/bin/restic backup --stdin --stdin-filename drive-scsi1[.]raw ' >/dev/null; then break; fi
  kill -0 "$BACKUP_PID"
  sleep 0.25
done
pgrep -f '^/usr/bin/restic backup --stdin --stdin-filename drive-scsi1[.]raw ' >/dev/null
umount -l "$MOUNT"
if wait "$BACKUP_PID"; then
  echo 'backup succeeded after mount loss' >&2
  exit 1
fi
BACKUP_PID=
grep -q 'repository mount changed while running restic' "$RESULTS/$NAME.log"
[ -z "$(find "$MOUNT" -mindepth 1 -print -quit)" ]
expect_failure pve-restic status "$STORAGE"
expect_failure pve-restic init "$STORAGE"
expect_failure timeout 30 vzdump "$VM_SRC" --storage "$STORAGE" --mode snapshot \
  --fleecing enabled=1,storage=local-lvm
[ -z "$(find "$MOUNT" -mindepth 1 -print -quit)" ]

# The same mount path and password are insufficient if the repository changed.
mount -t tmpfs -o size=32m tmpfs "$MOUNT"
OVERMOUNT=1
restic init -q
if pve-restic status "$STORAGE" > "$RESULTS/$NAME.swap" 2>&1; then exit 1; fi
assert_grep 'does not match the expected repository' "$RESULTS/$NAME.swap"
expect_failure pve-restic prune "$STORAGE" --apply --yes
expect_failure pvesm list "$STORAGE"
if [ -n "$VOL" ]; then expect_failure pvesm extractconfig "$VOL"; fi
[ "$(restic snapshots --no-lock --json)" = '[]' ]
umount "$MOUNT"
OVERMOUNT=

remount
pve-restic status "$STORAGE" > "$RESULTS/$NAME.remounted"
commit_ids > "$RESULTS/$NAME.after"
cmp "$RESULTS/$NAME.before" "$RESULTS/$NAME.after"
pvesm remove "$STORAGE"
ADDED=
if [ -n "${VM_STARTED:-}" ]; then qm stop "$VM_SRC"; VM_STARTED=; fi
record "$NAME" PASS "mount loss failed the backup without a new commit or stray writes; rejected the replacement and resumed after remount"

# ---------------------------------------------------------------------------------------------------
# The same guarantees without the explicit 'Is Mountpoint' setting, which is the beta5 default: the
# binding recorded at setup must detect the unmounted repository by itself.
# ---------------------------------------------------------------------------------------------------
STORAGE=restic-automount-$$
REPO=$MOUNT/automount-$$
MNT=$MOUNT
AUTO_NAME=automount-loss-mid-backup
AUTO_ADDED=0
AUTO_VM_STARTED=0
NOTMOUNT_ADDED=0
auto_finish() {
  local status=$?
  if [ -n "${AUTO_BACKUP:-}" ]; then wait "$AUTO_BACKUP" || true; fi
  if [ -n "${AUTO_OVERMOUNT:-}" ]; then umount "$MNT" || status=1; fi
  mountpoint -q "$MNT" || remount || status=1
  if (( NOTMOUNT_ADDED )); then
    { pvesm remove "$NOTMOUNT_STORAGE" && rm -rf "$NOTMOUNT_DIR"; } || status=1
  fi
  if (( AUTO_ADDED )); then pvesm remove "$STORAGE" || status=1; fi
  if (( AUTO_VM_STARTED )); then qm stop "$VM_SRC" || status=1; fi
  if (( status )); then record "$AUTO_NAME" FAIL "see $RESULTS/$AUTO_NAME.log"; fi
  exit "$status"
}
# From here the first case's cleanup is over; the second case has its own.
trap auto_finish EXIT
# Omit is_mountpoint so the provider has to record the mount itself.
pvesm add restic "$STORAGE" --restic-repo "$REPO" --restic-password "$(cat "$RESTIC_PASSWORD_FILE")" \
  --content backup > "$RESULTS/$AUTO_NAME.add.log" 2>&1
AUTO_ADDED=1
pvesh get "/storage/$STORAGE" --output-format json > "$RESULTS/$AUTO_NAME.storage.json"
python3 - "$RESULTS/$AUTO_NAME.storage.json" "$MNT" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1]))
# The binding is recorded at setup and names the mount the repository lives on; 'is_mountpoint' is not set.
binding = json.loads(cfg['restic-local-binding'])
assert binding[0] == sys.argv[2], binding
assert 'is_mountpoint' not in cfg or cfg['is_mountpoint'] in ('', None), cfg.get('is_mountpoint')
PY
[ $? -eq 0 ] || { record "$AUTO_NAME" FAIL "the storage did not record the repository mount automatically"; exit 1; }

# A repository on a directory that is not a mount point at all must still work: no false refusal.
NOTMOUNT_STORAGE=restic-notmount-$$
NOTMOUNT_DIR=/var/lib/vz/restic-notmount-$$
pvesm add restic "$NOTMOUNT_STORAGE" --restic-repo "$NOTMOUNT_DIR" \
  --restic-password "$(cat "$RESTIC_PASSWORD_FILE")" --content backup > "$RESULTS/notmount.add.log" 2>&1 \
  || { record "$AUTO_NAME" FAIL "a repository on a plain directory was refused at setup"; exit 1; }
NOTMOUNT_ADDED=1
if pve-restic status "$NOTMOUNT_STORAGE" > "$RESULTS/notmount.status.log" 2>&1; then
  NOTMOUNT_OK=PASS
else
  NOTMOUNT_OK=FAIL
fi
pvesm list "$NOTMOUNT_STORAGE" > "$RESULTS/notmount.list.log" 2>&1 || NOTMOUNT_OK=FAIL
pvesm remove "$NOTMOUNT_STORAGE" >/dev/null 2>&1; rm -rf "$NOTMOUNT_DIR"; NOTMOUNT_ADDED=0
[ "$NOTMOUNT_OK" = PASS ] \
  || { record "$AUTO_NAME" FAIL "a repository on a directory that is not a mount point was refused"; exit 1; }

# Now the actual loss: the same mount goes away while a backup streams.
# commit_ids reads through plain restic, so it must point at this case's repository, not the first one's.
export RESTIC_REPOSITORY="$REPO"
qm status "$VM_SRC" | grep -q running || { qm start "$VM_SRC"; AUTO_VM_STARTED=1; }
commit_ids > "$RESULTS/$AUTO_NAME.before"
timeout 180 vzdump "$VM_SRC" --storage "$STORAGE" --mode snapshot --bwlimit 32768 \
  --fleecing enabled=1,storage=local-lvm > "$RESULTS/$AUTO_NAME.log" 2>&1 &
AUTO_BACKUP=$!
for _ in $(seq 1 240); do
  if pgrep -f '^/usr/bin/restic backup --stdin --stdin-filename drive-scsi1[.]raw ' >/dev/null; then break; fi
  kill -0 "$AUTO_BACKUP" 2>/dev/null || true
  sleep 0.25
done
pgrep -f '^/usr/bin/restic backup --stdin --stdin-filename drive-scsi1[.]raw ' >/dev/null \
  || { record "$AUTO_NAME" FAIL "the backup never reached the second disk"; exit 1; }
umount -l "$MNT"
if wait "$AUTO_BACKUP"; then
  record "$AUTO_NAME" FAIL "the backup succeeded after the repository mount was lost"; exit 1
fi
AUTO_BACKUP=
assert_grep 'repository mount changed while running restic' "$RESULTS/$AUTO_NAME.log" \
  || { record "$AUTO_NAME" FAIL "the loss was not detected as a mount change"; exit 1; }
[ -z "$(find "$MNT" -mindepth 1 -print -quit)" ] \
  || { record "$AUTO_NAME" FAIL "data was written under the detached mount"; exit 1; }
# The repository can only be read once the mount is back; the commit set is what decides publication.
remount
commit_ids > "$RESULTS/$AUTO_NAME.after"
cmp "$RESULTS/$AUTO_NAME.before" "$RESULTS/$AUTO_NAME.after" \
  || { record "$AUTO_NAME" FAIL "the failed backup published a commit"; exit 1; }
pve-restic status "$STORAGE" > "$RESULTS/$AUTO_NAME.remounted" 2>&1 \
  || { record "$AUTO_NAME" FAIL "the storage did not recover after the mount returned"; exit 1; }
pvesm remove "$STORAGE"
AUTO_ADDED=0
if (( AUTO_VM_STARTED )); then qm stop "$VM_SRC"; AUTO_VM_STARTED=0; fi
record "$AUTO_NAME" PASS "without Is Mountpoint the recorded mount detected the loss, failed the backup, published nothing and recovered on remount; a plain directory repository is not refused"
