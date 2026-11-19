# Charge Limit (assem.charge-limit)

Caps battery charging to preserve battery health, using the kernel's native
`charge_control_end_threshold` (ASUS `asus-wmi` driver). No asusctl or asusd.

The controls live **inside Omarchy's own battery popup**: there is no extra bar icon. The plugin is an
Omarchy clone of the built-in Power widget (`omarchy.power`), the same mechanism as
`omarchy plugin clone`: enabling it swaps it into the Power widget's slot, and disabling it puts the
original back. Its popup is Omarchy's Power popup unchanged, plus one *Charge limit* section.

Developed for the ASUS Vivobook 14 **X1404VA** (BIOS 314, kernel 7.2, Omarchy 4.0.0.alpha).
Works on any laptop whose battery exposes `/sys/class/power_supply/BAT*/charge_control_end_threshold`.

```
 Bar:  … 󰂂 …            (one icon: the Power widget, now served by this plugin)
        │ click
        ▼
 ┌ Battery popup (omarchy.power Panel.qml, verbatim) ───────────┐
 │ 󰂂 Battery · THRESHOLD                                   80%  │
 │ ███████████████████████████████░░░░░░░                       │
 │ Battery size … · Charge cycles … · Charge limit … · State …  │
 │ ──────────────────────────────────────────────────────────── │
 │ CHARGE LIMIT                                            80%  │  ◀ ChargeLimitSection.qml
 │ ██████████████████████████████████████┃░░░░░░░░              │    (the only insertion)
 │ DRAINING TO LIMIT · AT 93%            (only when true)       │
 │ [ 60% Longevity ] [ 80% Balanced ] [ 100% Full ]             │
 │ Custom  ───────●──────────────  [ Apply 75% ]                │
 │ Saved limit  80%          Boot service  Enabled              │
 │ Health       95%          Persistent    Yes                  │
 │ ──────────────────────────────────────────────────────────── │
 │ POWER PROFILE  [Power-saver] [Balanced] [Performance]        │  (unchanged)
 └──────────────────────────────────────────────────────────────┘
```

## How it works

```
 ChargeLimitSection.qml ──(status: on open, UPower change, after Apply)──▶ bin/charge-limit status
        │  ChargeLimitModel.js (pure logic, node-tested)                      │ reads sysfs, config
        │                                                                     │ (helper check), systemctl
        └──(Apply / preset)──▶ bin/charge-limit set N ──▶ pkexec ──▶ charge-limit-helper (root)
                                                          polkit      write → read back → save config
 charge-limit.service (boot, waits ≤30 s) / charge-limit-resume.service ──▶ charge-limit-helper apply
```

| Part | Where it goes | Runs as |
|---|---|---|
| `Panel.qml` (= upstream Power popup + 1 insertion), `Model.js` (upstream, unchanged) | plugin folder | you |
| `ChargeLimitSection.qml`, `ChargeLimitModel.js`, `i18n/en.json`, CLI `bin/charge-limit` | plugin folder | you |
| `system/charge-limit-helper`: the only privileged code | `/usr/local/libexec/charge-limit/` | root (pkexec / systemd) |
| Config `ENABLED=yes|no`, `LIMIT=50-100` | `/etc/charge-limit.conf` | read by all, written by the helper |
| `charge-limit.service`: applies the config at boot | `/etc/systemd/system/` | root |
| `charge-limit-resume.service`: re-applies after suspend/hibernate | `/etc/systemd/system/` | root |
| polkit action `org.omarchy.charge-limit.set` | `/usr/share/polkit-1/actions/` | — |
| optional rule (only with `--passwordless`): `wheel` users change it without a password | `/etc/polkit-1/rules.d/50-charge-limit.rules` | — |

