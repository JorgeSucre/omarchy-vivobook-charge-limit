#!/bin/bash
# Offline tests for the charge-limit backend, installer and CLI. Run as a
# normal user:   tests/run.sh
# Everything happens in a temporary fake tree with a fake systemctl and a fake
# "firmware"; the real /sys, /etc and systemd are never touched (the scripts
# ignore their test hooks when run as root, so refuse root).
set -u
[[ $EUID -ne 0 ]] || { echo "Run the tests as a normal user." >&2; exit 1; }

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
HELPER=$REPO/system/charge-limit-helper
INSTALL=$REPO/system/install.sh
CLI=$REPO/bin/charge-limit
WORK=$(mktemp -d)
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
mkdir -p "$WORK/tmp"
export TMPDIR=$WORK/tmp

pass=0 fail=0
ok() { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; }
check() { local name=$1; shift; if "$@"; then ok "$name"; else no "$name"; fi; }
rc() { local want=$1; shift; "$@" >/dev/null 2>&1; [[ $? -eq $want ]]; }

R=$WORK/root
B=$R/sys/class/power_supply/BAT0

# Fake systemctl: state lives in $SC_DIR.
export SC_DIR=$WORK/sc
MOCK_SC=$WORK/systemctl
cat >"$MOCK_SC" <<'EOF'
#!/bin/bash
d=$SC_DIR; mkdir -p "$d"; echo "$*" >>"$d/log"
q=no; args=()
for a; do if [[ $a == --quiet ]]; then q=yes; else args+=("$a"); fi; done
set -- "${args[@]}"; cmd=$1; shift
case $cmd in
  is-enabled) s=$(cat "$d/$1.enabled" 2>/dev/null || echo disabled); [[ $q == no ]] && echo "$s"; [[ $s == enabled ]] ;;
  is-active) [[ -e $d/$1.active ]] ;;
  is-failed) [[ -e $d/$1.failed ]] ;;
  enable) [[ -e $d/fail-enable ]] && exit 1; for u; do echo enabled >"$d/$u.enabled"; done ;;
  disable) for u; do echo disabled >"$d/$u.enabled"; done ;;
  daemon-reload) [[ -e $d/fail-reload ]] && exit 1; exit 0 ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$MOCK_SC"
FAKEPK=$WORK/pkexec
printf '#!/bin/bash\necho "$@" >>"%s/pkexec.log"\nexec "$@"\n' "$WORK" >"$FAKEPK"; chmod +x "$FAKEPK"

# fresh: fake tree with a laptop battery, a mouse battery and an AC adapter.
fresh() {
  chmod -R u+w "$R" "$SC_DIR" 2>/dev/null; rm -rf "$R" "$SC_DIR"; mkdir -p "$SC_DIR"
  mkdir -p "$R/etc" "$R/sys/class/power_supply"/{AC0,BAT0,hidpp_battery_0}
  echo Mains >"$R/sys/class/power_supply/AC0/type"
  echo Battery >"$B/type"; echo 100 >"$B/charge_control_end_threshold"
  echo 72 >"$B/capacity"; echo Charging >"$B/status"; echo 38 >"$B/cycle_count"
  echo 50000000 >"$B/energy_full_design"; echo 47500000 >"$B/energy_full"
  local m=$R/sys/class/power_supply/hidpp_battery_0
  echo Battery >"$m/type"; echo Device >"$m/scope"
}
firmware() { cat >"$R/firmware"; chmod +x "$R/firmware"; }
H() { CHARGE_LIMIT_TEST_ROOT=$R "$HELPER" "$@"; }
thr() { cat "$B/charge_control_end_threshold"; }
conf_is() { [[ "$(grep -v '^#' "$R/etc/charge-limit.conf" 2>/dev/null | tr '\n' ' ')" == "$1" ]]; }
setconf() { printf '%b' "$1" >"$R/etc/charge-limit.conf"; }
I() { CHARGE_LIMIT_TEST_ROOT=$R CHARGE_LIMIT_TEST_SYSTEMCTL=$MOCK_SC "$INSTALL" "$@"; }
U() { CHARGE_LIMIT_TEST_ROOT=$R CHARGE_LIMIT_TEST_SYSTEMCTL=$MOCK_SC "$R/usr/local/libexec/charge-limit/uninstall.sh" "$@"; }
# Checksums and modes of everything except sysfs, to prove rollback restores files exactly.
snap() { (cd "$R" && find . -path ./sys -prune -o -type f -print0 | sort -z | xargs -0 -r sha256sum; \
          find . -path ./sys -prune -o -printf '%p %m\n' | sort); }
enabled() { [[ $(cat "$SC_DIR/$1.enabled" 2>/dev/null) == enabled ]]; }

echo "helper: validation"
fresh
for v in 49 101 0 -5 abc 8.5 "80 " " 80" "80;id" '$(id)' 1000 "" $'80\n' "$(printf '8%.0s' {1..5000})" ../../etc/passwd; do
  check "rejects set $(printf %q "${v:0:12}")" rc 2 H set "$v"
