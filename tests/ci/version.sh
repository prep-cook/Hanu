#!/usr/bin/env bash
# An empty commit moves the branch without changing HEAD's symbolic ref or any source.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/hanu-version.XXXXXXXX")
work=$(cd "$work" && pwd -P)
trap 'rm -rf "$work"' EXIT
export HOME="$work"
git clone -q . "$work/repo"
cd "$work/repo"
git switch -qC version-check
mkdir "$work/empty"
export ZIG_LOCAL_CACHE_DIR="$work/cache"
release=$(sed -n 's/^ *\.version = "\([^"]*\)",$/\1/p' build.zig.zon)

check_version() {
    zig build -Dtui=false --system "$work/empty" -p "$work/out"
    expected="hanu $release"
    if [[ $release == *-* ]]; then
        expected+="+$(git rev-parse --short HEAD)"
    fi
    actual=$("$work/out/bin/hanu" --version)
    [[ $actual == "$expected" ]] || { echo "expected $expected, got $actual" >&2; exit 1; }
}

check_version
git -c user.name=Test -c user.email=test@example.org commit -q --allow-empty -m 'test(build): move HEAD'
check_version
