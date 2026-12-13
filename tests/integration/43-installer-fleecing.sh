#!/bin/bash
# Fleecing is configured after installation, never during it.
#
# usage: 43-installer-fleecing.sh /absolute/path/to/pve-restic.deb
#
# Three paths, all on the disposable host:
#   * the install itself never prompts: no debconf question exists and an unattended
#     reinstall leaves /etc/vzdump.conf exactly as it was
#   * a VM backup on a node without a fleecing default fails with the instruction to
#     run 'pve-restic fleecing', and does so before any data is streamed
#   * 'pve-restic fleecing configure <storage>' writes the node-wide default, after
#     which the same backup succeeds and the default is used
# /etc/vzdump.conf is saved first and put back at the end, including on failure.
. "$(dirname "$0")/lib.sh"
DEB=${1:?path to the package}
NAME=installer-fleecing
ART=$RESULTS/$NAME
rm -rf "$ART"; mkdir -p "$ART"
VZDUMP_CONF=/etc/vzdump.conf
S=restic-installer-$$
ADDED=0
CONF_CHANGED=0
restore_config() {
  if [ -f "$ART/vzdump.conf.orig" ]; then
    cp -a "$ART/vzdump.conf.orig" "$VZDUMP_CONF"
  else
    rm -f "$VZDUMP_CONF"
  fi
}
finish() {
  local rc=$?
  if (( CONF_CHANGED )); then restore_config || rc=1; fi
  if (( ADDED )); then pvesm remove "$S" || rc=1; fi
  if (( rc )); then record "$NAME" FAIL "see $ART"; fi
  exit "$rc"
}
trap finish EXIT

[ "$(dpkg-deb -f "$DEB" Package)" = pve-restic ]
FLEECING=/usr/lib/pve-restic/fleecing
[ -x "$FLEECING" ] || { echo "refusing: $FLEECING is not installed" >&2; exit 1; }

# The package must not ask anything during install: a dialog inside the dpkg transaction holds the
# frontend lock and can wedge every later apt run if its terminal disappears.
if dpkg-deb -c "$DEB" | grep -q './DEBIAN/templates$'; then
  record "$NAME" FAIL "the package still ships a debconf template"; exit 1
fi
dpkg-deb -I "$DEB" postinst > "$ART/postinst" 2>/dev/null || { record "$NAME" FAIL "no postinst"; exit 1; }
if grep -Eq 'db_input|db_go|db_get|db_subst|confmodule' "$ART/postinst"; then
  record "$NAME" FAIL "the postinst still talks to debconf"; exit 1
fi

# An unattended reinstall must not touch the node's vzdump configuration.
: > "$ART/vzdump.conf.unattended"
if [ -e "$VZDUMP_CONF" ]; then
  cp -a "$VZDUMP_CONF" "$ART/vzdump.conf.orig"
  sed '/^[[:blank:]]*fleecing[[:blank:]]*:/d' "$ART/vzdump.conf.orig" > "$ART/vzdump.conf.unattended"
fi
CONF_CHANGED=1
cat "$ART/vzdump.conf.unattended" > "$VZDUMP_CONF"
DEBIAN_FRONTEND=noninteractive dpkg -i "$DEB" > "$ART/reinstall-unattended.log" 2>&1 \
  || { record "$NAME" FAIL "unattended reinstallation failed"; exit 1; }
cmp -s "$ART/vzdump.conf.unattended" "$VZDUMP_CONF" \
  || { record "$NAME" FAIL "the install changed $VZDUMP_CONF"; exit 1; }

# An eligible fleecing storage must exist for the CLI to have a choice.
$FLEECING list > "$ART/eligible" 2>&1 \
  || { record "$NAME" FAIL "the fleecing helper could not list storages"; exit 1; }
[ -s "$ART/eligible" ] || { record "$NAME" FAIL "no storage is eligible for fleecing on this host"; exit 1; }
CHOICE=$(awk 'NR == 1 { print $1 }' "$ART/eligible")

# Prepare a restic storage and a running VM, with fleecing still unconfigured.
restic_env restic-rest
require_repo "$LOCALREST_REPO"
RUN=$(tr -d '-' < /proc/sys/kernel/random/uuid | cut -c1-12)
export RESTIC_REPOSITORY="${RESTIC_REPOSITORY%/repo}/installer-$RUN"
restic init -q
pvesm add restic "$S" --restic-repo "$RESTIC_REPOSITORY" --username "$RESTIC_REST_USERNAME" \
  --namespace "installer-$RUN" --content backup > "$ART/add.log" 2>&1
ADDED=1
pve-restic set-secret "$S" repo < "$RESTIC_PASSWORD_FILE" >/dev/null
pve-restic set-secret "$S" rest < /etc/pve/priv/storage/restic-rest.rest-pw >/dev/null
qm status "$VM_SRC" | grep -q running || qm start "$VM_SRC"

# Without a fleecing default a VM backup must refuse with the instruction to run the CLI.
vzdump "$VM_SRC" --storage "$S" --mode snapshot > "$ART/backup-refused.log" 2>&1 \
  && { record "$NAME" FAIL "a VM backup ran without fleecing configured"; exit 1; }
assert_grep 'fleecing is not configured' "$ART/backup-refused.log" \
  || { record "$NAME" FAIL "the refusal does not name the missing fleecing configuration: $(tail -3 "$ART/backup-refused.log")"; exit 1; }
assert_grep 'pve-restic fleecing configure <storage>' "$ART/backup-refused.log" \
  || { record "$NAME" FAIL "the refusal does not tell the operator which command to run"; exit 1; }
[ -z "$(newest_volid "$S" $VM_SRC)" ] \
  || { record "$NAME" FAIL "the refused backup published a recovery point"; exit 1; }

# The CLI writes the node-wide default, and the same backup now succeeds using it.
pve-restic fleecing configure "$CHOICE" > "$ART/fleecing-configure.log" 2>&1 \
  || { record "$NAME" FAIL "pve-restic fleecing configure failed: $(tail -2 "$ART/fleecing-configure.log")"; exit 1; }
assert_grep "^[[:space:]]*fleecing[[:space:]]*:[[:space:]]*enabled=1,storage=$CHOICE[[:space:]]*$" "$VZDUMP_CONF" \
  || { record "$NAME" FAIL "the CLI did not write 'fleecing: enabled=1,storage=$CHOICE' to $VZDUMP_CONF"; exit 1; }

# No --fleecing on the command line: the default from /etc/vzdump.conf must be used. Proxmox refuses an
# external provider without fleecing, so a successful backup proves the default was applied.
vzdump "$VM_SRC" --storage "$S" --mode snapshot > "$ART/backup.log" 2>&1 \
  || { record "$NAME" FAIL "a backup relying on the configured fleecing default failed: $(tail -2 "$ART/backup.log")"; exit 1; }
VOLID=$(newest_volid "$S" $VM_SRC)
[ -n "$VOLID" ] || { record "$NAME" FAIL "the backup published no recovery point"; exit 1; }

restore_config
CONF_CHANGED=0
record "$NAME" PASS "the install never prompts and leaves $VZDUMP_CONF untouched; a VM backup without fleecing refuses with the 'pve-restic fleecing configure' instruction; 'pve-restic fleecing configure $CHOICE' writes the default and the backup then succeeds ($VOLID)"