done
check "threshold untouched after bad input" test "$(thr)" = 100
check "no config written after bad input" test ! -e "$R/etc/charge-limit.conf"
check "rejects unknown command" rc 2 H frobnicate
check "rejects extra arguments" rc 2 H set 80 extra
check "rejects apply with unknown flag" rc 2 H apply --now
check "refuses to run unprivileged without test root" rc 4 "$HELPER" apply

echo "helper: set / enable / disable"
check "set 80 succeeds" rc 0 H set 80
check "threshold is 80" test "$(thr)" = 80
check "config is ENABLED=yes LIMIT=80" conf_is "ENABLED=yes LIMIT=80 "
check "leading zero normalised (080 -> 80)" rc 0 H set 080
check "set 50 (minimum)" rc 0 H set 50
check "set 100 (maximum)" rc 0 H set 100
H set 75 >/dev/null 2>&1
check "disable succeeds" rc 0 H disable
check "disable writes 100" test "$(thr)" = 100
check "disable keeps saved limit, records ENABLED=no" conf_is "ENABLED=no LIMIT=75 "
check "enable succeeds" rc 0 H enable
check "enable restores 75" test "$(thr)" = 75
check "config mode is 0644" test "$(stat -c %a "$R/etc/charge-limit.conf")" = 644
check "peripheral battery untouched" test ! -e "$R/sys/class/power_supply/hidpp_battery_0/charge_control_end_threshold"
fresh
check "enable without config uses the default 80" rc 0 H enable
check "  ...threshold 80" test "$(thr)" = 80
check "  ...config ENABLED=yes LIMIT=80" conf_is "ENABLED=yes LIMIT=80 "

echo "helper: transactions (H1)"
fresh; setconf 'ENABLED=yes\nLIMIT=60\n'; echo 60 >"$B/charge_control_end_threshold"
chmod 444 "$B/charge_control_end_threshold"
check "read-only sysfs: set -> 4" rc 4 H set 75
check "  ...threshold unchanged" test "$(thr)" = 60
check "  ...config unchanged" conf_is "ENABLED=yes LIMIT=60 "
fresh; setconf 'ENABLED=yes\nLIMIT=60\n'; echo 60 >"$B/charge_control_end_threshold"
firmware <<'EOF'
#!/bin/bash
v=$2; if ((v <= 60)); then r=60; elif ((v <= 80)); then r=80; else r=100; fi; echo "$r" >"$1"
EOF
out=$(H set 75 2>&1); code=$?
check "firmware rounds 75 -> 80: set -> 5" test "$code" = 5
check "  ...reports the actual value" grep -q "firmware reports 80% after writing 75%" <<<"$out"
check "  ...rolled back to 60" test "$(thr)" = 60
check "  ...config unchanged" conf_is "ENABLED=yes LIMIT=60 "
check "rounding firmware still accepts 80" rc 0 H set 80
check "  ...config committed" conf_is "ENABLED=yes LIMIT=80 "
fresh
firmware <<'EOF'
#!/bin/bash
echo 100 >"$1"
EOF
check "firmware ignores writes: set -> 5" rc 5 H set 80
check "  ...no config created" test ! -e "$R/etc/charge-limit.conf"
fresh; setconf 'ENABLED=no\nLIMIT=60\n'
chmod 555 "$R/etc"
check "config write failure: set -> 4" rc 4 H set 80
check "  ...threshold rolled back to 100" test "$(thr)" = 100
check "  ...config unchanged" conf_is "ENABLED=no LIMIT=60 "
check "  ...no temp files left behind" test "$(ls -A "$R/etc")" = charge-limit.conf
chmod 755 "$R/etc"
fresh
firmware <<'EOF'
#!/bin/bash
echo 90 >"$1"; chmod 444 "$1"
EOF
out=$(H set 80 2>&1); code=$?
check "failed rollback -> 7" test "$code" = 7
check "  ...says ROLLBACK FAILED" grep -q "ROLLBACK FAILED" <<<"$out"
check "  ...config not committed" test ! -e "$R/etc/charge-limit.conf"
fresh; setconf 'ENABLED=no\nLIMIT=70\n'; chmod 444 "$B/charge_control_end_threshold"
check "enable on read-only sysfs -> 4" rc 4 H enable
check "  ...config still ENABLED=no" conf_is "ENABLED=no LIMIT=70 "
fresh; setconf 'ENABLED=yes\nLIMIT=80\n'; echo 80 >"$B/charge_control_end_threshold"
firmware <<'EOF'
#!/bin/bash
echo 80 >"$1"
EOF
check "disable when firmware keeps 80 -> 5" rc 5 H disable
check "  ...threshold still 80" test "$(thr)" = 80
check "  ...config still ENABLED=yes" conf_is "ENABLED=yes LIMIT=80 "
fresh; setconf 'ENABLED=yes\nLIMIT=80\n'; chmod 555 "$R/etc"
check "disable with unwritable config -> 4" rc 4 H disable
check "  ...threshold rolled back" test "$(thr)" = 100
chmod 755 "$R/etc"

