#!/bin/bash
# Fleecing is configured after installation, never during it.
#
# usage: 43-installer-fleecing.sh /absolute/path/to/pve-restic.deb
#
# Paths, all on the disposable host:
#   * the install itself never prompts: no debconf question exists and an unattended
#     reinstall leaves /etc/vzdump.conf exactly as it was
#   * a VM backup whose effective fleecing settings (node default, or a per-job
#     override when given) do not enable a storage fails - missing default and
#     enabled=0 alike - with the instruction to run 'pve-restic fleecing', before
#     any data is streamed
#   * a per-job '--fleecing enabled=1,storage=...' succeeds with no node default
#   * 'pve-restic fleecing configure <storage>' writes the node-wide default;
#     changing it requires an explicit '--yes', which replaces the line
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
# frontend lock and can wedge every later apt run if its terminal disappears. A debconf template
# lives in the control archive, not the payload, so extract the control archive to check for one
# (dpkg-deb -c lists payload files and would never show it).
mkdir -p "$ART/control"
dpkg-deb -e "$DEB" "$ART/control" > "$ART/control-extract.log" 2>&1 \
  || { record "$NAME" FAIL "could not extract the package control archive"; exit 1; }
if [ -e "$ART/control/templates" ]; then
  record "$NAME" FAIL "the package still ships a debconf template in its control archive"; exit 1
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
OTHER=$(awk -v c="$CHOICE" '$1 != c { print $1; exit }' "$ART/eligible")
[ -n "$OTHER" ] || OTHER=$CHOICE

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

# Without effective fleecing a VM backup must refuse, naming the fix, before any data is streamed.
# Two shapes of the same defect: no fleecing line at all, and a line that does not enable fleecing.
for shape in absent disabled; do
  if [ "$shape" = disabled ]; then
    printf 'fleecing: enabled=0,storage=%s\n' "$CHOICE" > "$VZDUMP_CONF"
  fi
  vzdump "$VM_SRC" --storage "$S" --mode snapshot > "$ART/backup-refused-$shape.log" 2>&1 \
    && { record "$NAME" FAIL "a VM backup ran with the fleecing setting $shape"; exit 1; }
  assert_grep 'fleecing is not effectively configured' "$ART/backup-refused-$shape.log" \
    || { record "$NAME" FAIL "the $shape refusal does not name the missing effective fleecing: $(tail -3 "$ART/backup-refused-$shape.log")"; exit 1; }
  assert_grep 'pve-restic fleecing configure <storage>' "$ART/backup-refused-$shape.log" \
    || { record "$NAME" FAIL "the $shape refusal does not tell the operator which command to run"; exit 1; }
  [ -z "$(newest_volid "$S" $VM_SRC)" ] \
    || { record "$NAME" FAIL "the refused ($shape) backup published a recovery point"; exit 1; }
done

# A per-job fleecing setting is effective on its own: with no node-wide default a backup naming
# fleecing storage for this run succeeds (the native Proxmox job-level override).
: > "$VZDUMP_CONF"
vzdump "$VM_SRC" --storage "$S" --mode snapshot --fleecing "enabled=1,storage=$CHOICE" > "$ART/backup-job-fleecing.log" 2>&1 \
  || { record "$NAME" FAIL "a backup with a per-job fleecing setting and no node default failed: $(tail -2 "$ART/backup-job-fleecing.log")"; exit 1; }
JOB_VOLID=$(newest_volid "$S" $VM_SRC)
[ -n "$JOB_VOLID" ] || { record "$NAME" FAIL "the per-job fleecing backup published no recovery point"; exit 1; }

# The CLI writes the node-wide default, and the same backup now succeeds using it.
pve-restic fleecing configure "$CHOICE" > "$ART/fleecing-configure.log" 2>&1 \
  || { record "$NAME" FAIL "pve-restic fleecing configure failed: $(tail -2 "$ART/fleecing-configure.log")"; exit 1; }
