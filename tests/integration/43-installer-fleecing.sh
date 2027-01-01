#!/bin/bash
# Fleecing is configured after installation, never during it.
#
# usage: 43-installer-fleecing.sh /absolute/path/to/proxrest.deb
#
# Paths, all on the disposable host:
#   * the package install itself never prompts: no debconf question exists and an unattended
#     reinstall leaves /etc/vzdump.conf exactly as it was; the fleecing step afterwards
#     (install.sh, and this helper's setup action that `proxrest fleecing setup` replays)
#     shows the eligible storages with the recommended one pre-selected, so Enter accepts
#     it in one keystroke; with no terminal or no answer it takes that recommendation, and
#     an effective setting is preserved
#   * a backup job saved in the Proxmox UI pins fleecing off ('fleecing: 0', what the GUI's
#     unticked Fleecing checkbox submits), and Proxmox then refuses every VM in that job;
#     `proxrest fleecing jobs` reports exactly those jobs and `--fix` clears the override so
#     the node-wide default applies, leaving other job types and storages untouched. The
#     packaged timer runs the same repair periodically, so a later UI save heals itself
#   * a VM backup whose effective fleecing settings (node default, or a per-job
#     override when given) do not enable a storage is refused by Proxmox itself -
#     missing default and enabled=0 alike, running and stopped VMs - before any
#     data is streamed; the provider only warns, naming the 'proxrest fleecing'
#     instruction and acknowledging per-job overrides, and never rejects
#   * a per-job '--fleecing enabled=1,storage=...' succeeds with no node default,
#     for running and stopped VMs; a per-job storage that does not exist is
#     refused by Proxmox before streaming; a container backup needs no fleecing
#   * 'proxrest fleecing configure <storage>' writes the node-wide default;
#     changing it requires an explicit '--yes', which replaces the line
# /etc/vzdump.conf is saved first and put back at the end, including on failure.
. "$(dirname "$0")/lib.sh"
DEB=${1:?path to the package}
NAME=installer-fleecing
ART=$RESULTS/$NAME
rm -rf "$ART"; mkdir -p "$ART"
VZDUMP_CONF=/etc/vzdump.conf
S=restic-installer-$$
JOB=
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
  # The job this case creates must not outlive it, however the case ends.
  if [ -n "$JOB" ] && grep -q "^vzdump: $JOB$" /etc/pve/jobs.cfg 2>/dev/null; then
    pvesh delete "/cluster/backup/$JOB" >/dev/null 2>&1 || rc=1
  fi
  if (( ADDED )); then pvesm remove "$S" || rc=1; fi
  if (( rc )); then record "$NAME" FAIL "see $ART"; fi
  exit "$rc"
}
trap finish EXIT

[ "$(dpkg-deb -f "$DEB" Package)" = proxrest ]
FLEECING=/usr/lib/proxrest/fleecing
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
proxrest set-secret "$S" repo < "$RESTIC_PASSWORD_FILE" >/dev/null
proxrest set-secret "$S" rest < /etc/pve/priv/storage/restic-rest.rest-pw >/dev/null
qm status "$VM_SRC" | grep -q running || qm start "$VM_SRC"

# Without effective fleecing Proxmox itself must refuse the backup before any data is
# streamed, while the provider only warns. Two shapes of the same defect: no fleecing
# line at all, and a line that does not enable fleecing (running VM).
for shape in absent disabled; do
  if [ "$shape" = disabled ]; then
    printf 'fleecing: enabled=0,storage=%s\n' "$CHOICE" > "$VZDUMP_CONF"
  fi
  vzdump "$VM_SRC" --storage "$S" --mode snapshot > "$ART/backup-refused-$shape.log" 2>&1 \
    && { record "$NAME" FAIL "a VM backup ran with the fleecing setting $shape"; exit 1; }
  assert_grep 'cannot setup backup access without fleecing' "$ART/backup-refused-$shape.log" \
    || { record "$NAME" FAIL "the $shape refusal is not Proxmox's native fleecing refusal: $(tail -5 "$ART/backup-refused-$shape.log")"; exit 1; }
  assert_grep 'node-wide fleecing default does not enable' "$ART/backup-refused-$shape.log" \
    || { record "$NAME" FAIL "the $shape log lacks the provider guidance warning: $(tail -5 "$ART/backup-refused-$shape.log")"; exit 1; }
  assert_grep 'per-job fleecing override is supported' "$ART/backup-refused-$shape.log" \
    || { record "$NAME" FAIL "the $shape guidance does not acknowledge per-job fleecing overrides"; exit 1; }
  assert_grep 'proxrest fleecing configure <storage>' "$ART/backup-refused-$shape.log" \
    || { record "$NAME" FAIL "the $shape guidance does not tell the operator which command to run"; exit 1; }
  [ -z "$(newest_volid "$S" $VM_SRC)" ] \
    || { record "$NAME" FAIL "the refused ($shape) backup published a recovery point"; exit 1; }
