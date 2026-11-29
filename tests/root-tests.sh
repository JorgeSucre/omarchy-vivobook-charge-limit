#!/bin/bash
# Root-only installer tests: real uid 0, real chown/chmod, the installer in its
# real (system) mode with real paths. Only run by tests/root-run.sh, inside its
# isolated chroot; it refuses to run anywhere else.
set -u
[[ $EUID -eq 0 && -e /etc/.vcl-test-root ]] || { echo "Only for tests/root-run.sh." >&2; exit 1; }
for m in /usr/local /usr/share/polkit-1; do
  [[ $(stat -f -c %T "$m") == tmpfs ]] || { echo "$m is not an isolated tmpfs; refusing." >&2; exit 1; }
done

INSTALL=/src/system/install.sh
P=/usr/local/libexec/vivobook-charge-limit
E=/etc/systemd/system
U1=vivobook-charge-limit.service U2=vivobook-charge-limit-resume.service
SD=/var/lib/vivobook-charge-limit SN=/var/lib/.vivobook-charge-limit.new SO=/var/lib/.vivobook-charge-limit.old
STATE=$SD/install-state
POL=/usr/share/polkit-1/actions/io.github.jorgesucre.vivobook-charge-limit.policy
CONF=/etc/vivobook-charge-limit.conf
B=/sys/class/power_supply/BAT0
FX=/src/tests/fixtures/legacy

pass=0 fail=0
ok() { pass=$((pass + 1)); printf '  ok   %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '  FAIL %s\n' "$1"; }
check() { local name=$1; shift; if "$@"; then ok "$name"; else no "$name"; fi; }
rc() { local want=$1; shift; "$@" >/dev/null 2>&1; [[ $? -eq $want ]]; }

fresh() {
  rm -rf /etc/systemd /etc/polkit-1 /etc/vivobook-charge-limit.conf /etc/charge-limit.conf /opt /tmp/fail-reload /tmp/new \
    /var/lib/vivobook-charge-limit /var/lib/.vivobook-charge-limit.new /var/lib/.vivobook-charge-limit.old \
    /usr/local/* /usr/share/polkit-1/* /sys/class/power_supply/*
  mkdir -p "$B"; echo Battery >"$B/type"; echo 100 >"$B/charge_control_end_threshold"; echo 72 >"$B/capacity"
}
# Every path of the trees the installer may touch, with type, mode, owner,
# group and link target, plus file checksums.
TREES=(/etc /var/lib /usr/local /usr/share/polkit-1 /opt)
snap() {
  local t
  for t in "${TREES[@]}"; do [[ -e $t ]] && find "$t" -printf '%p %y %m %U %G %l\n'; done | sort
  for t in "${TREES[@]}"; do [[ -e $t ]] && find "$t" -type f -print0; done | sort -z | xargs -0 -r sha256sum
}
thr() { cat "$B/charge_control_end_threshold"; }
I() { /bin/bash "$INSTALL" "$@"; }
U() { "$P/uninstall.sh" "$@"; }
owner_of() { stat -c '%u:%g %a' -- "$1"; }
refused() {  # name args...: exit 3, tree identical (incl. owners), threshold untouched
  local name=$1 before
  shift
  before=$(snap)
  check "$name -> refused (3)" rc 3 I "$@"
  check "  ...every path identical (content, type, mode, owner, group)" test "$(snap)" = "$before"
  check "  ...threshold untouched" test "$(thr)" = 100
}
# A change to an installed file must stop upgrade and uninstall with nothing
# changed; --keep-modified then keeps that file exactly as it is.
modified() {  # name path mutation
  local name=$1 path=$2 before meta
  fresh; I >/dev/null 2>&1
  eval "$3"
  meta=$(stat -c '%F %u:%g %a %s' -- "$path" 2>/dev/null)
  before=$(snap)
  check "$name: upgrade refused (3)" rc 3 I
  check "  ...identical" test "$(snap)" = "$before"
  check "$name: uninstall refused (3)" rc 3 U
  check "  ...identical, limit still 80" eval 'test "$(snap)" = "$before" && test "$(thr)" = 80'
  # A changed helper is never run as root, so the threshold cannot be reset:
  # uninstall then says so and exits 1 (L2). Any other change: exit 0, reset.
  if [[ $path == */vivobook-charge-limit-helper ]]; then
    check "$name: uninstall --keep-modified -> 1 (limit not reset, and it says so)" \
      eval 'out=$(U --keep-modified 2>&1); test $? = 1 && grep -q "NOT reset to 100%" <<<"$out" && ! grep -qx "Charge limit removed." <<<"$out" && test "$(thr)" = 80'
  else
    check "$name: uninstall --keep-modified" rc 0 U --keep-modified
  fi
  check "  ...that path kept exactly (type, owner, mode, size)" test "$(stat -c '%F %u:%g %a %s' -- "$path" 2>/dev/null)" = "$meta"
  check "  ...install record gone" test ! -e "$STATE"
}

