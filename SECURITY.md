# Security

## What this plugin can do

- **Reads** battery readings from `/sys/class/power_supply/*` and `/etc/charge-limit.conf` (no privileges).
- **Root code** is one bash script, `/usr/local/libexec/charge-limit/charge-limit-helper` (root-owned, 0755):
  - Accepts only `apply [--wait]`, `set <50-100>`, `enable`, `disable`, `reset`, `check`. Anything else exits 2.
    `check` (read-only, prints the validated config) is the only command that runs without root.
  - Takes no paths and runs nothing from its arguments. It sets a fixed `PATH` and `LC_ALL`.
  - Writes only two things: the `charge_control_end_threshold` of the first power supply with `type=Battery` and
    no `scope=Device` (refusing symlinks), and `/etc/charge-limit.conf` (temp file + rename, 0644).
  - Parses the config line by line with strict patterns (never `source`s it). It refuses symlinks, non-regular files,
    files over 4 KiB, files not owned by root or writable by group/others, duplicate and unknown keys.
  - `set`/`enable`/`disable` are transactions: write the threshold, read it back, then save the config. On failure the
    previous threshold is restored and the config is unchanged (exit 4/5); if even that fails, exit 7.
  - Its test hooks (`CHARGE_LIMIT_TEST_*`: fake tree, fake firmware, wait time) are ignored when it runs as root.
- **Who may run it:** the polkit action `io.github.jorgesucre.vivobook-charge-limit.set` is bound to that exact path (`exec.path`).
  Default: an admin password, remembered briefly (`auth_admin_keep`), for active local sessions only.
  The rule `50-io.github.jorgesucre.vivobook-charge-limit.rules`, installed only with `install.sh --passwordless`, makes it passwordless for
  `wheel` users in an active local session. The panel's Install button never installs it.
- **Upgrading from an earlier release:** releases before 1.0.0 used the polkit action `org.omarchy.charge-limit.set`
  (`org.omarchy.charge-limit.policy`, `50-charge-limit.rules`). The installer removes those files in the same transaction
  that installs the new ones, so no old action or passwordless rule is left behind. It removes a legacy file only if it is
  a regular file that names this helper or that action. Anything else with those names is left alone and reported. The
  uninstaller removes them too.
- **The battery popup** (QML, as your user) only runs `bin/charge-limit status` and `bin/charge-limit set <50-100>`.
  It never writes sysfs, never calls pkexec itself and has no install button. The value is validated in QML, in the
  CLI and again in the helper.
- **`bin/charge-limit setup`** (CLI only) runs `pkexec /bin/bash <plugin>/system/install.sh` with an admin password.
  That script lives in your plugin folder, so anyone who can write to it can change what setup runs as root.
  Prefer `sudo ./system/install.sh` from a checkout you trust.
- **systemd units** run only `charge-limit-helper apply --wait` (bounded to 30 s), hardened as listed in the README
  (`systemd-analyze security` 3.8). The installer refuses to proceed if another tool writes the threshold, and
  rolls back every file and unit change if a step fails; it never touches the threshold on failure.
- **Power profiles** (as your user): unchanged. It uses `omarchy-powerprofiles-list`, `omarchy-powerprofiles-set` and
  `~/.local/state/omarchy/powerprofiles/<ac|battery>`.
- **No network access**, no background downloads, no telemetry. All displayed text is plain text.

## Reporting a vulnerability

Please use GitHub's **Report a vulnerability** button on this repository's Security tab
(private vulnerability reporting) rather than opening a public issue.
