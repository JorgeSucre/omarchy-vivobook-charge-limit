#!/bin/bash
# Removes the native charge-limit backend and restores normal charging (100%).
#   sudo /usr/local/libexec/charge-limit/uninstall.sh [--keep-limit]
# DESTDIR=/some/dir removes a staged copy instead (no systemctl, no sysfs write).
set -uo pipefail

DESTDIR=${DESTDIR:-}
KEEP=no
[[ ${1:-} == --keep-limit ]] && KEEP=yes
[[ -n $DESTDIR || $EUID -eq 0 ]] || { echo "Run as root (sudo), or set DESTDIR." >&2; exit 1; }

LIBEXEC=$DESTDIR/usr/local/libexec/charge-limit
if [[ -z $DESTDIR ]]; then
  if [[ $KEEP == no && -x $LIBEXEC/charge-limit-helper ]]; then
    "$LIBEXEC/charge-limit-helper" reset || echo "Could not reset the limit to 100%." >&2
  fi
  systemctl disable charge-limit.service charge-limit-resume.service 2>/dev/null || true
fi

rm -f "$DESTDIR/etc/systemd/system/charge-limit.service" \
      "$DESTDIR/etc/systemd/system/charge-limit-resume.service" \
      "$DESTDIR/usr/share/polkit-1/actions/org.omarchy.charge-limit.policy" \
      "$DESTDIR/etc/polkit-1/rules.d/50-charge-limit.rules" \
      "$DESTDIR/etc/charge-limit.conf" \
      "$LIBEXEC/charge-limit-helper" "$LIBEXEC/uninstall.sh"
rmdir "$LIBEXEC" 2>/dev/null || true

[[ -z $DESTDIR ]] && systemctl daemon-reload
echo "Charge limit removed."
