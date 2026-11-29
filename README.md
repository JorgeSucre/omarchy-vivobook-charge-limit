# Omarchy VivoBook Charge Limit

Plugin id: `io.github.jorgesucre.vivobook-charge-limit`

![The Power popup with the Charge limit section, on an ASUS VivoBook 14 X1404VA](preview.png)

Native battery charge limit management for ASUS VivoBook laptops on Omarchy Linux, integrated into
the original Power popup. It caps charging to preserve battery health using the kernel's own
`charge_control_end_threshold` (ASUS `asus-wmi` driver). It does not use asusctl or asusd.

The controls live **inside Omarchy's own battery popup**, so there is no extra bar icon. The plugin
declares `clonedFrom: omarchy.power`, Omarchy's standard way to replace a built-in widget. When you
enable it, it takes the Power widget's slot. When you disable it, Omarchy's original Power widget
comes back. The popup is Omarchy's Power popup unchanged, plus one *Charge limit* section.

## Tested hardware

| | |
|---|---|
| Laptop | ASUS VivoBook 14 **X1404VA** (BIOS 314) |
| Kernel | 7.2 (`asus-wmi`) |
| Omarchy | 4.0.0.alpha |

This is the **only model tested**. Other ASUS VivoBook or ASUS laptops may work if their battery
exposes `/sys/class/power_supply/BAT*/charge_control_end_threshold`, but they have not been tested
and are not claimed to work. On a laptop without that file, the section says so and shows no
controls. Reports from other models are welcome.

## Requirements

- Omarchy with the shell plugin system (built and tested on 4.0.0.alpha).
- A battery that exposes `charge_control_end_threshold` (on ASUS, the `asus-wmi` kernel driver).
- `bash`, `systemd` and `polkit` (`pkexec`), all present on a standard Omarchy install.
- Root access once, to install the backend.
- No other tool managing the charge threshold. The installer checks for asusd/asusctl, TLP
  thresholds, UPower's threshold, and other units or rules that write it.

## Limitations

- Only the end threshold (50–100%) is set. There is no start threshold.
- The limit comes from the kernel and firmware, not from this plugin. The X1404VA pauses charging
  above the limit, but it does not discharge down to the limit while plugged in.
- Some firmware rounds or refuses values. The plugin reports the value the battery actually reports
  and leaves the saved setting unchanged.
- It replaces the Power widget's slot. Do not enable another plugin that also clones
  `omarchy.power`, including the older `assem.charge-limit`. Only one of them can own the slot.
- The backend is installed separately, with `sudo`. A plugin cannot do this by itself.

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
        └──(Apply / preset)──▶ bin/charge-limit set N ──▶ pkexec ──▶ vivobook-charge-limit-helper (root)
                                                          polkit      write → read back → save config
 vivobook-charge-limit.service (boot, waits ≤30 s) / vivobook-charge-limit-resume.service ──▶ helper apply
