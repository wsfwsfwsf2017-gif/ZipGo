#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

version=26.05
engine=".build/7zz-${version}"
base="https://github.com/ip7z/7zip/releases/download/${version}"
mkdir -p "$engine"
stage="$(mktemp -d "$engine/.prepare.XXXXXX")"
trap 'rm -rf "$stage"' EXIT

fetch() {
    local name="$1" digest="$2" path="$engine/$1"
    if [[ ! -f "$path" ]]; then
        /usr/bin/curl --fail --silent --show-error --location --retry 2 "$base/$name" -o "$stage/$name"
        printf '%s  %s\n' "$digest" "$stage/$name" | /usr/bin/shasum -a 256 -c - >&2
        mv "$stage/$name" "$path"
    fi
    printf '%s  %s\n' "$digest" "$path" | /usr/bin/shasum -a 256 -c - >&2
}

fetch 7z2605-mac.tar.xz 12ef6830317743cfd3f0ab1724bde43fcc270d8b6d8564f8c12c2a2b7f993570
fetch 7z2605-src.tar.xz 0b6080b8c3e7a579161d2d495224c0e51c467576cb4c7048b0ab485ef44cc22e
/usr/bin/tar -xJf "$engine/7z2605-mac.tar.xz" -C "$stage" 7zz License.txt
/usr/bin/tar -xJf "$engine/7z2605-src.tar.xz" -C "$stage" DOC/copying.txt
/usr/bin/lipo -thin arm64 "$stage/7zz" -output "$stage/7zz-arm64"
chmod 755 "$stage/7zz-arm64"
mv "$stage/7zz-arm64" "$engine/7zz"
mv "$stage/License.txt" "$engine/License.txt"
mv "$stage/DOC/copying.txt" "$engine/LGPL.txt"
printf '%s/%s\n' "$PWD" "$engine"
