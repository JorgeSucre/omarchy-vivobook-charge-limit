# Security

## What this plugin can do

- **Reads** battery readings from `/sys/class/power_supply/*` and `/etc/vivobook-charge-limit.conf` (no privileges).
- **Root code** is one bash script, `/usr/local/libexec/vivobook-charge-limit/vivobook-charge-limit-helper` (root-owned, 0755):
  - Accepts only `apply [--wait]`, `set <50-100>`, `enable`, `disable`, `reset`, `check`. Anything else exits 2.
    `check` (read-only, prints the validated config) is the only command that runs without root.
  - Takes no paths and runs nothing from its arguments. It sets a fixed `PATH` and `LC_ALL`.
  - Writes only two things: the `charge_control_end_threshold` of the first power supply with `type=Battery` and
    no `scope=Device` (refusing symlinks), and `/etc/vivobook-charge-limit.conf` (temp file + rename, 0644).
  - Parses the config line by line with strict patterns (never `source`s it). It refuses symlinks, non-regular files,
    files over 4 KiB, files not owned by root or writable by group/others, duplicate and unknown keys.
  - `set`/`enable`/`disable` are transactions: write the threshold, read it back, then save the config. On failure the
    previous threshold is restored and the config is unchanged (exit 4/5); if even that fails, exit 7.
  - Its test hooks (`CHARGE_LIMIT_TEST_*`: fake tree, fake firmware, wait time) are ignored when it runs as root.
- **Who may run it:** the polkit action `io.github.jorgesucre.vivobook-charge-limit.set` is bound to that exact path (`exec.path`).
  Default: an admin password, remembered briefly (`auth_admin_keep`), for active local sessions only.
  The rule `50-io.github.jorgesucre.vivobook-charge-limit.rules`, installed only with `install.sh --passwordless`, makes it passwordless for
  `wheel` users in an active local session. The panel's Install button never installs it.
- **Installer and uninstaller** (`system/install.sh`, run as root by you). They never overwrite, remove, unmask or
  take over anything they did not install: a unit, mask, symlink, drop-in or enablement link with the plugin's unit
  names, or anything at its paths, stops the install with exit 3 and nothing changed. There is no override. Ownership
  is recorded in `/var/lib/vivobook-charge-limit/install-state` (sha256, mode and owner of every file); uninstall and
  upgrade act only on files that still match it. Every change is journaled and synced to
  `/var/lib/vivobook-charge-limit/txn` before it is made, so a failed, signalled or killed run is undone (or, if it
  had committed, finished) by the next run. They never run `systemctl enable/disable/mask/unmask`. They refuse if any
  parent directory of an installed path is not root-owned or is group/world-writable (whoever could write there
  could replace the root helper), and they use or delete `/var/lib/vivobook-charge-limit` (and its `.new`/`.old`
  names) only if its `owner` id, record, journal, entries, modes and owner all match; never because it is empty.
  Recovery reads the journal once and replays exactly what it validated: no control bytes, one exact form per line,
  per-operation path lists (old-release links only if declared in the same journal), and backups that exist and
  match what was there. Otherwise it stops (exit 3) and keeps the evidence. A committed change is always completed, never undone.
  See the README, "Install safety".
- **Uninstall** resets the threshold to 100% (not to the value from before installation) unless `--keep-limit`, and
  never reinstalls a backend that `--migrate` replaced. It never runs a helper that changed after installation; it
  then reports that the threshold was not reset and exits 1.
- **Migration from earlier releases** (v1.0.0 and the `assem.charge-limit` backend, which used `charge-limit.service`,
  `/usr/local/libexec/charge-limit/`, `/etc/charge-limit.conf` and the polkit action `org.omarchy.charge-limit.set`
  or a v1.0.0 policy bound to the old helper): only with `--migrate`, and only if every old file matches a released
  version byte for byte (`system/legacy.sha256`) with its original mode and owner. Otherwise nothing is changed. The
  old polkit action and passwordless rule are removed in the same transaction, so no stale grant is left.
- **The battery popup** (QML, as your user) only runs `bin/charge-limit status` and `bin/charge-limit set <50-100>`.
  It never writes sysfs, never calls pkexec itself and has no install button. The value is validated in QML, in the
  CLI and again in the helper.
- **`bin/charge-limit setup`** (CLI only) runs `pkexec /bin/bash <plugin>/system/install.sh` with an admin password.
  That script lives in your plugin folder, so anyone who can write to it can change what setup runs as root.
  Setup refuses (exit 3, before asking for a password) if `system/` or any file in it is a symlink, belongs to
  someone other than you or root, or is writable by group or others. That does not protect against code already
  running as your user. Prefer `sudo ./system/install.sh` from a checkout you trust.
- **systemd units** (`vivobook-charge-limit.service`, `vivobook-charge-limit-resume.service`) run only
  `vivobook-charge-limit-helper apply --wait` (bounded to 30 s), hardened as listed in the README
  (`systemd-analyze security` 3.8). The installer refuses to proceed if another tool writes the threshold; it never
  touches the threshold on failure.
- **Power profiles** (as your user): unchanged. It uses `omarchy-powerprofiles-list`, `omarchy-powerprofiles-set` and
  `~/.local/state/omarchy/powerprofiles/<ac|battery>`.
- **No network access**, no background downloads, no telemetry. All displayed text is plain text.

## Reporting a vulnerability

Please use GitHub's **Report a vulnerability** button on this repository's Security tab
(private vulnerability reporting) rather than opening a public issue.
