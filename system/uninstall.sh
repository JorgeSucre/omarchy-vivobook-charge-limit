#!/bin/bash
# Removes the Omarchy VivoBook Charge Limit backend and restores normal
# charging (100%). Installed as /usr/local/libexec/vivobook-charge-limit/uninstall.sh:
#   sudo /usr/local/libexec/vivobook-charge-limit/uninstall.sh [--keep-limit] [--keep-config] [--keep-modified]
#
#   --keep-limit     leave the battery threshold as it is (default: write 100%)
#   --keep-config    keep /etc/vivobook-charge-limit.conf for a later reinstall
#   --keep-modified  also proceed when installed files were changed afterwards;
#                    those files are left in place and listed
#
# Only files whose content, mode and owner still match the install record are
# removed. It is a transaction, like the install (see install.sh).
exec /bin/bash "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/install.sh" --uninstall "$@"