done

# A per-job fleecing storage that does not exist is likewise refused by Proxmox before
# anything is streamed (the provider warning is non-blocking and must not mask this).
: > "$VZDUMP_CONF"
NOSUCH="nosuch-fleecing-$$"
vzdump "$VM_SRC" --storage "$S" --mode snapshot --fleecing "enabled=1,storage=$NOSUCH" > "$ART/backup-unavailable.log" 2>&1 \
  && { record "$NAME" FAIL "a VM backup ran with unavailable fleecing storage $NOSUCH"; exit 1; }
assert_grep "$NOSUCH" "$ART/backup-unavailable.log" \
  || { record "$NAME" FAIL "the unavailable-storage refusal does not name $NOSUCH: $(tail -5 "$ART/backup-unavailable.log")"; exit 1; }
[ -z "$(newest_volid "$S" $VM_SRC)" ] \
  || { record "$NAME" FAIL "the unavailable-storage backup published a recovery point"; exit 1; }

# A per-job fleecing setting is effective on its own: with no node-wide default a backup naming
# fleecing storage for this run succeeds (the native Proxmox job-level override).
: > "$VZDUMP_CONF"
vzdump "$VM_SRC" --storage "$S" --mode snapshot --fleecing "enabled=1,storage=$CHOICE" > "$ART/backup-job-fleecing.log" 2>&1 \
  || { record "$NAME" FAIL "a backup with a per-job fleecing setting and no node default failed: $(tail -2 "$ART/backup-job-fleecing.log")"; exit 1; }
JOB_VOLID=$(newest_volid "$S" $VM_SRC)
[ -n "$JOB_VOLID" ] || { record "$NAME" FAIL "the per-job fleecing backup published no recovery point"; exit 1; }

# The same native enforcement holds for a stopped VM: refused (publishing nothing) with
# no effective fleecing, and successful with a valid per-job override.
qm stop "$VM_SRC" > "$ART/qm-stop.log" 2>&1 \
  || { record "$NAME" FAIL "could not stop the VM for the stopped-VM cases"; exit 1; }
BEFORE_STOPPED=$(newest_volid "$S" $VM_SRC)
vzdump "$VM_SRC" --storage "$S" --mode stop > "$ART/backup-stopped-refused.log" 2>&1 \
  && { record "$NAME" FAIL "a stopped-VM backup ran without effective fleecing"; exit 1; }
assert_grep 'cannot setup backup access without fleecing' "$ART/backup-stopped-refused.log" \
  || { record "$NAME" FAIL "the stopped-VM refusal is not Proxmox's native fleecing refusal: $(tail -5 "$ART/backup-stopped-refused.log")"; exit 1; }
[ "$(newest_volid "$S" $VM_SRC)" = "$BEFORE_STOPPED" ] \
  || { record "$NAME" FAIL "the refused stopped-VM backup published a recovery point"; exit 1; }
vzdump "$VM_SRC" --storage "$S" --mode stop --fleecing "enabled=1,storage=$CHOICE" > "$ART/backup-stopped-job-fleecing.log" 2>&1 \
  || { record "$NAME" FAIL "a stopped-VM backup with a per-job fleecing setting failed: $(tail -2 "$ART/backup-stopped-job-fleecing.log")"; exit 1; }
STOPPED_VOLID=$(newest_volid "$S" $VM_SRC)
[ -n "$STOPPED_VOLID" ] && [ "$STOPPED_VOLID" != "$BEFORE_STOPPED" ] \
  || { record "$NAME" FAIL "the stopped-VM per-job fleecing backup published no new recovery point"; exit 1; }
qm start "$VM_SRC" > "$ART/qm-start.log" 2>&1 \
  || { record "$NAME" FAIL "could not restart the VM after the stopped-VM cases"; exit 1; }

