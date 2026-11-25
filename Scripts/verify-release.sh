#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/version.sh
require_tag "${1:-}"

directory="${2:-dist/release}"
directory="$(cd "$directory" && pwd)"
name="ZipGo-$version-arm64"
(cd "$directory" && /usr/bin/shasum -a 256 "$name.dmg" "$name.zip") | cmp - "$directory/SHA256SUMS.txt"

stage="$(mktemp -d "${TMPDIR:-/tmp}/zipgo-verify.XXXXXX")"
mounted=false
cleanup() {
    if [[ "$mounted" == true ]]; then
        /usr/bin/hdiutil detach "$stage/dmg" >/dev/null || return
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
mkdir -p "$stage"/{dmg,zip}
/usr/bin/hdiutil verify "$directory/$name.dmg" >/dev/null
/usr/bin/hdiutil attach -readonly -nobrowse -mountpoint "$stage/dmg" "$directory/$name.dmg" >/dev/null
mounted=true
xcrun swiftc Sources/ZipGoShared/FinderRequest.swift FinderExtension/FinderMenu.swift \
    Tests/FinderVolumeCheck.swift -o "$stage/check-volume"
"$stage/check-volume" "$stage/dmg"
[[ "$(readlink "$stage/dmg/Applications")" == /Applications ]]
./Scripts/verify-app.sh "$stage/dmg/ZipGo.app"
/usr/bin/ditto -x -k "$directory/$name.zip" "$stage/zip"
./Scripts/verify-app.sh "$stage/zip/ZipGo.app"
/usr/bin/diff -qr "$stage/dmg/ZipGo.app" "$stage/zip/ZipGo.app"