echo "helper: apply, boot wait and resume (B1)"
fresh
check "apply without config is a no-op" rc 0 H apply
check "threshold untouched without config" test "$(thr)" = 100
setconf 'ENABLED=yes\nLIMIT=80\n'
check "apply with config succeeds" rc 0 H apply
check "apply writes 80" test "$(thr)" = 80
echo 100 >"$B/charge_control_end_threshold"
check "apply --wait after firmware reset (resume)" rc 0 H apply --wait
check "limit restored to 80" test "$(thr)" = 80
setconf 'ENABLED=no\nLIMIT=80\n'; H apply >/dev/null 2>&1
check "apply with ENABLED=no writes 100" test "$(thr)" = 100
setconf '# comment\n\nLIMIT=60\n'; H apply >/dev/null 2>&1
check "comments and blank lines ignored; ENABLED defaults to yes" test "$(thr)" = 60
fresh; setconf 'LIMIT=80\n'; rm "$B/charge_control_end_threshold"
SECONDS=0; rc 3 H apply; code=$?
check "apply without --wait fails at once when interface missing" test "$code" = 0 -a "$SECONDS" -le 1
( sleep 1.5; echo 100 >"$B/charge_control_end_threshold" ) &
out=$(CHARGE_LIMIT_TEST_WAIT=5 H apply --wait 2>&1); code=$?; wait
check "apply --wait succeeds when the driver adds the interface late" test "$code" = 0
check "  ...writes 80" test "$(thr)" = 80
check "  ...logs how long it waited" grep -q "appeared after" <<<"$out"
rm "$B/charge_control_end_threshold"
SECONDS=0; out=$(CHARGE_LIMIT_TEST_WAIT=2 H apply --wait 2>&1); code=$?
check "apply --wait gives up with 3 after the bounded wait" test "$code" = 3
check "  ...waited about the bound, not forever" test "$SECONDS" -ge 2 -a "$SECONDS" -le 4
check "  ...logs giving up" grep -q "giving up" <<<"$out"
fresh; setconf 'LIMIT=999\n'; rm "$B/charge_control_end_threshold"
SECONDS=0; rc 6 H apply --wait; code=$?
check "config error is not retried (6 at once)" test "$code" = 0 -a "$SECONDS" -le 1
fresh; setconf 'LIMIT=80\n'; chmod 444 "$B/charge_control_end_threshold"
SECONDS=0; rc 4 H apply --wait; code=$?
check "permission error is not retried (4 at once)" test "$code" = 0 -a "$SECONDS" -le 1
fresh; setconf 'LIMIT=75\n'
firmware <<'EOF'
#!/bin/bash
echo 80 >"$1"
EOF
check "apply reports firmware mismatch -> 5" rc 5 H apply --wait

echo "helper: invalid config"
for bad in 'LIMIT=30' 'LIMIT=abc' 'LIMIT=$(touch /tmp/x)' 'ENABLED=maybe' 'FOO=1' 'LIMIT = 80' 'rm -rf /' \
           'LIMIT=80\r' 'LIMIT=60\nLIMIT=90' 'ENABLED=yes\nENABLED=no'; do
  fresh; setconf "$bad\n"
  check "apply rejects config '$bad'" rc 6 H apply
  check "  ...and leaves threshold at 100" test "$(thr)" = 100
done
fresh; head -c 5000 /dev/zero | tr '\0' '#' >"$R/etc/charge-limit.conf"
check "oversized config (>4096 bytes) rejected" rc 6 H apply
fresh; printf 'LIMIT=80\n' >"$WORK/other.conf"; ln -s "$WORK/other.conf" "$R/etc/charge-limit.conf"
check "symlinked config rejected" rc 6 H apply
check "  ...set refuses to replace a symlinked config" rc 6 H set 80
check "  ...symlink target untouched" grep -qx LIMIT=80 "$WORK/other.conf"
fresh; mkdir "$R/etc/charge-limit.conf"
check "config that is a directory rejected" rc 6 H apply
fresh; setconf 'LIMIT=999\n'
check "enable refuses invalid config" rc 6 H enable
check "check reports invalid" grep -qx $'config\tinvalid' <(H check)
fresh
check "check reports missing" grep -qx $'config\tmissing' <(H check)
setconf 'ENABLED=no\nLIMIT=65\n'
check "check reports values" test "$(H check | tr '\t\n' ': ')" = "config:present enabled:no configured:65 "

