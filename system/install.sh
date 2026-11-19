#!/bin/bash
# Installs, upgrades, uninstalls or recovers the Omarchy VivoBook Charge Limit
# backend. Run as root:
#
#   sudo ./system/install.sh [--limit 50-100] [--passwordless] [--ignore-conflicts] [--migrate]
#   sudo ./system/install.sh --recover
#   sudo /usr/local/libexec/vivobook-charge-limit/uninstall.sh [--keep-limit] [--keep-config] [--keep-modified]
#
#   --limit N           starting limit for a new install (default 80)
#   --passwordless      also install a polkit rule so "wheel" users in an active
#                       local session change the limit without a password
#   --ignore-conflicts  install even if another tool (TLP, asusd, ...) also sets
#                       the threshold. It never allows overwriting a file.
#   --migrate           replace a backend from an earlier release (v1.0.0 or the
#                       assem.charge-limit plugin). Only files that match a
#                       released version byte for byte are touched.
#   --recover           only finish or undo an interrupted install/uninstall
#
# Safety rules:
#   - Nothing that already exists is overwritten or removed unless this
#     installer created it (recorded with its sha256 in
#     /var/lib/vivobook-charge-limit/install-state) or it is a verified file of
#     an earlier release (--migrate). Anything else, including systemd masks,
#     symlinks, drop-ins and units with our names, stops the install with exit 3
#     before any change. There is no option to override this.
#   - Every change is a transaction with an on-disk journal and backups in
#     /var/lib/vivobook-charge-limit/txn. Each step is journaled (and synced)
#     before it is made, so even after SIGKILL or a power cut the next run of
#     this script (any mode) finishes or undoes it. INT/TERM/HUP undo at once.
#   - Uninstall removes only files whose content, mode and owner still match
#     what was installed. Files changed after installation are kept and listed;
#     without --keep-modified the uninstall then changes nothing (exit 3).
#
# DESTDIR=/some/dir stages the files there for packaging (no checks, no state,
# no systemctl, no sysfs write).
#
# Exit: 0 ok, 1 failed (rolled back) or not installed, 2 usage,
#       3 refused: a conflict, an unverifiable file or a modified file
#         (nothing was changed).
set -uo pipefail
umask 022

VERSION=1.1.0
NAME=vivobook-charge-limit
SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

ACTION=install
LIMIT=80 PASSWORDLESS=no IGNORE_CONFLICTS=no MIGRATE=no
KEEP_LIMIT=no KEEP_CONFIG=no KEEP_MODIFIED=no
usage() {
  echo "usage: install.sh [--limit 50-100] [--passwordless] [--ignore-conflicts] [--migrate]" >&2
  echo "       install.sh --recover" >&2
  echo "       install.sh --uninstall [--keep-limit] [--keep-config] [--keep-modified]" >&2
  exit 2
}
install_opts=0 uninstall_opts=0
while (($#)); do
  case $1 in
    --limit) (($# >= 2)) || usage; LIMIT=$2; install_opts=1; shift 2; continue ;;
    --passwordless) PASSWORDLESS=yes; install_opts=1 ;;
    --ignore-conflicts) IGNORE_CONFLICTS=yes; install_opts=1 ;;
    --migrate) MIGRATE=yes; install_opts=1 ;;
    --recover) [[ $ACTION == install ]] || usage; ACTION=recover ;;
    --uninstall) [[ $ACTION == install ]] || usage; ACTION=uninstall ;;
    --keep-limit) KEEP_LIMIT=yes; uninstall_opts=1 ;;
    --keep-config) KEEP_CONFIG=yes; uninstall_opts=1 ;;
    --keep-modified) KEEP_MODIFIED=yes; uninstall_opts=1 ;;
    *) usage ;;
  esac
  shift
done
case $ACTION in
  install) ((uninstall_opts == 0)) || usage ;;
  uninstall) ((install_opts == 0)) || usage ;;
  recover) ((install_opts + uninstall_opts == 0)) || usage ;;
