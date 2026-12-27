#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

source Scripts/version.sh
source Scripts/engine-version.sh
[[ "$(uname -m)" == arm64 ]]
engine="$(./Scripts/prepare-7zip.sh)"

swift build -c release --product ZipGo
swift build -c release --product ZipGoCLI
bin="$(swift build -c release --show-bin-path)"
app="dist/ZipGo.app"
mkdir -p dist
stage="$(mktemp -d dist/.zipgo-build.XXXXXX)"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/ZipGo.app"
extension="$bundle/Contents/PlugIns/ZipGoFinderMenu.appex"
mkdir -p "$bundle/Contents/"{MacOS,Helpers,Resources} "$extension/Contents/"{MacOS,Resources}
install -m 755 "$bin/ZipGo" "$bundle/Contents/MacOS/ZipGo"
install -m 755 "$bin/ZipGoCLI" "$bundle/Contents/Helpers/zipgo"
install -m 755 "$engine/7zz" "$bundle/Contents/Helpers/7zz"
install -m 644 LICENSE "$bundle/Contents/Resources/LICENSE"
install -m 644 Resources/ThirdPartyNotices.txt "$bundle/Contents/Resources/ThirdPartyNotices.txt"
install -m 644 "$engine/License.txt" "$bundle/Contents/Resources/7-Zip-License.txt"
install -m 644 "$engine/LGPL.txt" "$bundle/Contents/Resources/7-Zip-LGPL.txt"
install -m 644 "$engine/$source_archive" "$bundle/Contents/Resources/$source_archive"
install -m 644 Resources/ZipGo.icns "$bundle/Contents/Resources/ZipGo.icns"
/usr/bin/iconutil -c iconset Resources/ZipGo.icns -o "$stage/ZipGo.iconset"
install -m 644 "$stage/ZipGo.iconset/icon_16x16@2x.png" "$extension/Contents/Resources/ZipGoMenu.png"
install -m 644 Scripts/Info.plist "$bundle/Contents/Info.plist"
install -m 644 FinderExtension/Info.plist "$extension/Contents/Info.plist"

/usr/bin/plutil -insert CFBundleShortVersionString -string "$version" "$extension/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleVersion -string "$build" "$extension/Contents/Info.plist"
xcrun swiftc -O -target arm64-apple-macosx14.0 -parse-as-library \
    -framework AppKit -framework FinderSync -Xlinker -e -Xlinker _NSExtensionMain \
    Sources/ZipGoShared/FinderRequest.swift FinderExtension/FinderMenu.swift \
    -o "$extension/Contents/MacOS/ZipGoFinderMenu"
/usr/bin/codesign --force --sign - "$bundle/Contents/Helpers/7zz"
/usr/bin/codesign --force --sign - "$bundle/Contents/Helpers/zipgo"
/usr/bin/codesign --force --sign - --entitlements FinderExtension/Sandbox.entitlements "$extension"
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --deep --strict "$bundle"
rm -rf "$app"
mv "$bundle" "$app"
printf '%s/%s\n' "$PWD" "$app"
