#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

source Scripts/engine-version.sh
engine=".build/7zz-${engine_version}"
base="https://github.com/ip7z/7zip/releases/download/${engine_version}"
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

fetch "$engine_archive" "$engine_digest"
fetch "$source_archive" "$source_digest"
/usr/bin/tar -xJf "$engine/$engine_archive" -C "$stage" 7zz License.txt
/usr/bin/tar -xJf "$engine/$source_archive" -C "$stage" DOC/copying.txt
if [[ "$(/usr/bin/lipo -archs "$stage/7zz")" = arm64 ]]; then
    mv "$stage/7zz" "$stage/7zz-arm64"
else
    /usr/bin/lipo -thin arm64 "$stage/7zz" -output "$stage/7zz-arm64"
fi
chmod 755 "$stage/7zz-arm64"
mv "$stage/7zz-arm64" "$engine/7zz"
mv "$stage/License.txt" "$engine/License.txt"
mv "$stage/DOC/copying.txt" "$engine/LGPL.txt"
printf '%s/%s\n' "$PWD" "$engine"
