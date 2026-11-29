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
#     this script (any mode) finishes or undoes it. INT/TERM/HUP undo at once
#     (or, once committed, complete). A journal that is not entirely valid is
#     never acted on: recovery stops with exit 3 and keeps it.
#   - Uninstall removes only files whose content, mode and owner still match
#     what was installed. Files changed after installation are kept and listed;
#     without --keep-modified the uninstall then changes nothing (exit 3).
#
# DESTDIR=/some/dir stages the files there for packaging (no checks, no state,
# no systemctl, no sysfs write).
#
# Exit: 0 ok, 1 failed (rolled back), interrupted, or not installed; for an
#         uninstall also: removed, but the threshold could not be put back to
#         100% (a failed reset, or a helper changed after installation that is
#         therefore not run), which the message says,
#       2 usage,
#       3 refused: a conflict, an unverifiable file, a modified file or an
#         untrustworthy journal (nothing was changed).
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
MODE=system ROOT="" SYSTEMCTL=systemctl BUSCTL=busctl FAIL_AT="" KILL_AT="" TERM_AT="" TERM_SIG=TERM
if [[ -n ${CHARGE_LIMIT_TEST_ROOT:-} && $EUID -ne 0 ]]; then
  MODE=test ROOT=$CHARGE_LIMIT_TEST_ROOT
  SYSTEMCTL=${CHARGE_LIMIT_TEST_SYSTEMCTL:?test mode needs CHARGE_LIMIT_TEST_SYSTEMCTL}
  BUSCTL=${CHARGE_LIMIT_TEST_BUSCTL:-false}
  FAIL_AT=${CHARGE_LIMIT_TEST_FAIL_AT:-}
  KILL_AT=${CHARGE_LIMIT_TEST_KILL_AT:-}
  TERM_AT=${CHARGE_LIMIT_TEST_TERM_AT:-}
  case ${CHARGE_LIMIT_TEST_SIGNAL:-TERM} in INT | TERM | HUP) TERM_SIG=${CHARGE_LIMIT_TEST_SIGNAL:-TERM} ;; *) exit 2 ;; esac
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
# (systemd-analyze unit-paths, system manager)
UNIT_DIRS=(/etc/systemd/system.control /run/systemd/system.control /run/systemd/transient
  /run/systemd/generator.early /etc/systemd/system /etc/systemd/system.attached /run/systemd/system
  /run/systemd/system.attached /run/systemd/generator /usr/local/lib/systemd/system /usr/lib/systemd/system
  /run/systemd/generator.late)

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

