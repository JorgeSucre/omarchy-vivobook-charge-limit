# Charge Limit (assem.charge-limit)

Caps battery charging to preserve battery health, using the kernel's native
`charge_control_end_threshold` (ASUS `asus-wmi` driver). No asusctl or asusd.

![Charge Limit panel](preview.png)

Developed and tested offline for the ASUS Vivobook 14 **X1404VA** (BIOS 314, kernel 7.2).
Works on any laptop whose battery exposes `/sys/class/power_supply/BAT*/charge_control_end_threshold`.

## How it works

| Part | Where it goes | Runs as |
|---|---|---|
| Bar widget `Panel.qml` + CLI `bin/charge-limit` | plugin folder | you |
| `system/charge-limit-helper`: the only privileged code | `/usr/local/libexec/charge-limit/` | root (pkexec / systemd) |
| Config `ENABLED=yes|no`, `LIMIT=50-100` | `/etc/charge-limit.conf` | read by all, written by the helper |
| `charge-limit.service`: applies the config at boot | `/etc/systemd/system/` | root |
| `charge-limit-resume.service`: re-applies after suspend/hibernate | `/etc/systemd/system/` | root |
| polkit action `org.omarchy.charge-limit.set` | `/usr/share/polkit-1/actions/` | — |
| optional rule (only with `--passwordless`): `wheel` users change it without a password | `/etc/polkit-1/rules.d/50-charge-limit.rules` | — |

Reading needs no privileges: the widget reads the threshold, charge, health and cycles from sysfs.
Changing runs `pkexec charge-limit-helper set <N> | enable | disable`. Each change is a transaction:
the helper validates the value, picks the system battery itself (never a mouse/keyboard battery),
writes the threshold and reads it back, and only then saves the config (temp file + rename). If the
firmware refuses or rounds the value, or the config cannot be saved, the previous threshold is restored
and the config is left as it was. Turning the limit **off** writes 100% but keeps your saved value.

At boot the ASUS driver can add the threshold a moment after the service starts (about 1 s on the
X1404VA), so `apply --wait` polls for the interface for at most 30 s. Only a missing interface is
waited for; config, permission and firmware errors fail at once, and the unit ends `failed` if the
interface never appears. The panel shows the saved limit and the boot service state, and warns when
the service failed or is disabled, the config is invalid, or the battery differs from the saved setting.

The plugin does not touch `platform_profile`, fans, power-profiles-daemon or any other ASUS setting.
The Power and fans rows are unchanged from the original: they only use Omarchy's `omarchy-powerprofiles-set`.

## Install

1. Add the plugin:
   ```bash
   omarchy plugin add <this repo> --enable
   ```
2. Install the backend, either from the panel (**Install charge limit**, admin password) or:
   ```bash
   sudo ./system/install.sh                   # default limit 80%; each change asks for a password
   sudo ./system/install.sh --limit 60        # other starting limit (new installs only)
   sudo ./system/install.sh --passwordless    # opt in: wheel users change it without a password
   ```
   It first looks for other tools that set the threshold (asusd/asusctl, TLP thresholds, UPower's
   charge threshold, other units, tmpfiles or udev rules that write it) and stops if it finds any.
   Disable or remove them, or pass `--ignore-conflicts` if you are sure. Nothing is disabled for you.

   Then it copies the files, enables both services and applies the limit once. The install is a
   transaction: if any step fails, every file and the unit state go back to how they were, and the
   battery threshold is not touched. Re-running it upgrades the files and keeps your config; without
   `--passwordless` it removes an existing passwordless rule.

Verify:
```bash
cat /sys/class/power_supply/BAT0/charge_control_end_threshold   # 80
systemctl status charge-limit.service
# plug in below 80%: status goes Charging -> Not charging at ~80%
# suspend and resume, then check the threshold again
```

## Use

- Bar icon 󰌪 shows the active limit; click it for presets (60 / 80 / 100%) or a custom 50–100% value.
- **Turn limit off / on** keeps your saved value.
- CLI: `bin/charge-limit status | set <50-100> | enable | disable | setup | uninstall | profiles | profile <ac|battery> <profile>`.

## Remove / roll back

```bash
~/.config/omarchy/plugins/assem.charge-limit/bin/charge-limit uninstall   # or:
sudo /usr/local/libexec/charge-limit/uninstall.sh      # --keep-limit: leave the threshold; --keep-config: keep /etc/charge-limit.conf
omarchy plugin remove assem.charge-limit
```

Uninstall writes 100% back, disables both services and deletes every installed file, including
`/etc/charge-limit.conf` (unless `--keep-config`). If anything goes wrong, a reboot also returns to the firmware's default
(100% on the X1404VA) once the services are gone: nothing is stored in the BIOS by this plugin.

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
tests/run.sh    # offline, as a normal user: fake sysfs, fake systemctl, fake firmware; never touches /sys, /etc or systemd
```

## License

MIT, see [LICENSE](LICENSE).
