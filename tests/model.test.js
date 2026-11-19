// node --test tests/model.test.js
// Tests for the charge-limit section logic and for the (unchanged) upstream
// battery popup model that the integration ships alongside.
"use strict"
const test = require("node:test")
const assert = require("node:assert/strict")
const fs = require("node:fs")
const path = require("node:path")
const CL = require("../ChargeLimitModel.js")
const Power = require("../Model.js")

const ROOT = path.join(__dirname, "..")
const ready = (over) => Object.assign({
  present: "yes", supported: "yes", installed: "yes", writable: "yes",
  limit: "80", enabled: "yes", configured: "80", persistent: "yes",
  config: "present", boot: "enabled", resume: "enabled", mismatch: "no",
  capacity: "72", status: "Charging", health: "95", cycles: "38"
}, over || {})
const status = (o) => Object.entries(o).map(([k, v]) => k + "\t" + v).join("\n") + "\n"

test("parseStatus reads key<TAB>value lines and ignores junk", () => {
  const s = CL.parseStatus("limit\t80\nbogus line\n\tnokey\nconfig\tpresent \n")
  assert.deepEqual(s, { limit: "80", config: "present" })
  assert.deepEqual(CL.parseStatus(""), {})
  assert.deepEqual(CL.parseStatus(undefined), {})
})

test("supported hardware, installed, persistent: ready", () => {
  const v = CL.viewState(CL.parseStatus(status(ready())), { onBattery: false, percentage: 72 })
  assert.equal(v.mode, "ready")
  assert.equal(v.limit, 80)
  assert.equal(v.configured, 80)
  assert.equal(v.persistent, true)
  assert.equal(v.warning, "")
  assert.equal(CL.headerValue(v), "80%")
  assert.equal(CL.serviceKey(v), "service.enabled")
  assert.deepEqual(CL.savedKey(v), { key: "saved.value", arg: 80 })
})

test("unsupported hardware hides controls and never claims persistence", () => {
  const v = CL.viewState(ready({ supported: "no", limit: "" }), {})
  assert.equal(v.mode, "unsupported")
  assert.equal(v.persistent, false)
  assert.equal(CL.headerValue(v), "")
  assert.equal(CL.canApply(v, 80, false), false)
})

test("no battery or no data: hidden", () => {
  assert.equal(CL.viewState({}, {}).mode, "hidden")
  assert.equal(CL.viewState({ present: "no" }, {}).mode, "hidden")
  assert.equal(CL.viewState(null, null).mode, "hidden")
})

test("backend not installed: setup hint, no controls", () => {
  const v = CL.viewState(ready({ installed: "no", persistent: "no", config: "missing" }), {})
  assert.equal(v.mode, "setup")
  assert.equal(CL.canApply(v, 80, false), false)
})

test("missing configuration: ready, not persistent, saved 'Not set'", () => {
  const v = CL.viewState(ready({ config: "missing", configured: "", enabled: "", persistent: "no", limit: "100" }), {})
  assert.equal(v.mode, "ready")
  assert.equal(v.persistent, false)
  assert.deepEqual(CL.savedKey(v), { key: "saved.none" })
  assert.equal(CL.canApply(v, 80, false), true)
})

test("invalid configuration: warns, still lets you rewrite it", () => {
  const v = CL.viewState(ready({ config: "invalid", configured: "", persistent: "no" }), {})
  assert.equal(v.mode, "configInvalid")
  assert.equal(v.warning, "warn.configInvalid")
  assert.equal(v.persistent, false)
  assert.deepEqual(CL.savedKey(v), { key: "saved.invalid" })
  assert.equal(CL.canApply(v, 60, false), true)
})

test("disabled limit shows Off (saved value)", () => {
  const v = CL.viewState(ready({ enabled: "no", limit: "100", configured: "75" }), {})
  assert.deepEqual(CL.savedKey(v), { key: "saved.off", arg: 75 })
  assert.equal(v.limit, 100)
})

test("hardware/config mismatch warns", () => {
  const v = CL.viewState(ready({ limit: "100", mismatch: "yes" }), {})
  assert.equal(v.warning, "warn.mismatch")
})

test("persistence: failed or disabled units are never persistent", () => {
  for (const over of [
    { boot: "failed" }, { resume: "failed" }, { boot: "disabled" }, { resume: "disabled" },
    { boot: "unknown" }, { persistent: "no" }, { config: "missing" }, { config: "invalid" }
  ]) {
    const v = CL.viewState(ready(over), {})
    assert.equal(v.persistent, false, JSON.stringify(over))
  }
  assert.equal(CL.viewState(ready({ boot: "failed" }), {}).warning, "warn.serviceFailed")
  assert.equal(CL.serviceKey(CL.viewState(ready({ resume: "failed" }), {})), "service.failed")
  assert.equal(CL.viewState(ready({ resume: "disabled" }), {}).warning, "warn.serviceDisabled")
  assert.equal(CL.serviceKey(CL.viewState(ready({ boot: "disabled" }), {})), "service.disabled")
})