echo "helper: missing interfaces and battery selection"
fresh; rm "$B/charge_control_end_threshold"
check "set without threshold file -> 3" rc 3 H set 80
check "no config written without interface" test ! -e "$R/etc/charge-limit.conf"
fresh; rm -r "$B"
check "only a peripheral battery -> 3" rc 3 H set 80
fresh; rm -r "$R/sys/class/power_supply"/*
check "no power supplies at all -> 3" rc 3 H set 80
fresh; rm -r "$B"; echo 100 >"$R/sys/class/power_supply/hidpp_battery_0/charge_control_end_threshold"
check "peripheral with a threshold is never chosen -> 3" rc 3 H set 80
check "  ...peripheral threshold untouched" test "$(cat "$R/sys/class/power_supply/hidpp_battery_0/charge_control_end_threshold")" = 100
fresh; mv "$B/charge_control_end_threshold" "$WORK/real"; ln -s "$WORK/real" "$B/charge_control_end_threshold"
check "symlinked threshold file refused" rc 3 H set 80
fresh; mv "$B" "$R/sys/class/power_supply/BAT1"
check "finds a battery not named BAT0" rc 0 H set 80
check "  ...and writes BAT1" test "$(cat "$R/sys/class/power_supply/BAT1/charge_control_end_threshold")" = 80
fresh; B1=$R/sys/class/power_supply/BAT1; mkdir "$B1"; echo Battery >"$B1/type"; echo 100 >"$B1/charge_control_end_threshold"
check "two system batteries: set succeeds" rc 0 H set 70
check "  ...writes the first (BAT0)" test "$(thr)" = 70
check "  ...leaves BAT1 alone" test "$(cat "$B1/charge_control_end_threshold")" = 100
fresh; B1=$R/sys/class/power_supply/BAT1; mkdir "$B1"; echo Battery >"$B1/type"; echo 100 >"$B1/charge_control_end_threshold"
rm "$B/charge_control_end_threshold"
check "BAT0 without threshold, BAT1 with: uses BAT1" rc 0 H set 70
check "  ...BAT1 is 70" test "$(cat "$B1/charge_control_end_threshold")" = 70

echo "helper: reset"
fresh; echo 80 >"$B/charge_control_end_threshold"; setconf 'LIMIT=80\n'
check "reset writes 100" rc 0 H reset
check "  ...threshold 100, config kept" test "$(thr)" = 100 -a -e "$R/etc/charge-limit.conf"

echo "cli"
fresh
C() { CHARGE_LIMIT_TEST_ROOT=$R CHARGE_LIMIT_TEST_PKEXEC=$FAKEPK CHARGE_LIMIT_TEST_SYSTEMCTL=$MOCK_SC "$CLI" "$@" 2>/dev/null; }
field() { C status | awk -F'\t' -v k="$1" '$1 == k { print $2 }'; }
check "status: supported before install" test "$(field supported)" = yes
check "status: not installed" test "$(field installed)" = no
check "status: not persistent" test "$(field persistent)" = no
check "status: current threshold 100" test "$(field limit)" = 100
check "status: capacity" test "$(field capacity)" = 72
check "status: health 95%" test "$(field health)" = 95
check "status: picks laptop battery, not mouse" test "$(field cycles)" = 38
check "set before install -> 3" rc 3 C set 80
I >/dev/null 2>&1
check "status: installed" test "$(field installed)" = yes
check "status: config present" test "$(field config)" = present
check "status: boot service enabled" test "$(field boot)" = enabled
check "status: resume service enabled" test "$(field resume)" = enabled
check "status: persistent" test "$(field persistent)" = yes
check "status: configured 80, hardware 80, no mismatch" \
  test "$(field configured)/$(field limit)/$(field mismatch)" = 80/80/no
echo disabled >"$SC_DIR/charge-limit.service.enabled"
check "status: boot disabled -> not persistent" test "$(field boot)/$(field persistent)" = disabled/no
echo enabled >"$SC_DIR/charge-limit.service.enabled"; touch "$SC_DIR/charge-limit.service.failed"
check "status: boot failed -> not persistent" test "$(field boot)/$(field persistent)" = failed/no
rm "$SC_DIR/charge-limit.service.failed"
echo 100 >"$B/charge_control_end_threshold"
check "status: hardware reset detected as mismatch" test "$(field mismatch)" = yes
mv "$R/etc/charge-limit.conf" "$WORK/conf.bak"
check "status: config missing -> not persistent" test "$(field config)/$(field persistent)" = missing/no
printf 'LIMIT=abc\n' >"$R/etc/charge-limit.conf"
check "status: config invalid -> not persistent" test "$(field config)/$(field persistent)" = invalid/no
mv "$WORK/conf.bak" "$R/etc/charge-limit.conf"
: >"$WORK/pkexec.log"
check "cli rejects '80;id' without calling pkexec" rc 2 C set '80;id'
check "  ...pkexec not called" test ! -s "$WORK/pkexec.log"
check "cli set 65" rc 0 C set 65
check "  ...pkexec got the fixed helper path and the validated value" \
  grep -qx "$R/usr/local/libexec/charge-limit/charge-limit-helper set 65" "$WORK/pkexec.log"
check "status: limit 65" test "$(field limit)" = 65
check "cli disable" rc 0 C disable
check "status: enabled no, hardware 100, no mismatch" test "$(field enabled)/$(field limit)/$(field mismatch)" = no/100/no
check "cli enable" rc 0 C enable
check "status: limit back to 65" test "$(field limit)" = 65
chmod 444 "$B/charge_control_end_threshold"
check "cli set propagates helper failure (4)" rc 4 C set 70
chmod 644 "$B/charge_control_end_threshold"
fresh; rm "$B/charge_control_end_threshold"
check "status: unsupported without interface" test "$(field supported)" = no
fresh; rm -r "$R/sys/class/power_supply"/*
check "status: present no without battery" test "$(field present)" = no

echo "install: fresh install and polkit default (M2)"
fresh
check "install succeeds" rc 0 I
for f in usr/local/libexec/charge-limit/charge-limit-helper:755 usr/local/libexec/charge-limit/uninstall.sh:755 \
         etc/systemd/system/charge-limit.service:644 etc/systemd/system/charge-limit-resume.service:644 \
         usr/share/polkit-1/actions/io.github.jorgesucre.vivobook-charge-limit.policy:644 etc/charge-limit.conf:644; do
  check "installed ${f%%:*} mode ${f##*:}" test "$(stat -c %a "$R/${f%%:*}" 2>/dev/null)" = "${f##*:}"
done
check "no passwordless rule by default" test ! -e "$R/etc/polkit-1/rules.d/50-io.github.jorgesucre.vivobook-charge-limit.rules"
check "boot unit enabled" enabled charge-limit.service
check "resume unit enabled" enabled charge-limit-resume.service
check "daemon-reload ran" grep -qx daemon-reload "$SC_DIR/log"
check "default config 80 applied" test "$(thr)" = 80
check "backup dir cleaned up" test -z "$(ls -A "$TMPDIR")"
check "--passwordless installs the rule" rc 0 I --passwordless
check "  ...rule present" test -e "$R/etc/polkit-1/rules.d/50-io.github.jorgesucre.vivobook-charge-limit.rules"
check "reinstall without --passwordless removes the rule" rc 0 I
check "  ...rule gone" test ! -e "$R/etc/polkit-1/rules.d/50-io.github.jorgesucre.vivobook-charge-limit.rules"
check "unknown install option -> 2" rc 2 I --no-passwordless
check "--limit 40 -> 2" rc 2 I --limit 40
fresh
check "install --limit 60" rc 0 I --limit 60
check "  ...config 60" conf_is "ENABLED=yes LIMIT=60 "

echo "install: conflicts (H2)"
fresh; printf 'STOP_CHARGE_THRESH_BAT0=80\n' >"$R/etc/tlp.conf"; before=$(snap)
check "TLP thresholds -> 3" rc 3 I
check "  ...nothing changed" test "$(snap)" = "$before"
check "  ...threshold untouched" test "$(thr)" = 100
check "--ignore-conflicts proceeds" rc 0 I --ignore-conflicts
fresh; touch "$SC_DIR/asusd.service.active"
check "running asusd -> 3" rc 3 I
fresh; echo enabled >"$SC_DIR/tlp.service.enabled"
check "enabled tlp.service -> 3" rc 3 I
fresh; mkdir -p "$R/usr/bin"; printf '#!/bin/sh\n' >"$R/usr/bin/asusctl"; chmod +x "$R/usr/bin/asusctl"
check "installed asusctl -> 3" rc 3 I
fresh; mkdir -p "$R/etc/systemd/system"
printf '[Service]\nExecStart=/bin/sh -c "echo 60 > /sys/class/power_supply/BAT0/charge_control_end_threshold"\n' \
  >"$R/etc/systemd/system/battery-limit.service"
check "other unit writing the threshold -> 3" rc 3 I
fresh; mkdir -p "$R/etc/udev/rules.d"
printf 'SUBSYSTEM=="power_supply", ATTR{charge_control_end_threshold}="60"\n' >"$R/etc/udev/rules.d/99-limit.rules"
check "udev rule assigning the threshold -> 3" rc 3 I
fresh; mkdir -p "$R/usr/lib/udev/rules.d"
printf 'SUBSYSTEM=="power_supply", TEST=="charge_control_end_threshold", IMPORT{builtin}="hwdb"\n' \
  >"$R/usr/lib/udev/rules.d/60-upower-battery.rules"
check "UPower's read-only udev rule is not a conflict" rc 0 I
fresh; printf '#!/bin/bash\necho "b true"\n' >"$WORK/busctl"; chmod +x "$WORK/busctl"
check "UPower ChargeThresholdEnabled -> 3" rc 3 env CHARGE_LIMIT_TEST_BUSCTL="$WORK/busctl" \
  CHARGE_LIMIT_TEST_ROOT="$R" CHARGE_LIMIT_TEST_SYSTEMCTL="$MOCK_SC" "$INSTALL"
fresh; I >/dev/null 2>&1
check "own installed units are not a conflict (reinstall)" rc 0 I

echo "install: rollback on failure (M1)"
STAGES=(helper units polkit polkit-legacy polkit-rule config reload enable)
for st in "${STAGES[@]}"; do
  fresh; before=$(snap)
  check "fresh install failing at '$st' -> 1" rc 1 env CHARGE_LIMIT_TEST_FAIL_AT="$st" \
    CHARGE_LIMIT_TEST_ROOT="$R" CHARGE_LIMIT_TEST_SYSTEMCTL="$MOCK_SC" "$INSTALL"
  check "  ...no files left behind" test "$(snap)" = "$before"
  check "  ...units not enabled" eval '! enabled charge-limit.service && ! enabled charge-limit-resume.service'
  check "  ...threshold untouched" test "$(thr)" = 100
done
for st in "${STAGES[@]}"; do
  fresh; I --passwordless >/dev/null 2>&1
  H set 70 >/dev/null 2>&1
  echo '# old version' >>"$R/usr/local/libexec/charge-limit/charge-limit-helper"
  before=$(snap)
  check "upgrade failing at '$st' -> 1" rc 1 env CHARGE_LIMIT_TEST_FAIL_AT="$st" \
    CHARGE_LIMIT_TEST_ROOT="$R" CHARGE_LIMIT_TEST_SYSTEMCTL="$MOCK_SC" "$INSTALL"
  check "  ...every file restored byte for byte" test "$(snap)" = "$before"
  check "  ...units still enabled" eval 'enabled charge-limit.service && enabled charge-limit-resume.service'
  check "  ...threshold not reset (still 70)" test "$(thr)" = 70
done
fresh; touch "$SC_DIR/fail-enable"; before=$(snap)
check "systemctl enable failing -> 1" rc 1 I
check "  ...rolled back" test "$(snap)" = "$before"
fresh; touch "$SC_DIR/fail-reload"; before=$(snap)
check "systemctl daemon-reload failing -> 1" rc 1 I
check "  ...rolled back" test "$(snap)" = "$before"
fresh; I >/dev/null 2>&1; setconf 'ENABLED=no\nLIMIT=55\n'
check "successful upgrade" rc 0 I --limit 90
check "  ...keeps the existing config" conf_is "ENABLED=no LIMIT=55 "
fresh; rm "$B/charge_control_end_threshold"
check "install without interface still succeeds (applied later)" rc 0 I

echo "install: migration from the org.omarchy.* polkit namespace"
LP=usr/share/polkit-1/actions/org.omarchy.charge-limit.policy
LR=etc/polkit-1/rules.d/50-charge-limit.rules
NP=usr/share/polkit-1/actions/io.github.jorgesucre.vivobook-charge-limit.policy
NR=etc/polkit-1/rules.d/50-io.github.jorgesucre.vivobook-charge-limit.rules
legacy_files() {
  mkdir -p "$R/usr/share/polkit-1/actions" "$R/etc/polkit-1/rules.d"
  sed 's/io\.github\.jorgesucre\.vivobook-charge-limit\.set/org.omarchy.charge-limit.set/' \
    "$REPO/system/io.github.jorgesucre.vivobook-charge-limit.policy" >"$R/$LP"
  sed 's/io\.github\.jorgesucre\.vivobook-charge-limit\.set/org.omarchy.charge-limit.set/' \
    "$REPO/system/50-io.github.jorgesucre.vivobook-charge-limit.rules" >"$R/$LR"
}
fresh; legacy_files
check "upgrade from legacy install succeeds" rc 0 I
check "  ...legacy policy removed" test ! -e "$R/$LP"
check "  ...legacy passwordless rule removed" test ! -e "$R/$LR"
check "  ...new policy installed" test -f "$R/$NP"
check "  ...no new rule without --passwordless" test ! -e "$R/$NR"
check "  ...no polkit file names the legacy action" \
  eval '! grep -rqsF org.omarchy.charge-limit.set "$R/usr/share/polkit-1" "$R/etc/polkit-1"'
check "  ...exactly one action bound to the helper" \
  test "$(grep -rlsF '>/usr/local/libexec/charge-limit/charge-limit-helper<' "$R/usr/share/polkit-1/actions" | wc -l)" = 1
fresh; legacy_files
check "legacy --passwordless upgrade keeps passwordless only via the new rule" rc 0 I --passwordless
check "  ...new rule present, legacy rule gone" eval 'test -f "$R/$NR" && test ! -e "$R/$LR"'
check "  ...new rule names only the new action" \
  eval 'grep -qF io.github.jorgesucre.vivobook-charge-limit.set "$R/$NR" && ! grep -qF org.omarchy "$R/$NR"'
fresh; mkdir -p "$R/etc/polkit-1/rules.d"; echo '// someone else' >"$R/$LR"
check "foreign file with a legacy name is left alone" rc 0 I
check "  ...still there, unchanged" grep -qx '// someone else' "$R/$LR"
fresh; mkdir -p "$R/usr/share/polkit-1/actions"; ln -s /dev/null "$R/$LP"
check "legacy-named symlink is not followed or removed" rc 0 I
check "  ...symlink kept" test -L "$R/$LP"
for st in polkit-legacy polkit-rule config reload enable; do
  fresh; legacy_files; before=$(snap)
  check "legacy upgrade failing at '$st' -> 1" rc 1 env CHARGE_LIMIT_TEST_FAIL_AT="$st" \
    CHARGE_LIMIT_TEST_ROOT="$R" CHARGE_LIMIT_TEST_SYSTEMCTL="$MOCK_SC" "$INSTALL"
  check "  ...legacy files restored, nothing new left" test "$(snap)" = "$before"
done
fresh; I >/dev/null 2>&1; legacy_files
check "uninstall also removes legacy polkit files" rc 0 U
check "  ...no files left" test -z "$(find "$R" -path "$R/sys" -prune -o -type f -print)"
fresh; I >/dev/null 2>&1; mkdir -p "$R/etc/polkit-1/rules.d"; echo '// someone else' >"$R/$LR"
check "uninstall leaves a foreign legacy-named file" rc 0 U
check "  ...still there" test -f "$R/$LR"

echo "uninstall"
fresh; I >/dev/null 2>&1
check "bad uninstall option -> 2" rc 2 U --force
check "  ...nothing removed" test -x "$R/usr/local/libexec/charge-limit/charge-limit-helper"
check "uninstall succeeds" rc 0 U
check "  ...threshold reset to 100" test "$(thr)" = 100
check "  ...units disabled" eval '! enabled charge-limit.service && ! enabled charge-limit-resume.service'
check "  ...no files left" test -z "$(find "$R" -path "$R/sys" -prune -o -type f -print)"
fresh; I >/dev/null 2>&1
check "uninstall --keep-limit --keep-config" rc 0 U --keep-limit --keep-config
check "  ...threshold kept at 80" test "$(thr)" = 80
check "  ...config kept" conf_is "ENABLED=yes LIMIT=80 "
check "reinstall after --keep-config reuses it" rc 0 I --limit 60
check "  ...config still 80" conf_is "ENABLED=yes LIMIT=80 "
fresh; I >/dev/null 2>&1; chmod 444 "$B/charge_control_end_threshold"
check "uninstall reports a failed reset (1) but still removes files" rc 1 U
check "  ...files removed" test ! -e "$R/etc/systemd/system/charge-limit.service"

echo "staged install (DESTDIR, packaging)"
S=$WORK/stage
check "install stages" rc 0 env DESTDIR="$S" "$INSTALL"
check "staged uninstall leaves no files" rc 0 env DESTDIR="$S" "$S/usr/local/libexec/charge-limit/uninstall.sh"
check "  ...none" test -z "$(find "$S" -type f)"

echo "battery popup integration"
check "Panel.qml is the upstream omarchy.power popup + one insertion" "$REPO/tools/build-panel.sh" --check
check "upstream snapshot matches its checksums" eval '(cd "$REPO/upstream/omarchy.power" && sha256sum --quiet -c SHA256SUMS)'
if [[ -f /usr/share/omarchy/shell/plugins/panels/power/Panel.qml ]]; then
  if cmp -s /usr/share/omarchy/shell/plugins/panels/power/Panel.qml "$REPO/upstream/omarchy.power/Panel.qml"; then
    ok "installed Omarchy Power popup matches the snapshot ($(cat "$REPO/upstream/omarchy.power/OMARCHY_VERSION"))"
  else
    no "installed Omarchy Power popup changed since the snapshot: run tools/build-panel.sh --sync and review"
  fi
fi
mf() { python3 -c "import json,sys; m=json.load(open('$REPO/manifest.json')); print($1)"; }
check "manifest: clone of omarchy.power" test "$(mf "m['omarchy']['clonedFrom']")" = omarchy.power
check "manifest: only the bar-widget kind" test "$(mf "m['kinds']")" = "['bar-widget']"
check "manifest: one entry point, Panel.qml" test "$(mf "m['entryPoints']")" = "{'barWidget': 'Panel.qml'}"
check "no other manifest the plugin loader would pick up" \
  test "$(find "$REPO" -path "$REPO/.git" -prune -o \( -name manifest.json -o -name '*.manifest.json' \) -print)" = "$REPO/manifest.json"
check "exactly one bar icon in the popup widget" test "$(grep -c 'BarIconButton {' "$REPO/Panel.qml")" = 1
check "exactly one charge-limit section in the popup" test "$(grep -c 'ChargeLimitSection {' "$REPO/Panel.qml")" = 1
check "no other QML widget files with a bar icon" test "$(grep -l 'BarIconButton' "$REPO"/*.qml | wc -l)" = 1
check "QML never writes sysfs or runs pkexec/sudo (code, not comments)" \
  eval '! grep -hvE "^[[:space:]]*//" "$REPO"/*.qml | grep -qE "/sys/|pkexec|sudo|charge-limit-helper"'
