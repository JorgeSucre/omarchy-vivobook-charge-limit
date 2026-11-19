#!/bin/bash
# Offline tests for the charge-limit backend and CLI. Run as a normal user:
#   tests/run.sh
# Everything happens in a temporary fake tree; the real /sys and /etc are never
# touched (the helper ignores the test hook when run as root, so refuse root).
set -u
[[ $EUID -ne 0 ]] || { echo "Run the tests as a normal user." >&2; exit 1; }

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
HELPER=$REPO/system/charge-limit-helper
CLI=$REPO/bin/charge-limit
WORK=$(mktemp -d)
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT

pass=0 fail=0
ok() { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; }
check() { local name=$1; shift; if "$@"; then ok "$name"; else no "$name"; fi; }

# fresh <root>: fake tree with a laptop battery, a mouse battery and an AC adapter.
fresh() {
  local r=$1
  chmod -R u+w "$r" 2>/dev/null; rm -rf "$r"
  mkdir -p "$r/etc" "$r/sys/class/power_supply"/{AC0,BAT0,hidpp_battery_0}
  echo Mains >"$r/sys/class/power_supply/AC0/type"
  local b=$r/sys/class/power_supply/BAT0
  echo Battery >"$b/type"; echo 100 >"$b/charge_control_end_threshold"
  echo 72 >"$b/capacity"; echo Charging >"$b/status"; echo 38 >"$b/cycle_count"
  echo 50000000 >"$b/energy_full_design"; echo 47500000 >"$b/energy_full"
  local m=$r/sys/class/power_supply/hidpp_battery_0
  echo Battery >"$m/type"; echo Device >"$m/scope"
}

R=$WORK/root
H() { CHARGE_LIMIT_TEST_ROOT=$R "$HELPER" "$@" 2>/dev/null; }
thr() { cat "$R/sys/class/power_supply/BAT0/charge_control_end_threshold"; }
conf() { grep -c -x "$1" "$R/etc/charge-limit.conf" >/dev/null 2>&1; }
rc() { local want=$1; shift; "$@" >/dev/null; [[ $? -eq $want ]]; }

echo "helper: validation"
fresh "$R"
for v in 49 101 0 -5 abc 8.5 "80 " " 80" "80;id" '$(id)' 1000 ""; do
  check "rejects set '$v'" rc 2 H set "$v"
done
check "threshold untouched after bad input" test "$(thr)" = 100
check "no config written after bad input" test ! -e "$R/etc/charge-limit.conf"
check "rejects unknown command" rc 2 H frobnicate
check "rejects extra arguments" rc 2 H set 80 extra
check "rejects path-like argument" rc 2 H set ../../etc/passwd
check "refuses to run unprivileged without test root" rc 4 "$HELPER" apply 2>/dev/null

echo "helper: set / enable / disable"
check "set 80 succeeds" rc 0 H set 80
check "threshold is 80" test "$(thr)" = 80
check "config LIMIT=80" conf LIMIT=80
check "config ENABLED=yes" conf ENABLED=yes
check "leading zero normalised (080 -> 80)" rc 0 H set 080
check "set 50 (minimum)" rc 0 H set 50
check "set 100 (maximum)" rc 0 H set 100
H set 75 >/dev/null
check "disable succeeds" rc 0 H disable
check "disable writes 100" test "$(thr)" = 100
check "disable keeps saved limit" conf LIMIT=75
check "disable records ENABLED=no" conf ENABLED=no
check "enable succeeds" rc 0 H enable
check "enable restores 75" test "$(thr)" = 75
check "config mode is 0644" test "$(stat -c %a "$R/etc/charge-limit.conf")" = 644
check "peripheral battery untouched" test ! -e "$R/sys/class/power_supply/hidpp_battery_0/charge_control_end_threshold"

