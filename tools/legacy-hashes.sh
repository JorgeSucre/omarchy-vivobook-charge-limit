#!/bin/bash
# Regenerates system/legacy.sha256: the sha256 of every backend file that a
# release before 1.1.0 could have installed, with the path it was installed to.
# The 1.1.0 installer migrates an old backend only if every file it finds
# matches one of these hashes. Needs the git history; run from the repo.
#   tools/legacy-hashes.sh           print the list
#   tools/legacy-hashes.sh --check   compare with system/legacy.sha256
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
# Last commit of the old layout (v1.0.0). Everything it descends from counts.
LAST_OLD=da4705116b59a7ae38b8fc45feff1cbfde5ac602
MAP=(
  "system/charge-limit.service|/etc/systemd/system/charge-limit.service"
  "system/charge-limit-resume.service|/etc/systemd/system/charge-limit-resume.service"
  "system/charge-limit-helper|/usr/local/libexec/charge-limit/charge-limit-helper"
  "system/uninstall.sh|/usr/local/libexec/charge-limit/uninstall.sh"
  "system/org.omarchy.charge-limit.policy|/usr/share/polkit-1/actions/org.omarchy.charge-limit.policy"
  "system/50-charge-limit.rules|/etc/polkit-1/rules.d/50-charge-limit.rules"
  "system/io.github.jorgesucre.vivobook-charge-limit.policy|/usr/share/polkit-1/actions/io.github.jorgesucre.vivobook-charge-limit.policy"
  "system/50-io.github.jorgesucre.vivobook-charge-limit.rules|/etc/polkit-1/rules.d/50-io.github.jorgesucre.vivobook-charge-limit.rules"
)
list() {
  local m src dst c
  for m in "${MAP[@]}"; do
    src=${m%%|*} dst=${m##*|}
    for c in $(git rev-list "$LAST_OLD" -- "$src"); do
      git cat-file -e "$c:$src" 2>/dev/null || continue
      printf '%s  %s\n' "$(git show "$c:$src" | sha256sum | cut -d' ' -f1)" "$dst"
    done
  done | sort -u -k2,2 -k1,1
}
if [[ ${1:-} == --check ]]; then
  diff <(list) system/legacy.sha256 && echo "system/legacy.sha256 is up to date"
else
  list
fi