check "section only runs the plugin CLI (status + commandFor)" \
  eval 'grep -q "command: \[section.cli, \"status\"\]" "$REPO/ChargeLimitSection.qml" && grep -q "return \[String(cli), \"set\", String(v)\]" "$REPO/ChargeLimitModel.js"'
check "section has no polling timer" eval '! grep -q "Timer" "$REPO/ChargeLimitSection.qml"'
check "power-profile code untouched (setProfile uses omarchy-powerprofiles-set)" \
  grep -q '"omarchy-powerprofiles-set", root.discharging ? "battery" : "ac", profile' "$REPO/Panel.qml"
if command -v node >/dev/null; then
  check "node model tests (tests/model.test.js)" rc 0 node --test "$REPO/tests/model.test.js"
  # Contract: real CLI output in each state -> what the popup shows.
  view() { C status | node "$REPO/tests/contract.js" "${1:-72}"; }
  fresh
  check "popup: not installed -> setup" test "$(view | cut -d' ' -f1)" = setup
  I >/dev/null 2>&1
  check "popup: installed -> ready, persistent" test "$(view)" = "ready persistent=true warning=- above=false"
  echo "Not charging" >"$B/status"
  check "popup: 93% on AC with an 80% limit, not charging -> draining message" test "$(view 93)" = "ready persistent=true warning=- above=true"
  echo Charging >"$B/status"
  check "popup: still charging -> no draining message" test "$(view 93)" = "ready persistent=true warning=- above=false"
  touch "$SC_DIR/charge-limit-resume.service.failed"
  check "popup: resume unit failed -> not persistent, warning" test "$(view)" = "ready persistent=false warning=warn.serviceFailed above=false"
  rm "$SC_DIR/charge-limit-resume.service.failed"
  echo 100 >"$B/charge_control_end_threshold"
  check "popup: hardware reset vs saved 80 -> not persistent, mismatch warning" test "$(view)" = "ready persistent=false warning=warn.mismatch above=false"
  echo 80 >"$B/charge_control_end_threshold"
  printf 'LIMIT=abc\n' >"$R/etc/charge-limit.conf"
  check "popup: invalid config" test "$(view)" = "configInvalid persistent=false warning=warn.configInvalid above=false"
  rm "$R/etc/charge-limit.conf"
  check "popup: missing config -> not persistent" test "$(view | cut -d' ' -f1-2)" = "ready persistent=false"
  fresh; rm "$B/charge_control_end_threshold"
  check "popup: unsupported hardware" test "$(view | cut -d' ' -f1-2)" = "unsupported persistent=false"
  fresh; rm -r "$R/sys/class/power_supply"/*
  check "popup: no battery -> section hidden" test "$(view | cut -d' ' -f1)" = hidden
  fresh; I >/dev/null 2>&1
  printf '#!/bin/bash\nexit 126\n' >"$WORK/pk-cancel"; chmod +x "$WORK/pk-cancel"
  check "apply with cancelled polkit -> 126, nothing changed" \
    rc 126 env CHARGE_LIMIT_TEST_ROOT="$R" CHARGE_LIMIT_TEST_PKEXEC="$WORK/pk-cancel" CHARGE_LIMIT_TEST_SYSTEMCTL="$MOCK_SC" "$CLI" set 60
  check "  ...threshold still 80" test "$(thr)" = 80
  check "apply 60 through the CLI -> 0, read-back 60" eval 'C set 60 >/dev/null && test "$(field limit)" = 60'
else
  echo "  skip node tests (node not installed)"
fi

echo "static checks"
check "unit ExecStart uses the fixed helper path with --wait" \
  grep -qx 'ExecStart=/usr/local/libexec/charge-limit/charge-limit-helper apply --wait' "$REPO/system/charge-limit.service"
check "polkit exec.path matches the helper path" \
  grep -q '>/usr/local/libexec/charge-limit/charge-limit-helper<' "$REPO/system/io.github.jorgesucre.vivobook-charge-limit.policy"
check "polkit action id is io.github.jorgesucre.vivobook-charge-limit.set" \
  grep -q '<action id="io.github.jorgesucre.vivobook-charge-limit.set">' "$REPO/system/io.github.jorgesucre.vivobook-charge-limit.policy"
check "no org.omarchy polkit namespace in shipped polkit files" \
  eval '! grep -qF org.omarchy "$REPO"/system/*.policy "$REPO"/system/*.rules'
check "manifest id matches the README and setup hint" eval \
  'id=$(python3 -c "import json; print(json.load(open(\"$REPO/manifest.json\"))[\"id\"])"); test "$id" = io.github.jorgesucre.vivobook-charge-limit && grep -qF "plugins/$id/system/install.sh" "$REPO/i18n/en.json" && grep -qF "omarchy plugin enable $id" "$REPO/README.md"'
check "polkit default requires admin auth" grep -q '<allow_active>auth_admin_keep</allow_active>' "$REPO/system/io.github.jorgesucre.vivobook-charge-limit.policy"
check "units do not set ProtectKernelTunables" eval '! grep -q "^ProtectKernelTunables" "$REPO"/system/*.service'
for f in bin/charge-limit system/charge-limit-helper system/install.sh system/uninstall.sh tests/run.sh tools/build-panel.sh; do
  check "bash -n $f" bash -n "$REPO/$f"
done
check "manifest and i18n are valid JSON" eval 'python3 -m json.tool "$REPO/manifest.json" >/dev/null && python3 -m json.tool "$REPO/i18n/en.json" >/dev/null'
if command -v shellcheck >/dev/null; then
  check "shellcheck" shellcheck -S warning "$REPO"/bin/charge-limit "$REPO"/system/*.sh "$REPO"/system/charge-limit-helper
else
  echo "  skip shellcheck (not installed)"
fi
if command -v systemd-analyze >/dev/null; then
  V=$WORK/verify; DESTDIR=$V "$INSTALL" >/dev/null
  out=$(systemd-analyze verify --man=no --root="$V" "$V"/etc/systemd/system/charge-limit*.service 2>&1)
  check "systemd-analyze verify (staged root) is clean" test -z "$out"
  for u in charge-limit charge-limit-resume; do
    score=$(systemd-analyze security --offline=yes --root="$V" "$u.service" 2>/dev/null | sed -n 's/.*exposure level for .*: \([0-9.]*\).*/\1/p')
    check "systemd-analyze security $u <= 5.0 (got ${score:-?})" awk -v s="${score:-99}" 'BEGIN { exit !(s <= 5.0) }'
  done
else
  echo "  skip systemd-analyze (not installed)"
fi

echo
echo "$pass passed, $fail failed"
((fail == 0))
