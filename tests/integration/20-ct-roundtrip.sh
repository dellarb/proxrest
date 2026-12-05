#!/bin/bash
# Native CT backup (vzdump) + native restore (pct restore) round trip, comparing
# content, ownership, permissions, xattrs, ACLs, links, special files.
# usage: 20-ct-roundtrip.sh <storage> <target-ctid> [mode]
. "$(dirname "$0")/lib.sh"
STORAGE=$1; TARGET=$2; MODE=${3:-snapshot}
guard_id "$TARGET"
NAME="ct-roundtrip-$STORAGE-$MODE"

pct status $CT_SRC | grep -q running || pct start $CT_SRC
log "vzdump $CT_SRC -> $STORAGE ($MODE)"
START=$(date +%s)
if ! vzdump $CT_SRC --storage "$STORAGE" --mode "$MODE" > "$RESULTS/$NAME.backup.log" 2>&1; then
  record "$NAME" FAIL "vzdump failed: $(tail -3 "$RESULTS/$NAME.backup.log")"; exit 1
fi
BDUR=$(( $(date +%s) - START ))
VOLID=$(newest_volid "$STORAGE" $CT_SRC)
log "backup volid $VOLID (${BDUR}s)"

# Mount the stopped source for a comparison of fixture data and metadata around the restore.
RESTART_SOURCE=0
if pct status "$CT_SRC" | grep -qx 'status: running'; then
  trap 'if (( RESTART_SOURCE )); then pct start "$CT_SRC"; fi' EXIT
  pct stop "$CT_SRC"
  RESTART_SOURCE=1
fi
ct_manifest "$CT_SRC" "$RESULTS/$NAME.source-before"
destroy_guest "$TARGET"
START=$(date +%s)
if ! pct restore "$TARGET" "$VOLID" --storage local-lvm --unprivileged 1 > "$RESULTS/$NAME.restore.log" 2>&1; then
  record "$NAME" FAIL "pct restore failed: $(tail -3 "$RESULTS/$NAME.restore.log")"; exit 1
fi
RDUR=$(( $(date +%s) - START ))
pct status "$TARGET" | grep -q stopped || { record "$NAME" FAIL "restored CT not stopped"; exit 1; }
pct config "$TARGET" | grep -q '^mp0:' || { record "$NAME" FAIL "mp0 missing from restored config"; exit 1; }

pct config "$TARGET" > "$RESULTS/$NAME.restored.cfg"

# Restore placement: containers keep their archive map, but PVE allocates from it, so the restored
# guest must own volumes named after the target and the source volumes must be untouched.
PLACE=1; PDETAIL=""
while IFS= read -r line; do
  vol=${line#*: }; vol=${vol%%,*}
  case $vol in
    *"vm-$TARGET-disk-"*) ;;
    *) PLACE=0; PDETAIL="$PDETAIL; '$vol' does not name vm-$TARGET-disk-*" ;;
  esac
done < <(grep -E '^(rootfs|mp[0-9]+):' "$RESULTS/$NAME.restored.cfg")
if grep -q "vm-$CT_SRC-" "$RESULTS/$NAME.restored.cfg"; then
  PLACE=0; PDETAIL="$PDETAIL; the restored config names the source container's volumes"
fi
pvesm list local-lvm > "$RESULTS/$NAME.target.volumes"
for vol in $(grep -E '^(rootfs|mp[0-9]+):' "$RESULTS/$NAME.restored.cfg" | grep -Eo 'vm-[0-9]+-disk-[0-9]+'); do
  grep -q "$vol" "$RESULTS/$NAME.target.volumes" || { PLACE=0; PDETAIL="$PDETAIL; $vol was named but not allocated"; }
done
ct_manifest "$CT_SRC" "$RESULTS/$NAME.source-after"
for k in meta sums xattr acl hardlinks; do
  diff -q "$RESULTS/$NAME.source-before.$k" "$RESULTS/$NAME.source-after.$k" >/dev/null \
    || { PLACE=0; PDETAIL="$PDETAIL; the source container's $k changed during the restore"; }
done
[ $PLACE = 1 ] || { record "$NAME" FAIL "restore placement:$PDETAIL"; exit 1; }
if (( RESTART_SOURCE )); then pct start "$CT_SRC"; RESTART_SOURCE=0; fi

ct_manifest "$TARGET" "$RESULTS/$NAME.restored"
OK=1; DETAIL="backup ${BDUR}s restore ${RDUR}s; own volumes vm-$TARGET-disk-*, source untouched"
for k in meta sums xattr acl hardlinks; do
  if diff -u "$FIX/ct.$k" "$RESULTS/$NAME.restored.$k" > "$RESULTS/$NAME.diff.$k"; then DETAIL="$DETAIL; $k ok"
  else OK=0; DETAIL="$DETAIL; $k DIFFERS"; fi
done
pct start "$TARGET" && sleep 3 && pct exec "$TARGET" -- cat /fixture/hello.txt >/dev/null && DETAIL="$DETAIL; starts" || { OK=0; DETAIL="$DETAIL; START FAILED"; }
pct stop "$TARGET" >/dev/null 2>&1 || true
[ $OK = 1 ] && record "$NAME" PASS "$DETAIL ($VOLID)" || { record "$NAME" FAIL "$DETAIL ($VOLID)"; exit 1; }
