#!/usr/bin/env bash
# After fetching packages, run from the repository root. Add --smoke on a native host.
set -euo pipefail
cd "$(dirname "$0")/../.."
case ${1:-} in
    x86_64-linux|aarch64-linux) target=$1-musl ;;
    aarch64-macos) target=$1 ;;
    *) echo "usage: $0 {x86_64-linux|aarch64-linux|aarch64-macos} [--smoke]" >&2; exit 2 ;;
esac
version=$(sed -n 's/^ *\.version = "\([^"]*\)",$/\1/p' build.zig.zon)
archive="zig-out/release/hanu-${version:?}-$1.tar.gz"
zig build --system "${HANU_ZIG_PKG_DIR:-$PWD/zig-pkg}" -p "$PWD/zig-out/$1" \
    -Dtarget="$target" -Doptimize=ReleaseSafe
mkdir -p zig-out/release
COPYFILE_DISABLE=1 tar -czf "$archive" LICENSE THIRD_PARTY_LICENSES README.md -C "zig-out/$1/bin" hanu

if [[ ${2:-} == --smoke ]]; then
    expected="hanu $version"
    if [[ $version == *-* ]]; then expected+="+$(git rev-parse --short HEAD)"; fi
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    tar -xzf "$archive" -C "$work"
    mkdir "$work/home"
    cd "$work"
    actual=$(env -i HOME="$work/home" PATH="$PATH" ./hanu --version)
    echo "$actual"
    [[ $actual == "$expected" ]] || { echo "expected $expected, got $actual" >&2; exit 1; }
    if [[ $target == *-musl ]]; then file ./hanu | grep -F 'statically linked'; fi
    echo '{"control":"/clear"}' | env -i HOME="$work/home" PATH="$PATH" HANU_API_KEY=fixture-only \
        ./hanu --json-events | grep -F '"action":"clear"'
fi