esac
[[ $LIMIT =~ ^[0-9]{1,3}$ ]] && ((10#$LIMIT >= 50 && 10#$LIMIT <= 100)) \
  || { echo "--limit must be 50-100" >&2; exit 2; }

# Modes: system (root, real paths), stage (DESTDIR), test (fake root, fake
# systemctl; only for a non-root user, so root always uses the real paths).
MODE=system ROOT="" SYSTEMCTL=systemctl BUSCTL=busctl FAIL_AT="" KILL_AT="" TERM_AT=""
if [[ -n ${CHARGE_LIMIT_TEST_ROOT:-} && $EUID -ne 0 ]]; then
  MODE=test ROOT=$CHARGE_LIMIT_TEST_ROOT
  SYSTEMCTL=${CHARGE_LIMIT_TEST_SYSTEMCTL:?test mode needs CHARGE_LIMIT_TEST_SYSTEMCTL}
  BUSCTL=${CHARGE_LIMIT_TEST_BUSCTL:-false}
  FAIL_AT=${CHARGE_LIMIT_TEST_FAIL_AT:-}
  KILL_AT=${CHARGE_LIMIT_TEST_KILL_AT:-}
  TERM_AT=${CHARGE_LIMIT_TEST_TERM_AT:-}
elif [[ -n ${DESTDIR:-} ]]; then
  MODE=stage ROOT=$DESTDIR
elif [[ $EUID -ne 0 ]]; then
  echo "Run as root (sudo), or set DESTDIR to stage." >&2
  exit 1
fi
if [[ $MODE == system ]]; then OWN=(-o root -g root) UIDGID="0 0"; else OWN=() UIDGID="$(id -u) $(id -g)"; fi

# ---------- Paths ----------
LIBEXEC=/usr/local/libexec/$NAME
HELPER=$LIBEXEC/$NAME-helper
ENGINE=$LIBEXEC/install.sh
UNINSTALLER=$LIBEXEC/uninstall.sh
SYSD=/etc/systemd/system
UNITS=("$NAME.service" "$NAME-resume.service")
POLICY=/usr/share/polkit-1/actions/io.github.jorgesucre.$NAME.policy
RULE=/etc/polkit-1/rules.d/50-io.github.jorgesucre.$NAME.rules
CONF=/etc/$NAME.conf
STATEDIR=/var/lib/$NAME
STATE=$STATEDIR/install-state
TXN=$STATEDIR/txn
CONF_HEADER="# Battery charge limit. Managed by $NAME; applied at boot and after resume."

# source | destination | mode
FILES=(
  "$NAME-helper|$HELPER|755"
  "install.sh|$ENGINE|755"
  "uninstall.sh|$UNINSTALLER|755"
  "legacy.sha256|$LIBEXEC/legacy.sha256|644"
  "$NAME.service|$SYSD/$NAME.service|644"
  "$NAME-resume.service|$SYSD/$NAME-resume.service|644"
  "io.github.jorgesucre.$NAME.policy|$POLICY|644"
)
RULE_SRC=50-io.github.jorgesucre.$NAME.rules
# What `systemctl enable` would create from the units' [Install] sections
# (tests/run.sh checks that this matches the WantedBy= lines).
LINKS=(
  "$SYSD/multi-user.target.wants/$NAME.service|$SYSD/$NAME.service"
  "$SYSD/suspend.target.wants/$NAME-resume.service|$SYSD/$NAME-resume.service"
  "$SYSD/hibernate.target.wants/$NAME-resume.service|$SYSD/$NAME-resume.service"
  "$SYSD/hybrid-sleep.target.wants/$NAME-resume.service|$SYSD/$NAME-resume.service"
  "$SYSD/suspend-then-hibernate.target.wants/$NAME-resume.service|$SYSD/$NAME-resume.service"
)
# Every place systemd reads unit files, drop-ins or links from.
UNIT_DIRS=(/etc/systemd/system /etc/systemd/system.control /run/systemd/system /run/systemd/system.control
  /run/systemd/transient /run/systemd/generator /run/systemd/generator.early /run/systemd/generator.late
  /usr/local/lib/systemd/system /usr/lib/systemd/system)

# The backend of releases before 1.1.0 (v1.0.0 and the assem.charge-limit plugin).
OLD_LIBEXEC=/usr/local/libexec/charge-limit
OLD_UNITS=(charge-limit.service charge-limit-resume.service)
OLD_FILES=("$SYSD/charge-limit.service" "$SYSD/charge-limit-resume.service"
  "$OLD_LIBEXEC/charge-limit-helper" "$OLD_LIBEXEC/uninstall.sh"
  /usr/share/polkit-1/actions/org.omarchy.charge-limit.policy /etc/polkit-1/rules.d/50-charge-limit.rules)
OLD_CONF=/etc/charge-limit.conf
OLD_CONF_HEADER="# Battery charge limit. Managed by charge-limit; applied at boot and after resume."
LEGACY_HASHES=$SRC/legacy.sha256

say() { echo "$*"; }
warn() { echo "$*" >&2; }
sc() { [[ $MODE == stage ]] && return 0; "$SYSTEMCTL" "$@"; }
exists() { [[ -e $1 || -L $1 ]]; }
sha() { sha256sum <"$1" | cut -d' ' -f1; }
meta() { stat -c '%a %u %g' -- "$1"; }
durable() { sync -f "$ROOT$STATEDIR" 2>/dev/null || sync; }

# Test hooks: fail a named step, or send ourselves SIGKILL / SIGTERM at the
# Nth checkpoint (before and after every journaled change, and during replay).
CP=0
checkpoint() {
  CP=$((CP + 1))
  [[ $MODE == test && -n $KILL_AT && $CP == "$KILL_AT" ]] && kill -KILL $$
  [[ $MODE == test && -n $TERM_AT && $CP == "$TERM_AT" ]] && kill -TERM $$
  return 0
}
step() {
  echo "  - $1"
  [[ -n $FAIL_AT && $FAIL_AT == "$1" ]] && { echo "    (simulated failure)" >&2; return 1; }
  return 0
}

# ---------- Install state (ownership record) ----------
declare -A S_FILE=() S_LINK=()
S_DIRS=() S_CONF="" S_MIGRATED=() S_ID=""
read_state() {  # 0 read, 1 none, 2 unusable
  local f=$ROOT$STATE kind a b c d e
  exists "$f" || return 1
  [[ -f $f && ! -L $f ]] || { warn "$STATE is not a regular file"; return 2; }
  if [[ $MODE == system ]]; then
    [[ $(stat -c %u "$f") == 0 ]] && ! (( 8#$(stat -c %a "$f") & 8#022 )) \
      || { warn "$STATE must be owned by root and not writable by others"; return 2; }
  fi
  while IFS=$'\t' read -r kind a b c d e; do
    case $kind in
      format) [[ $a == 1 ]] || { warn "$STATE has an unknown format"; return 2; } ;;
      version) ;;
      id) S_ID=$a ;;
      file) S_FILE[$a]="$b $c $d $e" ;;
      link) S_LINK[$a]=$b ;;
      dir) S_DIRS+=("$a") ;;
      conf) S_CONF=$a ;;
      migrated) S_MIGRATED+=("$a") ;;
      *) warn "$STATE has an invalid line"; return 2 ;;
    esac
  done <"$f"
  return 0
}
owned_file() { [[ -n ${S_FILE[$1]:-} ]]; }
owned_link() { [[ -n ${S_LINK[$1]:-} ]]; }
file_status() {  # ok | missing | modified, against the record
  local d=$ROOT$1
  exists "$d" || { echo missing; return; }
  [[ -f $d && ! -L $d ]] || { echo modified; return; }
  [[ "$(sha "$d") $(meta "$d")" == "${S_FILE[$1]}" ]] && echo ok || echo modified
}
link_status() {
  local d=$ROOT$1
  [[ -L $d ]] || { exists "$d" && echo modified || echo missing; return; }
  [[ $(readlink -- "$d") == "${S_LINK[$1]}" ]] && echo ok || echo modified
}

