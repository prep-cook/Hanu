#!/usr/bin/env bash
# Install into a dedicated directory, or validate a restored tool cache.
set -euo pipefail
[[ $# == 1 && -n $1 ]] || { echo "usage: $0 INSTALL_DIR" >&2; exit 2; }
dest=${1%/}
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

verify() {
    [[ -f $1/zig && -x $1/zig && -f $1/lib/zig/std/std.zig ]] || {
        echo "incomplete Zig cache: $1 (need executable zig and lib/zig/std/std.zig)" >&2
        exit 1
    }
    local actual
    actual=$("$1/zig" version)
    [[ $actual == "$version" ]] || { echo "expected Zig $version, got $actual" >&2; exit 1; }
}

[[ -n $dest && ! -L $dest && ( ! -e $dest || -d $dest ) ]] || { echo "invalid Zig directory: $1" >&2; exit 1; }
entries=
if [[ -d $dest ]]; then entries=$(ls -A "$dest"); fi
if [[ -n $entries ]]; then
    verify "$dest"
else
    parent=$(dirname "$dest")
    mkdir -p "$parent"
    tmp=$(mktemp -d "$parent/.zig.XXXXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    stage=$tmp/tool
    mkdir "$stage"
    url="https://ziglang.org/download/$version/zig-$arch-$os-$version.tar.xz"
    curl --proto '=https' --fail --location --retry 3 --output "$tmp/zig.tar.xz" "$url"
    (cd "$tmp"; printf '%s  zig.tar.xz\n' "$sha" | "${checksum[@]}" -c -)
    tar -xJf "$tmp/zig.tar.xz" -C "$stage" --strip-components=1
    # Normalize distributions shipping lib/std rather than lib/zig/std.
    if [[ -f $stage/lib/std/std.zig && ! -e $stage/lib/zig ]]; then
        mv "$stage/lib" "$tmp/lib"
        mkdir "$stage/lib"
        mv "$tmp/lib" "$stage/lib/zig"
    fi
    verify "$stage"
    # POSIX rename replaces an empty directory but never nests under a racing install.
    python3 -IB -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$stage" "$dest"
fi
echo "Zig $version ($arch-$os): $dest"
