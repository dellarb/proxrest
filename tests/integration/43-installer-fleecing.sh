#!/bin/bash
# The installer's fleecing question: a node-wide default for VM backup fleecing, asked once at install.
#
# usage: 43-installer-fleecing.sh /absolute/path/to/pve-restic.deb
#
# Two paths, both on the disposable host:
#   * unattended install (DEBIAN_FRONTEND=noninteractive, what an operator's apt run does when nothing
#     answers): the question is not forced, /etc/vzdump.conf is left exactly as it was
#   * an answered question: the chosen storage is written as the node-wide default and a backup that names no
#     fleecing storage uses it
# /etc/vzdump.conf is saved first and put back at the end, including on failure.
. "$(dirname "$0")/lib.sh"
DEB=${1:?path to the package}
NAME=installer-fleecing
ART=$RESULTS/$NAME
rm -rf "$ART"; mkdir -p "$ART"
VZDUMP_CONF=/etc/vzdump.conf
S=restic-installer-$$
ADDED=0
finish() {
  local rc=$?
  if [ -f "$ART/vzdump.conf.orig" ]; then cp -a "$ART/vzdump.conf.orig" "$VZDUMP_CONF"; fi
  if (( ADDED )); then pvesm remove "$S" || rc=1; fi
  if (( rc )); then record "$NAME" FAIL "see $ART"; fi
  exit "$rc"
}
trap finish EXIT

export DEBIAN_FRONTEND=noninteractive
[ "$(dpkg-deb -f "$DEB" Package)" = pve-restic ]
FLEECING=/usr/lib/pve-restic/fleecing
[ -x "$FLEECING" ] || { echo "refusing: $FLEECING is not installed" >&2; exit 1; }

# The case rewrites a host-wide file, so it must not run over a hand-made configuration.
cp -a "$VZDUMP_CONF" "$ART/vzdump.conf.orig" 2>/dev/null || : > "$ART/vzdump.conf.orig"
if grep -qE '^[[:space:]]*fleecing[[:space:]]*:' "$VZDUMP_CONF" 2>/dev/null; then
  echo "refusing: $VZDUMP_CONF already sets fleecing; this case would overwrite a real setting" >&2
  exit 1
fi
# Reinstall the exact package with the question unanswered.
dpkg -i "$DEB" > "$ART/reinstall-unattended.log" 2>&1 \
  || { record "$NAME" FAIL "unattended reinstallation failed"; exit 1; }
cmp -s "$ART/vzdump.conf.orig" "$VZDUMP_CONF" \
  || { record "$NAME" FAIL "an unanswered install changed $VZDUMP_CONF"; exit 1; }

# An eligible fleecing storage must exist for the question to have a choice.
$FLEECING list > "$ART/eligible" 2>&1 \
  || { record "$NAME" FAIL "the installer helper could not list fleecing storages"; exit 1; }
[ -s "$ART/eligible" ] || { record "$NAME" FAIL "no storage is eligible for fleecing on this host"; exit 1; }
CHOICE=$(awk 'NR == 1 { print $1 }' "$ART/eligible")

# The answered path: preseed the answer and reconfigure, which runs the same debconf question the
# first install asked.
echo "pve-restic pve-restic/fleecing-storage select $CHOICE" | debconf-set-selections
dpkg-reconfigure -f noninteractive pve-restic > "$ART/reconfigure.log" 2>&1 \
  || { record "$NAME" FAIL "reconfiguration with an answer failed"; exit 1; }
assert_grep "^[[:space:]]*fleecing[[:space:]]*:[[:space:]]*$CHOICE[[:space:]]*$" "$VZDUMP_CONF" \
  || { record "$NAME" FAIL "the answered question did not write 'fleecing: $CHOICE' to $VZDUMP_CONF"; exit 1; }

# And it is a working default: a backup that names no fleecing storage uses it and succeeds.
restic_env restic-rest
[ "$RESTIC_REPOSITORY" = rest:http://127.0.0.1:8001/spike/repo ]
RUN=$(tr -d '-' < /proc/sys/kernel/random/uuid | cut -c1-12)
export RESTIC_REPOSITORY="${RESTIC_REPOSITORY%/repo}/installer-$RUN"
restic init -q
pvesm add restic "$S" --restic-repo "$RESTIC_REPOSITORY" --username "$RESTIC_REST_USERNAME" \
  --namespace "installer-$RUN" --content backup > "$ART/add.log" 2>&1
ADDED=1
pve-restic set-secret "$S" repo < "$RESTIC_PASSWORD_FILE" >/dev/null
pve-restic set-secret "$S" rest < /etc/pve/priv/storage/restic-rest.rest-pw >/dev/null
qm status "$VM_SRC" | grep -q running || qm start "$VM_SRC"
# No --fleecing on the command line: the default from /etc/vzdump.conf must be used. Proxmox refuses an
# external provider without fleecing, so a successful backup proves the default was applied.
vzdump "$VM_SRC" --storage "$S" --mode snapshot > "$ART/backup.log" 2>&1 \
  || { record "$NAME" FAIL "a backup relying on the configured fleecing default failed: $(tail -2 "$ART/backup.log")"; exit 1; }
VOLID=$(newest_volid "$S" $VM_SRC)
[ -n "$VOLID" ] || { record "$NAME" FAIL "the backup published no recovery point"; exit 1; }

# Removing the package must not silently keep a default the operator cannot see any more is not a claim
# here; but the configuration itself must survive an upgrade path (reinstall), which 82 already covers.
record "$NAME" PASS "an unanswered install leaves $VZDUMP_CONF untouched; an answered question writes 'fleecing: $CHOICE' and a backup without --fleecing uses it ($VOLID)"
