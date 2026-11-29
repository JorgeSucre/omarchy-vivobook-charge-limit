// Pure logic for the charge-limit section of the battery popup. No QML, no
// I/O: it turns `bin/charge-limit status` output and an apply result into what
// the section shows, so it can be tested with node (tests/model.test.js).

var MIN = 50
var MAX = 100
var STEP = 5

var PRESETS = [
  { value: 60, label: "preset.longevity" },
  { value: 80, label: "preset.balanced" },
  { value: 100, label: "preset.full" }
]

// key<TAB>value lines -> object. Values are trimmed and capped.
function parseStatus(raw) {
  var out = {}
  var lines = String(raw || "").split("\n")
  for (var i = 0; i < lines.length; i++) {
    var tab = lines[i].indexOf("\t")
    if (tab <= 0) continue
    out[lines[i].slice(0, tab)] = lines[i].slice(tab + 1).trim().slice(0, 60)
  }
  return out
}

function intOrNull(v) {
  var s = String(v === undefined || v === null ? "" : v)
  if (!/^[0-9]{1,3}$/.test(s)) return null
  return parseInt(s, 10)
}

// A whole number 50-100, or null. Accepts numbers and digit strings only.
function validLimit(v) {
  if (typeof v === "number") {
    if (!isFinite(v) || Math.floor(v) !== v) return null
    return v >= MIN && v <= MAX ? v : null
  }
  var n = intOrNull(v)
  return n !== null && n >= MIN && n <= MAX ? n : null
}

// Slider position -> a valid pending value on the 5% grid.
function snapSlider(v) {
  var n = Number(v)
  if (!isFinite(n)) return MIN
  n = Math.round(n / STEP) * STEP
  return Math.max(MIN, Math.min(MAX, n))
}

// mode: "hidden" (no data / no battery), "unsupported", "setup",
// "configInvalid", "ready".
function viewState(status, live) {
  var s = status || {}
  var l = live || {}
  var v = {
    mode: "hidden",
    limit: intOrNull(s.limit),            // actual hardware threshold
    configured: intOrNull(s.configured),  // saved in /etc/vivobook-charge-limit.conf
    enabled: s.enabled !== "no",
    configState: s.config === "present" || s.config === "invalid" ? s.config : "missing",
    boot: s.boot || "disabled",
    resume: s.resume || "disabled",
    persistent: false,
    mismatch: s.mismatch === "yes",
    health: intOrNull(s.health),
    capacity: null,
    // Battery vs limit, from the kernel's own status (not assumed firmware
    // behaviour): "" | "paused" | "draining" | "holding". See chargeState().
    chargeState: "",
    aboveLimit: false,
    persistState: "no",   // "yes" | "no" | "mismatch"
    warning: ""
  }
  if (s.present !== "yes") return v
  if (s.supported !== "yes") { v.mode = "unsupported"; return v }
  if (s.installed !== "yes") { v.mode = "setup"; return v }
  v.mode = v.configState === "invalid" ? "configInvalid" : "ready"

  // Persistent only when the backend says so: valid config and both units
  // enabled and not failed, and the hardware actually holds the saved value.
  // Never inferred from files existing; a mismatch is its own state.
  var setupOk = s.persistent === "yes" && v.configState === "present"
    && v.boot === "enabled" && v.resume === "enabled"
  v.persistState = !setupOk ? "no" : (v.mismatch ? "mismatch" : "yes")
  v.persistent = v.persistState === "yes"

  var pct = Number(l.percentage)
  v.capacity = isFinite(pct) && l.percentage !== null && l.percentage !== undefined
    ? Math.round(Math.max(0, Math.min(100, pct))) : intOrNull(s.capacity)

  v.chargeState = chargeState(l.onBattery === true, v.limit, v.capacity, s.status)
  v.aboveLimit = v.chargeState === "paused" || v.chargeState === "draining"

  if (s.pending === "yes") v.warning = "warn.pending"
  else if (v.mode === "configInvalid") v.warning = "warn.configInvalid"
  else if (v.boot === "failed" || v.resume === "failed") v.warning = "warn.serviceFailed"
  else if (v.boot !== "enabled" || v.resume !== "enabled") v.warning = "warn.serviceDisabled"
  else if (v.mismatch) v.warning = "warn.mismatch"
  return v
}

