#!/usr/bin/env bash
# One offline case per container. The host checkout and HOME are never mounted.
set -euo pipefail
image=${HANU_M3_IMAGE-docker.io/library/python@sha256:a01e48f10f90ac3ee65ef6937b9d7c831a3570c81b98d39a547ff09fb359de7f}
[[ -n $image && $image != -* && ! $image =~ [[:space:]] ]] || {
    echo 'invalid HANU_M3_IMAGE: expected a nonempty image reference without whitespace or leading dash' >&2
    exit 2
}
if [[ $# == 1 && $1 == --print-image ]]; then printf '%s\n' "$image"; exit 0; fi
here=$(cd "$(dirname "$0")" && pwd)
if [[ ${1:-} == ui.py || ${2:-} == ui.py || ${2:-} == */ui.py ]]; then
    echo 'ui.py requires the private hc namespace (tests/check.sh hc-ui)' >&2
    exit 2
fi
if [[ $# -lt 2 || ! -f $1 || ! -x $1 || ! $2 =~ ^[a-z0-9_]+\.py$ || $2 == fixture.py || ! -f $here/$2 ]]; then
    echo "usage: $0 BINARY SCRIPT.py [ARGS...]" >&2
    exit 2
fi
if ! docker image inspect -- "$image" >/dev/null; then
    echo "M3 needs a running Docker-compatible engine and preloaded $image; or set HANU_M3_RUNNER=namespace" >&2
    exit 1
fi
stage=$(mktemp -d "${TMPDIR:-/tmp}/hanu-m3.XXXXXXXX")
run_pid=
cleanup() {
    local rc=$? cid i
    trap '' INT TERM
    if [[ -n $run_pid ]]; then
        # Cancellation can race the engine writing the cidfile.
        for ((i=0; i<50; i++)); do
            [[ ! -s $stage/cid ]] && kill -0 "$run_pid" 2>/dev/null || break
            sleep .05
        done
        if cid=$(cat "$stage/cid" 2>/dev/null) && [[ -n $cid ]]; then
            docker rm -f "$cid" >/dev/null 2>&1 || :
        fi
        kill "$run_pid" 2>/dev/null || :
        wait "$run_pid" 2>/dev/null || :
    fi
    rm -rf "$stage"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
stage=$(cd "$stage" && pwd -P)
# With all caps dropped, container root cannot bypass a runner-owned 0700
# directory. Keep the parent private on the host and mount only its readable child.
input=$stage/input
mkdir -m755 "$input"
cp "$1" "$input/hanu"
cp "$here"/*.py "$input/"
chmod 755 "$input/hanu"
chmod 644 "$input"/*.py
# The pinned Python image lacks Git. Use the host Git with its own loader
# and libraries so the test does not depend on the image's glibc version.
if [[ $2 == w5_limits.py ]]; then
    git=$(command -v git)
    mkdir -m755 "$input/git-lib"
    cp "$git" "$input/git-lib/git"
    while read -r lib; do
        cp -L "$lib" "$input/git-lib/"
        if [[ ${lib##*/} == ld-* ]]; then loader=${lib##*/}; fi
    done < <(ldd "$git" | awk '$2 == "=>" && $3 ~ /^\// {print $3} $1 ~ /^\// {print $1}')
    printf '#!/bin/sh\nexec /case/git-lib/%s --library-path /case/git-lib /case/git-lib/git "$@"\n' "$loader" > "$input/git"
    chmod 755 "$input/git" "$input/git-lib/"*
fi
shift
docker run --rm --cidfile "$stage/cid" --stop-timeout=1 --pull=never \
    --network=none --cap-drop=ALL --security-opt=no-new-privileges \
    --pids-limit=256 --memory=1g --tmpfs /root:mode=0700 --tmpfs /tmp:rw,exec,nosuid,nodev,mode=0700 \
    --mount "type=bind,src=$input,dst=/case,readonly" --entrypoint bash -- "$image" -euc '
        cd /tmp
        mkdir -m700 bin run config data state cache tmp home project
        cp /case/hanu bin/hanu
        if [[ -f /case/git ]]; then cp /case/git /tmp/bin/git; fi
        cp /case/*.py .
        script=$1; shift
        exec env -i HOME=/tmp/home XDG_RUNTIME_DIR=/tmp/run XDG_CONFIG_HOME=/tmp/config \
            XDG_DATA_HOME=/tmp/data XDG_STATE_HOME=/tmp/state XDG_CACHE_HOME=/tmp/cache \
            TMPDIR=/tmp/tmp PATH="/tmp/bin:$PATH" SHELL="$(command -v bash)" TERM=xterm-256color LANG=C.UTF-8 \
            python3 -IB "/tmp/$script" "$@"
    ' m3 "$@" &
run_pid=$!
rc=0
wait "$run_pid" || rc=$?
run_pid=
exit "$rc"
