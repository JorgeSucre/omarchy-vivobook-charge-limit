import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "ChargeLimitModel.js" as CL

// Charge-limit section inside Omarchy's own battery popup (omarchy.power).
// Reads `bin/charge-limit status` when the popup opens, when the power source
// or battery state changes (UPower notifications) and after Apply. No timer.
// Changes run `bin/charge-limit set <N>`, i.e. pkexec + the root helper, which
// writes, reads back and only then saves; QML never touches sysfs or root.
Column {
  id: section

  property QtObject bar: null
  property bool opened: false
  property bool discharging: false

  readonly property string cli: String(Qt.resolvedUrl("bin/charge-limit")).replace(/^file:\/\//, "")
  readonly property color fg: bar ? bar.foreground : Commons.Color.foreground

  property var status: ({})
  readonly property var view: CL.viewState(status, {
    onBattery: discharging,
    percentage: UPower.displayDevice && UPower.displayDevice.isPresent ? UPower.displayDevice.percentage * 100 : null
  })
  readonly property bool controlsVisible: view.mode === "ready" || view.mode === "configInvalid"
  readonly property bool busy: applyProc.running

  // Pending slider value (not applied until Apply), and the last value the
  // hardware confirmed after an Apply from this popup.
  property int pendingValue: 80
  property bool pendingDirty: false
  property int lastApplied: -1
  property int requested: -1
  property var pendingResult: null
  property string message: ""
  property bool messageIsError: false

  visible: view.mode !== "hidden"
  spacing: Style.space(10)

  Commons.Translations { id: strings; directory: Qt.resolvedUrl("i18n") }
  function t(key) { return strings.t(key) }
  function num(v) { return Commons.I18n.formatNumber(v) }
  function pct(v) { return num(v) + "%" }

  function refresh() { if (!statusProc.running) statusProc.running = true }

  function onStatus(raw) {
    var next = CL.parseStatus(raw)
    if (Object.keys(next).length === 0) return  // keep last good state across a blip
    status = next
    var v = section.view
    if (!pendingDirty) pendingValue = CL.snapSlider(v.configured !== null && v.enabled ? v.configured : (v.limit !== null ? v.limit : 80))
    if (pendingResult) {
      var r = CL.applyResult(pendingResult.code, pendingResult.requested, next)
      var text = t(r.key)
      for (var i = 0; i < r.args.length; i++) text = text.arg(typeof r.args[i] === "number" ? num(r.args[i]) : r.args[i])
      message = text
      messageIsError = !r.ok
      if (r.ok) { lastApplied = pendingResult.requested; pendingDirty = false }
      pendingResult = null
    }
  }

  // Presets and Apply both go through CL.commandFor: a value already in force
  // (or anything invalid, or a click while busy) runs nothing, so no polkit.
  function apply(value) {
    if (CL.validLimit(value) === null) { message = t("apply.invalid").arg(String(value)); messageIsError = true; return }
    var command = CL.commandFor(view, value, cli, busy)
    if (command === null) return
    message = ""
    requested = CL.validLimit(value)
    applyProc.command = command
    applyProc.running = true
  }

  onOpenedChanged: if (opened) { message = ""; pendingDirty = false; refresh() }
  Component.onCompleted: refresh()

  Connections {
    target: UPower
    function onOnBatteryChanged() { if (section.opened) section.refresh() }
  }
  Connections {
    target: UPower.displayDevice
    ignoreUnknownSignals: true
    function onStateChanged() { if (section.opened) section.refresh() }
  }

  Process {
    id: statusProc
    command: [section.cli, "status"]
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: section.onStatus(text) }
  }

  Process {
    id: applyProc
    onExited: function(code) {
      section.pendingResult = { code: code, requested: section.requested }
      section.refresh()
    }
  }

  PanelSeparator { foreground: section.fg }

  // ---------- Header: CHARGE LIMIT ··· 80% ----------
  Item {
    width: parent.width
    implicitHeight: Math.max(header.implicitHeight, headerValue.implicitHeight)
    PanelSectionHeader {
      id: header
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      text: section.t("title")
      foreground: section.fg
      fontFamily: section.bar ? section.bar.fontFamily : Style.font.family
    }
    PlainText {
      id: headerValue
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      text: CL.headerValue(section.view) === "" ? "" : section.pct(section.view.limit)
      font.bold: true
    }
  }

  // ---------- Not available ----------
  PlainText {
    visible: section.view.mode === "unsupported" || section.view.mode === "setup"
    width: parent.width
    wrapMode: Text.WordWrap
    opacity: 0.75
    font.pixelSize: Style.font.bodySmall
    text: section.view.mode === "unsupported" ? section.t("unsupported") : section.t("setup.hint")
  }

  // ---------- Charge bar with the limit marked ----------
  Item {
    visible: section.controlsVisible
    width: parent.width
    implicitHeight: Style.space(8)
    Rectangle {
      id: track
      anchors.fill: parent
      radius: height / 2
      color: Qt.rgba(section.fg.r, section.fg.g, section.fg.b, 0.12)
    }
    Rectangle {
      anchors.left: track.left
      height: track.height
      radius: track.radius
      color: section.fg
      width: Math.max(track.height, track.width * Math.min(1, (section.view.capacity || 0) / 100))
      Behavior on width { NumberAnimation { duration: Style.duration(320); easing.type: Easing.OutCubic } }
    }
    Rectangle {
      visible: section.view.limit !== null && section.view.limit < 100
      width: Style.space(2)
      height: track.height + Style.space(8)
      anchors.verticalCenter: track.verticalCenter
      x: track.width * (section.view.limit || 0) / 100 - width / 2
      color: Commons.Color.accent
    }
  }

  // ---------- Battery vs limit on the charger (from the kernel's status) ----------
  Column {
    readonly property var keys: CL.chargeStateKeys(section.view)
    visible: section.controlsVisible && keys !== null
    width: parent.width
    spacing: Style.space(4)
    PlainText {
      width: parent.width
      font.pixelSize: Style.font.caption
      font.bold: true
      font.letterSpacing: 1.2
      opacity: 0.75
      text: parent.keys ? section.t(parent.keys.status).arg(section.num(section.view.capacity || 0)).toUpperCase() : ""
    }
    PlainText {
      visible: !!parent.keys && parent.keys.hint !== ""
      width: parent.width
      wrapMode: Text.WordWrap
      opacity: 0.75
      font.pixelSize: Style.font.bodySmall
      text: parent.keys && parent.keys.hint !== "" ? section.t(parent.keys.hint).arg(section.num(section.view.limit || 0)) : ""
    }
  }

  // ---------- Presets ----------
  Row {
    id: presetRow
    visible: section.controlsVisible
    width: parent.width
    spacing: Style.space(6)
    readonly property real cellWidth: (width - spacing * (CL.PRESETS.length - 1)) / CL.PRESETS.length
    Repeater {
      model: CL.PRESETS
      Button {
        required property var modelData
        width: presetRow.cellWidth
        text: section.pct(modelData.value) + "  " + section.t(modelData.label)
        fontSize: Style.font.bodySmall
        foreground: section.fg
        fontFamily: section.bar ? section.bar.fontFamily : Style.font.family
        verticalPadding: Style.spacing.controlPaddingY + Style.space(2)
        bordered: true
        active: section.view.limit === modelData.value
        enabled: !section.busy
        onClicked: section.apply(modelData.value)
      }
    }
  }

  // ---------- Custom ----------
  Row {
    visible: section.controlsVisible
    width: parent.width
    spacing: Style.space(10)
    PlainText {
      id: customLabel
      anchors.verticalCenter: parent.verticalCenter
      font.pixelSize: Style.font.bodySmall
      opacity: 0.6
      text: section.t("custom")
    }
    PanelSlider {
      bar: section.bar
      anchors.verticalCenter: parent.verticalCenter
      width: parent.width - customLabel.implicitWidth - applyButton.width - parent.spacing * 2
      minimum: CL.MIN
      maximum: CL.MAX
      step: CL.STEP
      integer: true
      value: section.pendingValue
      onMoved: function(v) { section.pendingValue = CL.snapSlider(v); section.pendingDirty = true }
      onReleased: function(v) { section.pendingValue = CL.snapSlider(v); section.pendingDirty = true }
    }
    Button {
      id: applyButton
      width: Style.space(96)
      anchors.verticalCenter: parent.verticalCenter
      text: section.busy ? section.t("applying") : section.t("apply").arg(section.num(section.pendingValue))
      fontSize: Style.font.bodySmall
      foreground: section.fg
      fontFamily: section.bar ? section.bar.fontFamily : Style.font.family
      bordered: true
      enabled: CL.canApply(section.view, section.pendingValue, section.busy)
      opacity: enabled ? 1 : 0.4
      onClicked: section.apply(section.pendingValue)
    }
  }

  // ---------- Result / warnings ----------
  PlainText {
    visible: section.message !== ""
    width: parent.width
    wrapMode: Text.WordWrap
    color: section.messageIsError ? Commons.Color.accent : section.fg
    opacity: section.messageIsError ? 1 : 0.75
    font.pixelSize: Style.font.bodySmall
    text: section.message
  }
  PlainText {
    visible: section.controlsVisible && section.view.warning !== ""
    width: parent.width
    wrapMode: Text.WordWrap
    color: Commons.Color.accent
    font.pixelSize: Style.font.bodySmall
    text: section.view.warning === "warn.mismatch"
      ? section.t("warn.mismatch").arg(section.num(section.view.limit || 0))
          .arg(section.num(section.view.enabled ? (section.view.configured || 0) : 100))
      : section.t(section.view.warning)
  }

  // ---------- Status ----------
  Row {
    visible: section.controlsVisible
    width: parent.width
    spacing: Style.space(20)
    Column {
      width: (parent.width - parent.spacing) / 2
      spacing: Style.spacing.labelGap
      InfoPair {
        label: section.t("saved")
        value: {
          var s = CL.savedKey(section.view)
          return s.arg === undefined ? section.t(s.key) : section.t(s.key).arg(section.num(s.arg))
        }
      }
      InfoPair { label: section.t("health"); value: section.view.health !== null ? section.pct(section.view.health) : "—" }
    }
    Column {
      width: (parent.width - parent.spacing) / 2
      spacing: Style.spacing.labelGap
      InfoPair { label: section.t("service"); value: section.t(CL.serviceKey(section.view)) }
      InfoPair { label: section.t("persist"); value: section.t(CL.persistKey(section.view)) }
    }
  }

  component PlainText: Text {
    textFormat: Text.PlainText
    color: section.fg
    font.family: section.bar ? section.bar.fontFamily : Style.font.family
    font.pixelSize: Style.font.body
  }

  component InfoPair: Row {
    property string label: ""
    property string value: ""
    width: parent.width
    spacing: Style.space(8)
    PlainText { text: label; opacity: 0.6; font.pixelSize: Style.font.bodySmall }
    Item { width: Math.max(0, parent.width - parent.children[0].implicitWidth - parent.children[2].implicitWidth - parent.spacing * 2); height: 1 }
    PlainText { text: value; font.pixelSize: Style.font.bodySmall }
  }
}
