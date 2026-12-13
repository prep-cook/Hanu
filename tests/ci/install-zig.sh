#!/usr/bin/env bash
# Install into a dedicated directory, or validate a restored tool cache.
set -euo pipefail
[[ $# == 1 && -n $1 ]] || { echo "usage: $0 INSTALL_DIR" >&2; exit 2; }
dest=$1
version=0.17.1
case $(uname -s) in
    Linux)  os=linux; checksum=(sha256sum) ;;
    Darwin) os=macos; checksum=(shasum -a 256) ;;
    *) echo 'unsupported OS' >&2; exit 1 ;;
esac
case $(uname -m) in
    aarch64|arm64) arch=aarch64 ;;
    x86_64) arch=x86_64 ;;
    *) echo 'unsupported architecture' >&2; exit 1 ;;
esac
case $arch-$os in
    x86_64-linux)  sha=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a ;;
    aarch64-linux) sha=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795 ;;
    aarch64-macos) sha=75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d ;;
    x86_64-macos)  sha=9af07b20319fbd0c92ee46ad23e81d6a782b1aaea2cfb8dcbff35f1d2c7ddbb7 ;;
esac

if [[ ! -x $dest/zig ]]; then
    mkdir -p "$dest"
    [[ -z $(ls -A "$dest") ]] || { echo "incomplete Zig cache: $dest" >&2; exit 1; }
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/zig.XXXXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    url="https://ziglang.org/download/$version/zig-$arch-$os-$version.tar.xz"
    curl --proto '=https' --fail --location --retry 3 --output "$tmp/zig.tar.xz" "$url"
    (cd "$tmp"; printf '%s  zig.tar.xz\n' "$sha" | "${checksum[@]}" -c -)
    tar -xJf "$tmp/zig.tar.xz" -C "$dest" --strip-components=1
fi
actual=$("$dest/zig" version)
[[ $actual == "$version" ]] || { echo "expected Zig $version, got $actual" >&2; exit 1; }
echo "Zig $actual ($arch-$os): $dest"