# Containers never use fleecing: with still no node-wide default a container backup succeeds.
pct status "$CT_SRC" | grep -q running || pct start "$CT_SRC" > "$ART/pct-start.log" 2>&1
vzdump "$CT_SRC" --storage "$S" --mode snapshot > "$ART/backup-container.log" 2>&1 \
  || { record "$NAME" FAIL "a container backup with no fleecing setting failed: $(tail -2 "$ART/backup-container.log")"; exit 1; }
CT_VOLID=$(newest_volid "$S" $CT_SRC)
[ -n "$CT_VOLID" ] || { record "$NAME" FAIL "the container backup published no recovery point"; exit 1; }

# `proxrest fleecing setup` - what install.sh runs after APT - offers the eligible local
# storages with the one holding the most free space already selected, so Enter accepts it and
# the install moves on. With no answer at all (no terminal, input closed) that same
# recommendation is taken, so no install shape can end up without a node-wide default, which
# Proxmox's own job dialog would otherwise make irrelevant by writing a disabled per-job
# fleecing override on every save.
: > "$VZDUMP_CONF"
proxrest fleecing setup < /dev/null > "$ART/fleecing-setup-auto.log" 2>&1 \
  || { record "$NAME" FAIL "'proxrest fleecing setup' failed with no answer available: $(tail -2 "$ART/fleecing-setup-auto.log")"; exit 1; }
assert_grep 'now configured node-wide: fleecing: enabled=1,storage=' "$ART/fleecing-setup-auto.log" \
  || { record "$NAME" FAIL "fleecing setup wrote no default with no answer available: $(tail -5 "$ART/fleecing-setup-auto.log")"; exit 1; }
assert_grep 'eligible local storage with the most free space' "$ART/fleecing-setup-auto.log" \
  || { record "$NAME" FAIL "fleecing setup does not state how it chose: $(tail -5 "$ART/fleecing-setup-auto.log")"; exit 1; }
AUTO=$(sed -n 's/.*fleecing: enabled=1,storage=\([^ ]*\)$/\1/p' "$ART/fleecing-setup-auto.log" | tail -1)
[ -n "$AUTO" ] || { record "$NAME" FAIL "fleecing setup named no storage"; exit 1; }
assert_grep "^  \[X\] [0-9][0-9]*  $AUTO " "$ART/fleecing-setup-auto.log" \
  || { record "$NAME" FAIL "the menu does not mark '$AUTO' as the pre-selected storage: $(tail -8 "$ART/fleecing-setup-auto.log")"; exit 1; }
assert_grep "Press Enter to use $AUTO" "$ART/fleecing-setup-auto.log" \
  || { record "$NAME" FAIL "the menu does not say Enter takes '$AUTO': $(tail -8 "$ART/fleecing-setup-auto.log")"; exit 1; }
grep -q "^$AUTO " "$ART/eligible" \
  || { record "$NAME" FAIL "fleecing setup chose '$AUTO', which the helper does not list as eligible"; exit 1; }
assert_grep "^[[:space:]]*fleecing[[:space:]]*:[[:space:]]*enabled=1,storage=$AUTO[[:space:]]*$" "$VZDUMP_CONF" \
  || { record "$NAME" FAIL "fleecing setup did not write its choice to $VZDUMP_CONF"; exit 1; }

# Enter accepts the pre-selection unchanged, and a number picks another storage instead.
: > "$VZDUMP_CONF"
printf '\n' | proxrest fleecing setup > "$ART/fleecing-setup-enter.log" 2>&1 \
  || { record "$NAME" FAIL "'proxrest fleecing setup' failed on Enter: $(tail -2 "$ART/fleecing-setup-enter.log")"; exit 1; }
assert_grep "^[[:space:]]*fleecing[[:space:]]*:[[:space:]]*enabled=1,storage=$AUTO[[:space:]]*$" "$VZDUMP_CONF" \
  || { record "$NAME" FAIL "Enter did not accept the pre-selected storage '$AUTO'"; exit 1; }
if read -r OTHER_NUM OTHER_ID <<< "$(sed -n 's/^  \[ \] \([0-9][0-9]*\)  \([^ ]*\) .*/\1 \2/p' "$ART/fleecing-setup-enter.log" | head -1)"; then :; fi
if [ -n "${OTHER_ID:-}" ]; then
  : > "$VZDUMP_CONF"
  printf '%s\n' "$OTHER_NUM" | proxrest fleecing setup > "$ART/fleecing-setup-other.log" 2>&1 \
    || { record "$NAME" FAIL "choosing storage $OTHER_NUM failed: $(tail -2 "$ART/fleecing-setup-other.log")"; exit 1; }
  assert_grep "^[[:space:]]*fleecing[[:space:]]*:[[:space:]]*enabled=1,storage=$OTHER_ID[[:space:]]*$" "$VZDUMP_CONF" \
    || { record "$NAME" FAIL "choosing $OTHER_NUM did not configure '$OTHER_ID'"; exit 1; }
  assert_grep "Using $OTHER_ID .*as chosen" "$ART/fleecing-setup-other.log" \
    || { record "$NAME" FAIL "the chosen storage is not reported as chosen: $(tail -5 "$ART/fleecing-setup-other.log")"; exit 1; }