echo "helper: persistence (apply at boot/resume)"
fresh "$R"
check "apply without config is a no-op" rc 0 H apply
check "threshold untouched without config" test "$(thr)" = 100
printf 'ENABLED=yes\nLIMIT=80\n' >"$R/etc/charge-limit.conf"
check "apply with config succeeds" rc 0 H apply
check "apply writes 80" test "$(thr)" = 80
echo 100 >"$R/sys/class/power_supply/BAT0/charge_control_end_threshold"   # firmware reset on resume
check "apply again after firmware reset" rc 0 H apply
check "limit restored to 80" test "$(thr)" = 80
printf 'ENABLED=no\nLIMIT=80\n' >"$R/etc/charge-limit.conf"
H apply >/dev/null
check "apply with ENABLED=no writes 100" test "$(thr)" = 100
printf '# comment\n\nLIMIT=60\n' >"$R/etc/charge-limit.conf"
H apply >/dev/null
check "comments and blank lines ignored; ENABLED defaults to yes" test "$(thr)" = 60

echo "helper: invalid config"
for bad in 'LIMIT=30' 'LIMIT=abc' 'LIMIT=$(touch /tmp/x)' 'ENABLED=maybe' 'FOO=1' 'LIMIT = 80' 'rm -rf /'; do
  fresh "$R"; printf '%s\n' "$bad" >"$R/etc/charge-limit.conf"
  check "apply rejects config '$bad'" rc 6 H apply
  check "  ...and leaves threshold at 100" test "$(thr)" = 100
done
fresh "$R"; printf 'LIMIT=999\n' >"$R/etc/charge-limit.conf"
check "enable refuses invalid config" rc 6 H enable

