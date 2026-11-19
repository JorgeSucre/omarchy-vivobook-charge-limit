#!/bin/bash
# Builds Panel.qml = Omarchy's own battery popup (omarchy.power) + one inserted
# ChargeLimitSection, so the popup stays the first-party one.
#
#   tools/build-panel.sh           rebuild Panel.qml from upstream/omarchy.power
#   tools/build-panel.sh --check   exit 1 if Panel.qml differs from a rebuild
#   tools/build-panel.sh --sync    first refresh upstream/omarchy.power from the
#                                  installed Omarchy (read-only on the system)
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
UP=$REPO/upstream/omarchy.power
SYSTEM=/usr/share/omarchy/shell/plugins/panels/power
ANCHOR='        // ---------- Power profile picker ----------'

if [[ ${1:-} == --sync ]]; then
  cp "$SYSTEM"/{Panel.qml,Model.js} "$UP/"
  cp "$SYSTEM/manifest.json" "$UP/manifest.upstream.json"
  cat /usr/share/omarchy/version >"$UP/OMARCHY_VERSION"
  (cd "$UP" && sha256sum Panel.qml Model.js manifest.upstream.json >SHA256SUMS)
  cp "$UP/Model.js" "$REPO/Model.js"
fi

(cd "$UP" && sha256sum --quiet -c SHA256SUMS) || { echo "upstream copy does not match SHA256SUMS" >&2; exit 1; }
[[ $(grep -cxF "$ANCHOR" "$UP/Panel.qml") == 1 ]] || { echo "insertion anchor not found once in upstream Panel.qml" >&2; exit 1; }

build() {
  awk -v anchor="$ANCHOR" '
    $0 == anchor {
      print "        // ---------- Charge limit (io.github.jorgesucre.vivobook-charge-limit) ----------"
      print "        ChargeLimitSection {"
      print "          width: parent.width"
      print "          bar: root.bar"
      print "          opened: root.opened"
      print "          discharging: root.discharging"
      print "        }"
      print ""
    }
    { print }
  ' "$UP/Panel.qml"
}

if [[ ${1:-} == --check ]]; then
  diff -u <(build) "$REPO/Panel.qml" >/dev/null || { echo "Panel.qml is not upstream + the charge-limit insertion" >&2; exit 1; }
  cmp -s "$UP/Model.js" "$REPO/Model.js" || { echo "Model.js differs from upstream" >&2; exit 1; }
  exit 0
fi
build >"$REPO/Panel.qml"
echo "Built Panel.qml from omarchy.power $(cat "$UP/OMARCHY_VERSION")"
