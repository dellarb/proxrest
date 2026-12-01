#!/bin/bash
# Direct streaming evidence: 16 GiB logical disk (> free root fs, /run, repo fs).
# Samples temp/scratch usage and process RSS during backup and restore.
. "$(dirname "$0")/lib.sh"
ID=9905; TGT=9915; STORAGE=${1:-restic-local}
guard_id $ID; guard_id $TGT
destroy_guest $ID; destroy_guest $TGT
qm create $ID --name spike-big --memory 128 --scsihw virtio-scsi-pci --scsi0 local-lvm:16 >/dev/null
P=$(pvesm path local-lvm:vm-$ID-disk-0)
for off in 0 4096 8192 12288 16000; do   # 5 x 8 MiB of data spread over the disk (MiB offsets)
  openssl enc -aes-128-ctr -nosalt -pass pass:big$off -pbkdf2 -in <(head -c $((8*1024*1024)) /dev/zero) 2>/dev/null | dd of="$P" bs=1M seek=$off conv=notrunc,fsync status=none
done
SUM=$(sha256sum "$P" | cut -d' ' -f1)

sample() { # name
  set +e +o pipefail; local out=$RESULTS/staging-$1.samples
  : > "$out"
  while [ -f "$RESULTS/.sampling" ]; do
    printf '%s root_used_kb=%s run_used_kb=%s vartmp_kb=%s restic_rss_kb=%s nbdfuse_rss_kb=%s qemuimg_rss_kb=%s pool=%s\n' "$(date +%s)" \
      "$(df --output=used / | tail -1)" "$(df --output=used /run | tail -1)" "$(du -sk /var/tmp 2>/dev/null | cut -f1)" \
      "$(ps -C restic -o rss= | awk '{s+=$1}END{print s+0}')" "$(ps -C nbdfuse -o rss= | awk '{s+=$1}END{print s+0}')" \
      "$(ps -C qemu-img -o rss= | awk '{s+=$1}END{print s+0}')" \
      "$(lvs --noheadings -o data_percent pve/data | tr -d ' ')" >> "$out"
    sleep 1
  done
}
summ() { sed 's/= */=/g' "$RESULTS/staging-$1.samples" | awk -v n="$1" '{for(i=2;i<=NF;i++){split($i,a,"=");v=a[2]+0; if(!(a[1] in mn)||v<mn[a[1]])mn[a[1]]=v; if(v>mx[a[1]])mx[a[1]]=v}} END{printf "%s:",n; for(k in mx) printf " %s[min=%s,max=%s]",k,mn[k],mx[k]; print ""}'; }

stop_sample() {
  rm -f "$RESULTS/.sampling"
  if [ -n "${SP:-}" ]; then wait "$SP"; fi
  SP=
}
trap stop_sample EXIT
touch "$RESULTS/.sampling"; sample backup & SP=$!
T0=$(date +%s); vzdump $ID --storage $STORAGE --mode stop --fleecing enabled=1,storage=local-lvm > "$RESULTS/staging-backup.log" 2>&1; RC=$?; T1=$(date +%s)
stop_sample
V=$(newest_volid $STORAGE $ID)
touch "$RESULTS/.sampling"; sample restore & SP=$!
T2=$(date +%s); qmrestore "$V" $TGT --storage local-lvm > "$RESULTS/staging-restore.log" 2>&1; RC2=$?; T3=$(date +%s)
stop_sample
P2=$(pvesm path local-lvm:vm-$TGT-disk-0)
SUM2=$(sha256sum "$P2" | cut -d' ' -f1)
ALLOC=$(lvs --noheadings -o data_percent pve/vm-$TGT-disk-0 | tr -d ' ')
D="backup ${RC}/$((T1-T0))s restore ${RC2}/$((T3-T2))s; restored 16GiB disk checksum $([ "$SUM" = "$SUM2" ] && echo match || echo MISMATCH); restored thin allocation ${ALLOC}%; $(grep -o 'component disk-drive-scsi0:.*' "$RESULTS/staging-backup.log"); $(summ backup) $(summ restore)"
[ $RC = 0 ] && [ $RC2 = 0 ] && [ "$SUM" = "$SUM2" ] && record no-staging-16g PASS "$D" || record no-staging-16g FAIL "$D"
destroy_guest $ID; destroy_guest $TGT