echo "root: install as uid 0 in system mode"
fresh; base=$(snap)
check "install succeeds" rc 0 I
for f in "$P/vivobook-charge-limit-helper" "$P/install.sh" "$P/uninstall.sh" "$E/$U1" "$E/$U2" "$POL" "$CONF" "$STATE" "$SD/owner"; do
  check "$f owned by root:root" test "$(stat -c %u:%g "$f")" = 0:0
done
check "created directories owned by root, 755" eval '[[ $(owner_of "$P") == "0:0 755" && $(owner_of "$SD") == "0:0 755" ]]'
check "record stores owner 0 0 for every file" eval '! grep "^file" "$STATE" | awk -F"\t" "\$5 != 0 || \$6 != 0" | grep -q .'
check "limit applied by the real helper (80)" test "$(thr)" = 80
chown 1000 "$CONF"
check "the helper refuses a config not owned by root (6)" rc 6 "$P/vivobook-charge-limit-helper" apply
chown 0 "$CONF"
chmod 666 "$CONF"
check "the helper refuses a world-writable config (6)" rc 6 "$P/vivobook-charge-limit-helper" apply
chmod 644 "$CONF"
installed=$(snap)
check "reinstall changes nothing (owners included)" eval 'I >/dev/null 2>&1 && test "$(snap)" = "$installed"'
check "uninstall" rc 0 U
check "  ...every path back as before (owners included)" test "$(snap)" = "$base"
check "  ...threshold 100" test "$(thr)" = 100

echo "root: owner, group and mode changes after installation"
modified "helper chown alice" "$P/vivobook-charge-limit-helper" 'chown 1000 "$P/vivobook-charge-limit-helper"'
modified "unit chgrp alice" "$E/$U1" 'chgrp 1000 "$E/$U1"'
modified "policy chmod 600" "$POL" 'chmod 600 "$POL"'
modified "helper chmod 4755 (setuid)" "$P/vivobook-charge-limit-helper" 'chmod 4755 "$P/vivobook-charge-limit-helper"'
modified "uninstaller chown root:alice" "$P/uninstall.sh" 'chown 0:1000 "$P/uninstall.sh"'

echo "root: files replaced by symlinks and symlinks by files"
modified "helper -> symlink to an identical copy" "$P/vivobook-charge-limit-helper" \
  'mkdir -p /opt; cp -a "$P/vivobook-charge-limit-helper" /opt/h; ln -sfn /opt/h "$P/vivobook-charge-limit-helper"'
modified "unit -> symlink to an identical copy" "$E/$U2" 'mkdir -p /opt; cp -a "$E/$U2" /opt/u; ln -sfn /opt/u "$E/$U2"'
modified "unit -> mask (/dev/null)" "$E/$U1" 'ln -sfn /dev/null "$E/$U1"'
modified "enablement link -> regular file" "$E/multi-user.target.wants/$U1" \
  'rm "$E/multi-user.target.wants/$U1"; cp "$E/$U1" "$E/multi-user.target.wants/$U1"'
modified "enablement link -> another target" "$E/suspend.target.wants/$U2" 'ln -sfn /opt/x "$E/suspend.target.wants/$U2"'

echo "root: the install record and the state directory"
st_refused() {  # name mutation: upgrade and uninstall refuse, nothing changes
  local before
  fresh; I >/dev/null 2>&1; eval "$2"; before=$(snap)
  check "$1: upgrade refused (3)" rc 3 I
  check "$1: uninstall refused (3)" rc 3 U
  check "  ...identical" test "$(snap)" = "$before"
}
st_refused "record chmod 666" 'chmod 666 "$STATE"'
st_refused "record chown alice" 'chown 1000 "$STATE"'
st_refused "owner file chown alice" 'chown 1000 "$SD/owner"'
st_refused "owner file -> symlink" 'cp -a "$SD/owner" /tmp/o; ln -sfn /tmp/o "$SD/owner"'
st_refused "state directory chmod 777" 'chmod 777 "$SD"'
st_refused "state directory chown alice" 'chown 1000 "$SD"'
st_refused "extra file in the state directory" 'echo x >"$SD/notes"'

