#!/bin/bash
# Offline tests for the charge-limit backend, installer and CLI. Run as a
# normal user:   tests/run.sh
# Everything happens in a temporary fake tree with a fake systemctl and a fake
# "firmware"; the real /sys, /etc and systemd are never touched (the scripts
# ignore their test hooks when run as root, so refuse root).
set -u
[[ $EUID -ne 0 ]] || { echo "Run the tests as a normal user." >&2; exit 1; }

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
HELPER=$REPO/system/vivobook-charge-limit-helper
INSTALL=$REPO/system/install.sh
CLI=$REPO/bin/charge-limit
WORK=$(mktemp -d)
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
mkdir -p "$WORK/tmp"
export TMPDIR=$WORK/tmp
export CHARGE_LIMIT_TEST_ID=6a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d   # fixed state-directory id (test mode only)

pass=0 fail=0
ok() { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; }
check() { local name=$1; shift; if "$@"; then ok "$name"; else no "$name"; fi; }
rc() { local want=$1; shift; "$@" >/dev/null 2>&1; [[ $? -eq $want ]]; }

R=$WORK/root
B=$R/sys/class/power_supply/BAT0

# Fake systemctl. Unit-file questions go to the real `systemctl --root=<fake
# root>` (offline: it reads only that tree), so masks, links and drop-ins are
# judged by real systemd rules. A file $SC_DIR/<unit>.enabled overrides the
# answer (CLI tests); runtime state (active/failed) lives in $SC_DIR.
export SC_DIR=$WORK/sc
MOCK_SC=$WORK/systemctl
cat >"$MOCK_SC" <<'EOF2'
#!/bin/bash
d=$SC_DIR; mkdir -p "$d"; echo "$*" >>"$d/log"
q=no; args=()
for a; do if [[ $a == --quiet ]]; then q=yes; else args+=("$a"); fi; done
set -- "${args[@]}"; cmd=$1; shift
case $cmd in
  is-enabled)
    if [[ -f $d/$1.enabled ]]; then s=$(cat "$d/$1.enabled")
    else s=$(systemctl --root="${CHARGE_LIMIT_TEST_ROOT:?}" is-enabled "$1" 2>/dev/null); fi
    [[ $q == no ]] && echo "$s"; [[ $s == enabled ]] ;;
  is-active) [[ -e $d/$1.active ]] ;;
  is-failed) [[ -e $d/$1.failed ]] ;;
  daemon-reload) [[ -e $d/fail-reload ]] && exit 1; exit 0 ;;
  *) echo "unexpected systemctl $cmd" >>"$d/unexpected"; exit 1 ;;
esac
EOF2
chmod +x "$MOCK_SC"
FAKEPK=$WORK/pkexec
printf '#!/bin/bash\necho "$@" >>"%s/pkexec.log"\nexec "$@"\n' "$WORK" >"$FAKEPK"; chmod +x "$FAKEPK"