assert_grep "^[[:space:]]*fleecing[[:space:]]*:[[:space:]]*enabled=1,storage=$CHOICE[[:space:]]*$" "$VZDUMP_CONF" \
  || { record "$NAME" FAIL "the CLI did not write 'fleecing: enabled=1,storage=$CHOICE' to $VZDUMP_CONF"; exit 1; }
# On an already configured node the helper still reports the choices (and the existing setting
# via status); an empty list must not be mistaken for "no eligible storage".
$FLEECING list > "$ART/eligible-configured" 2>&1
[ -s "$ART/eligible-configured" ] \
  || { record "$NAME" FAIL "fleecing list is empty on an already configured node"; exit 1; }
$FLEECING status > "$ART/fleecing-status.log" 2>&1 \
  || { record "$NAME" FAIL "fleecing status does not report the configured node default"; exit 1; }
assert_grep "fleecing: enabled=1,storage=$CHOICE" "$ART/fleecing-status.log" \
  || { record "$NAME" FAIL "fleecing status does not print the existing setting"; exit 1; }

# No --fleecing on the command line: the default from /etc/vzdump.conf must be used. Proxmox refuses an
# external provider without fleecing, so a successful backup proves the default was applied.
vzdump "$VM_SRC" --storage "$S" --mode snapshot > "$ART/backup.log" 2>&1 \
  || { record "$NAME" FAIL "a backup relying on the configured fleecing default failed: $(tail -2 "$ART/backup.log")"; exit 1; }
VOLID=$(newest_volid "$S" $VM_SRC)
[ -n "$VOLID" ] || { record "$NAME" FAIL "the backup published no recovery point"; exit 1; }

# Changing the default is explicit: without --yes the command refuses and leaves the file alone;
# with --yes it replaces the line (exactly one fleecing line afterwards) and backups use it.
cp -a "$VZDUMP_CONF" "$ART/vzdump.conf.before-reconfigure"
pve-restic fleecing configure "$OTHER" > "$ART/fleecing-reconfigure-refused.log" 2>&1 \
  && { record "$NAME" FAIL "reconfiguring fleecing without --yes succeeded"; exit 1; }
cmp -s "$ART/vzdump.conf.before-reconfigure" "$VZDUMP_CONF" \
  || { record "$NAME" FAIL "a refused reconfiguration changed $VZDUMP_CONF"; exit 1; }
pve-restic fleecing configure "$OTHER" --yes > "$ART/fleecing-reconfigure.log" 2>&1 \
  || { record "$NAME" FAIL "pve-restic fleecing configure --yes failed: $(tail -2 "$ART/fleecing-reconfigure.log")"; exit 1; }
[ "$(grep -c '^[[:space:]]*fleecing[[:space:]]*:' "$VZDUMP_CONF")" = 1 ] \
  || { record "$NAME" FAIL "reconfiguration left other than one fleecing line in $VZDUMP_CONF"; exit 1; }
assert_grep "^[[:space:]]*fleecing[[:space:]]*:[[:space:]]*enabled=1,storage=$OTHER[[:space:]]*$" "$VZDUMP_CONF" \
  || { record "$NAME" FAIL "--yes did not replace the fleecing line with storage=$OTHER"; exit 1; }
vzdump "$VM_SRC" --storage "$S" --mode snapshot > "$ART/backup-reconfigured.log" 2>&1 \
  || { record "$NAME" FAIL "a backup relying on the reconfigured fleecing default failed: $(tail -2 "$ART/backup-reconfigured.log")"; exit 1; }
VOLID=$(newest_volid "$S" $VM_SRC)
[ -n "$VOLID" ] || { record "$NAME" FAIL "the reconfigured-default backup published no recovery point"; exit 1; }

restore_config
CONF_CHANGED=0
record "$NAME" PASS "the install never prompts and leaves $VZDUMP_CONF untouched; VM backups with no effective fleecing (absent or enabled=0) refuse with the 'pve-restic fleecing configure' instruction and publish nothing; a per-job --fleecing succeeds with no node default; 'pve-restic fleecing configure $CHOICE' writes the default and backups use it; reconfiguring needs --yes and replaces the line with storage=$OTHER ($VOLID)"