echo "root: state directories that already exist"
owner_file() { printf 'vivobook-charge-limit state directory %s' 0f6c1e2a-3b4d-4e5f-8a9b-0c1d2e3f4a5b >"$1/owner"; chmod 644 "$1/owner"; }
fresh; mkdir -m 755 "$SD"
refused "empty root-owned state directory"
fresh; mkdir -m 755 "$SD"; owner_file "$SD"; printf 'format\t1\nid\t0f6c1e2a-3b4d-4e5f-8a9b-0c1d2e3f4a5b\n' >"$SD/install-state"; chown -R 1000:1000 "$SD"
refused "state directory with a consistent owner file and record, owned by alice"
fresh; mkdir -m 755 "$SD"; owner_file "$SD"; printf 'format\t1\nid\t0f6c1e2a-3b4d-4e5f-8a9b-0c1d2e3f4a5b\n' >"$SD/install-state"; chmod 600 "$SD/install-state"
refused "root-owned state directory whose record has mode 600"
fresh; mkdir -m 755 "$SN"
refused "empty root-owned .new"
fresh; mkdir -m 755 "$SN"; owner_file "$SN"; chown -R 1000:1000 "$SN"
refused ".new with an owner file, owned by alice"
fresh; mkdir -m 755 "$SO"; owner_file "$SO"; echo keep >"$SO/data"; chown 1000:1000 "$SO/data"; chmod 600 "$SO/data"
refused ".old with an alice-owned file we never put there"
check "  ...that file intact (alice, 600, content)" eval '[[ $(owner_of "$SO/data") == "1000:1000 600" && $(cat "$SO/data") == keep ]]'
fresh; mkdir -m 777 "$SO"; owner_file "$SO"
refused ".old with mode 777"
fresh; mkdir -m 755 "$SN"; owner_file "$SN"
check "a root-owned .new leftover exactly as the installer leaves it is cleaned up" eval 'I >/dev/null 2>&1 && test ! -e "$SN" && test -f "$STATE"'

echo "root: resources of others stay exactly as they were"
unit_text() { printf '[Unit]\nDescription=other\n[Service]\nExecStart=/opt/x\n[Install]\nWantedBy=multi-user.target\n'; }
fresh; mkdir -p "$E"; unit_text >"$E/$U1"; chown 1000:1000 "$E/$U1"; chmod 600 "$E/$U1"
refused "alice's unit with our name (600)"
fresh; mkdir -p "$E"; ln -s /dev/null "$E/$U2"; chown -h 1000:1000 "$E/$U2"
refused "alice-owned mask with our name"
fresh; printf 'LIMIT=70\n' >"$CONF"; chown 1000:1000 "$CONF"; chmod 600 "$CONF"
refused "alice's file at our config path"
fresh; mkdir -p "$P"; chown 1000:1000 "$P"
refused "alice-owned directory at our libexec path"
fresh; mkdir -p /usr/local/libexec; chown 1000:1000 /usr/local/libexec; chmod 750 /usr/local/libexec
refused "alice-owned parent of the helper directory (she could swap the root helper)"
fresh; mkdir -p /usr/local/libexec; chmod 775 /usr/local/libexec
refused "group-writable parent of the helper directory"
fresh; mkdir -p "$E"; chmod 777 "$E"
refused "world-writable /etc/systemd/system"
fresh; mkdir -p /usr/local/libexec; chown 0:1000 /usr/local/libexec; chmod 755 /usr/local/libexec
check "a root-owned parent with another group, not group-writable, is fine" rc 0 I
check "  ...left as it was, also after uninstall" eval 'U >/dev/null 2>&1 && test "$(owner_of /usr/local/libexec)" = "0:1000 755"'
fresh; I >/dev/null 2>&1; chown 1000 "$P"; before=$(snap)
check "helper directory chown alice after install: upgrade refused (3)" rc 3 I
check "  ...identical" test "$(snap)" = "$before"
fresh; I >/dev/null 2>&1; mkdir -p "$E/$U1.d"; printf '[Service]\nNice=5\n' >"$E/$U1.d/a.conf"; chown -R 1000:1000 "$E/$U1.d"; chmod 640 "$E/$U1.d/a.conf"
check "an alice-owned drop-in added later survives uninstall unchanged" \
  eval 'U >/dev/null 2>&1 && [[ $(owner_of "$E/$U1.d/a.conf") == "1000:1000 640" && $(cat "$E/$U1.d/a.conf") == *Nice=5* ]]'
fresh; I >/dev/null 2>&1; echo mine >"$P/notes"; chown 1000:1000 "$P/notes"
check "an alice-owned file added to our directory survives uninstall, with the directory" \
  eval 'U >/dev/null 2>&1 && [[ $(owner_of "$P/notes") == "1000:1000 644" && -d $P ]]'

echo "root: final audit fixes (I6, L1)"
for w in multi-user suspend hybrid-sleep; do
  fresh; mkdir -p "$E/$w.target.wants"; chown 1000:1000 "$E/$w.target.wants"
  refused "I6 alice-owned $E/$w.target.wants (she could swap our enablement link)"