test("draining-to-limit message only when the state supports it", () => {
  const above = (over, live) => CL.viewState(ready(Object.assign({ status: "Discharging" }, over)), live).aboveLimit
  assert.equal(above({}, { onBattery: false, percentage: 93 }), true)    // plugged in, 93% > 80%
  assert.equal(above({}, { onBattery: true, percentage: 93 }), false)    // on battery: normal discharge
  assert.equal(above({}, { onBattery: false, percentage: 81 }), false)   // within rounding
  assert.equal(above({}, { onBattery: false, percentage: 79 }), false)   // below the limit
  assert.equal(above({ limit: "100" }, { onBattery: false, percentage: 93 }), false) // no limit
  assert.equal(above({ status: "Charging" }, { onBattery: false, percentage: 93 }), false)
  assert.equal(CL.viewState(ready(), { onBattery: false, percentage: 93 }).capacity, 93) // UPower wins
  assert.equal(CL.viewState(ready(), {}).capacity, 72) // falls back to sysfs
})

test("slider and value validation", () => {
  assert.equal(CL.validLimit(80), 80)
  assert.equal(CL.validLimit("80"), 80)
  assert.equal(CL.validLimit("080"), 80)
  for (const bad of [49, 101, 80.5, NaN, Infinity, -1, "80;id", "8 0", "", null, undefined, "abc", "1000", {}]) {
    assert.equal(CL.validLimit(bad), null, String(bad))
  }
  assert.equal(CL.snapSlider(77), 75)
  assert.equal(CL.snapSlider(78), 80)
  assert.equal(CL.snapSlider(10), 50)
  assert.equal(CL.snapSlider(250), 100)
  assert.equal(CL.snapSlider("x"), 50)
})

test("Apply is offered only for a valid, different value and not while busy", () => {
  const v = CL.viewState(ready(), {})
  assert.equal(CL.canApply(v, 80, false), false) // already the hardware value
  assert.equal(CL.canApply(v, 75, false), true)
  assert.equal(CL.canApply(v, 75, true), false)
  assert.equal(CL.canApply(v, 45, false), false)
  assert.equal(CL.canApply(v, 75.5, false), false)
})

test("presets are 60/80/100", () => {
  assert.deepEqual(CL.PRESETS.map((p) => p.value), [60, 80, 100])
  for (const p of CL.PRESETS) assert.equal(CL.validLimit(p.value), p.value)
})

test("apply success reports the read-back value", () => {
  assert.deepEqual(CL.applyResult(0, 80, { limit: "80" }), { ok: true, key: "apply.ok", args: [80] })
  // Helper said ok but the later read differs: never a false success.
  assert.equal(CL.applyResult(0, 80, { limit: "100" }).ok, false)
  assert.equal(CL.applyResult(0, 80, {}).ok, false)
})

test("apply failures: polkit cancel/deny, firmware, write, config, rollback", () => {
  const cases = {
    126: "apply.cancelled", 127: "apply.denied", 2: "apply.invalid", 3: "apply.unsupported",
    4: "apply.writeFailed", 5: "apply.firmware", 6: "apply.configInvalid", 7: "apply.rollbackFailed", 1: "apply.failed"
  }
  for (const [code, key] of Object.entries(cases)) {
    const r = CL.applyResult(Number(code), 75, { limit: "80" })
    assert.equal(r.ok, false, code)
    assert.equal(r.key, key, code)
  }
  assert.deepEqual(CL.applyResult(5, 75, { limit: "80" }).args, [75, 80]) // firmware kept 80
})

test("every message key used by the model exists in i18n/en.json", () => {
  const en = JSON.parse(fs.readFileSync(path.join(ROOT, "i18n/en.json"), "utf8"))
  const src = fs.readFileSync(path.join(ROOT, "ChargeLimitModel.js"), "utf8") +
              fs.readFileSync(path.join(ROOT, "ChargeLimitSection.qml"), "utf8")
  const keys = new Set([...src.matchAll(/"((?:apply|warn|saved|service|preset|status|hint)\.[A-Za-z.]+|title|unsupported|setup\.hint|custom|applying|apply|health|persist|saved|service|yes|no)"/g)].map((m) => m[1]))
  for (const k of keys) assert.ok(k in en, "missing i18n key " + k)
  for (const [k, v] of Object.entries(en)) assert.equal(typeof v, "string", k)
})

// ---------- The original battery popup (omarchy.power) still behaves ----------
const S = { Charging: 1, Discharging: 2, FullyCharged: 4, PendingCharge: 5 }

test("upstream Model.js is byte-identical to the installed omarchy.power copy", () => {
  assert.equal(fs.readFileSync(path.join(ROOT, "Model.js"), "utf8"),
               fs.readFileSync(path.join(ROOT, "upstream/omarchy.power/Model.js"), "utf8"))
})

test("battery icon, mode label and threshold detection are the original ones", () => {
  const dev = { isPresent: true, percentage: 0.8, state: S.PendingCharge, changeRate: 0 }
  assert.equal(Power.chargeThresholdActive(dev, false, S), true)       // held at the limit
  assert.equal(Power.modeLabel(dev, false, S), "Threshold")
  assert.equal(Power.batteryIcon(dev, false, S), "󰂂")
  assert.equal(Power.chargeThresholdActive({ isPresent: true, percentage: 0.5, state: S.Charging, changeRate: 20, timeToFull: 3600 }, false, S), false)
  assert.equal(Power.modeLabel({ isPresent: true, percentage: 0.5, state: S.Discharging }, true, S), "On battery")
  assert.equal(Power.batteryFraction({ isPresent: false }), 0)
  assert.deepEqual(Power.parseKeyValue("percentage\t80%\ncycles\t38\n"), { percentage: "80%", cycles: "38" })
})
