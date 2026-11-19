#!/bin/bash
# Installs (or upgrades) the native charge-limit backend. Run as root:
#   sudo ./system/install.sh [--limit 50-100] [--passwordless] [--ignore-conflicts]
#
#   --limit N           starting limit for a new install (default 80); an
#                       existing /etc/charge-limit.conf is always kept
#   --passwordless      also install a polkit rule so "wheel" users in an active
#                       local session change the limit without a password.
#                       Without it, every change asks for an admin password.
#   --ignore-conflicts  install even if another tool manages the threshold
#
# DESTDIR=/some/dir stages the files there (packaging): no conflict scan,
# no systemctl, no sysfs write.
#
# The install is a transaction: existing files are backed up, and if any step
# fails every file is put back, unit enablement is restored, and the battery
# threshold is never touched. Exit: 0 ok, 1 failed (rolled back), 2 usage,
# 3 conflicting tool found.
set -uo pipefail
umask 022

SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DESTDIR=${DESTDIR:-}
LIMIT=80
PASSWORDLESS=no
IGNORE_CONFLICTS=no

usage() { echo "usage: install.sh [--limit 50-100] [--passwordless] [--ignore-conflicts]" >&2; exit 2; }
while (($#)); do
  case $1 in
    --limit) (($# >= 2)) || usage; LIMIT=$2; shift 2 ;;
    --passwordless) PASSWORDLESS=yes; shift ;;
    --ignore-conflicts) IGNORE_CONFLICTS=yes; shift ;;
    *) usage ;;
  esac
done
[[ $LIMIT =~ ^[0-9]{1,3}$ ]] && ((10#$LIMIT >= 50 && 10#$LIMIT <= 100)) \
  || { echo "--limit must be 50-100" >&2; exit 2; }

# Modes: system (root, real paths), stage (DESTDIR), test (fake root + fake systemctl).
MODE=system ROOT="" SYSTEMCTL=systemctl BUSCTL=busctl FAIL_AT=""
if [[ -n ${CHARGE_LIMIT_TEST_ROOT:-} && $EUID -ne 0 ]]; then
  MODE=test ROOT=$CHARGE_LIMIT_TEST_ROOT
  SYSTEMCTL=${CHARGE_LIMIT_TEST_SYSTEMCTL:?test mode needs CHARGE_LIMIT_TEST_SYSTEMCTL}
  BUSCTL=${CHARGE_LIMIT_TEST_BUSCTL:-false}
  FAIL_AT=${CHARGE_LIMIT_TEST_FAIL_AT:-}
elif [[ -n $DESTDIR ]]; then
  MODE=stage ROOT=$DESTDIR
elif [[ $EUID -ne 0 ]]; then
  echo "Run as root (sudo), or set DESTDIR to stage." >&2
  exit 1
fi

LIBEXEC=/usr/local/libexec/charge-limit
HELPER=$LIBEXEC/charge-limit-helper
POLICY=/usr/share/polkit-1/actions/io.github.jorgesucre.vivobook-charge-limit.policy
RULE=/etc/polkit-1/rules.d/50-io.github.jorgesucre.vivobook-charge-limit.rules
# Earlier releases used the org.omarchy.* polkit namespace. An upgrade removes
# those files so no stale action or rule keeps granting access to the helper.
LEGACY_ACTION=org.omarchy.charge-limit.set
LEGACY_POLICY=/usr/share/polkit-1/actions/org.omarchy.charge-limit.policy
LEGACY_RULE=/etc/polkit-1/rules.d/50-charge-limit.rules
CONF=/etc/charge-limit.conf
UNITS=(charge-limit.service charge-limit-resume.service)
OWN=()
[[ $MODE == system ]] && OWN=(-o root -g root)

sc() { [[ $MODE == stage ]] && return 0; "$SYSTEMCTL" "$@"; }

# Test hook: make the named step fail.
step() {
  echo "  - $1"
  [[ -n $FAIL_AT && $FAIL_AT == "$1" ]] && { echo "    (simulated failure)" >&2; return 1; }
  return 0
}

# ---------- Conflicts ----------
conflicts=()
scan_conflicts() {
  local svc b f d
  for svc in asusd.service tlp.service; do
    [[ $(sc is-enabled "$svc" 2>/dev/null) == enabled* ]] && conflicts+=("$svc is enabled")
    sc is-active --quiet "$svc" 2>/dev/null && conflicts+=("$svc is running")
  done
  for b in asusctl asusd tlp; do
    [[ -x $ROOT/usr/bin/$b ]] && conflicts+=("$b is installed (/usr/bin/$b)")
  done
  for f in "$ROOT"/etc/tlp.conf "$ROOT"/etc/tlp.d/*.conf; do
    [[ -f $f ]] && grep -qsE '^[[:space:]]*(START|STOP)_CHARGE_THRESH' "$f" \
      && conflicts+=("TLP sets charge thresholds in ${f#"$ROOT"}")
  done
  # Units/tmpfiles that mention the threshold, and udev rules that assign it
  # (UPower's 60-upower-battery.rules only tests for it, which is fine).
  for d in /etc/systemd/system /usr/lib/systemd/system /etc/tmpfiles.d /usr/lib/tmpfiles.d; do
    while IFS= read -r f; do
      case ${f##*/} in charge-limit.service | charge-limit-resume.service) continue ;; esac
      conflicts+=("${f#"$ROOT"} writes the charge threshold")
    done < <(grep -rlsE 'charge_control_(start|end)_threshold' "$ROOT$d" 2>/dev/null)
  done
  for d in /etc/udev/rules.d /usr/lib/udev/rules.d; do
    while IFS= read -r f; do
      conflicts+=("${f#"$ROOT"} assigns the charge threshold")
    done < <(grep -rlsE 'ATTRS?\{charge_control_(start|end)_threshold\}=[^=]' "$ROOT$d" 2>/dev/null)
  done
  # UPower's own charge-threshold feature (GNOME/KDE "preserve battery health").
  local bat
  for bat in "$ROOT"/sys/class/power_supply/*; do
    [[ -f $bat/charge_control_end_threshold ]] || continue
    [[ $("$BUSCTL" get-property org.freedesktop.UPower "/org/freedesktop/UPower/devices/battery_${bat##*/}" \
          org.freedesktop.UPower.Device ChargeThresholdEnabled 2>/dev/null) == "b true" ]] \
      && conflicts+=("UPower charge threshold is enabled for ${bat##*/}")
  done
  return 0
}

