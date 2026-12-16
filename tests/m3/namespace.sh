#!/usr/bin/env bash
# namespace.sh NEW_CASE_DIR BINARY|- COMMAND [ARGS...]
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
box=$1; binary=$2; shift 2
mkdir -m700 "$box"
mkdir -m700 "$box"/{bin,run,config,data,state,cache,tmp,home,project}
cp "$here/private-hc.sh" "$box/enter.sh"
cp "$here"/*.py "$box/"
cp -R "$here/messages" "$box/"
if [[ $binary != - ]]; then cp "$binary" "$box/bin/hanu"; fi
hc=${HANU_M3_HC:-/root/.local/bin/herdr-core}
if [[ -n ${HANU_M3_HC:-} || -f $hc ]]; then
    cp "$hc" "$box/bin/herdr-core"
    ln -s herdr-core "$box/bin/hc"
fi

# Resolve profile symlinks before masking /root. Always offer python3 to Bash tools.
python=$(command -v python3 || command -v python)
python=$(readlink -f "$python")
ln -s "$python" "$box/bin/python3"
ln -s python3 "$box/bin/python"
PRIVATE_SHELL=$(readlink -f "$(command -v bash)")
ip=$(readlink -f "$(command -v ip)")
PRIVATE_PATH="${PRIVATE_SHELL%/*}:${python%/*}:${ip%/*}:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/run/current-system/sw/bin"
HOST_PID_NS=$(readlink /proc/self/ns/pid)
HOST_NET_NS=$(readlink /proc/self/ns/net)
HOST_MNT_NS=$(readlink /proc/self/ns/mnt)
export PRIVATE_PATH PRIVATE_SHELL HOST_PID_NS HOST_NET_NS HOST_MNT_NS
opts=(-m -p -f -n --mount-proc --propagation private)
if [[ $(unshare --help 2>&1) == *--kill-child* ]]; then opts+=(--kill-child); fi
exec unshare "${opts[@]}" "$PRIVATE_SHELL" "$box/enter.sh" "$box" "$@"