done
fresh; mkdir -p "$E/suspend.target.wants"; chmod 777 "$E/suspend.target.wants"
refused "I6 world-writable $E/suspend.target.wants"
fresh; mkdir -p "$E/suspend.target.wants"; chown 0:1000 "$E/suspend.target.wants"; chmod 755 "$E/suspend.target.wants"
check "I6 a root-owned, not group-writable .wants directory with another group is fine" rc 0 I
fresh; I >/dev/null 2>&1; chown 1000 "$E/multi-user.target.wants"; before=$(snap)
check "I6 .wants directory chown alice after install: upgrade refused (3)" rc 3 I
check "  ...identical" test "$(snap)" = "$before"
fresh; I >/dev/null 2>&1; mkdir -p /etc/polkit-1/rules.d
cp /src/system/50-io.github.jorgesucre.vivobook-charge-limit.rules /etc/polkit-1/rules.d/; chmod 644 /etc/polkit-1/rules.d/*; before=$(snap)
check "L1 upgrade with a root-owned, released, unrecorded rule: refused (3)" rc 3 I
check "  ...rule kept, identical" test "$(snap)" = "$before"

echo "root: rollback restores owners and modes"
fresh; before=$(snap); touch /tmp/fail-reload
check "install with a failing daemon-reload -> 1" rc 1 I
check "  ...every path identical" test "$(snap)" = "$before"
fresh; I >/dev/null 2>&1; "$P/vivobook-charge-limit-helper" set 70 >/dev/null 2>&1
cp -a /src/system /tmp/new; echo '# newer' >>/tmp/new/vivobook-charge-limit-helper; sed -i 's/^VERSION=.*/VERSION=1.1.1/' /tmp/new/install.sh
before=$(snap); touch /tmp/fail-reload
check "upgrade with a failing daemon-reload -> 1" rc 1 /bin/bash /tmp/new/install.sh
check "  ...every file restored with its owner and mode" test "$(snap)" = "$before"
check "  ...limit still 70" test "$(thr)" = 70
rm -f /tmp/fail-reload
check "the same upgrade then succeeds" rc 0 /bin/bash /tmp/new/install.sh
check "  ...new helper root-owned 755" test "$(owner_of "$P/vivobook-charge-limit-helper")" = "0:0 755"

echo "root: migration from earlier releases"
legacy() {
  local f
  while IFS= read -r f; do
    f=${f#.}; mkdir -p "$(dirname "$f")"; cp "$FX/$1$f" "$f"; chown 0:0 "$f"
    case $f in */libexec/*) chmod 755 "$f" ;; *) chmod 644 "$f" ;; esac
  done < <(cd "$FX/$1" && find . -type f)
  mkdir -p "$E/multi-user.target.wants" "$E/suspend.target.wants"
  ln -s /etc/systemd/system/charge-limit.service "$E/multi-user.target.wants/charge-limit.service"
  ln -s /etc/systemd/system/charge-limit-resume.service "$E/suspend.target.wants/charge-limit-resume.service"
  printf '# Battery charge limit. Managed by charge-limit; applied at boot and after resume.\nENABLED=yes\nLIMIT=60\n' >/etc/charge-limit.conf
}
fresh; legacy assem
check "root-owned assem backend migrates with --migrate" rc 0 I --migrate
check "  ...setting carried over (60), files root-owned" eval '[[ $(thr) == 60 && $(stat -c %u:%g "$CONF") == 0:0 ]] && ! ls /etc/charge-limit.conf "$E"/charge-limit* >/dev/null 2>&1'
fresh; legacy v1.0.0; mkdir -p "$E/foo\x2dbar.target.wants"; ln -s /etc/systemd/system/charge-limit.service "$E/foo\x2dbar.target.wants/charge-limit.service"; before=$(snap); touch /tmp/fail-reload
check "R1 migration with an old link in an escaped target, failing at daemon-reload -> 1" rc 1 I --migrate
check "  ...old backend restored exactly (owners included), no journal" eval 'test "$(snap)" = "$before" && test ! -e "$SD/txn"'
rm -f /tmp/fail-reload
check "  ...then the same migration succeeds and removes that link" eval 'I --migrate >/dev/null 2>&1 && test ! -e "$E/foo\x2dbar.target.wants/charge-limit.service"'
fresh; legacy v1.0.0; chown 1000 /usr/local/libexec/charge-limit/charge-limit-helper
refused "old helper owned by alice" --migrate
fresh; legacy v1.0.0; chmod 664 "$E/charge-limit.service"
refused "old unit with mode 664" --migrate
fresh; legacy assem; chown 1000 /etc/charge-limit.conf
refused "old config owned by alice" --migrate

fresh
echo
echo "root: $pass passed, $fail failed"
((fail == 0))
