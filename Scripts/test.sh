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
