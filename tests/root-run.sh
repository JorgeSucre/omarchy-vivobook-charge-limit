#!/bin/bash
# Runs tests/root-tests.sh as uid 0, with real chown/chmod and the installer
# in its real (non-test) mode, fully isolated from the host:
#   - a user namespace: uid 0 inside is your user outside, and uids 1..65535
#     inside are your /etc/subuid range, so chown to other owners really works;
#   - a private mount namespace and a chroot whose /etc, /var/lib, /sys, /tmp
#     are fresh directories and whose /usr/local and /usr/share/polkit-1 are
#     empty tmpfs mounts. The host /usr is visible but not writable (its files
#     belong to the real root, which is not mapped). systemctl runs offline,
#     as it does in any chroot; daemon-reload is only logged.
# Nothing on the host is written except the temporary directory, which is
# removed at the end. Run as a normal user:  tests/root-run.sh
set -u
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

if [[ ${1:-} != --inside ]]; then
  [[ $EUID -ne 0 ]] || { echo "Run as a normal user; this makes its own isolated root." >&2; exit 1; }
  if ! command -v unshare >/dev/null || ! command -v newuidmap >/dev/null \
     || ! grep -q "^$(id -un):" /etc/subuid /etc/subgid 2>/dev/null; then
    echo "  skip root tests (needs unshare, newuidmap/newgidmap and a /etc/subuid + /etc/subgid range)"
    exit 0
  fi
  T=$(mktemp -d "${TMPDIR:-/tmp}/vcl-root.XXXXXX") || exit 1
  unshare --map-root-user --map-auto --mount --fork /bin/bash "${BASH_SOURCE[0]}" --inside "$T" "$REPO"
  rc=$?
  rm -rf -- "$T"
  exit "$rc"
fi

# ---------- Inside the namespace (uid 0 there), before the chroot ----------
T=$2 REPO=$3
set -e
mount --make-rprivate /
# /usr, /usr/share, /var and /etc are our own directories (root-owned here), so
# the installer's parent-directory checks see a normal root-owned layout. Only
# the host's /usr/bin and /usr/lib (programs and libraries) are bound in.
mkdir -p "$T"/{proc,dev,etc,var/lib,root,tmp,src,testbin,sys/class/power_supply} \
  "$T"/usr/{bin,lib,local,share/polkit-1}
chmod 755 "$T" "$T"/usr "$T"/usr/share "$T"/var "$T"/var/lib "$T"/etc
mount --rbind /usr/bin "$T/usr/bin"
mount --rbind /usr/lib "$T/usr/lib"
ln -s lib "$T/usr/lib64"; ln -s bin "$T/usr/sbin"
mount -t tmpfs -o mode=755 tmpfs "$T/usr/local"
mount -t tmpfs -o mode=755 tmpfs "$T/usr/share/polkit-1"
mount --rbind /proc "$T/proc"
mount --rbind /dev "$T/dev"
ln -s usr/bin "$T/bin"; ln -s usr/bin "$T/sbin"; ln -s usr/lib "$T/lib"; ln -s usr/lib "$T/lib64"
chmod 1777 "$T/tmp"
printf 'root:x:0:0::/root:/bin/bash\nalice:x:1000:1000::/:/usr/bin/nologin\nnobody:x:65534:65534::/:/usr/bin/nologin\n' >"$T/etc/passwd"
printf 'root:x:0:\nwheel:x:998:\nalice:x:1000:\nnobody:x:65534:\n' >"$T/etc/group"
: >"$T/etc/.vcl-test-root"
(cd "$REPO" && tar --exclude=.git -cf - .) | tar -C "$T/src" -xf -
cat >"$T/testbin/systemctl" <<'EOF'
#!/bin/bash
# In the chroot, unit-file queries go to the real systemctl (offline in a
# chroot). daemon-reload is logged, or fails if /tmp/fail-reload exists.
if [[ ${1:-} == daemon-reload ]]; then
  echo daemon-reload >>/tmp/systemctl.log
  [[ -e /tmp/fail-reload ]] && exit 1
  exit 0
fi
exec /usr/bin/systemctl "$@"
EOF
chmod 755 "$T/testbin/systemctl"
set +e
chroot "$T" /usr/bin/env -i PATH=/testbin:/usr/bin HOME=/root LC_ALL=C /bin/bash /src/tests/root-tests.sh
rc=$?
# Empty the trees we own here so the caller can delete them; the mounts go
# away with this namespace.
chroot "$T" /bin/bash -c '[[ -e /etc/.vcl-test-root ]] && rm -rf /etc/* /etc/.[!.]* /var/lib /var/lib/.[!.]* /sys /tmp/* /opt /src /testbin /root' 2>/dev/null
exit "$rc"