# Test hooks: fail a named step, or send ourselves SIGKILL, or SIGTERM / SIGINT
# / SIGHUP (CHARGE_LIMIT_TEST_SIGNAL), at the Nth checkpoint (before and after
# every journaled change, and during replay).
CP=0
checkpoint() {
  CP=$((CP + 1))
  [[ $MODE == test && -n $KILL_AT && $CP == "$KILL_AT" ]] && kill -KILL $$
  [[ $MODE == test && -n $TERM_AT && $CP == "$TERM_AT" ]] && kill -"$TERM_SIG" $$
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

# ---------- Journal: load once, validate, then act on that same copy ----------
# Recovery acts on the journal as root, so before anything is undone or
# completed the whole journal is read into memory once (JL) and checked; the
# replay then runs on exactly those lines, never on a second read of the file.
#   - The file: regular, no NUL or other control byte (tab only), and its last
#     line complete.
#   - Every line: one exact form. Each operation has its own list of paths
#     (an install creates, replaces, removes and makes other things than an
#     uninstall), so a path that is fine for one operation is refused for
#     another. Old-release enablement links are removable only if the same
#     journal declared them first ("oldlink"), and they must have a systemd
#     unit name (escapes such as \x2d included): the same rule scan_legacy uses.
#   - Backups: numbered 0, 1, 2, ... in order, one per replaced or removed path;
#     to undo, each must exist and be what was there (a regular file, or a
#     symlink to the exact target the link had). Only the next number may also
#     exist (a copy made just before its journal line).
# A journal that fails any check (torn, edited, not the installer's) is never
# replayed or completed, not even in part; it is kept with the backups for the
# administrator, and the run stops with exit 3.
UUID_RE='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
UNIT_NAME_RE='[-A-Za-z0-9:_.@\]+'   # characters of a systemd unit name (escapes like \x2d use the backslash)
OLDLINK_RE="^$SYSD/$UNIT_NAME_RE\\.(wants|requires|upholds)/charge-limit(-resume)?\\.service\$"
words() { printf ' %s' "$@"; printf ' '; }
inlist() { [[ $1 == *" $2 "* ]]; }
_dests=(); for _e in "${FILES[@]}"; do _e=${_e#*|}; _dests+=("${_e%%|*}"); done
JA_CREATE=$(words "${_dests[@]}" "$RULE" "$CONF" "${LINKS[@]%%|*}")   # install: op_put / op_link
JA_REPLACE=$(words "${_dests[@]}" "$RULE" "$CONF")                    # install: op_put over a file
JA_REMOVE_I=$(words "$RULE" "${OLD_FILES[@]}" "$OLD_CONF")            # install: + declared old links
JA_REMOVE_U=$(words "${_dests[@]}" "$RULE" "$CONF" "${LINKS[@]%%|*}") # uninstall
JA_LINKS=$(words "${LINKS[@]%%|*}")
JA_DIRS=" "   # every directory op_mkdir can make (and uninstall later remove)
for _e in "${_dests[@]}" "$RULE" "${LINKS[@]%%|*}"; do
  _e=$(dirname "$_e")
  while [[ $_e != / ]]; do inlist "$JA_DIRS" "$_e" || JA_DIRS+="$_e "; _e=$(dirname "$_e"); done
done
unset _e _dests
link_target() {  # the target an enablement link must have, or nothing
  local l
  for l in "${LINKS[@]}"; do [[ ${l%%|*} == "$1" ]] && { echo "${l##*|}"; return; }; done
  [[ $1 =~ $OLDLINK_RE ]] && echo "$SYSD/${1##*/}"
}

JL=() J_OK=no J_OP="" J_COMMITTED=no J_MADE=no J_NB=0
declare -A J_BK=()   # backup number -> path
load_journal() {  # file: reads it once into JL; 1 (with a reason) if unusable
  local f=$1
  JL=() J_OK=no
  exists "$f" || return 0
  [[ -f $f && ! -L $f ]] || { warn "the journal is not a regular file"; return 1; }
  [[ -s $f ]] || return 0
  LC_ALL=C tr -d '\000' <"$f" | cmp -s - "$f" || { warn "the journal contains a NUL byte"; return 1; }
  LC_ALL=C grep -aq $'[^\t -~]' "$f" && { warn "the journal contains a control character"; return 1; }
  [[ $(tail -c 1 "$f" | od -An -c | tr -d ' ') == '\n' ]] || { warn "the journal's last line is incomplete"; return 1; }
  mapfile -t JL <"$f"
}
validate_journal() {  # id: checks JL; sets J_OK J_OP J_COMMITTED J_MADE J_NB J_BK
  local id=$1 line n=0 nb=0 T=$'\t' P jp jn k b want e oldl=" " backed=" "
  P="(/[^$T ]+)"   # no spaces: none of our paths has one, and the lists split on them
  J_OK=no J_OP="" J_COMMITTED=no J_MADE=no J_NB=0 J_BK=()
  bad() { warn "journal line $n: $1"; return 1; }
  for line in "${JL[@]}"; do
    n=$((n + 1))
    [[ $J_COMMITTED == yes ]] && { bad "an entry after commit"; return 1; }
    if [[ $line =~ ^statedir$T($UUID_RE)$ ]]; then
      [[ $n == 1 && ${BASH_REMATCH[1]} == "$id" ]] || { bad "unexpected statedir"; return 1; }
      J_MADE=yes; continue
    fi
    if [[ $line =~ ^begin$T(install|uninstall)$T($UUID_RE)$ ]]; then
      [[ -z $J_OP && ${BASH_REMATCH[2]} == "$id" ]] || { bad "unexpected begin"; return 1; }
      J_OP=${BASH_REMATCH[1]}; continue
    fi
    [[ -n $J_OP ]] || { bad "an entry before begin"; return 1; }
    if [[ $line =~ ^create$T$P$ ]]; then
      [[ $J_OP == install ]] && inlist "$JA_CREATE" "${BASH_REMATCH[1]}" || { bad "not a path this ${J_OP} creates"; return 1; }
    elif [[ $line =~ ^(replace|remove)$T$P$T(0|[1-9][0-9]{0,4})$ ]]; then
      k=${BASH_REMATCH[1]} jp=${BASH_REMATCH[2]} jn=${BASH_REMATCH[3]}
      case $J_OP/$k in
        install/replace) inlist "$JA_REPLACE" "$jp" ;;
        install/remove) inlist "$JA_REMOVE_I" "$jp" || inlist "$oldl" "$jp" ;;
        uninstall/remove) inlist "$JA_REMOVE_U" "$jp" ;;
        *) false ;;
      esac || { bad "not a path this ${J_OP} may ${k}"; return 1; }
      [[ $jn == "$nb" ]] || { bad "backup $jn is out of order (expected $nb)"; return 1; }
      inlist "$backed" "$jp" && { bad "$jp is backed up twice"; return 1; }
      backed+="$jp " J_BK[$jn]=$jp nb=$((nb + 1))
    elif [[ $line =~ ^oldlink$T$P$ ]]; then
      jp=${BASH_REMATCH[1]}
      [[ $J_OP == install && $jp =~ $OLDLINK_RE ]] && ! inlist "$oldl" "$jp" \
        || { bad "not an old-release enablement link"; return 1; }
      oldl+="$jp "
    elif [[ $line =~ ^mkdir$T$P$ ]]; then
      [[ $J_OP == install ]] && inlist "$JA_DIRS" "${BASH_REMATCH[1]}" || { bad "not a directory this ${J_OP} makes"; return 1; }
    elif [[ $line =~ ^rmdir$T$P$T([0-7]{3,4})$T([0-9]{1,10})$T([0-9]{1,10})$ ]]; then
      jp=${BASH_REMATCH[1]}
      case $J_OP in
        install) [[ $jp == "$OLD_LIBEXEC" ]] ;;
        uninstall) inlist "$JA_DIRS" "$jp" ;;
      esac || { bad "not a directory this ${J_OP} removes"; return 1; }
    elif [[ $line == commit ]]; then
      J_COMMITTED=yes
    else
      bad "not a valid entry"; return 1
    fi
  done
  J_NB=$nb
  # "statedir" means this transaction created the state directory: only a new
  # install does that, and its record appears only at commit. Undoing it
  # deletes the whole directory, so an uncommitted one beside a record (an
  # existing installation) is not believed.
  if [[ $J_MADE == yes ]]; then
    [[ $J_OP == "" || $J_OP == install ]] || { warn "the journal says an uninstall created the state directory"; return 1; }
    [[ $J_COMMITTED == yes ]] || ! exists "$ROOT$STATE" \
      || { warn "the journal says this change created the state directory, but an install record exists"; return 1; }
  fi
  # Undoing needs every backup, exactly as it was. A committed change is only
  # completed, which needs none (they may already be deleted).
  if [[ $J_COMMITTED == no ]] && ((${#JL[@]})); then
    for ((k = 0; k < nb; k++)); do
      b=$ROOT$TXN/b/$k jp=${J_BK[$k]}
      want=$(link_target "$jp")
      if inlist "$JA_LINKS" "$jp" || inlist "$oldl" "$jp"; then
        [[ -L $b && $(readlink -- "$b") == "$want" ]] \
          || { warn "backup $k (of $jp) is missing or is not the link that was there"; return 1; }
      else
        [[ -f $b && ! -L $b ]] || { warn "backup $k (of $jp) is missing or is not a regular file"; return 1; }
      fi
    done
    for e in "$ROOT$TXN"/b/* "$ROOT$TXN"/b/.[!.]* "$ROOT$TXN"/b/..?*; do
      exists "$e" || continue
      [[ ${e##*/} =~ ^(0|[1-9][0-9]{0,4})$ ]] && ((10#${e##*/} <= nb)) \
        || { warn "unexpected entry ${e##*/} among the backups"; return 1; }
    done
  fi
  J_OK=yes
}
journal_refused() {
  refuse "The journal of an interrupted change in $TXN cannot be trusted (see above), so it was neither undone nor completed. The journal and its backups (in $TXN/b, numbered as in the journal) are kept as they are. Restore the files by hand if needed, then remove $TXN:" "$TXN/journal"
}

restore() {  # path backup-number (the backup was validated)
  local d=$ROOT$1 b=$ROOT$TXN/b/$2 t
  t=$(tmpof "$d")
  rm -f -- "$t"
  exists "$b" || return 1
  mkdir -p -- "$(dirname "$d")" && cp -a --no-dereference -- "$b" "$t" && mv -fT -- "$t" "$d"
}
# Undo the validated journal (JL), newest first. Safe to repeat if interrupted:
# the backups stay until the journal is gone.
replay_rollback() {
  local i kind a b c d ok=0
  [[ $J_OK == yes && $J_COMMITTED == no ]] || { warn "  the journal was not validated; nothing was undone"; return 1; }
  for ((i = ${#JL[@]} - 1; i >= 0; i--)); do
    IFS=$'\t' read -r kind a b c d <<<"${JL[$i]}"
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
finish_txn() {  # how: install | uninstall | rollback (rollback after a validated journal)
  if [[ $1 == uninstall || ($1 == rollback && $J_MADE == yes) ]] && state_dir_id "$STATEDIR" trash >/dev/null; then
    # The whole state directory goes: one atomic rename, then delete.
    mv -T -- "$ROOT$STATEDIR" "$ROOT$TRASH" && sync -f "$ROOT/var/lib" 2>/dev/null
    checkpoint
    dispose_dir "$TRASH"
  elif [[ $1 == rollback ]]; then
    # Undone: the journal goes first, so a run killed here never finds a
    # journal without the backups it would need; leftover backups are cleanup.
    rm -f -- "$J"
    checkpoint
    rm -rf -- "$ROOT$TXN/b" "$ROOT$TXN/conf"
    checkpoint
    rmdir -- "$ROOT$TXN" 2>/dev/null
    durable
  else
    # Committed: the journal goes last, so a run killed here completes again.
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
# A committed transaction is only ever completed, never undone: the record
# already describes the new state (install) or is gone (uninstall).
complete_committed() {  # op
  if [[ $1 == uninstall ]]; then
    rm -f -- "$ROOT$STATE" "$ROOT$STATE.new" || return 1
  elif [[ -f $ROOT$STATE.new ]]; then
    mv -f -- "$ROOT$STATE.new" "$ROOT$STATE" || return 1
  fi
  finish_txn "$1"
}
abort() {  # roll back the transaction in progress (or finish it, if committed)
  trap - INT TERM HUP
  if ! { load_journal "$J" && validate_journal "$ID"; }; then
    warn "STOPPED: this run's own journal failed validation, so it was neither undone nor completed. The journal and backups are kept in $TXN; check them, then run: install.sh --recover"
    sc daemon-reload >/dev/null 2>&1
    exit 1
  fi
  if [[ $J_COMMITTED == yes ]]; then
    warn "Interrupted after the ${J_OP:-change} was committed; completing it instead of undoing it."
    if complete_committed "$J_OP"; then
      sc daemon-reload >/dev/null 2>&1
      if [[ $J_OP == install && -x $ROOT$HELPER ]] && ! "$ROOT$HELPER" apply >/dev/null 2>&1; then
        warn "Installed, but the limit could not be applied now. Run: sudo $HELPER apply"
      fi
      warn "The ${J_OP:-change} was completed."
    else
      warn "COULD NOT COMPLETE. The journal is kept in $TXN; run: install.sh --recover"
    fi
    exit 1
  fi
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
# leftover .new/.old, cannot be identified as ours, or if its journal cannot
# be trusted.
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
  { load_journal "$J" && validate_journal "$ID"; } || journal_refused
  if [[ $J_COMMITTED == yes ]]; then
    complete_committed "$J_OP" || return 1
    say "Completed an interrupted ${J_OP:-change}."
  else
    if ((${#JL[@]})); then
      replay_rollback || { warn "Could not undo the interrupted change; see $TXN."; return 1; }
    fi
    rm -f -- "$ROOT$STATE.new"
    finish_txn rollback
    say "Undid an interrupted ${J_OP:-change}."
  fi
  sc daemon-reload >/dev/null 2>&1
  # An interrupted uninstall may have reset the threshold already.
  local h=$ROOT$HELPER
  if [[ -f $ROOT$STATE && -x $h ]] && ! "$h" apply >/dev/null 2>&1; then
    warn "The configured charge limit could not be reapplied after recovery; the battery may charge to 100%. Run: sudo $HELPER apply"
  fi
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
    for d in "${UNIT_DIRS[@]}"; do
     for p in "$ROOT$d"/*.{wants,requires,upholds}/"$u"; do
      exists "$p" || continue
      owned_link "${p#"$ROOT"}" || conflict "${p#"$ROOT"} already exists"
     done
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
    for p in "$ROOT$LIBEXEC"/* "$ROOT$LIBEXEC"/.[!.]* "$ROOT$LIBEXEC"/..?*; do
      exists "$p" || continue
      owned_file "${p#"$ROOT"}" || conflict "${p#"$ROOT"} already exists"
    done
  fi
  # A released file at our polkit paths is accepted only on the migration path
  # (no install record; --migrate is then required). During an upgrade only
  # files in the record are ours, so a rule an administrator copied in later
  # is a conflict, never something to replace or remove.
  for p in "$POLICY" "$RULE"; do
    exists "$ROOT$p" || continue
    owned_file "$p" && continue
    [[ $upgrade == no ]] && legacy_file_ok "$p" && continue
    conflict "$p already exists and was not installed by this installation"
  done
  # A config that is not ours (not in the record) is never modified. A new
  # install refuses one that is not exactly in the plugin's own three-line
  # format; an upgrade leaves such a file alone (it was there before, e.g. kept
  # by uninstall --keep-config and then edited) and only notes it.
  if exists "$ROOT$CONF" && [[ -z $S_CONF ]] && ! conf_identity "$CONF" "$CONF_HEADER"; then
    if [[ $upgrade == yes ]]; then
      NOTES+=("$CONF is not this installation's and not in the plugin's exact format (edited by hand?); it is left as it is and still used")
    else
      conflict "$CONF already exists and is not exactly the three lines this plugin writes (header, ENABLED=, LIMIT=, root-owned, 644): edited by hand or not the plugin's"
    fi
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
  for p in "$LIBEXEC/x" "$SYSD/x" "${LINKS[@]%%|*}" "$POLICY" "$RULE" "$CONF" "$STATEDIR/x"; do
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
      if ! [[ ${p#"$ROOT"} =~ $OLDLINK_RE ]]; then AMBIG+=("${p#"$ROOT"} is in a directory whose name is not a systemd unit name")
      elif [[ -L $p && $(readlink -- "$p") == "$target" ]]; then LEG_LINKS+=("${p#"$ROOT"}"); LEG_FOUND=yes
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
      for d in "${UNIT_DIRS[@]}"; do
        [[ $d == "$SYSD" ]] && continue
        for p in "$ROOT$d"/*.{wants,requires,upholds}/"$u"; do
          exists "$p" && AMBIG+=("${p#"$ROOT"} also enables the old unit")
        done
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
    # Declared first: the journal may then remove exactly these old links.
    for l in "${LEG_LINKS[@]}"; do jw oldlink "$l" || abort; done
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
  # The config is ours only if this installation created it (or carried it
  # over from a verified old backend). Ownership survives upgrades even while
  # the file is missing: the helper recreates the same path with the same
  # verifiable content. A config that was already there (for example kept by
  # uninstall --keep-config) is used, but never adopted, so uninstall leaves it.
  NEW_CONF_OWNED=yes
  if [[ $upgrade == yes && -n $S_CONF ]]; then
    exists "$ROOT$CONF" || say "    no $CONF (choose a limit in the popup to create it)"
  elif exists "$ROOT$CONF"; then
    NEW_CONF_OWNED=""
    say "    using the existing $CONF; it is not recorded as installed, so uninstall will leave it"
    if [[ $LEG_CONF == yes ]]; then
      op_remove "$OLD_CONF" || abort
      say "    removed the old $OLD_CONF (ENABLED=$OLD_ENABLED, LIMIT=$OLD_LIMIT); $CONF takes precedence"
    fi
  elif [[ $LEG_CONF == yes ]]; then
    cfg=$ROOT$TXN/conf
    printf '%s\nENABLED=%s\nLIMIT=%s\n' "$CONF_HEADER" "$OLD_ENABLED" "$OLD_LIMIT" >"$cfg" || abort
    op_put "$cfg" "$CONF" 644 || abort
    op_remove "$OLD_CONF" || abort
    say "    carried over the old setting (ENABLED=$OLD_ENABLED, LIMIT=$OLD_LIMIT)"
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
  IN_TXN=no   # committed: from here an interruption is finished by the next run (recover)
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

  # A kept unit stays enabled; say when the helper it runs is going away.
  local u limit_msg=""
  if [[ " ${remove_files[*]} " == *" $HELPER "* ]]; then
    for u in "${UNITS[@]}"; do
      [[ -n ${S_FILE[$SYSD/$u]:-} && " ${remove_files[*]} " != *" $SYSD/$u "* ]] && exists "$ROOT$SYSD/$u" \
        && kept+=("$SYSD/$u is kept and still enabled, but runs $HELPER, which is removed: it will fail at boot or resume. Disable or edit $u.")
    done
  fi

  # The threshold goes back to 100% inside the transaction, so a failure or
  # signal from here on rolls back and reapplies the limit (abort), and a
  # SIGKILL is undone by the next run, which also reapplies it (recover).
  RESET=no
  reapply() {
    [[ $RESET == yes ]] || return 0
    if [[ -x $ROOT$HELPER ]] && "$ROOT$HELPER" apply >/dev/null 2>&1; then
      warn "The configured charge limit was reapplied."
    else
      warn "The configured charge limit could NOT be reapplied; the battery now charges to 100%. Run: sudo $HELPER apply"
    fi
  }
  AFTER_ROLLBACK=reapply

  say "Removing $NAME:"
  begin_txn uninstall || { [[ $IN_TXN == yes ]] && abort; warn "Could not start the transaction; nothing was changed."; exit 1; }
  step reset || abort
  if [[ $KEEP_LIMIT == yes ]]; then
    limit_msg="The battery threshold was left as it is (--keep-limit)."
  elif [[ " ${remove_files[*]} " == *" $HELPER "* ]]; then
    if "$ROOT$HELPER" reset >/dev/null; then RESET=yes
    else status=1; limit_msg="The battery threshold could NOT be reset to 100% (see above); it is still limited."; fi
  else
    # The helper was changed after installation: it is not ours to run as root.
    status=1
    limit_msg="The battery threshold was NOT reset to 100%: $HELPER changed after installation, so it was not run. It is still limited; write 100 to charge_control_end_threshold yourself."
  fi
  step links || abort
  for p in "${remove_links[@]}"; do op_remove "$p" || abort; done
  step files || abort
  for p in "${remove_files[@]}"; do op_remove "$p" || abort; done
  step config || abort
  if [[ -n $S_CONF && $KEEP_CONFIG == no ]] && exists "$ROOT$CONF"; then
    if conf_identity "$CONF" "$CONF_HEADER"; then op_remove "$CONF" || abort
    else kept+=("$CONF (changed by hand)"); fi
  elif [[ -z $S_CONF ]] && exists "$ROOT$CONF"; then
    kept+=("$CONF (it was there before this installation)")
  fi
  step dirs || abort
  for ((e = ${#S_DIRS[@]} - 1; e >= 0; e--)); do op_rmdir "${S_DIRS[$e]}" || abort; done
  step reload || abort
  sc daemon-reload >/dev/null 2>&1 || abort
  step commit || abort
  jw commit || abort
  rm -f -- "$ROOT$STATE" || abort
  checkpoint
  IN_TXN=no   # committed: from here an interruption is finished by the next run (recover)
  finish_txn uninstall
  if ((${#kept[@]})); then warn "Left in place:"; printf '  - %s\n' "${kept[@]}" >&2; fi
  if [[ $status == 0 ]]; then
    say "Charge limit removed.${limit_msg:+ $limit_msg}"
    [[ $RESET == yes ]] && say "The battery charges to 100% again."
  else
    warn "Charge limit removed, with a problem: $limit_msg"
  fi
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
