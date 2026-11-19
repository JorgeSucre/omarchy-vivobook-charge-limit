# Security

## What this plugin can do

- **Reads** battery readings from `/sys/class/power_supply/*` and `/etc/charge-limit.conf` (no privileges).
- **Root code** is one bash script, `/usr/local/libexec/charge-limit/charge-limit-helper` (root-owned, 0755):
  - Accepts only `apply`, `set <50-100>`, `enable`, `disable`, `reset`. Anything else exits 2.
  - Takes no paths and runs nothing from its arguments. It sets a fixed `PATH` and `LC_ALL`.
  - Writes only two things: the `charge_control_end_threshold` of the first power supply with `type=Battery` and
    no `scope=Device` (refusing symlinks), and `/etc/charge-limit.conf` (temp file + rename, 0644).
  - Parses the config line by line with strict patterns (never `source`s it). A bad config is refused without writing.
  - Reads the threshold back and fails (exit 5) if the firmware reports a different value.
  - Its test hook (`CHARGE_LIMIT_TEST_ROOT`) is ignored when it runs as root.
- **Who may run it:** the polkit action `org.omarchy.charge-limit.set` is bound to that exact path (`exec.path`).
  Default: an admin password, remembered briefly (`auth_admin_keep`), for active local sessions only.
  The optional rule `50-charge-limit.rules` makes it passwordless for `wheel` users in an active local session.
  Leave it out with `install.sh --no-passwordless`.
- **Setup** (`Install charge limit`) runs `pkexec /bin/bash <plugin>/system/install.sh`, which asks for an admin password
  through polkit's generic action. That script lives in your plugin folder, so anyone who can write to it can change
  what setup runs as root. Read it before you install, or run `sudo ./system/install.sh` from a checkout you trust.
- **systemd units** run only `charge-limit-helper apply`, with `ProtectSystem=strict`, `ProtectHome`,
  `PrivateNetwork`, `PrivateTmp`, `NoNewPrivileges` and no sockets.
- **Power profiles** (as your user): unchanged. It uses `omarchy-powerprofiles-list`, `omarchy-powerprofiles-set` and
  `~/.local/state/omarchy/powerprofiles/<ac|battery>`.
- **No network access**, no background downloads, no telemetry. All displayed text is plain text.

## Reporting a vulnerability

Please use GitHub's **Report a vulnerability** button on this repository's Security tab
(private vulnerability reporting) rather than opening a public issue.
