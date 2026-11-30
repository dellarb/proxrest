#!/bin/bash
# Fresh-host disaster-recovery test (run on a CLEAN / rolled-back PVE host):
# attach the existing remote repository using only location + passwords, discover recovery points
# for guests that do not exist here, restore VM + CT natively, verify against baseline fixtures.
#
# Prereqs on the clean host:  touch /etc/pve-restic-disposable; apt install restic fuse3 libnbd-bin attr acl socat;
#   dpkg -i pve-restic_*.deb; copy tests/integration/*.sh and tests/results/fixtures/* (to $FIX)
# Secrets are fed on stdin:  HERMES_REPO, HERMES_REST_USER via env; passwords via files given as args.
# usage: HERMES_REPO=... HERMES_REST_USER=... 80-fresh-host.sh <repo-pw-file> <rest-pw-file>
. "$(dirname "$0")/lib.sh"
S=restic-dr
pvesm status --storage $S >/dev/null 2>&1 || pvesm add restic $S --restic-repo "$HERMES_REPO" --username "$HERMES_REST_USER" \
  --namespace recovered-host --content backup --restic-append-only 1
pve-restic set-secret $S repo < "$1" >/dev/null
pve-restic set-secret $S rest < "$2" >/dev/null
[ "$(pve-restic status $S | awk '/^state/{print $2}')" = ok ] || { record fresh-host-attach FAIL "$(pve-restic status $S)"; exit 1; }
LIST=$(pve-restic list $S); echo "$LIST" > "$RESULTS/fresh-host-list.txt"
qm status $VM_SRC >/dev/null 2>&1 && echo "note: VM $VM_SRC exists locally" || true
record fresh-host-discovery PASS "$(echo "$LIST" | grep -c 'restic-dr:backup') points from namespaces: $(echo "$LIST" | awk 'NR>1 && $5!=""{print $5}' | sort -u | tr '\n' ' ')"

VVOL=$(pvesm list $S --vmid $VM_SRC | awk 'NR>1{print $1}' | tail -1)
CVOL=$(pvesm list $S --vmid $CT_SRC | awk 'NR>1{print $1}' | tail -1)
destroy_guest 9961; destroy_guest 9962
qmrestore "$VVOL" 9961 --storage local-lvm > "$RESULTS/fresh-vm-restore.log" 2>&1 && \
  [ "$(vm_disk_sum 9961 scsi1)" = "$(cat "$FIX/vm-scsi1.sha256")" ] && qm start 9961 && wait_boot 9961 400 \
  && record fresh-host-vm-restore PASS "$VVOL -> 9961: scsi1 matches baseline, boots" \
  || record fresh-host-vm-restore FAIL "$(tail -3 "$RESULTS/fresh-vm-restore.log")"
qm stop 9961 >/dev/null 2>&1 || true
pct restore 9962 "$CVOL" --storage local-lvm --unprivileged 1 > "$RESULTS/fresh-ct-restore.log" 2>&1 && {
  ct_manifest 9962 "$RESULTS/fresh-ct"
  OK=1; for k in meta sums xattr acl hardlinks; do diff -q "$FIX/ct.$k" "$RESULTS/fresh-ct.$k" >/dev/null || OK=0; done
  [ $OK = 1 ] && record fresh-host-ct-restore PASS "$CVOL -> 9962: data/ownership/modes/xattrs/ACLs/links match baseline" \
    || record fresh-host-ct-restore FAIL "metadata differs"
} || record fresh-host-ct-restore FAIL "$(tail -3 "$RESULTS/fresh-ct-restore.log")"
