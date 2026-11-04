#!/bin/bash

info_plist="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/Info.plist"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$info_plist")"
build="$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$info_plist")"

if [[ ! "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ||
      ! "$build" =~ ^[1-9][0-9]*$ ]]; then
    printf 'Info.plist 版本号或构建号无效。\n' >&2
    exit 1
fi

require_tag() {
    if [[ "${1:-}" != "v$version" ]]; then
        printf '标签 %s 与 Info.plist 版本 v%s 不一致。\n' "${1:-未指定}" "$version" >&2
        exit 1
    fi
}