// Battery vs limit while plugged in, judged only from what the kernel reports
// (sysfs status), never from assumed firmware behaviour:
//   "paused"   on AC, clearly above the limit, kernel says not charging
//              (ASUS firmware typically pauses charging; observed "Holding"
//              on the X1404VA at 79% with a 60% limit)
//   "draining" on AC, clearly above the limit, kernel says Discharging
//              (only shown when the hardware actually reports it)
//   "holding"  on AC, at the limit (within 1%), not charging
//   ""         on battery, charging, no limit, or unknown values
function chargeState(onBattery, limit, capacity, status) {
  if (onBattery || limit === null || limit >= MAX || capacity === null) return ""
  var st = String(status || "")
  if (st === "Charging") return ""
  if (capacity > limit + 1) {
    if (st === "Discharging") return "draining"
    if (st === "Not charging" || st === "Full") return "paused"
    return ""
  }
  if (capacity >= limit - 1 && (st === "Not charging" || st === "Full")) return "holding"
  return ""
}

// The single place a click turns into a command. null means: do nothing (no
// process, no polkit prompt). A preset or Apply that matches what is already
// in force (hardware == saved, limit on) is a no-op; with a mismatch, the same
// click re-applies to repair it.
function commandFor(view, value, cli, busy) {
  if (!view || view.mode !== "ready" && view.mode !== "configInvalid") return null
  if (busy) return null
  var v = validLimit(value)
  if (v === null) return null
  if (isInForce(view, v)) return null
  return [String(cli), "set", String(v)]
}

function isInForce(view, value) {
  return !!view && view.mode === "ready" && view.limit === value && !view.mismatch
    && view.configState === "present" && view.enabled && view.configured === value
}

// What the bar on top of the section shows.
function headerValue(view) {
  if (!view || view.mode !== "ready" && view.mode !== "configInvalid") return ""
  return view.limit === null ? "" : String(view.limit) + "%"
}

function savedKey(view) {
  if (view.configState === "invalid") return { key: "saved.invalid" }
  if (view.configState !== "present" || view.configured === null) return { key: "saved.none" }
  return view.enabled ? { key: "saved.value", arg: view.configured } : { key: "saved.off", arg: view.configured }
}

function serviceKey(view) {
  if (view.boot === "failed" || view.resume === "failed") return "service.failed"
  if (view.boot === "enabled" && view.resume === "enabled") return "service.enabled"
  if (view.boot === "unknown" || view.resume === "unknown") return "service.unknown"
  return "service.disabled"
}

// Apply is offered only when clicking it would run something.
function canApply(view, pending, busy) {
  return commandFor(view, pending, "cli", busy) !== null
}

function persistKey(view) {
  return view.persistState === "yes" ? "yes" : view.persistState === "mismatch" ? "persist.mismatch" : "no"
}

function chargeStateKeys(view) {
  switch (view.chargeState) {
    case "paused": return { status: "state.paused", hint: "hint.paused" }
    case "draining": return { status: "state.draining", hint: "hint.draining" }
    case "holding": return { status: "state.holding", hint: "" }
    default: return null
  }
}

// Result of `charge-limit set N` (exit code), judged against the status read
// *after* it ran, so the message always shows the value the hardware reports.
//   ok      true only when the helper succeeded and the read-back matches
//   key     i18n key; args: values for %1/%2
function applyResult(code, requested, after) {
  var s = after || {}
  var actual = intOrNull(s.limit)
  var shown = actual === null ? "?" : actual
  switch (Number(code)) {
    case 0:
      if (actual === requested) return { ok: true, key: "apply.ok", args: [actual] }
      return { ok: false, key: "apply.readback", args: [requested, shown] }
    case 126: return { ok: false, key: "apply.cancelled", args: [] }
    case 127: return { ok: false, key: "apply.denied", args: [] }
    case 2: return { ok: false, key: "apply.invalid", args: [requested] }
    case 3: return { ok: false, key: "apply.unsupported", args: [] }
    case 4: return { ok: false, key: "apply.writeFailed", args: [shown] }
    case 5: return { ok: false, key: "apply.firmware", args: [requested, shown] }
    case 6: return { ok: false, key: "apply.configInvalid", args: [] }
    case 7: return { ok: false, key: "apply.rollbackFailed", args: [shown] }
    default: return { ok: false, key: "apply.failed", args: [String(code)] }
  }
}

if (typeof module !== "undefined") {
  module.exports = {
    MIN: MIN, MAX: MAX, STEP: STEP, PRESETS: PRESETS,
    parseStatus: parseStatus, validLimit: validLimit, snapSlider: snapSlider,
    viewState: viewState, headerValue: headerValue, savedKey: savedKey,
    serviceKey: serviceKey, canApply: canApply, applyResult: applyResult,
    chargeState: chargeState, commandFor: commandFor, isInForce: isInForce,
    persistKey: persistKey, chargeStateKeys: chargeStateKeys
  }
}