echo "helper: missing interfaces"
fresh "$R"; rm "$R/sys/class/power_supply/BAT0/charge_control_end_threshold"
check "set without threshold file -> 3" rc 3 H set 80
check "no config written without interface" test ! -e "$R/etc/charge-limit.conf"
printf 'LIMIT=80\n' >"$R/etc/charge-limit.conf"
check "apply without threshold file -> 3" rc 3 H apply
fresh "$R"; rm -r "$R/sys/class/power_supply/BAT0"
check "only a peripheral battery -> 3" rc 3 H set 80
fresh "$R"; rm -r "$R/sys/class/power_supply"/*
check "no power supplies at all -> 3" rc 3 H set 80
fresh "$R"; rm -r "$R/sys/class/power_supply/BAT0"; echo 100 >"$R/sys/class/power_supply/hidpp_battery_0/charge_control_end_threshold"
check "peripheral with a threshold is never chosen -> 3" rc 3 H set 80
check "  ...peripheral threshold untouched" test "$(cat "$R/sys/class/power_supply/hidpp_battery_0/charge_control_end_threshold")" = 100
fresh "$R"; b=$R/sys/class/power_supply/BAT0
mv "$b/charge_control_end_threshold" "$WORK/real"; ln -s "$WORK/real" "$b/charge_control_end_threshold"
check "symlinked threshold file refused" rc 3 H set 80
fresh "$R"; mv "$R/sys/class/power_supply/BAT0" "$R/sys/class/power_supply/BAT1"
check "finds a battery not named BAT0" rc 0 H set 80
check "  ...and writes BAT1" test "$(cat "$R/sys/class/power_supply/BAT1/charge_control_end_threshold")" = 80

echo "helper: permission errors"
fresh "$R"; chmod 444 "$R/sys/class/power_supply/BAT0/charge_control_end_threshold"
check "read-only threshold -> 4" rc 4 H set 80
fresh "$R"; chmod 555 "$R/etc"
check "unwritable config dir -> 4" rc 4 H set 80
check "  ...threshold not written when config fails" test "$(thr)" = 100
check "  ...no temp files left behind" test -z "$(ls -A "$R/etc")"
chmod 755 "$R/etc"

echo "cli"
fresh "$R"
FAKEPK=$WORK/pkexec; printf '#!/bin/bash\necho "$@" >>"%s/pkexec.log"\nexec "$@"\n' "$WORK" >"$FAKEPK"; chmod +x "$FAKEPK"
C() { CHARGE_LIMIT_TEST_ROOT=$R CHARGE_LIMIT_TEST_PKEXEC=$FAKEPK "$CLI" "$@" 2>/dev/null; }
field() { C status | awk -F'\t' -v k="$1" '$1 == k { print $2 }'; }
check "status: supported before install" test "$(field supported)" = yes
check "status: not installed" test "$(field installed)" = no
check "status: current threshold 100" test "$(field limit)" = 100
check "status: capacity" test "$(field capacity)" = 72
check "status: health 95%" test "$(field health)" = 95
check "status: picks laptop battery, not mouse" test "$(field cycles)" = 38
check "set before install -> 3" rc 3 C set 80
DESTDIR=$R "$REPO/system/install.sh" >/dev/null
check "status: installed after staging" test "$(field installed)" = yes
check "status: persistent after staging" test "$(field persistent)" = yes
check "status: configured 80" test "$(field configured)" = 80
: >"$WORK/pkexec.log"
check "cli rejects '80;id' without calling pkexec" rc 2 C set '80;id'
check "  ...pkexec not called" test ! -s "$WORK/pkexec.log"
check "cli set 65" rc 0 C set 65
check "  ...pkexec got fixed helper path and validated value" \
  grep -qx "$R/usr/local/libexec/charge-limit/charge-limit-helper set 65" "$WORK/pkexec.log"
check "status: limit 65" test "$(field limit)" = 65
check "cli disable" rc 0 C disable
check "status: enabled no" test "$(field enabled)" = no
check "cli enable" rc 0 C enable
check "status: limit back to 65" test "$(field limit)" = 65
fresh "$R"; rm "$R/sys/class/power_supply/BAT0/charge_control_end_threshold"
check "status: unsupported without interface" test "$(field supported)" = no
fresh "$R"; rm -r "$R/sys/class/power_supply"/*
check "status: present no without battery" test "$(field present)" = no

echo "install / uninstall (staged)"
S=$WORK/stage
check "install stages" rc 0 env DESTDIR="$S" "$REPO/system/install.sh"
for f in usr/local/libexec/charge-limit/charge-limit-helper:755 usr/local/libexec/charge-limit/uninstall.sh:755 \
         etc/systemd/system/charge-limit.service:644 etc/systemd/system/charge-limit-resume.service:644 \
         usr/share/polkit-1/actions/org.omarchy.charge-limit.policy:644 etc/polkit-1/rules.d/50-charge-limit.rules:644 \
         etc/charge-limit.conf:644; do
  check "installed ${f%%:*} mode ${f##*:}" test "$(stat -c %a "$S/${f%%:*}" 2>/dev/null)" = "${f##*:}"
done
check "default config is 80, enabled" grep -qx LIMIT=80 "$S/etc/charge-limit.conf"
printf 'ENABLED=no\nLIMIT=70\n' >"$S/etc/charge-limit.conf"
DESTDIR=$S "$REPO/system/install.sh" >/dev/null
check "reinstall keeps existing config" grep -qx LIMIT=70 "$S/etc/charge-limit.conf"
check "--limit rejects 40" rc 2 env DESTDIR="$S" "$REPO/system/install.sh" --limit 40 2>/dev/null
DESTDIR=$S "$REPO/system/install.sh" --no-passwordless >/dev/null
check "--no-passwordless removes the polkit rule" test ! -e "$S/etc/polkit-1/rules.d/50-charge-limit.rules"
check "uninstall (staged)" rc 0 env DESTDIR="$S" "$S/usr/local/libexec/charge-limit/uninstall.sh"
check "uninstall leaves no files" test -z "$(find "$S" -type f)"
S2=$WORK/stage2; DESTDIR=$S2 "$REPO/system/install.sh" --limit 60 >/dev/null
check "--limit 60 sets the initial config" grep -qx LIMIT=60 "$S2/etc/charge-limit.conf"
check "unit ExecStart uses the fixed helper path" \
  grep -qx 'ExecStart=/usr/local/libexec/charge-limit/charge-limit-helper apply' "$REPO/system/charge-limit.service"
check "polkit exec.path matches the helper path" \
  grep -q '>/usr/local/libexec/charge-limit/charge-limit-helper<' "$REPO/system/org.omarchy.charge-limit.policy"

echo
echo "$pass passed, $fail failed"
((fail == 0))
