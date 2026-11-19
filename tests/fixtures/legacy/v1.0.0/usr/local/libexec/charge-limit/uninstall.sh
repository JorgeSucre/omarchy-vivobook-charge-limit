#!/bin/bash
# Removes the native charge-limit backend and restores normal charging (100%).
#   sudo /usr/local/libexec/charge-limit/uninstall.sh [--keep-limit] [--keep-config]
#
#   --keep-limit   leave the battery threshold as it is (default: write 100%)
#   --keep-config  keep /etc/charge-limit.conf for a later reinstall
#
# DESTDIR=/some/dir removes a staged copy instead (no systemctl, no sysfs write).
set -uo pipefail

KEEP_LIMIT=no
KEEP_CONFIG=no
usage() { echo "usage: uninstall.sh [--keep-limit] [--keep-config]" >&2; exit 2; }
while (($#)); do
  case $1 in
    --keep-limit) KEEP_LIMIT=yes ;;
    --keep-config) KEEP_CONFIG=yes ;;
    *) usage ;;
  esac
  shift
done

DESTDIR=${DESTDIR:-}
MODE=system ROOT="" SYSTEMCTL=systemctl
if [[ -n ${CHARGE_LIMIT_TEST_ROOT:-} && $EUID -ne 0 ]]; then
  MODE=test ROOT=$CHARGE_LIMIT_TEST_ROOT
  SYSTEMCTL=${CHARGE_LIMIT_TEST_SYSTEMCTL:?test mode needs CHARGE_LIMIT_TEST_SYSTEMCTL}
elif [[ -n $DESTDIR ]]; then
  MODE=stage ROOT=$DESTDIR
elif [[ $EUID -ne 0 ]]; then
  echo "Run as root (sudo), or set DESTDIR." >&2
  exit 1
fi
sc() { [[ $MODE == stage ]] && return 0; "$SYSTEMCTL" "$@"; }

LIBEXEC=$ROOT/usr/local/libexec/charge-limit
status=0
if [[ $MODE != stage && $KEEP_LIMIT == no ]]; then
  if [[ -x $LIBEXEC/charge-limit-helper ]]; then
    "$LIBEXEC/charge-limit-helper" reset >/dev/null || { echo "Could not reset the limit to 100%." >&2; status=1; }
  fi
fi
sc disable charge-limit.service charge-limit-resume.service >/dev/null 2>&1 || true

rm -f "$ROOT/etc/systemd/system/charge-limit.service" \
      "$ROOT/etc/systemd/system/charge-limit-resume.service" \
      "$ROOT/usr/share/polkit-1/actions/io.github.jorgesucre.vivobook-charge-limit.policy" \
      "$ROOT/etc/polkit-1/rules.d/50-io.github.jorgesucre.vivobook-charge-limit.rules" \
      "$LIBEXEC/charge-limit-helper" "$LIBEXEC/uninstall.sh"
# Files from earlier releases (org.omarchy.* namespace), removed only if ours.
legacy() {  # legacy <path> <marker>
  [[ -f $ROOT$1 && ! -L $ROOT$1 ]] && grep -qsF -- "$2" "$ROOT$1" && rm -f "$ROOT$1"
  return 0
}
legacy /usr/share/polkit-1/actions/org.omarchy.charge-limit.policy /usr/local/libexec/charge-limit/charge-limit-helper
legacy /etc/polkit-1/rules.d/50-charge-limit.rules org.omarchy.charge-limit.set
[[ $KEEP_CONFIG == yes ]] || rm -f "$ROOT/etc/charge-limit.conf"
rmdir "$LIBEXEC" 2>/dev/null || true

sc daemon-reload >/dev/null 2>&1 || true
echo "Charge limit removed."
exit "$status"
