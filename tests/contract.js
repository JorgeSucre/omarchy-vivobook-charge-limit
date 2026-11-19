// Reads `bin/charge-limit status` output on stdin and prints what the popup
// section would show: "<mode> persistent=<bool> warning=<key>".
"use strict"
const CL = require("../ChargeLimitModel.js")
let raw = ""
process.stdin.on("data", (d) => { raw += d })
process.stdin.on("end", () => {
  const v = CL.viewState(CL.parseStatus(raw), { onBattery: false, percentage: Number(process.argv[2] || 72) })
  console.log(`${v.mode} persistent=${v.persistent} warning=${v.warning || "-"} above=${v.aboveLimit}`)
})