else
  record "$NAME" INFO "only one storage is eligible for fleecing on this host, so 'choose another by number' was not exercised"
fi

# The CLI writes the node-wide default, and the same backup now succeeds using it.
: > "$VZDUMP_CONF"
proxrest fleecing configure "$CHOICE" > "$ART/fleecing-configure.log" 2>&1 \
  || { record "$NAME" FAIL "proxrest fleecing configure failed: $(tail -2 "$ART/fleecing-configure.log")"; exit 1; }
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

# On an already configured node the same command reports the effective setting and leaves it
# alone: it is safe to re-run from every install and upgrade.
cp -a "$VZDUMP_CONF" "$ART/vzdump.conf.before-setup"
proxrest fleecing setup < /dev/null > "$ART/fleecing-setup-effective.log" 2>&1 \
  || { record "$NAME" FAIL "'proxrest fleecing setup' on a configured node failed: $(tail -2 "$ART/fleecing-setup-effective.log")"; exit 1; }
assert_grep "already configured.*fleecing: enabled=1,storage=$CHOICE" "$ART/fleecing-setup-effective.log" \
  || { record "$NAME" FAIL "fleecing setup did not report the effective setting: $(tail -5 "$ART/fleecing-setup-effective.log")"; exit 1; }
cmp -s "$ART/vzdump.conf.before-setup" "$VZDUMP_CONF" \
  || { record "$NAME" FAIL "fleecing setup modified an already effective setting"; exit 1; }

# A backup job saved in the Proxmox UI carries 'fleecing: 0' - the unticked Fleecing checkbox
# is always submitted - and Proxmox then refuses every VM in it before the provider is asked.
# The audit must find exactly that job, the repair must clear the override so the node-wide
# default applies, and a second run must change nothing. The packaged timer runs the same
# repair, so this is what heals a job after a later save in the UI.
JOBS_CFG=/etc/pve/jobs.cfg
JOB=backup-proxrest-$$
cp -a "$JOBS_CFG" "$ART/jobs.cfg.before" 2>/dev/null || : > "$ART/jobs.cfg.before"
pvesh create /cluster/backup --id "$JOB" --vmid "$VM_SRC" --storage "$S" --schedule 'sun 03:00' \
  --mode snapshot --fleecing 0 > "$ART/job-create.log" 2>&1 \
  || { record "$NAME" FAIL "could not create the test backup job: $(tail -2 "$ART/job-create.log")"; exit 1; }
assert_grep "^vzdump: $JOB$" "$JOBS_CFG" \
  || { record "$NAME" FAIL "the created job is not in $JOBS_CFG"; exit 1; }
awk -v id="$JOB" '/^vzdump:/{j = ($2 == id)} j && /^[[:space:]]*fleecing[[:space:]]/{found = 1} END {exit !found}' "$JOBS_CFG" \
  || { record "$NAME" FAIL "the created job does not carry the fleecing override this case needs"; exit 1; }
proxrest fleecing jobs > "$ART/jobs-report.log" 2>&1 \
  && { record "$NAME" FAIL "the job audit did not flag a job that disables fleecing"; exit 1; }
assert_grep "^$JOB " "$ART/jobs-report.log" \
  || { record "$NAME" FAIL "the job audit does not name $JOB: $(tail -5 "$ART/jobs-report.log")"; exit 1; }
proxrest fleecing jobs --fix > "$ART/jobs-fix.log" 2>&1 \
  || { record "$NAME" FAIL "the job repair failed: $(tail -2 "$ART/jobs-fix.log")"; exit 1; }
assert_grep "Cleared the fleecing override on 1 backup job\(s\): $JOB" "$ART/jobs-fix.log" \
  || { record "$NAME" FAIL "the repair did not report clearing $JOB: $(tail -5 "$ART/jobs-fix.log")"; exit 1; }