# fresh: fake tree with a laptop battery, a mouse battery and an AC adapter.
fresh() {
  chmod -R u+w "$R" "$SC_DIR" 2>/dev/null; rm -rf "$R" "$SC_DIR"; mkdir -p "$SC_DIR"
  mkdir -p "$R/etc" "$R/var/lib" "$R/sys/class/power_supply"/{AC0,BAT0,hidpp_battery_0}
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
conf_is() { [[ "$(grep -v '^#' "$R/etc/vivobook-charge-limit.conf" 2>/dev/null | tr '\n' ' ')" == "$1" ]]; }
setconf() { printf '%b' "$1" >"$R/etc/vivobook-charge-limit.conf"; }
I() { CHARGE_LIMIT_TEST_ROOT=$R CHARGE_LIMIT_TEST_SYSTEMCTL=$MOCK_SC "$INSTALL" "$@"; }
U() { CHARGE_LIMIT_TEST_ROOT=$R CHARGE_LIMIT_TEST_SYSTEMCTL=$MOCK_SC "$R/usr/local/libexec/vivobook-charge-limit/uninstall.sh" "$@"; }
# The whole fake root except sysfs: every path with its type, mode, owner and
# link target, plus the checksum of every regular file. Equal snapshots mean
# the tree is identical byte for byte.
snap() { (cd "$R" && find . -path ./sys -prune -o -path ./firmware -prune -o -printf '%p %y %m %U %G %l\n' | sort; \
          find . -path ./sys -prune -o -path ./firmware -prune -o -type f -print0 | sort -z | xargs -0 -r sha256sum); }
enabled() {
  [[ -f $SC_DIR/$1.enabled ]] && { [[ $(cat "$SC_DIR/$1.enabled") == enabled ]]; return; }
  [[ $(systemctl --root="$R" is-enabled "$1" 2>/dev/null) == enabled ]]
}
U1=vivobook-charge-limit.service U2=vivobook-charge-limit-resume.service
STATE=$R/var/lib/vivobook-charge-limit/install-state

echo "helper: validation"
fresh
for v in 49 101 0 -5 abc 8.5 "80 " " 80" "80;id" '$(id)' 1000 "" $'80\n' "$(printf '8%.0s' {1..5000})" ../../etc/passwd; do
  check "rejects set $(printf %q "${v:0:12}")" rc 2 H set "$v"
done
check "threshold untouched after bad input" test "$(thr)" = 100
check "no config written after bad input" test ! -e "$R/etc/vivobook-charge-limit.conf"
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
check "config mode is 0644" test "$(stat -c %a "$R/etc/vivobook-charge-limit.conf")" = 644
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
check "  ...no config created" test ! -e "$R/etc/vivobook-charge-limit.conf"
fresh; setconf 'ENABLED=no\nLIMIT=60\n'
chmod 555 "$R/etc"
check "config write failure: set -> 4" rc 4 H set 80
check "  ...threshold rolled back to 100" test "$(thr)" = 100
check "  ...config unchanged" conf_is "ENABLED=no LIMIT=60 "
check "  ...no temp files left behind" test "$(ls -A "$R/etc")" = vivobook-charge-limit.conf
chmod 755 "$R/etc"
fresh
firmware <<'EOF'
#!/bin/bash
echo 90 >"$1"; chmod 444 "$1"
EOF
out=$(H set 80 2>&1); code=$?
check "failed rollback -> 7" test "$code" = 7
check "  ...says ROLLBACK FAILED" grep -q "ROLLBACK FAILED" <<<"$out"
check "  ...config not committed" test ! -e "$R/etc/vivobook-charge-limit.conf"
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
fresh; head -c 5000 /dev/zero | tr '\0' '#' >"$R/etc/vivobook-charge-limit.conf"
check "oversized config (>4096 bytes) rejected" rc 6 H apply
fresh; printf 'LIMIT=80\n' >"$WORK/other.conf"; ln -s "$WORK/other.conf" "$R/etc/vivobook-charge-limit.conf"
check "symlinked config rejected" rc 6 H apply
check "  ...set refuses to replace a symlinked config" rc 6 H set 80
check "  ...symlink target untouched" grep -qx LIMIT=80 "$WORK/other.conf"
fresh; mkdir "$R/etc/vivobook-charge-limit.conf"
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
check "no config written without interface" test ! -e "$R/etc/vivobook-charge-limit.conf"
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
check "  ...threshold 100, config kept" test "$(thr)" = 100 -a -e "$R/etc/vivobook-charge-limit.conf"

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
echo disabled >"$SC_DIR/vivobook-charge-limit.service.enabled"
check "status: boot disabled -> not persistent" test "$(field boot)/$(field persistent)" = disabled/no
echo enabled >"$SC_DIR/vivobook-charge-limit.service.enabled"; touch "$SC_DIR/vivobook-charge-limit.service.failed"
check "status: boot failed -> not persistent" test "$(field boot)/$(field persistent)" = failed/no
rm "$SC_DIR/vivobook-charge-limit.service.failed"
echo 100 >"$B/charge_control_end_threshold"
check "status: hardware reset detected as mismatch" test "$(field mismatch)" = yes
mv "$R/etc/vivobook-charge-limit.conf" "$WORK/conf.bak"
check "status: config missing -> not persistent" test "$(field config)/$(field persistent)" = missing/no
printf 'LIMIT=abc\n' >"$R/etc/vivobook-charge-limit.conf"
check "status: config invalid -> not persistent" test "$(field config)/$(field persistent)" = invalid/no
mv "$WORK/conf.bak" "$R/etc/vivobook-charge-limit.conf"
: >"$WORK/pkexec.log"
check "cli rejects '80;id' without calling pkexec" rc 2 C set '80;id'
check "  ...pkexec not called" test ! -s "$WORK/pkexec.log"
check "cli set 65" rc 0 C set 65
check "  ...pkexec got the fixed helper path and the validated value" \
  grep -qx "$R/usr/local/libexec/vivobook-charge-limit/vivobook-charge-limit-helper set 65" "$WORK/pkexec.log"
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

P=/usr/local/libexec/vivobook-charge-limit
E=etc/systemd/system
OLDHDR="# Battery charge limit. Managed by charge-limit; applied at boot and after resume."
NEWHDR="# Battery charge limit. Managed by vivobook-charge-limit; applied at boot and after resume."
notxn() { ! [[ -e $R/var/lib/vivobook-charge-limit/txn ]]; }
nostray() { [[ -z $(find "$R" -path "$R/sys" -prune -o -name '*.vivobook-charge-limit-new' -print) ]]; }
record_ok() {  # every recorded file has the recorded sha256 and mode
  local k p h m u g
  while IFS=$'\t' read -r k p h m u g; do
    [[ $k == file ]] || continue
    [[ $(sha256sum <"$R$p" | cut -d' ' -f1) == "$h" && $(stat -c %a "$R$p") == "$m" ]] || return 1
  done <"$STATE"
}
# A refused install: exit 3, the tree identical byte for byte, threshold untouched.
refused() {
  local name=$1 before
  shift
  before=$(snap)
  check "$name -> refused (3)" rc 3 I "$@"
  check "  ...tree identical byte for byte" test "$(snap)" = "$before"
  check "  ...threshold untouched" test "$(thr)" = 100
}
targets() {
  mkdir -p "$R/usr/lib/systemd/system"
  local t
  for t in multi-user suspend hibernate hybrid-sleep suspend-then-hibernate; do
    printf '[Unit]\nDescription=%s\n' "$t" >"$R/usr/lib/systemd/system/$t.target"
  done
}
unit_text() { printf '[Unit]\nDescription=%s\n[Service]\nType=oneshot\nExecStart=%s\n[Install]\nWantedBy=multi-user.target\n' "$1" "$2"; }
# A newer version of the backend, for upgrade tests.
NEW=$WORK/newsys
newsrc() {
  rm -rf "$NEW"; cp -a "$REPO/system" "$NEW"
  echo '# newer build' >>"$NEW/vivobook-charge-limit-helper"
  sed -i 's/^VERSION=.*/VERSION=1.1.1/' "$NEW/install.sh"
}
IN() { CHARGE_LIMIT_TEST_ROOT=$R CHARGE_LIMIT_TEST_SYSTEMCTL=$MOCK_SC "$NEW/install.sh" "$@"; }
# Run with SIGKILL (or a failure) at checkpoint/step; returns the exit code.
killrun() { env CHARGE_LIMIT_TEST_KILL_AT="$1" CHARGE_LIMIT_TEST_ROOT="$R" CHARGE_LIMIT_TEST_SYSTEMCTL="$MOCK_SC" "${@:2}" >/dev/null 2>&1; }
failrun() { env CHARGE_LIMIT_TEST_FAIL_AT="$1" CHARGE_LIMIT_TEST_ROOT="$R" CHARGE_LIMIT_TEST_SYSTEMCTL="$MOCK_SC" "${@:2}" >/dev/null 2>&1; }

echo "install: fresh install, install record, polkit default"
fresh; base=$(snap)
check "install succeeds" rc 0 I
for f in $P/vivobook-charge-limit-helper:755 $P/install.sh:755 $P/uninstall.sh:755 $P/legacy.sha256:644 \
         /$E/$U1:644 /$E/$U2:644 /etc/vivobook-charge-limit.conf:644 \
         /usr/share/polkit-1/actions/io.github.jorgesucre.vivobook-charge-limit.policy:644 \
         /var/lib/vivobook-charge-limit/install-state:644; do
  check "installed ${f%%:*} mode ${f##*:}" test "$(stat -c %a "$R${f%%:*}" 2>/dev/null)" = "${f##*:}"
done
check "no passwordless rule by default" test ! -e "$R/etc/polkit-1/rules.d/50-io.github.jorgesucre.vivobook-charge-limit.rules"
check "systemd (offline, real rules) reports both units enabled" eval 'enabled $U1 && enabled $U2'
check "record lists the 7 installed files" test "$(grep -c '^file' "$STATE")" = 7
check "record lists the 5 enablement links" test "$(grep -c '^link' "$STATE")" = 5
check "record: hashes and modes match the installed files" record_ok
check "record: the config is ours" grep -qx $'conf\t/etc/vivobook-charge-limit.conf' "$STATE"
check "no journal left" notxn
check "no temp files left" nostray
check "default limit 80 applied" test "$(thr)" = 80
check "daemon-reload ran" grep -qx daemon-reload "$SC_DIR/log"
check "never runs systemctl enable/disable/mask/unmask" test ! -e "$SC_DIR/unexpected"
installed=$(snap)
check "reinstall of the same version" rc 0 I
check "  ...changes nothing, byte for byte" test "$(snap)" = "$installed"
check "--passwordless installs and records the rule" \
  eval 'I --passwordless >/dev/null 2>&1 && grep -q "rules.d/50-io.github.jorgesucre.vivobook-charge-limit.rules" "$STATE"'
check "reinstall without --passwordless removes it and its record" \
  eval 'I >/dev/null 2>&1 && test ! -e "$R/etc/polkit-1/rules.d/50-io.github.jorgesucre.vivobook-charge-limit.rules" && ! grep -q "^file.*rules.d" "$STATE"'
check "uninstall" rc 0 U
check "  ...tree back to the pre-install state, byte for byte" test "$(snap)" = "$base"
check "  ...threshold reset to 100" test "$(thr)" = 100
check "unknown install option -> 2" rc 2 I --no-passwordless
check "--limit 40 -> 2" rc 2 I --limit 40
check "uninstall option given to install -> 2" rc 2 I --keep-config
fresh
check "install --limit 60" rc 0 I --limit 60
check "  ...config 60" conf_is "ENABLED=yes LIMIT=60 "

echo "install: units, masks, links, drop-ins and files that are not ours (B1)"
fresh; targets; mkdir -p "$R/$E"; unit_text "admin unit" /opt/admin/limit >"$R/$E/$U1"
systemctl --root="$R" enable "$U1" >/dev/null 2>&1
check "S1 setup: the foreign unit is enabled" enabled "$U1"
refused "S1 foreign unit with our name in /etc, enabled"
fresh; mkdir -p "$R/$E"
unit_text other "/bin/sh -c 'echo 60 > /sys/class/power_supply/BAT0/charge_control_end_threshold'" >"$R/$E/$U1"
refused "S1b foreign unit with our name that writes the threshold"
fresh; mkdir -p "$R/$E"; unit_text other /x | sed 's/WantedBy=multi-user/WantedBy=suspend/' >"$R/$E/$U2"
refused "S1c foreign unit with the resume unit's name, different content"
fresh; targets; unit_text vendor /usr/bin/vendor >"$R/usr/lib/systemd/system/$U1"
systemctl --root="$R" enable "$U1" >/dev/null 2>&1
refused "S2 vendor unit with our name in /usr/lib, enabled"
fresh; mkdir -p "$R/usr/local/lib/systemd/system"; unit_text local /x >"$R/usr/local/lib/systemd/system/$U2"
refused "S2b unit with our name in /usr/local/lib"
fresh; mkdir -p "$R/$E"; ln -s /dev/null "$R/$E/$U1"; ln -s /dev/null "$R/$E/$U2"
check "S3 setup: systemd reports the unit masked" test "$(systemctl --root="$R" is-enabled "$U1" 2>/dev/null)" = masked
refused "S3 administrator mask (-> /dev/null) on both units"
check "  ...masks still in place" eval 'test "$(readlink "$R/$E/$U1")" = /dev/null && test "$(readlink "$R/$E/$U2")" = /dev/null'
fresh; mkdir -p "$R/$E"; ln -s /dev/null "$R/$E/$U2"
refused "S3a mask on the resume unit only"
fresh; mkdir -p "$R/run/systemd/system"; ln -s /dev/null "$R/run/systemd/system/$U1"
refused "S3b runtime mask in /run"
fresh; mkdir -p "$R/$E/$U1.d"; printf '[Service]\nExecStart=\nExecStart=/opt/x\nProtectSystem=no\n' >"$R/$E/$U1.d/override.conf"
refused "S4 drop-in for our unit in /etc (would replace ExecStart, drop hardening)"
fresh; mkdir -p "$R/run/systemd/system/$U2.d"; : >"$R/run/systemd/system/$U2.d/x.conf"
refused "S4b drop-in in /run"
fresh; mkdir -p "$R/usr/lib/systemd/system/vivobook-.service.d"; : >"$R/usr/lib/systemd/system/vivobook-.service.d/x.conf"
refused "S4c prefix drop-in (vivobook-.service.d) that applies to our units"
fresh; mkdir -p "$R/$E/vivobook-charge-limit-.service.d"
refused "S4d prefix drop-in for the resume unit (vivobook-charge-limit-.service.d)"
fresh; mkdir -p "$R/opt/admin" "$R/$E"; unit_text custom /opt/x >"$R/opt/admin/$U1"; ln -s "/opt/admin/$U1" "$R/$E/$U1"
refused "S5 custom symlink with our unit name"
fresh; mkdir -p "$R/$E/multi-user.target.wants"; ln -s /opt/x.service "$R/$E/multi-user.target.wants/$U1"
refused "S5b enablement link with our unit name, made by someone else"
fresh; printf 'ENABLED=yes\nLIMIT=70\n' >"$R/etc/vivobook-charge-limit.conf"
refused "S6 config at our path not written by this plugin"
fresh; ln -s /etc/other.conf "$R/etc/vivobook-charge-limit.conf"
refused "S6a symlink at our config path"
fresh; mkdir -p "$R$P"; echo x >"$R$P/tool"
refused "S7 foreign file in our libexec directory"
fresh; mkdir -p "$R/usr/local/libexec"; ln -s /opt "$R$P"
refused "S7b symlink at our libexec path"
fresh; mkdir -p "$R/usr/share/polkit-1/actions"; echo '<x/>' >"$R/usr/share/polkit-1/actions/io.github.jorgesucre.vivobook-charge-limit.policy"
refused "S8 foreign polkit policy at our path"
fresh; mkdir -p "$R/etc/polkit-1/rules.d"; echo '// other' >"$R/etc/polkit-1/rules.d/50-io.github.jorgesucre.vivobook-charge-limit.rules"
refused "S8b foreign polkit rule at our path" --passwordless
fresh; mkdir -p "$R/var/lib/vivobook-charge-limit"; echo x >"$R/var/lib/vivobook-charge-limit/notes"
refused "S9 non-empty state directory without an install record"
echo "install: state directory and its .new/.old must be provably ours"
SD=$R/var/lib/vivobook-charge-limit SN=$R/var/lib/.vivobook-charge-limit.new SO=$R/var/lib/.vivobook-charge-limit.old
ID1=0f6c1e2a-3b4d-4e5f-8a9b-0c1d2e3f4a5b
owner_file() { printf 'vivobook-charge-limit state directory %s' "${2:-$ID1}" >"$1/owner"; chmod 644 "$1/owner"; }
# What begin_txn leaves when killed after writing the owner file / journal.
our_new() { mkdir -m 755 "$SN"; owner_file "$SN"; [[ ${1:-} == journal ]] || return 0
  mkdir -m 700 "$SN/txn" "$SN/txn/b"; printf 'statedir\t%s\n' "$ID1" >"$SN/txn/journal"; }
fresh; mkdir -p "$SD"
refused "S9b empty state directory (emptiness is not proof)"
fresh; mkdir -p "$SD"; owner_file "$SD"
refused "S9c state directory with a valid-looking owner file but no record or journal"
fresh; mkdir -p "$SD"; owner_file "$SD"; printf 'format\t1\nid\t%s\n' 11111111-2222-4333-8444-555555555555 >"$SD/install-state"
refused "S9d state directory whose record names another id"
fresh; mkdir -p "$SD"; owner_file "$SD"; chmod 664 "$SD/owner"
refused "S9e owner file with the wrong mode"
fresh; mkdir -p "$R/var/lib/elsewhere"; ln -s elsewhere "$SD"
refused "S9f state directory is a symlink"
fresh; mkdir -p "$SN"
refused "S10 empty .new"
fresh; our_new; echo x >"$SN/extra"
refused "S10b .new with an extra file"
fresh; our_new journal; printf 'statedir\t%s\n' 11111111-2222-4333-8444-555555555555 >"$SN/txn/journal"
refused "S10c .new whose journal names another id"
fresh; our_new; ln -sf /etc/passwd "$SN/owner"
refused "S10d .new whose owner file is a symlink"
fresh; mkdir -p "$SO"
refused "S11 empty .old"
fresh; mkdir -p "$SO"; owner_file "$SO"; echo keep >"$SO/data"
refused "S11b .old with a file we never put there"
check "  ...that file is still there" grep -qx keep "$SO/data"
fresh; base=$(snap); our_new
check "our own .new leftover (owner file only) is cleaned up, then install proceeds" rc 0 I
check "  ...gone" test ! -e "$SN"
fresh; our_new journal
check "our own .new leftover (owner + journal) is cleaned up, then install proceeds" eval 'I >/dev/null 2>&1 && test ! -e "$SN"'
fresh; mkdir -m 755 "$SO"; owner_file "$SO"; mkdir -m 700 "$SO/txn"
check "our own .old leftover is cleaned up, then install proceeds" eval 'I >/dev/null 2>&1 && test ! -e "$SO"'
fresh; I >/dev/null 2>&1
check "the record and the owner file carry the same id" \
  eval 'id=$(sed -n "s/^id\t//p" "$STATE"); [[ -n $id ]] && test "$(cat "$SD/owner")" = "vivobook-charge-limit state directory $id"'
sed -i "s/^id\t.*/id\t11111111-2222-4333-8444-555555555555/" "$STATE"; before=$(snap)
check "upgrade refuses when the record's id does not match the owner file (3)" rc 3 I
check "  ...tree identical" test "$(snap)" = "$before"
check "uninstall refuses too (3)" rc 3 U
check "  ...tree identical" test "$(snap)" = "$before"
fresh; printf '%s\nENABLED=no\nLIMIT=65\n' "$NEWHDR" >"$R/etc/vivobook-charge-limit.conf"
check "S6b our own config (left by --keep-config) is adopted" rc 0 I
check "  ...its values are kept" conf_is "ENABLED=no LIMIT=65 "
fresh; printf 'ENABLED=yes\nLIMIT=70\n' >"$R/etc/charge-limit.conf"; sum=$(sha256sum <"$R/etc/charge-limit.conf")
check "an unrelated /etc/charge-limit.conf (no old backend) is not touched" \
  eval 'I >/dev/null 2>&1 && test "$(sha256sum <"$R/etc/charge-limit.conf")" = "$sum"'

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
STAGES=(files polkit-rule config units reload verify commit)
for st in "${STAGES[@]}"; do
  fresh; before=$(snap)
  check "fresh install failing at '$st' -> 1" rc 1 failrun "$st" "$INSTALL"
  check "  ...tree identical byte for byte, no journal" eval 'test "$(snap)" = "$before" && notxn'
  check "  ...threshold untouched" test "$(thr)" = 100
done
newsrc
for st in "${STAGES[@]}"; do
  fresh; I --passwordless >/dev/null 2>&1; H set 70 >/dev/null 2>&1
  before=$(snap)
  check "upgrade failing at '$st' -> 1" rc 1 failrun "$st" "$NEW/install.sh"
  check "  ...every file, link and record restored byte for byte" test "$(snap)" = "$before"
  check "  ...threshold still 70" test "$(thr)" = 70
done
fresh; touch "$SC_DIR/fail-reload"; before=$(snap)
check "systemctl daemon-reload failing -> 1" rc 1 I
check "  ...rolled back" test "$(snap)" = "$before"
fresh; before=$(snap)
check "SIGTERM mid-install -> the trap rolls back at once (1)" rc 1 env CHARGE_LIMIT_TEST_TERM_AT=12 \
  CHARGE_LIMIT_TEST_ROOT="$R" CHARGE_LIMIT_TEST_SYSTEMCTL="$MOCK_SC" "$INSTALL"
check "  ...tree identical, no journal" eval 'test "$(snap)" = "$before" && notxn'
fresh; rm "$B/charge_control_end_threshold"
check "install without interface still succeeds (applied later)" rc 0 I

echo "install: SIGKILL at every checkpoint, then recovery"
# Not a trap: SIGKILL cannot be caught. Recovery comes from the on-disk journal.
fresh; before=$(snap); I >/dev/null 2>&1; complete=$(snap)
n=1 rolled=0 finished=0 bad=0 mid=0
while ((n < 400)); do
  fresh; killrun "$n" "$INSTALL"; r=$?
  ((r == 0)) && break
  ((r == 137)) || { bad=$((bad + 1)); echo "    kill at $n: exit $r"; }
  I --recover >/dev/null 2>&1 || { bad=$((bad + 1)); echo "    kill at $n: recovery failed"; }
  s=$(snap)
  if [[ $s == "$before" ]]; then rolled=$((rolled + 1)); mid=$n
  elif [[ $s == "$complete" ]]; then finished=$((finished + 1))
  else bad=$((bad + 1)); echo "    kill at $n: tree is neither the old nor the installed one"; fi
  notxn || { bad=$((bad + 1)); echo "    kill at $n: journal left"; }
  n=$((n + 1))
done
check "install killed at each of $((n - 1)) checkpoints: recovery gives the old or the installed tree" test "$bad" = 0
check "  ...both outcomes seen (undone $rolled, completed $finished)" test "$rolled" -gt 0 -a "$finished" -gt 0
fresh; killrun "$mid" "$INSTALL"
check "a plain install after a kill recovers first, then installs" eval 'I >/dev/null 2>&1 && test "$(snap)" = "$complete"'
fresh; killrun "$mid" "$INSTALL"
check "  ...and an uninstall after a kill recovers and reports not installed (1)" eval 'I --uninstall >/dev/null 2>&1; test $? = 1 && test "$(snap)" = "$before"'
fresh; killrun "$mid" "$INSTALL"; mkdir -p "$R/var/lib/vivobook-charge-limit/txn"
check "status reports the interrupted change (pending)" eval 'C status | grep -qx $'"'"'pending\tyes'"'"''
m=1 bad=0
while ((m < 200)); do
  fresh; killrun "$mid" "$INSTALL"; killrun "$m" "$INSTALL" --recover; r=$?
  ((r == 0)) && break
  I --recover >/dev/null 2>&1
  [[ $(snap) == "$before" ]] && notxn || { bad=$((bad + 1)); echo "    recovery killed at $m: wrong tree"; }
  m=$((m + 1))
done
check "recovery itself killed at each of $((m - 1)) checkpoints: the next recovery still undoes everything" test "$bad" = 0

fresh; I >/dev/null 2>&1; H set 70 >/dev/null 2>&1; inst=$(snap)
n=1 rolled=0 finished=0 bad=0
while ((n < 400)); do
  fresh; I >/dev/null 2>&1; H set 70 >/dev/null 2>&1
  killrun "$n" "$R$P/uninstall.sh"; r=$?
  ((r == 0)) && break
  I --recover >/dev/null 2>&1
  s=$(snap)
  if [[ $s == "$inst" && $(thr) == 70 ]]; then rolled=$((rolled + 1))
  elif [[ $s == "$before" ]]; then finished=$((finished + 1))
  else bad=$((bad + 1)); echo "    uninstall killed at $n: wrong tree or threshold $(thr)"; fi
  n=$((n + 1))
done
check "uninstall killed at each of $((n - 1)) checkpoints: recovery gives the installed (limit reapplied) or the clean tree" test "$bad" = 0
check "  ...both outcomes seen (undone $rolled, completed $finished)" test "$rolled" -gt 0 -a "$finished" -gt 0

echo "install: upgrades"
newsrc; fresh; I >/dev/null 2>&1; H set 70 >/dev/null 2>&1; inst=$(snap); IN >/dev/null 2>&1; upgraded=$(snap)
n=1 rolled=0 finished=0 bad=0
while ((n < 400)); do
  fresh; I >/dev/null 2>&1; H set 70 >/dev/null 2>&1
  killrun "$n" "$NEW/install.sh"; r=$?
  ((r == 0)) && break
  I --recover >/dev/null 2>&1
  s=$(snap)
  if [[ $s == "$inst" ]]; then rolled=$((rolled + 1))
  elif [[ $s == "$upgraded" ]]; then finished=$((finished + 1))
  else bad=$((bad + 1)); echo "    upgrade killed at $n: wrong tree"; fi
  [[ $(thr) == 70 ]] || { bad=$((bad + 1)); echo "    upgrade killed at $n: threshold $(thr)"; }
  n=$((n + 1))
done
check "upgrade killed at each of $((n - 1)) checkpoints: recovery gives the old or the new version" test "$bad" = 0
check "  ...both outcomes seen (undone $rolled, completed $finished)" test "$rolled" -gt 0 -a "$finished" -gt 0

newsrc; fresh; I >/dev/null 2>&1; H set 65 >/dev/null 2>&1
check "upgrade to a newer version" rc 0 IN
check "  ...helper replaced and re-recorded" eval 'cmp -s "$NEW/vivobook-charge-limit-helper" "$R$P/vivobook-charge-limit-helper" && record_ok'
check "  ...new version recorded" grep -qx $'version\t1.1.1' "$STATE"
check "  ...setting kept (65)" eval 'conf_is "ENABLED=yes LIMIT=65 " && test "$(thr)" = 65'
check "  ...no journal or temp files" eval 'notxn && nostray'
fresh; I >/dev/null 2>&1; setconf 'ENABLED=no\nLIMIT=55\n'
check "upgrade keeps the existing config" eval 'I --limit 90 >/dev/null 2>&1 && conf_is "ENABLED=no LIMIT=55 "'
fresh; I >/dev/null 2>&1; echo '# local edit' >>"$R/$E/$U1"; before=$(snap)
check "upgrade refuses when an installed unit was edited (3)" rc 3 I
check "  ...tree identical" test "$(snap)" = "$before"
fresh; I >/dev/null 2>&1; chmod 700 "$R$P/vivobook-charge-limit-helper"; before=$(snap)
check "upgrade refuses after a mode change (3)" rc 3 I
check "  ...tree identical" test "$(snap)" = "$before"
fresh; I >/dev/null 2>&1
sed -i "s|^\(file\t$P/vivobook-charge-limit-helper\t[0-9a-f]*\t755\)\t.*|\1\t0\t0|" "$STATE"; before=$(snap)
check "upgrade refuses after an owner change (record says root, file is not) (3)" rc 3 I
check "  ...tree identical" test "$(snap)" = "$before"
fresh; I >/dev/null 2>&1; rm "$R/$E/$U2"; ln -s /dev/null "$R/$E/$U2"; before=$(snap)
check "upgrade refuses when the administrator masked a unit after install (3)" rc 3 I
check "  ...mask kept" test "$(readlink "$R/$E/$U2")" = /dev/null
fresh; I >/dev/null 2>&1; ln -sfn /opt/elsewhere "$R/$E/multi-user.target.wants/$U1"; before=$(snap)
check "upgrade refuses when an enablement link was changed (3)" rc 3 I
check "  ...tree identical" test "$(snap)" = "$before"
fresh; I >/dev/null 2>&1; mkdir -p "$R/$E/$U1.d"; printf '[Service]\nNice=5\n' >"$R/$E/$U1.d/local.conf"
check "upgrade with an administrator drop-in added later succeeds" rc 0 I
check "  ...drop-in untouched" grep -qx 'Nice=5' "$R/$E/$U1.d/local.conf"
fresh; I >/dev/null 2>&1; echo garbage >>"$STATE"; before=$(snap)
check "corrupt install record -> refused (3)" rc 3 I
check "  ...tree identical" test "$(snap)" = "$before"

echo "uninstall"
fresh; base=$(snap); I >/dev/null 2>&1
check "bad uninstall option -> 2" rc 2 U --force
check "install option given to uninstall -> 2" rc 2 U --limit 60
check "  ...nothing removed" test -x "$R$P/vivobook-charge-limit-helper"
check "uninstall succeeds" rc 0 U
check "  ...threshold reset to 100" test "$(thr)" = 100
check "  ...units no longer enabled" eval '! enabled $U1 && ! enabled $U2'
check "  ...tree back to the pre-install state, byte for byte" test "$(snap)" = "$base"
check "uninstall when not installed -> 1" rc 1 I --uninstall
fresh; I >/dev/null 2>&1
check "uninstall --keep-limit --keep-config" rc 0 U --keep-limit --keep-config
check "  ...threshold kept at 80" test "$(thr)" = 80
check "  ...config kept" conf_is "ENABLED=yes LIMIT=80 "
check "reinstall adopts the kept config" rc 0 I --limit 60
check "  ...config still 80" conf_is "ENABLED=yes LIMIT=80 "
fresh; I >/dev/null 2>&1; echo '# edited' >>"$R/$E/$U1"; before=$(snap)
check "uninstall refuses when an installed unit was edited (3)" rc 3 U
check "  ...tree identical, limit still applied" eval 'test "$(snap)" = "$before" && test "$(thr)" = 80'
check "uninstall --keep-modified" rc 0 U --keep-modified
check "  ...edited unit kept, with its link" eval 'grep -q "# edited" "$R/$E/$U1" && test -L "$R/$E/multi-user.target.wants/$U1"'
check "  ...everything else removed" eval 'test ! -e "$R$P/vivobook-charge-limit-helper" && test ! -e "$R/$E/$U2" && test ! -e "$STATE"'
fresh; I >/dev/null 2>&1; rm "$R/$E/$U2"; ln -s /dev/null "$R/$E/$U2"
check "uninstall refuses when the administrator masked a unit after install (3)" rc 3 U
check "  ...--keep-modified keeps the mask" eval 'U --keep-modified >/dev/null 2>&1 && test "$(readlink "$R/$E/$U2")" = /dev/null'
fresh; I >/dev/null 2>&1; chmod 700 "$R$P/vivobook-charge-limit-helper"
check "uninstall refuses after a mode change (3)" rc 3 U
fresh; I >/dev/null 2>&1; mkdir -p "$R/$E/$U1.d"; echo '[Service]' >"$R/$E/$U1.d/admin.conf"
check "uninstall leaves an administrator drop-in in place" eval 'U >/dev/null 2>&1 && test -f "$R/$E/$U1.d/admin.conf"'
fresh; I >/dev/null 2>&1; printf 'LIMIT=70\n' >"$R/etc/vivobook-charge-limit.conf"
check "uninstall keeps a hand-edited config and says so" \
  eval 'U 2>&1 >/dev/null | grep -q "changed by hand" && test -f "$R/etc/vivobook-charge-limit.conf"'
fresh; I >/dev/null 2>&1; echo x >"$R$P/notes"
check "uninstall keeps a file it did not install (and its directory)" eval 'U >/dev/null 2>&1 && test -f "$R$P/notes"'
fresh; I >/dev/null 2>&1; chmod 444 "$B/charge_control_end_threshold"
check "uninstall reports a failed reset (1) but still removes files" rc 1 U
check "  ...files removed" test ! -e "$R/$E/$U1"
for st in links files config dirs reload commit; do
  fresh; I >/dev/null 2>&1; H set 70 >/dev/null 2>&1; before=$(snap)
  check "uninstall failing at '$st' -> 1" rc 1 failrun "$st" "$R$P/uninstall.sh"
  check "  ...tree identical byte for byte" test "$(snap)" = "$before"
  check "  ...limit reapplied (70)" test "$(thr)" = 70
done

echo "install: migration from earlier releases (v1.0.0, assem.charge-limit)"
FX=$REPO/tests/fixtures/legacy
# Lay out an old backend exactly as its installer left it (enabled, config N).
legacy() {
  local f
  while IFS= read -r f; do
    f=${f#.}
    mkdir -p "$R$(dirname "$f")"; cp "$FX/$1$f" "$R$f"
    case $f in */libexec/*) chmod 755 "$R$f" ;; *) chmod 644 "$R$f" ;; esac
  done < <(cd "$FX/$1" && find . -type f)
  mkdir -p "$R/$E"/{multi-user,suspend,hibernate,hybrid-sleep,suspend-then-hibernate}.target.wants
  ln -s /etc/systemd/system/charge-limit.service "$R/$E/multi-user.target.wants/charge-limit.service"
  for f in suspend hibernate hybrid-sleep suspend-then-hibernate; do
    ln -s /etc/systemd/system/charge-limit-resume.service "$R/$E/$f.target.wants/charge-limit-resume.service"
  done
  printf '%s\nENABLED=yes\nLIMIT=%s\n' "$OLDHDR" "${2:-60}" >"$R/etc/charge-limit.conf"
}
old_gone() {
  ! ls -d "$R"/$E/charge-limit* "$R"/$E/*.wants/charge-limit* "$R/usr/local/libexec/charge-limit" "$R/etc/charge-limit.conf" \
    "$R/usr/share/polkit-1/actions/org.omarchy.charge-limit.policy" "$R/etc/polkit-1/rules.d/50-charge-limit.rules" >/dev/null 2>&1
}
one_action() {
  [[ $(grep -rlsF 'policykit.exec.path' "$R/usr/share/polkit-1/actions" | wc -l) == 1 ]] \
    && grep -qF ">$P/vivobook-charge-limit-helper<" "$R/usr/share/polkit-1/actions/io.github.jorgesucre.vivobook-charge-limit.policy"
}
for set in v1.0.0 assem; do
  fresh; legacy "$set"
  refused "$set backend found, no --migrate"
  check "$set backend with --migrate" rc 0 I --migrate
  check "  ...old units, links, helper, polkit files and config gone" old_gone
  check "  ...setting carried over (60), applied" eval 'conf_is "ENABLED=yes LIMIT=60 " && test "$(thr)" = 60'
  check "  ...new units enabled; record notes the migration" eval 'enabled $U1 && enabled $U2 && grep -q "^migrated" "$STATE"'
  check "  ...exactly one polkit action, bound to the new helper" one_action
  check "  ...no passwordless rule left" eval '! ls "$R"/etc/polkit-1/rules.d/*.rules >/dev/null 2>&1'
  migrated=$(snap)
  check "  ...rerunning the installer changes nothing" eval 'I >/dev/null 2>&1 && test "$(snap)" = "$migrated"'
  check "  ...uninstall does not bring the old backend back" eval 'U >/dev/null 2>&1 && old_gone && test ! -e "$R$P" && test ! -e "$STATE"'
done
amb() { fresh; legacy assem; eval "$2"; refused "unverifiable old backend: $1" --migrate; }
amb "edited old unit" 'echo "# edit" >>"$R/$E/charge-limit.service"'
amb "edited old helper" 'echo "# edit" >>"$R/usr/local/libexec/charge-limit/charge-limit-helper"'
amb "old helper with another mode" 'chmod 700 "$R/usr/local/libexec/charge-limit/charge-limit-helper"'
amb "hand-edited old config" 'printf "LIMIT=70\n" >"$R/etc/charge-limit.conf"'
amb "drop-in for the old unit" 'mkdir -p "$R/$E/charge-limit.service.d"'
amb "old link pointing elsewhere" 'ln -sfn /opt/x "$R/$E/multi-user.target.wants/charge-limit.service"'
amb "another charge-limit.service in /usr/lib" 'mkdir -p "$R/usr/lib/systemd/system"; echo "[Unit]" >"$R/usr/lib/systemd/system/charge-limit.service"'
amb "old unit replaced by a mask" 'rm "$R/$E/charge-limit.service"; ln -s /dev/null "$R/$E/charge-limit.service"'
amb "unknown file at the old polkit path" 'echo x >"$R/usr/share/polkit-1/actions/org.omarchy.charge-limit.policy"'
fresh; printf '%s\nENABLED=no\nLIMIT=75\n' "$OLDHDR" >"$R/etc/charge-limit.conf"
refused "old config left by --keep-config, no --migrate"
check "  ...with --migrate its setting is carried over" \
  eval 'I --migrate >/dev/null 2>&1 && conf_is "ENABLED=no LIMIT=75 " && test ! -e "$R/etc/charge-limit.conf"'
for st in migrate files polkit-rule config units verify commit; do
  fresh; legacy v1.0.0; before=$(snap)
  check "migration failing at '$st' -> 1" rc 1 failrun "$st" "$INSTALL" --migrate
  check "  ...old backend restored byte for byte" test "$(snap)" = "$before"
done
fresh; legacy assem; before=$(snap); I --migrate >/dev/null 2>&1; complete=$(snap)
n=1 rolled=0 finished=0 bad=0
while ((n < 400)); do
  fresh; legacy assem; killrun "$n" "$INSTALL" --migrate; r=$?
  ((r == 0)) && break
  I --recover >/dev/null 2>&1
  s=$(snap)
  if [[ $s == "$before" ]]; then rolled=$((rolled + 1))
  elif [[ $s == "$complete" ]]; then finished=$((finished + 1))
  else bad=$((bad + 1)); echo "    migration killed at $n: wrong tree"; fi
  n=$((n + 1))
done
check "migration killed at each of $((n - 1)) checkpoints: recovery gives the old or the migrated backend" test "$bad" = 0
check "  ...both outcomes seen (undone $rolled, completed $finished)" test "$rolled" -gt 0 -a "$finished" -gt 0

echo "staged install (DESTDIR, packaging)"
S=$WORK/stage
check "install stages" rc 0 env DESTDIR="$S" "$INSTALL"
check "staged uninstall leaves no files" rc 0 env DESTDIR="$S" "$S$P/uninstall.sh"
check "  ...none" test -z "$(find "$S" -type f -o -type l)"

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
  mkdir -p "$R/var/lib/vivobook-charge-limit/txn"
  check "popup: interrupted install/uninstall -> not persistent, pending warning" \
    test "$(view)" = "ready persistent=false warning=warn.pending above=false"
  rmdir "$R/var/lib/vivobook-charge-limit/txn"
  echo "Not charging" >"$B/status"
  check "popup: 93% on AC with an 80% limit, not charging -> draining message" test "$(view 93)" = "ready persistent=true warning=- above=true"
  echo Charging >"$B/status"
  check "popup: still charging -> no draining message" test "$(view 93)" = "ready persistent=true warning=- above=false"
  touch "$SC_DIR/vivobook-charge-limit-resume.service.failed"
  check "popup: resume unit failed -> not persistent, warning" test "$(view)" = "ready persistent=false warning=warn.serviceFailed above=false"
  rm "$SC_DIR/vivobook-charge-limit-resume.service.failed"
  echo 100 >"$B/charge_control_end_threshold"
  check "popup: hardware reset vs saved 80 -> not persistent, mismatch warning" test "$(view)" = "ready persistent=false warning=warn.mismatch above=false"
  echo 80 >"$B/charge_control_end_threshold"
  printf 'LIMIT=abc\n' >"$R/etc/vivobook-charge-limit.conf"
  check "popup: invalid config" test "$(view)" = "configInvalid persistent=false warning=warn.configInvalid above=false"
  rm "$R/etc/vivobook-charge-limit.conf"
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
for u in $U1 $U2; do
  check "$u ExecStart uses the fixed helper path with --wait" \
    grep -qx "ExecStart=$P/vivobook-charge-limit-helper apply --wait" "$REPO/system/$u"
done
check "polkit exec.path matches the helper path" \
  grep -qF ">$P/vivobook-charge-limit-helper<" "$REPO/system/io.github.jorgesucre.vivobook-charge-limit.policy"
links_match() {  # install.sh's LINKS table == the units' WantedBy= lines
  local u t want got
  want=$(for u in $U1 $U2; do for t in $(sed -n 's/^WantedBy=//p' "$REPO/system/$u"); do
    echo "/etc/systemd/system/$t.wants/$u|/etc/systemd/system/$u"; done; done | sort)
  got=$(sed -n 's/^  "\(\$SYSD\/[^"]*\)"$/\1/p' "$INSTALL" | grep wants \
    | sed 's#\$SYSD#/etc/systemd/system#g; s#\$NAME#vivobook-charge-limit#g' | sort)
  [[ -n $want && $want == "$got" ]]
}
check "installer's enablement links match the units' [Install] sections" links_match
check "installer version matches manifest.json" \
  test "$(sed -n 's/^VERSION=//p' "$INSTALL")" = "$(python3 -c "import json; print(json.load(open('$REPO/manifest.json'))['version'])")"
check "installer has no systemctl enable/disable/mask/unmask (code, not comments)" \
  eval '! grep -vE "^[[:space:]]*#" "$INSTALL" | grep -qE "(sc|systemctl) (enable|disable|mask|unmask)"'
check "no generic unit, helper or config names left in the shipped backend" \
  eval '! grep -lE "(^|[^-])charge-limit(\.service|-resume\.service|\.conf)" "$REPO"/system/*.service "$REPO"/system/vivobook-charge-limit-helper "$REPO/bin/charge-limit"'
fixtures_listed() {
  local f
  while IFS= read -r f; do
    grep -qxF "$(sha256sum <"$REPO/tests/fixtures/legacy/$f" | cut -d' ' -f1)  /${f#*/}" "$REPO/system/legacy.sha256" || return 1
  done < <(cd "$REPO/tests/fixtures/legacy" && find . -type f ! -name README.md | sed 's#^\./##')
}
check "every legacy fixture is a listed released version" fixtures_listed
if git -C "$REPO" cat-file -e da4705116b59a7ae38b8fc45feff1cbfde5ac602 2>/dev/null; then
  check "system/legacy.sha256 matches the git history (tools/legacy-hashes.sh --check)" rc 0 "$REPO/tools/legacy-hashes.sh" --check
else
  echo "  skip legacy hash check (no git history)"
fi
check "polkit action id is io.github.jorgesucre.vivobook-charge-limit.set" \
  grep -q '<action id="io.github.jorgesucre.vivobook-charge-limit.set">' "$REPO/system/io.github.jorgesucre.vivobook-charge-limit.policy"
check "no org.omarchy polkit namespace in shipped polkit files" \
  eval '! grep -qF org.omarchy "$REPO"/system/*.policy "$REPO"/system/*.rules'
check "manifest id matches the README and setup hint" eval \
  'id=$(python3 -c "import json; print(json.load(open(\"$REPO/manifest.json\"))[\"id\"])"); test "$id" = io.github.jorgesucre.vivobook-charge-limit && grep -qF "plugins/$id/system/install.sh" "$REPO/i18n/en.json" && grep -qF "omarchy plugin enable $id" "$REPO/README.md"'
check "polkit default requires admin auth" grep -q '<allow_active>auth_admin_keep</allow_active>' "$REPO/system/io.github.jorgesucre.vivobook-charge-limit.policy"
check "units do not set ProtectKernelTunables" eval '! grep -q "^ProtectKernelTunables" "$REPO"/system/*.service'
for f in bin/charge-limit system/vivobook-charge-limit-helper system/install.sh system/uninstall.sh tests/run.sh tests/root-run.sh tests/root-tests.sh tools/build-panel.sh tools/legacy-hashes.sh; do
  check "bash -n $f" bash -n "$REPO/$f"
done
check "manifest and i18n are valid JSON" eval 'python3 -m json.tool "$REPO/manifest.json" >/dev/null && python3 -m json.tool "$REPO/i18n/en.json" >/dev/null'
if command -v shellcheck >/dev/null; then
  check "shellcheck" shellcheck -S warning "$REPO"/bin/charge-limit "$REPO"/system/*.sh "$REPO"/system/vivobook-charge-limit-helper "$REPO"/tools/*.sh
else
  echo "  skip shellcheck (not installed)"
fi
if command -v systemd-analyze >/dev/null; then
  V=$WORK/verify; DESTDIR=$V "$INSTALL" >/dev/null
  out=$(systemd-analyze verify --man=no --root="$V" "$V"/etc/systemd/system/vivobook-charge-limit*.service 2>&1)
  check "systemd-analyze verify (staged root) is clean" test -z "$out"
  for u in vivobook-charge-limit vivobook-charge-limit-resume; do
    score=$(systemd-analyze security --offline=yes --root="$V" "$u.service" 2>/dev/null | sed -n 's/.*exposure level for .*: \([0-9.]*\).*/\1/p')
    check "systemd-analyze security $u <= 5.0 (got ${score:-?})" awk -v s="${score:-99}" 'BEGIN { exit !(s <= 5.0) }'
  done
else
  echo "  skip systemd-analyze (not installed)"
fi

echo "root tests (uid 0 in an isolated user namespace + chroot; real chown/chmod; tests/root-run.sh)"
out=$("$REPO/tests/root-run.sh" 2>&1); r=$?
if grep -q "skip root tests" <<<"$out"; then
  echo "$out"
else
  grep -E "FAIL" <<<"$out" | sed 's/^/  /'
  check "$(tail -n 1 <<<"$out" | sed 's/^root: //')" test "$r" = 0
fi

echo
echo "$pass passed, $fail failed"
((fail == 0))
