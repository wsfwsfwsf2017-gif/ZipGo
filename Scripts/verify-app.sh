#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/version.sh"
source "$(dirname "$0")/engine-version.sh"

app="${1:?请指定 ZipGo.app 路径}"
extension="$app/Contents/PlugIns/ZipGoFinderMenu.appex"
resources="$app/Contents/Resources"
for plist in "$app/Contents/Info.plist" "$extension/Contents/Info.plist"; do
    [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist")" == "$version" ]]
    [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$plist")" == "$build" ]]
    [[ "$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$plist")" == 14.0 ]]
done
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")" == local.zipgo.app ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIconFile' "$app/Contents/Info.plist")" == ZipGo.icns ]]
for binary in "$app/Contents/MacOS/ZipGo" "$app/Contents/Helpers/"{zipgo,7zz} "$extension/Contents/MacOS/ZipGoFinderMenu"; do
    [[ -x "$binary" && "$(/usr/bin/lipo -archs "$binary")" == arm64 ]]
done
/usr/bin/codesign --verify --deep --strict "$app"
/usr/bin/codesign -dv "$app" 2>&1 | /usr/bin/grep -Fx 'Signature=adhoc' >/dev/null
for resource in ZipGo.icns LICENSE ThirdPartyNotices.txt 7-Zip-License.txt 7-Zip-LGPL.txt "$source_archive"; do
    [[ -s "$resources/$resource" ]]
done
[[ -s "$extension/Contents/Resources/ZipGoMenu.png" ]]
cmp "$resources/ZipGo.icns" "$(dirname "$info_plist")/../Resources/ZipGo.icns"
cmp "$resources/LICENSE" "$(dirname "$info_plist")/../LICENSE"
printf '%s  %s\n' "$source_digest" \
    "$resources/$source_archive" | /usr/bin/shasum -a 256 -c -
cmp "$resources/ThirdPartyNotices.txt" "$(dirname "$info_plist")/../Resources/ThirdPartyNotices.txt"
"$app/Contents/Helpers/7zz" | /usr/bin/grep -F "7-Zip (z) $engine_version " >/dev/null
"$app/Contents/Helpers/zipgo" --help >/dev/null
printf 'ZipGo %s (%s) arm64: %s\n' "$version" "$build" "$app"