```

| Part | Where it goes | Runs as |
|---|---|---|
| `Panel.qml` (= upstream Power popup + 1 insertion), `Model.js` (upstream, unchanged) | plugin folder | you |
| `ChargeLimitSection.qml`, `ChargeLimitModel.js`, `i18n/en.json`, CLI `bin/charge-limit` | plugin folder | you |
| `system/vivobook-charge-limit-helper`: the only privileged code | `/usr/local/libexec/vivobook-charge-limit/` | root (pkexec / systemd) |
| `system/install.sh` (also the uninstaller's engine), `uninstall.sh`, `legacy.sha256` | `/usr/local/libexec/vivobook-charge-limit/` | root, only when you run them |
| Config `ENABLED=yes|no`, `LIMIT=50-100` | `/etc/vivobook-charge-limit.conf` | read by all, written by the helper |
| `vivobook-charge-limit.service`: applies the config at boot | `/etc/systemd/system/` | root |
| `vivobook-charge-limit-resume.service`: re-applies after suspend/hibernate | `/etc/systemd/system/` | root |
| Install record: every file and link installed, with its sha256, mode and owner | `/var/lib/vivobook-charge-limit/install-state` | written by the installer |
| polkit action `io.github.jorgesucre.vivobook-charge-limit.set` | `/usr/share/polkit-1/actions/` | — |
| optional rule (only with `--passwordless`): `wheel` users change it without a password | `/etc/polkit-1/rules.d/50-io.github.jorgesucre.vivobook-charge-limit.rules` | — |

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

## Why the manifest declares `clonedFrom`

The guide says to remove `omarchy.clonedFrom` before publishing, because it is normally left over
from `omarchy plugin clone`. Here it is intentional. In Omarchy 4.0.0.alpha
(`shell/services/PluginRegistry.qml`) it is the only thing that makes Omarchy:

- put the plugin in the Power widget's place in the bar when it is enabled, and bring the original
  Power widget back when it is disabled (`setEnabled`, `restoreCloneSource`);
- send calls addressed to `omarchy.power` to this plugin (`resolveEnabledId`): `SUPER + CTRL + P`,
  `panel omarchy.power` in `shortcuts`, and the menu's *Show/Hide Battery %*
  (`omarchy-shell omarchy.power togglePercentage`).

`omarchy.power` declares no host capabilities, so `clonedFrom` grants no extra permissions.
Without it, there would be two battery icons, and the keyboard shortcut and menu would open the
popup that has no charge limit.

## Install

1. Add the plugin:
   ```bash
   omarchy plugin add https://github.com/JorgeSucre/omarchy-vivobook-charge-limit
   ```
   Do not enable it yet. Omarchy clones it to
   `~/.config/omarchy/plugins/io.github.jorgesucre.vivobook-charge-limit`.

2. Read the backend scripts in `system/`, then install the backend (once, as root):
   ```bash
   cd ~/.config/omarchy/plugins/io.github.jorgesucre.vivobook-charge-limit
   sudo ./system/install.sh                   # default limit 80%; each change asks for a password
   sudo ./system/install.sh --limit 60        # other starting limit (new installs only)
   sudo ./system/install.sh --passwordless    # opt in: wheel users change it without a password
   sudo ./system/install.sh --migrate         # replace the backend of v1.0.0 or assem.charge-limit
   ```
   See [Install safety](#install-safety) for what it checks and when it refuses.
   Re-running it upgrades and keeps your config.

3. Enable it, which switches the Power widget to it:
   ```bash
   omarchy plugin enable io.github.jorgesucre.vivobook-charge-limit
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
omarchy plugin disable io.github.jorgesucre.vivobook-charge-limit   # puts Omarchy's own Power widget back
omarchy plugin remove io.github.jorgesucre.vivobook-charge-limit    # deletes the plugin folder
sudo /usr/local/libexec/vivobook-charge-limit/uninstall.sh   # remove the backend, back to 100%
#   --keep-limit: leave the threshold; --keep-config: keep /etc/vivobook-charge-limit.conf
#   --keep-modified: proceed even if installed files were changed since (they are kept)
```

Disabling the plugin only changes the bar; the backend keeps applying the limit until you uninstall it.

**Uninstall resets the charge threshold to 100%** (normal, full charging), whatever it was before you
installed the plugin. It does not remember or restore an earlier value. Pass `--keep-limit` to leave
the threshold as it is; it then stays until the next reboot or until something else changes it.

**Uninstalling 1.1.0 does not bring back an earlier backend.** If you installed 1.1.0 with
`--migrate`, the backend of v1.0.0 (or of `assem.charge-limit`) was removed in that step, and
`uninstall.sh` will not reinstall it. To go back, reinstall that release yourself after uninstalling.
Your old setting lives on only in `/etc/vivobook-charge-limit.conf` (kept with `--keep-config`).

Uninstall removes exactly what the install record lists, if it is unchanged: the
units and their enablement links, the helper, the polkit files, the config (unless `--keep-config`) and
the directories the installer created. A file changed after installation (edited, re-permissioned,
replaced by a mask) stops the uninstall with nothing changed, unless you pass `--keep-modified`, which
leaves those files in place and lists them. Drop-ins you added for the units are never touched.
A config that was already there before the install (for example one kept with `--keep-config`) is
used, but not recorded as installed, so a later uninstall leaves it and says so.
Nothing is stored in the BIOS by this plugin.

Uninstall reports the threshold honestly: it says "charges to 100% again" only after the helper
wrote and read back 100. If the helper was changed after installation (`--keep-modified`), it is not
run as root, so the threshold is not reset; uninstall then says so and exits 1, as it does when the
reset fails. The reset happens inside the transaction: if the uninstall then fails or is interrupted,
the configured limit is reapplied, and you are told if that did not work.

## Install safety

The backend uses only names of its own: `vivobook-charge-limit.service`,
`vivobook-charge-limit-resume.service`, `/usr/local/libexec/vivobook-charge-limit/`,
`/etc/vivobook-charge-limit.conf`, `/var/lib/vivobook-charge-limit/` and the
`io.github.jorgesucre.vivobook-charge-limit` polkit files. Before it changes anything, the installer
stops (exit 3, nothing changed) if it finds any of these that it did not install:

- a unit file, symlink or mask (`-> /dev/null`, also runtime masks in `/run`) with one of the unit
  names, in any directory systemd loads units from (`systemd-analyze unit-paths`, including
  `system.control`, `system.attached`, `transient` and the generator directories);
- a drop-in directory for those units, including prefix drop-ins such as `vivobook-.service.d`;
- an enablement link (`*.wants/`, `*.requires/`, `*.upholds/`) with one of the unit names, in any of
  those directories;
- during an upgrade, a polkit rule at the plugin's path that is not in the install record, even one
  identical to a released file (a released file is accepted only when migrating, with `--migrate`);
- anything at the libexec, config, polkit or state paths, including an empty directory;
- a parent directory of any installed path (such as `/usr/local/libexec`, `/etc/systemd/system` or
  the `*.target.wants` directories that hold its links) that is not root-owned or is writable by group or others: whoever can write there could swap the
  helper that polkit runs as root;
- another tool that sets the threshold (asusd/asusctl, TLP thresholds, UPower's charge threshold,
  other units, tmpfiles or udev rules that write it). Only this check can be skipped, with
  `--ignore-conflicts`; it never allows overwriting a file.

There is no option to install over files that are not the plugin's. It never runs `systemctl enable`,
`disable`, `mask` or `unmask`: it creates the exact `[Install]` links itself, records them, and checks
that systemd reports both units as enabled before it commits.

**Ownership record.** `/var/lib/vivobook-charge-limit/install-state` lists every file (with sha256,
mode and owner), link and directory the installer created. An upgrade replaces only files that still
match the record, and refuses if one was changed (restore it, or uninstall with `--keep-modified`).

**The state directory must be provably the installer's own.** `/var/lib/vivobook-charge-limit`, and
the `.vivobook-charge-limit.new` / `.old` names it uses while it is created or deleted, each carry an
`owner` file with a random id that the install record and the journal repeat. A directory is used or
removed only if that id matches everywhere and its entries, modes and owner (root) are exactly what
the installer makes. Anything else, including an empty directory, stops the install, upgrade and
uninstall with nothing adopted or deleted.

**Transactions and recovery.** Each install, upgrade, migration and uninstall writes a journal and
backups to `/var/lib/vivobook-charge-limit/txn`. Every step is journaled and synced before it is
made. If a step fails, or the run gets INT/TERM/HUP, everything is undone at once; once the change
has committed, an interruption completes it instead. If the run is
killed outright (SIGKILL, power loss), the next run of `install.sh` or `uninstall.sh` (or
`install.sh --recover`) finishes the change if it had committed, or undoes it otherwise. Until then
the popup warns that an install was interrupted.

Before it acts on a journal, recovery reads it once and checks all of it, then acts on exactly what
it checked: no NUL or other control bytes, every line complete and in one exact form, and each
operation only on its own paths (an install creates, replaces and removes different things than an
uninstall; old-release links are removable only if the same journal declared them first, by their
systemd unit name, escapes such as `\x2d` included). To undo, every backup must exist and be what
was there: a regular file, or a link to the exact target it had. A journal that fails any check
(torn, edited, or not the installer's) is neither undone nor completed, not even in part: the run
stops with exit 3 and keeps the journal and backups in `txn/` for you to inspect.

Exit codes: 0 done; 1 failed and rolled back, interrupted, or not installed, and for an uninstall
also "removed, but the threshold could not be put back to 100%" (the message says why); 2 usage;
3 refused, nothing changed.

**Migration from earlier releases** (v1.0.0, and the `assem.charge-limit` plugin's backend), which
used `charge-limit.service` and `/etc/charge-limit.conf`. The installer replaces them only with
`--migrate`, and only if every old file matches a released version byte for byte (`system/legacy.sha256`,
generated from the git history by `tools/legacy-hashes.sh`) with its original mode and owner, the old
links point to the old units, and no drop-in or second copy of the old units exists. If anything
cannot be verified it stops with nothing changed. The old setting (`ENABLED`, `LIMIT`) is carried over.
After migration the old plugin's popup can no longer change the limit, so switch plugins first.

## Hardening

Both units run with `ProtectSystem=strict`, `ProtectHome`, `PrivateNetwork`, `PrivateTmp`,
`NoNewPrivileges`, the `Protect{KernelModules,KernelLogs,ControlGroups,Clock,Hostname}` set,
`RestrictNamespaces`, `RestrictRealtime`, `RestrictSUIDSGID`, `LockPersonality`,
`MemoryDenyWriteExecute`, `SystemCallArchitectures=native` and `SystemCallFilter=@system-service`
(`systemd-analyze security`: 3.8). `ProtectKernelTunables` is deliberately absent: it makes `/sys`
read-only. `CapabilityBoundingSet=` would likely work (the threshold file is root-owned 0644 and the
power-supply driver checks no capability), but it is untested on hardware; to try it, add it with
`systemctl edit vivobook-charge-limit.service` and check `journalctl -u vivobook-charge-limit` after a reboot.
The installer leaves such drop-ins alone, and an upgrade or uninstall does not remove them.

## Tests

```bash
tests/run.sh    # backend + installer + popup integration + node model tests
```

Offline, as a normal user, in a temporary fake root: fake sysfs, a fake firmware, and `systemctl
--root=<fake root>` for unit-file state (it reads only that tree). It never touches the real `/sys`,
`/etc` or systemd. It covers every conflict above, failures at every installer step, SIGTERM, a
SIGKILL at every checkpoint of install, upgrade, migration, uninstall and recovery itself, and checks
that refused or rolled-back runs leave the tree identical byte for byte.

`tests/root-run.sh` (also run by `tests/run.sh`) repeats the ownership checks as uid 0 with the
installer in its real mode: real `chown`/`chmod`, owner, group and mode changes, files replaced by
symlinks and back, pre-existing state directories, other users' files at our paths, unsafe parent
directories, rollback restoring owners, and migration. It runs inside a user namespace (uid 0 there
is your user; other owners come from your `/etc/subuid` range) and a chroot with empty `/etc`,
`/var/lib`, `/usr/local` and polkit directories, so the host is never written. It needs `unshare`,
`newuidmap` and a subuid range, and skips itself otherwise.

```bash
tools/legacy-hashes.sh --check   # system/legacy.sha256 still matches the git history
```

## License

MIT, see [LICENSE](LICENSE). This project started from Assem130's asusctl-based charge-limit plugin.
The backend has since been rewritten to be native and is independent of it. Their copyright notice
is kept as the license requires. The Power popup files come from Omarchy (MIT).