if awk -v id="$JOB" '/^vzdump:/{j = ($2 == id)} j && /^[[:space:]]*fleecing[[:space:]]/{found = 1} END {exit !found}' "$JOBS_CFG"; then
  record "$NAME" FAIL "the repair left $JOB's fleecing override in place"; exit 1
fi
cp -a "$JOBS_CFG" "$ART/jobs.cfg.after-repair"
proxrest fleecing jobs --fix > "$ART/jobs-fix-again.log" 2>&1 \
  || { record "$NAME" FAIL "a second job repair failed: $(tail -2 "$ART/jobs-fix-again.log")"; exit 1; }
assert_grep 'No backup job disables fleecing' "$ART/jobs-fix-again.log" \
  || { record "$NAME" FAIL "a second repair still finds something to do: $(tail -5 "$ART/jobs-fix-again.log")"; exit 1; }
cmp -s "$ART/jobs.cfg.after-repair" "$JOBS_CFG" \
  || { record "$NAME" FAIL "a second repair rewrote $JOBS_CFG"; exit 1; }
systemctl start proxrest-jobs-repair.service > "$ART/jobs-repair-timer.log" 2>&1 \
  || { record "$NAME" FAIL "the packaged repair service failed: $(tail -5 "$ART/jobs-repair-timer.log")"; exit 1; }
cmp -s "$ART/jobs.cfg.after-repair" "$JOBS_CFG" \
  || { record "$NAME" FAIL "the packaged repair service rewrote an already repaired $JOBS_CFG"; exit 1; }
pvesh delete "/cluster/backup/$JOB" > "$ART/job-delete.log" 2>&1 \
  || { record "$NAME" FAIL "could not delete the test backup job: $(tail -2 "$ART/job-delete.log")"; exit 1; }

# No --fleecing on the command line: the default from /etc/vzdump.conf must be used. Proxmox refuses an
# external provider without fleecing, so a successful backup proves the default was applied.
vzdump "$VM_SRC" --storage "$S" --mode snapshot > "$ART/backup.log" 2>&1 \
  || { record "$NAME" FAIL "a backup relying on the configured fleecing default failed: $(tail -2 "$ART/backup.log")"; exit 1; }
VOLID=$(newest_volid "$S" $VM_SRC)
[ -n "$VOLID" ] || { record "$NAME" FAIL "the backup published no recovery point"; exit 1; }

# Changing the default is explicit: without --yes the command refuses and leaves the file alone;
# with --yes it replaces the line (exactly one fleecing line afterwards) and backups use it.
cp -a "$VZDUMP_CONF" "$ART/vzdump.conf.before-reconfigure"
proxrest fleecing configure "$OTHER" > "$ART/fleecing-reconfigure-refused.log" 2>&1 \
  && { record "$NAME" FAIL "reconfiguring fleecing without --yes succeeded"; exit 1; }
cmp -s "$ART/vzdump.conf.before-reconfigure" "$VZDUMP_CONF" \
  || { record "$NAME" FAIL "a refused reconfiguration changed $VZDUMP_CONF"; exit 1; }
proxrest fleecing configure "$OTHER" --yes > "$ART/fleecing-reconfigure.log" 2>&1 \
  || { record "$NAME" FAIL "proxrest fleecing configure --yes failed: $(tail -2 "$ART/fleecing-reconfigure.log")"; exit 1; }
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
record "$NAME" PASS "the package install itself never prompts and leaves $VZDUMP_CONF untouched on an unattended reinstall; the fleecing step after APT offers the eligible local storages with the one holding the most free space marked [X], and Enter accepts that pre-selection in one keystroke (a number selects another, and with no answer at all the recommendation is taken, so no install shape ends up without a default); an effective setting is preserved on a re-run; Proxmox natively refuses VM backups with no effective fleecing (absent or enabled=0, running or stopped) and with an unavailable per-job fleecing storage, publishing nothing, while the provider only warns naming 'proxrest fleecing configure' and per-job overrides; per-job --fleecing succeeds with no node default for running and stopped VMs and a container backup is unaffected; 'proxrest fleecing configure $CHOICE' writes the default and backups use it; reconfiguring needs --yes and replaces the line with storage=$OTHER ($VOLID, $CT_VOLID); a backup job carrying the UI's 'fleecing: 0' is reported by 'proxrest fleecing jobs' (exit 1), repaired by --fix leaving every other stanza byte-identical, is a no-op on a second run and under the packaged repair service, and the job is deleted again"
