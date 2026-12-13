#!/usr/bin/env bash
# One offline case per container. The host checkout and HOME are never mounted.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
image=${HANU_M3_IMAGE:-docker.io/library/python@sha256:a01e48f10f90ac3ee65ef6937b9d7c831a3570c81b98d39a547ff09fb359de7f}
if [[ ${1:-} == ui.py || ${2:-} == ui.py || ${2:-} == */ui.py ]]; then
    echo 'ui.py requires the private hc namespace (tests/check.sh hc-ui)' >&2
    exit 2
fi
if [[ $# -lt 2 || ! -f $1 || ! -x $1 || ! $2 =~ ^[a-z0-9_]+\.py$ || $2 == fixture.py || ! -f $here/$2 ]]; then
    echo "usage: $0 BINARY SCRIPT.py [ARGS...]" >&2
    exit 2
fi
if ! docker image inspect "$image" >/dev/null; then
    echo "M3 needs a running Docker-compatible engine and preloaded $image; or set HANU_M3_RUNNER=namespace" >&2
    exit 1
fi
stage=$(mktemp -d "${TMPDIR:-/tmp}/hanu-m3.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
# With all caps dropped, container root cannot bypass a runner-owned 0700
# directory. Keep the parent private on the host and mount only its readable child.
input=$stage/input
mkdir -m755 "$input"
cp "$1" "$input/hanu"
cp "$here"/*.py "$input/"
chmod 755 "$input/hanu"
chmod 644 "$input"/*.py
shift
docker run --rm --pull=never --network=none --cap-drop=ALL --security-opt=no-new-privileges \
    --pids-limit=256 --memory=1g --tmpfs /root:mode=0700 --tmpfs /tmp:rw,exec,nosuid,nodev,mode=0700 \
    --mount "type=bind,src=$input,dst=/case,readonly" --entrypoint bash "$image" -euc '
        cd /tmp
        mkdir -m700 bin run config data state cache tmp home project
        cp /case/hanu bin/hanu
        cp /case/*.py .
        script=$1; shift
        exec env -i HOME=/tmp/home XDG_RUNTIME_DIR=/tmp/run XDG_CONFIG_HOME=/tmp/config \
            XDG_DATA_HOME=/tmp/data XDG_STATE_HOME=/tmp/state XDG_CACHE_HOME=/tmp/cache \
            TMPDIR=/tmp/tmp PATH="/tmp/bin:$PATH" SHELL="$(command -v bash)" TERM=xterm-256color LANG=C.UTF-8 \
            python3 -IB "/tmp/$script" "$@"
    ' m3 "$@"