# The exact three-line file that the helper writes. Sets C_ENABLED/C_LIMIT.
conf_identity() {  # path header
  local d=$ROOT$1 l=()
  [[ -f $d && ! -L $d ]] || return 1
  (($(stat -c %s "$d") <= 4096)) || return 1
  [[ $(meta "$d") == "644 $UIDGID" ]] || return 1
  [[ $(tail -c 1 "$d" | od -An -c | tr -d ' ') == '\n' ]] || return 1
  mapfile -t l <"$d"
  ((${#l[@]} == 3)) && [[ ${l[0]} == "$2" ]] || return 1
  [[ ${l[1]} =~ ^ENABLED=(yes|no)$ ]] || return 1
  C_ENABLED=${BASH_REMATCH[1]}
  [[ ${l[2]} =~ ^LIMIT=([0-9]{2,3})$ ]] && ((10#${BASH_REMATCH[1]} >= 50 && 10#${BASH_REMATCH[1]} <= 100)) || return 1
  C_LIMIT=$((10#${BASH_REMATCH[1]}))
}

# ---------- Journal and transaction ----------
J="" NB=0 IN_TXN=no
NEWDIRS=()
tmpof() { echo "$1.$NAME-new"; }
jw() {  # append one tab-separated record, durably, before the change it describes
  local IFS=$'\t'
  printf '%s\n' "$*" >>"$J" || return 1
  durable
  checkpoint
}
# ---------- State directory identity ----------
# Every directory this installer makes under /var/lib (the state directory and,
# while it is being created or deleted, .new and .old) holds a file "owner"
# with a random id. The id is repeated in the install record and the journal.
# A directory is treated as ours only if it has exactly the expected entries,
# modes and owner, no symlinks, and every id in it agrees. Anything else is
# refused and left alone, even if it is empty.
STAGING=/var/lib/.$NAME.new
TRASH=/var/lib/.$NAME.old
ID=""
owner_text() { printf '%s state directory %s' "$NAME" "$1"; }
new_id() {
  local u
  # Test hook: a fixed id, so separate test installs can be compared byte for byte.
  if [[ $MODE == test && ${CHARGE_LIMIT_TEST_ID:-} =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
    echo "$CHARGE_LIMIT_TEST_ID"; return 0
  fi
  u=$(cat /proc/sys/kernel/random/uuid 2>/dev/null) || u=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n' \
    | sed -E 's/^(.{8})(.{4})(.{4})(.{4})(.{12})$/\1-\2-\3-\4-\5/')
  [[ $u =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] && echo "$u"
}
# state_dir_id <path> <statedir|staging|trash>: prints the id, or fails.
state_dir_id() {
  local d=$ROOT$1 kind=$2 e id line refs=0
  [[ -d $d && ! -L $d && $(meta "$d") == "755 $UIDGID" ]] || return 1
  e=$d/owner
  [[ -f $e && ! -L $e && $(meta "$e") == "644 $UIDGID" ]] && (($(stat -c %s "$e") < 120)) || return 1
  line=$(cat -- "$e") || return 1
  [[ $line =~ ^$NAME\ state\ directory\ ([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$ ]] || return 1
  id=${BASH_REMATCH[1]}
  [[ $line == "$(owner_text "$id")" && $(stat -c %s "$e") == ${#line} ]] || return 1
  for e in "$d"/* "$d"/.[!.]* "$d"/..?*; do
    exists "$e" || continue
    case ${e##*/} in
      owner) ;;
      install-state | install-state.new)
        [[ $kind != staging && -f $e && ! -L $e && $(meta "$e") == "644 $UIDGID" ]] || return 1 ;;
      txn) [[ -d $e && ! -L $e && $(meta "$e") == "700 $UIDGID" ]] || return 1 ;;
      *) return 1 ;;
    esac
  done
  for e in "$d"/txn/* "$d"/txn/.[!.]* "$d"/txn/..?*; do
    exists "$e" || continue
    case ${e##*/} in
      journal | conf) [[ -f $e && ! -L $e && $(stat -c '%u %g' "$e") == "$UIDGID" ]] || return 1 ;;
      b) [[ -d $e && ! -L $e && $(meta "$e") == "700 $UIDGID" ]] || return 1 ;;
      *) return 1 ;;
    esac
  done
  [[ $kind == staging && -e $d/txn/b ]] && [[ -n $(ls -A -- "$d/txn/b") ]] && return 1
  if [[ -f $d/install-state ]]; then
    grep -qx "id	$id" "$d/install-state" || return 1
    refs=$((refs + 1))
  fi
  if [[ -f $d/txn/journal ]]; then
    while IFS=$'\t' read -r e line kind_or_id; do
      case $e in
        statedir) [[ $line == "$id" ]] || return 1; refs=$((refs + 1)) ;;
        begin) [[ $kind_or_id == "$id" ]] || return 1; refs=$((refs + 1)) ;;
      esac
    done <"$d/txn/journal"
    if [[ $kind == staging && -s $d/txn/journal ]]; then
      [[ $(cat "$d/txn/journal") == "statedir	$id" ]] || return 1
    fi
  fi
  # The live state directory must be referenced by its record or journal.
  [[ $kind == statedir && $refs == 0 ]] && return 1
  echo "$id"
}
# Delete a directory identified above, journal last and the owner file at the
# very end, so a run killed part-way leaves something still identifiable.
dispose_dir() {
  local d=$ROOT$1
  rm -rf -- "$d/txn/b" "$d/txn/conf"
  checkpoint
  rm -f -- "$d/install-state.new" "$d/install-state" "$d/txn/journal"
  checkpoint
  rmdir -- "$d/txn" 2>/dev/null
  checkpoint
  rm -f -- "$d/owner" && rmdir -- "$d"
  sync -f "$ROOT/var/lib" 2>/dev/null || sync
}
refuse_dir() {
  refuse "$1 exists, but it cannot be identified as made by this installer (its owner file, ids, entries, modes or owner do not match). Nothing will be adopted or deleted. Check it, and remove it yourself if it is not needed:" "$1"
}

# The state directory, when we create it, appears atomically with its owner
# file and a journal that says so: it is built as .new, then renamed.
begin_txn() {
  local s=$ROOT$STAGING
  if ! [[ -d $ROOT$STATEDIR ]]; then
    exists "$s" && { warn "unexpected $STAGING"; return 1; }
    ID=$(new_id) || { warn "cannot generate an id"; return 1; }
    install -d "${OWN[@]}" -m 0755 "$s" || return 1
    if ! { owner_text "$ID" >"$s/owner" && chmod 0644 "$s/owner" && sync -f "$s"; }; then
      rm -rf -- "$s"; return 1
    fi
    checkpoint
    install -d "${OWN[@]}" -m 0700 "$s/txn" "$s/txn/b" && printf 'statedir\t%s\n' "$ID" >"$s/txn/journal" \
      && sync -f "$s" || return 1
    checkpoint
    mv -T -- "$s" "$ROOT$STATEDIR" || return 1
  else
    [[ -n $ID ]] || { warn "$STATEDIR was not verified"; return 1; }
    install -d "${OWN[@]}" -m 0700 "$ROOT$TXN" "$ROOT$TXN/b" || return 1
    : >"$ROOT$TXN/journal" || return 1
  fi
  J=$ROOT$TXN/journal
  IN_TXN=yes
  durable
  jw begin "$1" "$ID" || return 1
}
backup_record() {  # kind path: copy the current file aside, then journal it
  local b=$ROOT$TXN/b/$NB
  cp -a --no-dereference -- "$ROOT$2" "$b" || return 1
  durable
  jw "$1" "$2" "$NB" || return 1
  NB=$((NB + 1))
}
op_mkdir() {  # create a directory and missing parents, journaling each
  local d=$1 missing=()
  while ! [[ -d $ROOT$d ]]; do
    exists "$ROOT$d" && { warn "$d is in the way (not a directory)"; return 1; }
    missing=("$d" "${missing[@]}")
    d=$(dirname "$d")
  done
  for d in "${missing[@]}"; do
    jw mkdir "$d" || return 1
    install -d "${OWN[@]}" -m 0755 "$ROOT$d" || return 1
    NEWDIRS+=("$d")
    checkpoint
  done
}
op_put() {  # src dest mode: create or replace a file atomically
  local d=$ROOT$2 t
  t=$(tmpof "$d")
  op_mkdir "$(dirname "$2")" || return 1
  exists "$t" && { warn "unexpected $t; not touching it"; return 1; }
  if exists "$d"; then backup_record replace "$2" || return 1; else jw create "$2" || return 1; fi
  if install "${OWN[@]}" -m "$3" -- "$1" "$t" && mv -fT -- "$t" "$d"; then checkpoint; return 0; fi
  rm -f -- "$t"
  return 1
}
op_link() {  # path target
  local d=$ROOT$1 t
  t=$(tmpof "$d")
  op_mkdir "$(dirname "$1")" || return 1
  exists "$t" && { warn "unexpected $t; not touching it"; return 1; }
  if exists "$d"; then backup_record replace "$1" || return 1; else jw create "$1" || return 1; fi
  if ln -sT -- "$2" "$t" && mv -fT -- "$t" "$d"; then checkpoint; return 0; fi
  rm -f -- "$t"
  return 1
}
op_remove() {
  exists "$ROOT$1" || return 0
  backup_record remove "$1" || return 1
  rm -f -- "$ROOT$1" || return 1
  checkpoint
}
op_rmdir() {  # only if it is an empty directory
  local d=$ROOT$1
  [[ -d $d && ! -L $d ]] || return 0
  [[ -z $(ls -A -- "$d") ]] || return 0
  jw rmdir "$1" "$(stat -c %a "$d")" "$(stat -c %u "$d")" "$(stat -c %g "$d")" || return 1
  rmdir -- "$d" || return 1
  checkpoint
}

restore() {  # path backup-number
  local d=$ROOT$1 b=$ROOT$TXN/b/$2 t
  t=$(tmpof "$d")
  rm -f -- "$t"
  exists "$b" || return 0
  mkdir -p -- "$(dirname "$d")" && cp -a --no-dereference -- "$b" "$t" && mv -fT -- "$t" "$d"
}
# Undo every journaled step, newest first. Safe to repeat if interrupted.
replay_rollback() {
  local lines=() i kind a b c d ok=0
  mapfile -t lines <"$J"
  for ((i = ${#lines[@]} - 1; i >= 0; i--)); do
    IFS=$'\t' read -r kind a b c d <<<"${lines[$i]}"
    case $kind in
      create) rm -f -- "$ROOT$a" "$(tmpof "$ROOT$a")" ;;
      replace | remove) restore "$a" "$b" || { warn "  could not restore $a (copy kept in $TXN/b/$b)"; ok=1; } ;;
      mkdir) rmdir -- "$ROOT$a" 2>/dev/null ;;
      rmdir)
        if ! [[ -d $ROOT$a ]]; then
          if [[ $MODE == system ]]; then install -d -m "$b" -o "$c" -g "$d" "$ROOT$a"; else install -d -m "$b" "$ROOT$a"; fi \
            || { warn "  could not recreate $a"; ok=1; }
        fi ;;
    esac
    checkpoint
  done
  return "$ok"
}
finish_txn() {  # how: install | uninstall | rollback
  local made=no
  [[ -f $J ]] && grep -q '^statedir' "$J" && made=yes
  if [[ $1 == uninstall || ($1 == rollback && $made == yes) ]] && state_dir_id "$STATEDIR" trash >/dev/null; then
    # The whole state directory goes: one atomic rename, then delete.
    mv -T -- "$ROOT$STATEDIR" "$ROOT$TRASH" && sync -f "$ROOT/var/lib" 2>/dev/null
    checkpoint
    dispose_dir "$TRASH"
  else
    # The journal goes last, so a run killed here leaves nothing to replay.
    rm -rf -- "$ROOT$TXN/b" "$ROOT$TXN/conf"
    checkpoint
    rm -f -- "$J"
    checkpoint
    rmdir -- "$ROOT$TXN" 2>/dev/null
    durable
  fi
  IN_TXN=no
  return 0
}
abort() {  # roll back the transaction in progress
  trap - INT TERM HUP
  warn "Failed; rolling back."
  if replay_rollback; then
    rm -f -- "$ROOT$STATE.new"
    finish_txn rollback
    warn "Rolled back. Nothing was changed."
  else
    warn "ROLLBACK INCOMPLETE. The journal and backups are kept in $TXN; run: install.sh --recover"
  fi
  sc daemon-reload >/dev/null 2>&1
  [[ -n ${AFTER_ROLLBACK:-} ]] && $AFTER_ROLLBACK
  exit 1
}
trap '[[ $IN_TXN == yes ]] && abort; exit 1' INT TERM HUP

# Finish (journal says commit) or undo (no commit) an interrupted transaction.
# Also verifies the state directory and sets ID; refuses (exit 3) if it, or a
# leftover .new/.old, cannot be identified as ours.
recover() {
  [[ $MODE == stage ]] && return 0
  if exists "$ROOT$STAGING"; then
    state_dir_id "$STAGING" staging >/dev/null || refuse_dir "$STAGING"
    dispose_dir "$STAGING"   # killed before the rename: nothing else was changed
  fi
  if exists "$ROOT$TRASH"; then
    state_dir_id "$TRASH" trash >/dev/null || refuse_dir "$TRASH"
    dispose_dir "$TRASH"     # killed while deleting it
  fi
  exists "$ROOT$STATEDIR" || return 0
  ID=$(state_dir_id "$STATEDIR" statedir) || refuse_dir "$STATEDIR"
  [[ -d $ROOT$TXN ]] || return 0
  J=$ROOT$TXN/journal
  local op=""
  [[ -f $J ]] && op=$(sed -n 's/^begin\t\([a-z]*\).*/\1/p' "$J" | head -n 1)
  if [[ -f $J ]] && grep -qx commit "$J"; then
    if [[ $op == uninstall ]]; then
      rm -f -- "$ROOT$STATE" "$ROOT$STATE.new"
    elif [[ -f $ROOT$STATE.new ]]; then
      mv -f -- "$ROOT$STATE.new" "$ROOT$STATE" || return 1
    fi
    finish_txn "$op"
    say "Completed an interrupted ${op:-change}."
  else
    if [[ -f $J ]]; then
      replay_rollback || { warn "Could not undo the interrupted change; see $TXN."; return 1; }
    fi
    rm -f -- "$ROOT$STATE.new"
    finish_txn rollback
    say "Undid an interrupted ${op:-change}."
  fi
  sc daemon-reload >/dev/null 2>&1
  # An interrupted uninstall may have reset the threshold already.
  local h=$ROOT$HELPER
  [[ -f $ROOT$STATE && -x $h ]] && "$h" apply >/dev/null 2>&1
  return 0
}

# ---------- Checks ----------
CONFLICTS=() NOTES=()
conflict() { CONFLICTS+=("$1"); }

# Units, masks, links and drop-ins with our names that we do not own.
check_names() {
  local upgrade=$1 u d p pre st
  for u in "${UNITS[@]}"; do
    for d in "${UNIT_DIRS[@]}"; do
      p=$d/$u
      if exists "$ROOT$p" && ! owned_file "$p"; then
        if [[ -L $ROOT$p && $(readlink -- "$ROOT$p") == /dev/null ]]; then conflict "$p is masked (-> /dev/null)"
        else conflict "$p already exists"; fi
      fi
      if exists "$ROOT$p.d"; then
        if [[ $upgrade == yes ]]; then NOTES+=("drop-in directory $p.d changes this unit (left as is)")
        else conflict "drop-in directory $p.d exists"; fi
      fi
    done
    for p in "$ROOT"/etc/systemd/system/*.{wants,requires,upholds}/"$u" \
             "$ROOT"/run/systemd/system/*.{wants,requires,upholds}/"$u" \
             "$ROOT"/usr/lib/systemd/system/*.{wants,requires,upholds}/"$u" \
             "$ROOT"/usr/local/lib/systemd/system/*.{wants,requires,upholds}/"$u"; do
      exists "$p" || continue
      owned_link "${p#"$ROOT"}" || conflict "${p#"$ROOT"} already exists"
    done
    st=$(sc is-enabled "$u" 2>/dev/null)
    case $st in
      "" | not-found) ;;
      enabled) [[ $upgrade == yes ]] || conflict "systemctl reports $u as $st" ;;
      *) if [[ $upgrade == yes ]]; then NOTES+=("systemctl reports $u as $st"); else conflict "systemctl reports $u as $st"; fi ;;
    esac
  done
  # Prefix drop-ins (vivobook-.service.d, ...) apply to our units too.
  for d in "${UNIT_DIRS[@]}"; do
    for pre in vivobook-.service.d vivobook-charge-.service.d vivobook-charge-limit-.service.d; do
      exists "$ROOT$d/$pre" || continue
      if [[ $upgrade == yes ]]; then NOTES+=("drop-in directory $d/$pre changes this unit (left as is)")
      else conflict "drop-in directory $d/$pre exists"; fi
    done
  done
  # Our other paths. The libexec directory holds the root helper that polkit
  # runs, so it must be one we created, root-owned and not writable by others.
  if exists "$ROOT$LIBEXEC"; then
    [[ -d $ROOT$LIBEXEC && ! -L $ROOT$LIBEXEC ]] || conflict "$LIBEXEC exists and is not a directory"
    if [[ " ${S_DIRS[*]} " != *" $LIBEXEC "* ]]; then conflict "$LIBEXEC already exists"
    elif [[ $(meta "$ROOT$LIBEXEC") != "755 $UIDGID" ]]; then conflict "$LIBEXEC changed owner or mode since installation"; fi
    for p in "$ROOT$LIBEXEC"/* "$ROOT$LIBEXEC"/.[!.]*; do
      exists "$p" || continue
      owned_file "${p#"$ROOT"}" || conflict "${p#"$ROOT"} already exists"
    done
  fi
  for p in "$POLICY" "$RULE"; do
    exists "$ROOT$p" || continue
    owned_file "$p" || legacy_file_ok "$p" || conflict "$p already exists"
  done
  if exists "$ROOT$CONF" && [[ -z $S_CONF ]] && ! conf_identity "$CONF" "$CONF_HEADER"; then
    conflict "$CONF already exists and was not written by this plugin"
  fi
  [[ $upgrade == no ]] && exists "$ROOT$STATEDIR" && conflict "$STATEDIR already exists"
  for p in "$STAGING" "$TRASH"; do exists "$ROOT$p" && conflict "$p already exists"; done
}

# Whoever can write to a parent directory can rename our files away and put
# others in their place (for the helper: code that polkit runs as root). So
# every existing ancestor of every installed path must be root-owned and not
# writable by group or others.
check_parents() {
  [[ $MODE == system ]] || return 0
  local p d seen=" "
  for p in "$LIBEXEC/x" "$SYSD/x" "$POLICY" "$RULE" "$CONF" "$STATEDIR/x"; do
    d=$(dirname "$p")
    while :; do
      if [[ $seen != *" $d "* ]] && exists "$d"; then
        seen+="$d "
        local o m
        o=$(stat -L -c %u -- "$d") m=$(stat -L -c %a -- "$d")
        [[ $o == 0 ]] && ! (( 8#$m & 8#022 )) \
          || conflict "$d is owned by uid $o with mode $m: users other than root could replace what is installed below it"
      fi
      [[ $d == / ]] && break
      d=$(dirname "$d")
    done
  done
}

# Other tools that write the threshold (H2). Our own files are skipped by
# ownership, never by name.
check_tools() {
  local svc b f d bat
  for svc in asusd.service tlp.service; do
    [[ $(sc is-enabled "$svc" 2>/dev/null) == enabled* ]] && conflict "$svc is enabled"
    sc is-active --quiet "$svc" 2>/dev/null && conflict "$svc is running"
  done
  for b in asusctl asusd tlp; do
    [[ -x $ROOT/usr/bin/$b ]] && conflict "$b is installed (/usr/bin/$b)"
  done
  for f in "$ROOT"/etc/tlp.conf "$ROOT"/etc/tlp.d/*.conf; do
    [[ -f $f ]] && grep -qsE '^[[:space:]]*(START|STOP)_CHARGE_THRESH' "$f" \
      && conflict "TLP sets charge thresholds in ${f#"$ROOT"}"
  done
  for d in /etc/systemd/system /run/systemd/system /usr/local/lib/systemd/system /usr/lib/systemd/system \
           /etc/tmpfiles.d /run/tmpfiles.d /usr/lib/tmpfiles.d; do
    while IFS= read -r f; do
      f=${f#"$ROOT"}
      owned_file "$f" && continue
      [[ " ${LEG_RM[*]} " == *" $f "* ]] && continue
      conflict "$f writes the charge threshold"
    done < <(grep -rlsE 'charge_control_(start|end)_threshold' "$ROOT$d" 2>/dev/null)
  done
  for d in /etc/udev/rules.d /run/udev/rules.d /usr/lib/udev/rules.d; do
    while IFS= read -r f; do
      conflict "${f#"$ROOT"} assigns the charge threshold"
    done < <(grep -rlsE 'ATTRS?\{charge_control_(start|end)_threshold\}=[^=]' "$ROOT$d" 2>/dev/null)
  done
  for bat in "$ROOT"/sys/class/power_supply/*; do
    [[ -f $bat/charge_control_end_threshold ]] || continue
    [[ $("$BUSCTL" get-property org.freedesktop.UPower "/org/freedesktop/UPower/devices/battery_${bat##*/}" \
          org.freedesktop.UPower.Device ChargeThresholdEnabled 2>/dev/null) == "b true" ]] \
      && conflict "UPower charge threshold is enabled for ${bat##*/}"
  done
  return 0
}

# A file from a release before 1.1.0, byte for byte, with the mode and owner
# its installer gave it.
legacy_file_ok() {
  local d=$ROOT$1 mode=644
  [[ -f $d && ! -L $d && -f $LEGACY_HASHES ]] || return 1
  [[ $1 == */libexec/* ]] && mode=755
  [[ $(meta "$d") == "$mode $UIDGID" ]] || return 1
  grep -qxF "$(sha "$d")  $1" "$LEGACY_HASHES"
}

# Finds an older backend. Fills LEG_RM (files to remove), LEG_LINKS,
# LEG_REPLACE (old files at our new polkit paths) and AMBIG.
LEG_RM=() LEG_LINKS=() LEG_REPLACE=() AMBIG=() LEG_FOUND=no LEG_CONF=no
scan_legacy() {
  local p u d target units_found=no
  for p in "${OLD_FILES[@]}"; do
    exists "$ROOT$p" || continue
    if legacy_file_ok "$p"; then LEG_RM+=("$p"); LEG_FOUND=yes
    else AMBIG+=("$p does not match any released version (changed by hand, or not ours)"); fi
    [[ $p == "$SYSD"/charge-limit*.service ]] && units_found=yes
  done
  for p in "$POLICY" "$RULE"; do
    exists "$ROOT$p" && legacy_file_ok "$p" && { LEG_REPLACE+=("$p"); LEG_FOUND=yes; }
  done
  for u in "${OLD_UNITS[@]}"; do
    for p in "$ROOT$SYSD"/*.{wants,requires,upholds}/"$u"; do
      exists "$p" || continue
      target=$SYSD/$u
      if [[ -L $p && $(readlink -- "$p") == "$target" ]]; then LEG_LINKS+=("${p#"$ROOT"}"); LEG_FOUND=yes
      else AMBIG+=("${p#"$ROOT"} is not the link the old installer made"); fi
    done
  done
  if [[ $units_found == yes || ${#LEG_LINKS[@]} -gt 0 ]]; then
    for u in "${OLD_UNITS[@]}"; do
      for d in "${UNIT_DIRS[@]}"; do
        exists "$ROOT$d/$u.d" && AMBIG+=("drop-in directory $d/$u.d changes the old unit")
        [[ $d == "$SYSD" ]] && continue
        exists "$ROOT$d/$u" && AMBIG+=("$d/$u also exists")
      done
      for p in "$ROOT"/{run,usr/lib,usr/local/lib}/systemd/system/*.{wants,requires,upholds}/"$u"; do
        exists "$p" && AMBIG+=("${p#"$ROOT"} also enables the old unit")
      done
    done
    for d in "${UNIT_DIRS[@]}"; do
      for p in charge-.service.d charge-limit-.service.d; do
        exists "$ROOT$d/$p" && AMBIG+=("drop-in directory $d/$p changes the old units")
      done
    done
  fi
  if exists "$ROOT$OLD_CONF"; then
    if conf_identity "$OLD_CONF" "$OLD_CONF_HEADER"; then
      LEG_RM+=("$OLD_CONF"); LEG_FOUND=yes; LEG_CONF=yes
      OLD_ENABLED=$C_ENABLED OLD_LIMIT=$C_LIMIT
    elif [[ $LEG_FOUND == yes ]]; then
      AMBIG+=("$OLD_CONF was changed by hand")
    fi
  fi
  return 0
}

refuse() {
  warn "$1"
  shift
  printf '  - %s\n' "$@" >&2
  warn "Nothing was changed."
  exit 3
}

# ---------- Staging (packaging) ----------
stage_install() {
  local e src dest mode l
  for e in "${FILES[@]}"; do
    IFS='|' read -r src dest mode <<<"$e"
    install -D -m "$mode" "$SRC/$src" "$ROOT$dest" || exit 1
  done
  [[ $PASSWORDLESS == yes ]] && { install -D -m 644 "$SRC/$RULE_SRC" "$ROOT$RULE" || exit 1; }
  for l in "${LINKS[@]}"; do
    mkdir -p "$ROOT$(dirname "${l%%|*}")" && ln -sfT "${l##*|}" "$ROOT${l%%|*}" || exit 1
  done
  mkdir -p "$ROOT/etc" && printf '%s\nENABLED=yes\nLIMIT=%s\n' "$CONF_HEADER" "$((10#$LIMIT))" >"$ROOT$CONF" || exit 1
  say "Staged in $DESTDIR"
  exit 0
}
stage_uninstall() {
  local e src dest mode l
  for l in "${LINKS[@]}"; do rm -f "$ROOT${l%%|*}"; rmdir "$ROOT$(dirname "${l%%|*}")" 2>/dev/null; done
  for e in "${FILES[@]}"; do IFS='|' read -r src dest mode <<<"$e"; rm -f "$ROOT$dest"; done
  rm -f "$ROOT$RULE" "$ROOT$CONF"
  rmdir "$ROOT$LIBEXEC" 2>/dev/null
  say "Removed the staged files."
  exit 0
}

# ---------- Install / upgrade ----------
write_state() {
  local e src dest mode l d
  {
    printf 'format\t1\nversion\t%s\nid\t%s\n' "$VERSION" "$ID"
    for e in "${FILES[@]}"; do
      IFS='|' read -r src dest mode <<<"$e"
      printf 'file\t%s\t%s\t%s\n' "$dest" "$(sha "$ROOT$dest")" "$(meta "$ROOT$dest" | tr ' ' '\t')"
    done
    if [[ $PASSWORDLESS == yes ]]; then
      printf 'file\t%s\t%s\t%s\n' "$RULE" "$(sha "$ROOT$RULE")" "$(meta "$ROOT$RULE" | tr ' ' '\t')"
    fi
    for l in "${LINKS[@]}"; do printf 'link\t%s\t%s\n' "${l%%|*}" "${l##*|}"; done
    for d in "${S_DIRS[@]}" "${NEWDIRS[@]}"; do printf 'dir\t%s\n' "$d"; done | awk '!seen[$0]++'
    if [[ -n $NEW_CONF_OWNED ]]; then printf 'conf\t%s\n' "$CONF"; fi
    for d in "${S_MIGRATED[@]}"; do printf 'migrated\t%s\n' "$d"; done
    if [[ $LEG_FOUND == yes ]]; then printf 'migrated\t%s\n' "release before 1.1.0 (charge-limit.service)"; fi
  } >"$ROOT$STATE.new" && chmod 0644 "$ROOT$STATE.new"
}

do_install() {
  local rc upgrade=no e src dest mode p l st bad=() cfg
  for e in "${FILES[@]}"; do
    IFS='|' read -r src dest mode <<<"$e"
    [[ -f $SRC/$src ]] || { warn "Missing $SRC/$src. Run install.sh from the plugin folder."; exit 1; }
  done
  [[ $MODE == stage ]] && stage_install

  read_state; rc=$?
  ((rc == 2)) && refuse "The install record cannot be trusted:" "$STATE"
  if ((rc == 0)); then
    upgrade=yes
    for p in "${!S_FILE[@]}"; do
      st=$(file_status "$p"); [[ $st == ok ]] || bad+=("$p is $st since installation")
    done
    for p in "${!S_LINK[@]}"; do
      st=$(link_status "$p"); [[ $st == ok ]] || bad+=("$p is $st since installation")
    done
    ((${#bad[@]})) && refuse "Files this plugin installed were changed or removed. Restore them, or uninstall with --keep-modified first:" "${bad[@]}"
  else
    scan_legacy
    ((${#AMBIG[@]})) && refuse "Found a backend from an earlier release, but it cannot be verified:" "${AMBIG[@]}"
    if [[ $LEG_FOUND == yes && $MIGRATE != yes ]]; then
      refuse "A backend from an earlier release is installed (v1.0.0 or assem.charge-limit). Every file matches a released version. Rerun with --migrate to replace it. The old plugin's popup will stop changing the limit; switch to this plugin first." \
        "${LEG_RM[@]}" "${LEG_REPLACE[@]}" "${LEG_LINKS[@]}"
    fi
  fi

  CONFLICTS=()
  check_names "$upgrade"
  check_parents
  ((${#CONFLICTS[@]})) && refuse "These belong to something else, so the plugin will not install over them:" "${CONFLICTS[@]}"
  check_tools
  if ((${#CONFLICTS[@]})); then
    if [[ $IGNORE_CONFLICTS == yes ]]; then
      warn "Another tool may also set the battery charge threshold:"; printf '  - %s\n' "${CONFLICTS[@]}" >&2
      warn "Continuing because of --ignore-conflicts. Two writers can override each other."
    else
      refuse "Another tool may also set the battery charge threshold. Disable or remove it, or rerun with --ignore-conflicts:" "${CONFLICTS[@]}"
    fi
  fi
  ((${#NOTES[@]})) && { warn "Note:"; printf '  - %s\n' "${NOTES[@]}" >&2; }

  say "Installing $NAME $VERSION ($MODE):"
  begin_txn install || { [[ $IN_TXN == yes ]] && abort; warn "Could not start the transaction; nothing was changed."; exit 1; }
  if [[ $LEG_FOUND == yes ]]; then
    step migrate || abort
    for l in "${LEG_LINKS[@]}"; do op_remove "$l" || abort; done
    for p in "${LEG_RM[@]}"; do [[ $p == "$OLD_CONF" ]] || op_remove "$p" || abort; done
    op_rmdir "$OLD_LIBEXEC" || abort
  fi
  step files || abort
  for e in "${FILES[@]}"; do
    IFS='|' read -r src dest mode <<<"$e"
    if exists "$ROOT$dest" && [[ "$(sha "$ROOT$dest") $(meta "$ROOT$dest")" == "$(sha "$SRC/$src") $mode $UIDGID" ]]; then continue; fi
    op_put "$SRC/$src" "$dest" "$mode" || abort
  done
  step polkit-rule || abort
  if [[ $PASSWORDLESS == yes ]]; then
    op_put "$SRC/$RULE_SRC" "$RULE" 644 || abort
  elif exists "$ROOT$RULE"; then
    say "    removing the passwordless polkit rule (rerun with --passwordless to keep it)"
    op_remove "$RULE" || abort
  fi
  step config || abort
  NEW_CONF_OWNED=yes
  if [[ $upgrade == yes && -n $S_CONF ]]; then
    exists "$ROOT$CONF" || { NEW_CONF_OWNED=""; say "    no $CONF (choose a limit in the popup to create it)"; }
  elif [[ $LEG_CONF == yes ]]; then
    cfg=$ROOT$TXN/conf
    printf '%s\nENABLED=%s\nLIMIT=%s\n' "$CONF_HEADER" "$OLD_ENABLED" "$OLD_LIMIT" >"$cfg" || abort
    op_put "$cfg" "$CONF" 644 || abort
    op_remove "$OLD_CONF" || abort
    say "    carried over the old setting (ENABLED=$OLD_ENABLED, LIMIT=$OLD_LIMIT)"
  elif exists "$ROOT$CONF"; then
    say "    keeping $CONF from an earlier install"
  else
    cfg=$ROOT$TXN/conf
    printf '%s\nENABLED=yes\nLIMIT=%s\n' "$CONF_HEADER" "$((10#$LIMIT))" >"$cfg" || abort
    op_put "$cfg" "$CONF" 644 || abort
  fi
  step units || abort
  for l in "${LINKS[@]}"; do
    [[ -L $ROOT${l%%|*} && $(readlink -- "$ROOT${l%%|*}") == "${l##*|}" ]] && continue
    op_link "${l%%|*}" "${l##*|}" || abort
  done
  step reload || abort
  sc daemon-reload || abort
  step verify || abort
  for p in "${UNITS[@]}"; do
    [[ $(sc is-enabled "$p" 2>/dev/null) == enabled ]] || { warn "systemctl does not report $p as enabled"; abort; }
  done
  step commit || abort
  write_state || abort
  jw commit || abort
  mv -f -- "$ROOT$STATE.new" "$ROOT$STATE" || abort
  checkpoint
  finish_txn install

  [[ $MODE == test ]] && H=$ROOT$HELPER || H=$HELPER
  "$H" apply || warn "Installed, but the limit could not be applied now (see above)."
  [[ $PASSWORDLESS == yes ]] || say "Changes from the panel ask for an admin password (remembered for a few minutes)."
  say "Charge limit installed."
  exit 0
}

# ---------- Uninstall ----------
do_uninstall() {
  local rc p st e kept=() remove_files=() remove_links=() status=0
  [[ $MODE == stage ]] && stage_uninstall
  read_state; rc=$?
  ((rc == 2)) && refuse "The install record cannot be trusted:" "$STATE"
  if ((rc == 1)); then
    warn "$NAME is not installed (no $STATE)."
    [[ -e $ROOT$OLD_LIBEXEC/uninstall.sh ]] && warn "An older backend is installed; remove it with: sudo $OLD_LIBEXEC/uninstall.sh"
    exit 1
  fi
  for p in "${!S_FILE[@]}"; do
    st=$(file_status "$p")
    case $st in
      ok) remove_files+=("$p") ;;
      modified) kept+=("$p (changed since installation)") ;;
    esac
  done
  for p in "${!S_LINK[@]}"; do
    st=$(link_status "$p")
    case $st in
      ok) # Keep the link if the unit it enables is kept.
          if [[ " ${remove_files[*]} " == *" ${S_LINK[$p]} "* ]]; then remove_links+=("$p")
          else kept+=("$p (its unit is kept)"); fi ;;
      modified) kept+=("$p (changed since installation)") ;;
    esac
  done
  if ((${#kept[@]})) && [[ $KEEP_MODIFIED != yes ]]; then
    refuse "These were changed after installation. Restore them, or rerun with --keep-modified to leave them in place:" "${kept[@]}"
  fi

  # Back to 100% first, with the helper we installed (if unchanged).
  RESET=no
  if [[ $KEEP_LIMIT == no && " ${remove_files[*]} " == *" $HELPER "* ]]; then
    if "$ROOT$HELPER" reset >/dev/null; then RESET=yes; else warn "Could not reset the limit to 100%."; status=1; fi
  fi
  reapply() { [[ $RESET == yes && -x $ROOT$HELPER ]] && "$ROOT$HELPER" apply >/dev/null 2>&1; }
  AFTER_ROLLBACK=reapply

  say "Removing $NAME:"
  begin_txn uninstall || { [[ $IN_TXN == yes ]] && abort; warn "Could not start the transaction; nothing was changed."; exit 1; }
  step links || abort
  for p in "${remove_links[@]}"; do op_remove "$p" || abort; done
  step files || abort
  for p in "${remove_files[@]}"; do op_remove "$p" || abort; done
  step config || abort
  if [[ -n $S_CONF && $KEEP_CONFIG == no ]] && exists "$ROOT$CONF"; then
    if conf_identity "$CONF" "$CONF_HEADER"; then op_remove "$CONF" || abort
    else kept+=("$CONF (changed by hand)"); fi
  fi
  step dirs || abort
  for ((e = ${#S_DIRS[@]} - 1; e >= 0; e--)); do op_rmdir "${S_DIRS[$e]}" || abort; done
  step reload || abort
  sc daemon-reload >/dev/null 2>&1 || abort
  step commit || abort
  jw commit || abort
  rm -f -- "$ROOT$STATE" || abort
  checkpoint
  finish_txn uninstall
  if ((${#kept[@]})); then warn "Left in place:"; printf '  - %s\n' "${kept[@]}" >&2; fi
  say "Charge limit removed."
  exit "$status"
}

# One run at a time. The lock is on /var/lib itself, so taking it writes nothing.
if [[ $MODE != stage ]]; then
  [[ -d $ROOT/var/lib ]] || { warn "/var/lib does not exist"; exit 1; }
  exec 9<"$ROOT/var/lib"
  flock -n 9 || { warn "Another install or uninstall is running."; exit 1; }
fi
recover || exit 1
case $ACTION in
  recover) exit 0 ;;
  install) do_install ;;
  uninstall) do_uninstall ;;
esac
