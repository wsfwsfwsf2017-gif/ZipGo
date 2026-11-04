#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Scripts/version.sh
require_tag "${1:-}"
[[ "$(uname -m)" == arm64 ]]
./Scripts/verify-app.sh dist/ZipGo.app

name="ZipGo-$version-arm64"
stage="$(mktemp -d dist/.release.XXXXXX)"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/image" "$stage/assets"
/usr/bin/ditto dist/ZipGo.app "$stage/image/ZipGo.app"
ln -s /Applications "$stage/image/Applications"
/usr/bin/hdiutil create -volname ZipGo -srcfolder "$stage/image" -format UDZO -fs HFS+ "$stage/assets/$name.dmg"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent dist/ZipGo.app "$stage/assets/$name.zip"
(cd "$stage/assets" && /usr/bin/shasum -a 256 "$name.dmg" "$name.zip" > SHA256SUMS.txt)
./Scripts/verify-release.sh "$1" "$stage/assets"
mkdir -p dist/release
for asset in "$name.dmg" "$name.zip" SHA256SUMS.txt; do
    mv "$stage/assets/$asset" dist/release/
done
