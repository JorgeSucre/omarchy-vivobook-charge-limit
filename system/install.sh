#!/bin/bash
# Installs the native charge-limit backend. Run as root:
#   sudo ./system/install.sh [--limit 50-100] [--no-passwordless]
# DESTDIR=/some/dir stages the files there instead (no systemctl, no sysfs write).
set -euo pipefail
umask 022

SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DESTDIR=${DESTDIR:-}
LIMIT=80
PASSWORDLESS=yes

while (($#)); do
  case $1 in
    --limit) LIMIT=${2:-}; shift 2 ;;
    --no-passwordless) PASSWORDLESS=no; shift ;;
    *) echo "usage: install.sh [--limit 50-100] [--no-passwordless]" >&2; exit 2 ;;
  esac
done
[[ $LIMIT =~ ^[0-9]{1,3}$ ]] && ((10#$LIMIT >= 50 && 10#$LIMIT <= 100)) \
  || { echo "--limit must be 50-100" >&2; exit 2; }
[[ -n $DESTDIR || $EUID -eq 0 ]] || { echo "Run as root (sudo), or set DESTDIR to stage." >&2; exit 1; }

LIBEXEC=$DESTDIR/usr/local/libexec/charge-limit
install -Dm0755 "$SRC/charge-limit-helper" "$LIBEXEC/charge-limit-helper"
install -Dm0755 "$SRC/uninstall.sh" "$LIBEXEC/uninstall.sh"
install -Dm0644 "$SRC/charge-limit.service" "$DESTDIR/etc/systemd/system/charge-limit.service"
install -Dm0644 "$SRC/charge-limit-resume.service" "$DESTDIR/etc/systemd/system/charge-limit-resume.service"
install -Dm0644 "$SRC/org.omarchy.charge-limit.policy" "$DESTDIR/usr/share/polkit-1/actions/org.omarchy.charge-limit.policy"
if [[ $PASSWORDLESS == yes ]]; then
  install -Dm0644 "$SRC/50-charge-limit.rules" "$DESTDIR/etc/polkit-1/rules.d/50-charge-limit.rules"
else
  rm -f "$DESTDIR/etc/polkit-1/rules.d/50-charge-limit.rules"
fi
# Keep an existing config (reinstall/upgrade); otherwise start at --limit.
if [[ ! -f $DESTDIR/etc/charge-limit.conf ]]; then
  install -d "$DESTDIR/etc"
  printf '# Battery charge limit. Managed by charge-limit; applied at boot and after resume.\nENABLED=yes\nLIMIT=%s\n' \
    "$((10#$LIMIT))" >"$DESTDIR/etc/charge-limit.conf"
  chmod 0644 "$DESTDIR/etc/charge-limit.conf"
fi

[[ -n $DESTDIR ]] && { echo "Staged in $DESTDIR"; exit 0; }

systemctl daemon-reload
systemctl enable charge-limit.service charge-limit-resume.service
# Apply now. A missing interface or firmware rounding is reported, not fatal.
"$LIBEXEC/charge-limit-helper" apply || echo "Installed, but the limit could not be applied now (see above)." >&2
echo "Charge limit installed."
