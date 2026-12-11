#!/usr/bin/env bash
set -euo pipefail
B=$(cd "$(dirname "$0")" && pwd);box=$1;shift
mkdir -m700 "$box"; mkdir -m700 "$box"/{bin,run,config,data,state,cache,tmp,home,project};cp /root/.local/bin/herdr-core "$box/bin/herdr-core";ln -s herdr-core "$box/bin/hc"
cp "$B/private-hc.sh" "$box/enter.sh";for s in "$B"/*.py; do test ! -f "$s" || cp "$s" "$box/"; done
if [[ $1 != - ]]; then cp "$1" "$box/bin/hanu"; fi;shift
export HOST_PID_NS=$(readlink /proc/self/ns/pid) HOST_NET_NS=$(readlink /proc/self/ns/net) HOST_MNT_NS=$(readlink /proc/self/ns/mnt)
# All helpers remain accessible with the host HOME masked.
export PRIVATE_PATH="$(dirname "$(readlink -f "$(command -v python)")"):$(dirname "$(readlink -f "$(command -v ip)")"):/run/current-system/sw/bin:/usr/bin:/bin"
exec unshare -m -p -f -n --mount-proc --propagation private bash "$box/enter.sh" "$box" "$@"