if [[ $MODE != stage ]]; then
  scan_conflicts
  if ((${#conflicts[@]})); then
    echo "Another tool may also set the battery charge threshold:" >&2
    printf '  - %s\n' "${conflicts[@]}" >&2
    if [[ $IGNORE_CONFLICTS == yes ]]; then
      echo "Continuing because of --ignore-conflicts. Two writers can override each other." >&2
    else
      echo "Resolve these first (disable or remove them), or rerun with --ignore-conflicts." >&2
      echo "Nothing was changed." >&2
      exit 3
    fi
  fi
fi

# ---------- Transaction ----------
BACKUP=$(mktemp -d "${TMPDIR:-/tmp}/charge-limit-install.XXXXXX") || { echo "cannot create backup dir" >&2; exit 1; }
CREATED=()   # paths that did not exist before
REPLACED=()  # paths backed up as $BACKUP/<n>
NEW_DIRS=()  # directories created by this run, deepest last
declare -A WAS_ENABLED=()
for u in "${UNITS[@]}"; do
  WAS_ENABLED[$u]=$(sc is-enabled "$u" 2>/dev/null || true)
done
ENABLED_UNITS=no

backup() {
  local dest=$ROOT$1 n=${#REPLACED[@]}
  if [[ -e $dest || -L $dest ]]; then
    cp -a "$dest" "$BACKUP/$n" || return 1
    REPLACED+=("$1")
  else
    CREATED+=("$1")
  fi
}

mkdirs() {  # create a directory (and parents), remembering which ones are new
  local d=$1 missing=()
  while [[ ! -d $d ]]; do missing=("$d" "${missing[@]}"); d=$(dirname "$d"); done
  ((${#missing[@]})) || return 0
  install -d "${OWN[@]}" -m 0755 "${missing[@]}" || return 1
  NEW_DIRS+=("${missing[@]}")
}

put() {  # put <src> <dest> <mode>
  local dest=$ROOT$2 tmp
  backup "$2" || return 1
  mkdirs "$(dirname "$dest")" || return 1
  tmp=$(mktemp "$(dirname "$dest")/.${2##*/}.XXXXXX") || return 1
  if install "${OWN[@]}" -m "$3" "$1" "$tmp" && mv -f "$tmp" "$dest"; then return 0; fi
  rm -f "$tmp"
  return 1
}

drop() {  # remove a file we used to install, with backup
  [[ -e $ROOT$1 ]] || return 0
  backup "$1" && rm -f "$ROOT$1"
}

# Remove a legacy polkit file (with backup) only if it is ours: a regular file
# that names $2. Anything else is left alone and reported.
drop_legacy() {  # drop_legacy <path> <marker>
  local dest=$ROOT$1
  [[ -e $dest || -L $dest ]] || return 0
  if [[ -f $dest && ! -L $dest ]] && grep -qsF -- "$2" "$dest"; then
    echo "    removing legacy $1"
    drop "$1"
  else
    echo "    leaving $1: it does not look like this plugin's file; check it by hand" >&2
  fi
}

migrate_legacy() {
  drop_legacy "$LEGACY_POLICY" "$HELPER" && drop_legacy "$LEGACY_RULE" "$LEGACY_ACTION"
}

rollback() {
  echo "Install failed; rolling back. The battery threshold was not changed." >&2
  local i
  for i in "${CREATED[@]}"; do rm -f "$ROOT$i"; done
  for i in "${!REPLACED[@]}"; do
    rm -f "$ROOT${REPLACED[$i]}"
    cp -a "$BACKUP/$i" "$ROOT${REPLACED[$i]}" || echo "  could not restore ${REPLACED[$i]} (copy kept in $BACKUP/$i)" >&2
  done
  for ((i = ${#NEW_DIRS[@]} - 1; i >= 0; i--)); do rmdir "${NEW_DIRS[$i]}" 2>/dev/null; done
  if [[ $ENABLED_UNITS == yes ]]; then
    for u in "${UNITS[@]}"; do
      [[ ${WAS_ENABLED[$u]} == enabled* ]] || sc disable "$u" >/dev/null 2>&1
    done
  fi
  sc daemon-reload >/dev/null 2>&1
  echo "Rolled back. Backups: $BACKUP" >&2
  exit 1
}

new_config() {
  local tmp
  [[ -e $ROOT$CONF || -L $ROOT$CONF ]] && { echo "    keeping existing $CONF"; return 0; }
  CREATED+=("$CONF")
  mkdirs "$ROOT/etc" || return 1
  tmp=$(mktemp "$ROOT/etc/.charge-limit.conf.XXXXXX") || return 1
  printf '# Battery charge limit. Managed by charge-limit; applied at boot and after resume.\nENABLED=yes\nLIMIT=%s\n' \
    "$((10#$LIMIT))" >"$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "$ROOT$CONF" || { rm -f "$tmp"; return 1; }
}

echo "Installing charge limit ($MODE):"
step helper && put "$SRC/charge-limit-helper" "$HELPER" 0755 \
  && put "$SRC/uninstall.sh" "$LIBEXEC/uninstall.sh" 0755 || rollback
step units && put "$SRC/charge-limit.service" /etc/systemd/system/charge-limit.service 0644 \
  && put "$SRC/charge-limit-resume.service" /etc/systemd/system/charge-limit-resume.service 0644 || rollback
step polkit && put "$SRC/${POLICY##*/}" "$POLICY" 0644 || rollback
step polkit-legacy && migrate_legacy || rollback
if [[ $PASSWORDLESS == yes ]]; then
  step polkit-rule && put "$SRC/${RULE##*/}" "$RULE" 0644 || rollback
else
  [[ -e $ROOT$RULE ]] && echo "    removing the passwordless polkit rule (rerun with --passwordless to keep it)"
  step polkit-rule && drop "$RULE" || rollback
fi
step config && new_config || rollback
step reload && sc daemon-reload || rollback
ENABLED_UNITS=yes
step enable && sc enable "${UNITS[@]}" || rollback

rm -rf "$BACKUP"
[[ $MODE == stage ]] && { echo "Staged in $DESTDIR"; exit 0; }

# Apply now. Not part of the transaction: a missing interface or firmware
# rounding is reported but the install stays (boot/resume retry it).
if [[ $MODE == test ]]; then APPLY=$ROOT$HELPER; else APPLY=$HELPER; fi
"$APPLY" apply || echo "Installed, but the limit could not be applied now (see above)." >&2
[[ $PASSWORDLESS == yes ]] || echo "Changes from the panel ask for an admin password (remembered for a few minutes)."
echo "Charge limit installed."
