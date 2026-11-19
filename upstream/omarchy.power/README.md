# Upstream snapshot: omarchy.power

Exact copies of Omarchy's built-in Power widget (battery popup) from the Omarchy
version in `OMARCHY_VERSION`, taken from `/usr/share/omarchy/shell/plugins/panels/power/`.
Omarchy is MIT-licensed (https://github.com/basecamp/omarchy); these files keep that license.

`../../Panel.qml` is generated from `Panel.qml` here plus a single `ChargeLimitSection {}`
insertion (`tools/build-panel.sh`), and `../../Model.js` is an unchanged copy, as
`omarchy plugin clone omarchy.power` would produce. Do not edit these files by hand;
refresh them with `tools/build-panel.sh --sync`.
