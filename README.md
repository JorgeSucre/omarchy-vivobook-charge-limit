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
| optional rule: `wheel` users change it without a password | `/etc/polkit-1/rules.d/50-charge-limit.rules` | — |

Reading needs no privileges: the widget reads the threshold, charge, health and cycles from sysfs.
Changing runs `pkexec charge-limit-helper set <N> | enable | disable`. The helper validates the value,
picks the system battery itself (never a mouse/keyboard battery), saves the config atomically, writes
the threshold and reads it back. Turning the limit **off** writes 100% but keeps your saved value.

The plugin does not touch `platform_profile`, fans, power-profiles-daemon or any other ASUS setting.
The Power and fans rows are unchanged from the original: they only use Omarchy's `omarchy-powerprofiles-set`.

## Install

1. Add the plugin:
   ```bash
   omarchy plugin add <this repo> --enable
   ```
2. Install the backend, either from the panel (**Install charge limit**, one password prompt) or:
   ```bash
   sudo ./system/install.sh                 # default limit 80%
   sudo ./system/install.sh --limit 60      # other starting limit
   sudo ./system/install.sh --no-passwordless   # ask for a password on every change
   ```
   This copies the files above, enables both services and applies the limit once.
   Re-running it upgrades the files and keeps your config.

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
sudo /usr/local/libexec/charge-limit/uninstall.sh      # add --keep-limit to leave the threshold as is
omarchy plugin remove assem.charge-limit
```

Uninstall writes 100% back, disables both services and deletes every installed file, including
`/etc/charge-limit.conf`. If anything goes wrong, a reboot also returns to the firmware's default
(100% on the X1404VA) once the services are gone: nothing is stored in the BIOS by this plugin.

## Tests

```bash
tests/run.sh    # offline, as a normal user; uses a fake sysfs tree, never touches /sys or /etc
```

## License

MIT, see [LICENSE](LICENSE).
