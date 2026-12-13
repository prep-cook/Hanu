#!/usr/bin/env bash
# No host HC_*, HOME/XDG, key, dbus or systemd user bus survives exec.
set -euo pipefail
box=$1; shift
test -d "$box/home"
test "$(readlink /proc/self/ns/pid)" != "${HOST_PID_NS:?}"
test "$(readlink /proc/self/ns/net)" != "${HOST_NET_NS:?}"
test "$(readlink /proc/self/ns/mnt)" != "${HOST_MNT_NS:?}"
cd "$box"
mount --make-rprivate /
mount --bind . /tmp
cd /tmp
mount -t devpts -o newinstance,ptmxmode=0666,mode=620 devpts /dev/pts
if ! test -L /dev/ptmx; then mount --bind /dev/pts/ptmx /dev/ptmx; fi
for d in /root /run/user /run/dbus /run/systemd; do
    if test -d "$d"; then mount -t tmpfs -o mode=0700 tmpfs "$d"; fi
done
# The inherited sysfs mount still describes the host network namespace.
mount -t sysfs -o ro,nosuid,nodev,noexec sysfs /sys
ip link set lo up
exec env -i HOME=/tmp/home XDG_RUNTIME_DIR=/tmp/run XDG_CONFIG_HOME=/tmp/config \
    XDG_DATA_HOME=/tmp/data XDG_STATE_HOME=/tmp/state XDG_CACHE_HOME=/tmp/cache \
    TMPDIR=/tmp/tmp PATH="/tmp/bin:$PRIVATE_PATH" SHELL="$PRIVATE_SHELL" TERM=xterm-256color LANG=C.UTF-8 "$@"
