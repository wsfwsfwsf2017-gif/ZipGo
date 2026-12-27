#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

engine="$(./Scripts/prepare-7zip.sh)"
swift run ZipGoChecks "$engine/7zz"
swift build --product ZipGoCLI
bin="$(swift build --show-bin-path)"
stage="$(mktemp -d .build/.cli-test.XXXXXX)"
trap 'rm -rf "$stage"' EXIT
install -m 755 "$bin/ZipGoCLI" "$stage/zipgo"
install -m 755 "$engine/7zz" "$stage/7zz"
/usr/bin/python3 Tests/check-cli.py "$PWD/$stage/zipgo"

# Exercise the app's actual inbox and job model without opening windows.
objects() {
    if [[ -f "$bin/$1.o" ]]; then
        printf '%s\n' "$bin/$1.o"
    else
        printf '%s\n' "$bin/$1.build/"*.swift.o
    fi
}
shared=()
core=()
while IFS= read -r object; do shared+=("$object"); done < <(objects ZipGoShared)
while IFS= read -r object; do core+=("$object"); done < <(objects ZipGoCore)
compile=(xcrun swiftc -parse-as-library -target arm64-apple-macosx14.0 -I "$bin")
if [[ -d "$bin/Modules" ]]; then compile+=(-I "$bin/Modules"); fi
"${compile[@]}" "${shared[@]}" Sources/ZipGo/FinderInbox.swift Tests/FinderInboxCheck.swift \
    -o "$stage/FinderInboxCheck"
"$stage/FinderInboxCheck"
"${compile[@]}" "${shared[@]}" "${core[@]}" Sources/ZipGo/JobModel.swift Tests/JobModelCheck.swift \
    -o "$stage/JobModelCheck"
"$stage/JobModelCheck" "$engine/7zz"