**The section** reads `bin/charge-limit status` when the popup opens, when UPower reports a power-source
or battery-state change while it is open, and after an Apply. There is no polling timer. The charge bar
uses UPower's live percentage. Presets apply at once; the slider only changes a pending value until you
press **Apply**. Each change runs `bin/charge-limit set N` → `pkexec` (Omarchy's polkit dialog) → the
helper. After it returns, the section re-reads the status and reports the value the **battery actually
reports**. Cancelled or denied authentication, firmware rounding and write errors each get their own
message. *Persistent: Yes* only when the config is valid, both units are enabled and not failed, and the
battery reports the saved value; if it reports something else, it says *Mismatch* and explains.
Clicking the preset that is already in force does nothing (no helper, no password prompt); with a
mismatch the same click re-applies it.

Under the charge bar the section names the state the **kernel reports** while plugged in: *Charging
paused* (above the limit, not charging; what the X1404VA does), *Discharging to limit* (only if the
kernel actually reports discharging on AC), or *Holding at limit*. It never assumes the firmware
drains the battery.

The section does not follow changes made elsewhere (e.g. `bin/charge-limit set` in a terminal) while
it is open: it re-reads the status on the next open, power-source or battery-state change, or Apply.
Watching files would not help: sysfs attributes send no change notifications, and the config is
replaced by rename. Reopening the popup shows the current state.
On a laptop without the threshold the section explains that and shows no controls. Without the backend
it shows how to install it. The rest of the popup is unchanged.

**The backend**: each change is a transaction. The helper validates the value, picks the system battery
itself (never a mouse/keyboard battery), writes the threshold, reads it back, and only then saves the
config (temp file + rename). If the firmware refuses or rounds the value, or the config cannot be saved,
the previous threshold is restored and the config is left as it was. At boot the ASUS driver can add the
threshold about 1 s after the service starts, so `apply --wait` polls for the interface for at most
30 s. Config, permission and firmware errors fail at once.

**Keeping up with Omarchy.** `upstream/omarchy.power/` holds the exact Power popup this was built from
(`OMARCHY_VERSION`, `SHA256SUMS`). `tools/build-panel.sh` rebuilds `Panel.qml` as that file plus the one
`ChargeLimitSection {}` insertion, and `--check` verifies it. After an Omarchy update, `tests/run.sh`
flags a changed Power popup; then run `tools/build-panel.sh --sync` (it only reads `/usr/share`), review
`git diff upstream/`, and commit.

The plugin touches nothing outside the popup. It does not change power profiles, `platform_profile`, fans,
the battery service or its low-battery warnings.

## Install

1. Install the backend (once, as root):
   ```bash
   sudo ./system/install.sh                   # default limit 80%; each change asks for a password
   sudo ./system/install.sh --limit 60        # other starting limit (new installs only)
   sudo ./system/install.sh --passwordless    # opt in: wheel users change it without a password
   ```
   It first looks for other tools that set the threshold (asusd/asusctl, TLP thresholds, UPower's
   charge threshold, other units, tmpfiles or udev rules that write it) and stops if it finds any.
   Disable or remove them, or pass `--ignore-conflicts` if you are sure. Nothing is disabled for you.
   The install is a transaction: if any step fails, every file and the unit state go back to how they
   were, and the battery threshold is not touched. Re-running it upgrades and keeps your config.

2. Add the plugin and switch the Power widget to it:
   ```bash
   ln -s "$PWD" ~/.config/omarchy/plugins/assem.charge-limit    # or: omarchy plugin add <repo url>
   omarchy-shell shell rescanPlugins
   omarchy plugin enable assem.charge-limit
   ```
   Enabling a `clonedFrom: omarchy.power` plugin replaces the Power entry in your bar layout in place,
   and `omarchy-shell omarchy.power …` IPC calls are routed to it. There is still one battery icon.

Verify: click the battery icon. The popup is the usual one, with a *Charge limit* section that should show
80%, Boot service *Enabled* and Persistent *Yes*.

## Use

- Click the battery icon, then a preset (60 / 80 / 100%), or move **Custom** and press **Apply**.
- CLI: `bin/charge-limit status | set <50-100> | enable | disable | setup | uninstall | profiles | profile <ac|battery> <profile>`.

## Remove / roll back

```bash
omarchy plugin disable assem.charge-limit      # puts Omarchy's own Power widget back in its slot
rm ~/.config/omarchy/plugins/assem.charge-limit  # (or omarchy plugin remove assem.charge-limit)
sudo /usr/local/libexec/charge-limit/uninstall.sh   # optional: remove the backend, back to 100%
#   --keep-limit: leave the threshold; --keep-config: keep /etc/charge-limit.conf
```

Disabling the plugin only changes the bar; the backend keeps applying the limit until you uninstall it.
Uninstall writes 100% back, disables both services and deletes every installed file, including
`/etc/charge-limit.conf` (unless `--keep-config`). Nothing is stored in the BIOS by this plugin.

## Hardening

Both units run with `ProtectSystem=strict`, `ProtectHome`, `PrivateNetwork`, `PrivateTmp`,
`NoNewPrivileges`, the `Protect{KernelModules,KernelLogs,ControlGroups,Clock,Hostname}` set,
`RestrictNamespaces`, `RestrictRealtime`, `RestrictSUIDSGID`, `LockPersonality`,
`MemoryDenyWriteExecute`, `SystemCallArchitectures=native` and `SystemCallFilter=@system-service`
(`systemd-analyze security`: 3.8). `ProtectKernelTunables` is deliberately absent: it makes `/sys`
read-only. `CapabilityBoundingSet=` would likely work (the threshold file is root-owned 0644 and the
power-supply driver checks no capability), but it is untested on hardware; to try it, add it with
`systemctl edit charge-limit.service` and check `journalctl -u charge-limit` after a reboot.

## Tests

```bash
tests/run.sh    # backend + popup integration + node model tests; offline, as a normal user: fake sysfs, fake systemctl, fake firmware; never touches /sys, /etc or systemd
```

## License

MIT, see [LICENSE](LICENSE).
