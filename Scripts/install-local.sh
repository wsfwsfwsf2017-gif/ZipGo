#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

candidate="${1:-dist/ZipGo.app}"
app=/Applications/ZipGo.app
ext="$app/Contents/PlugIns/ZipGoFinderMenu.appex"
plugin=local.zipgo.app.FinderMenu
if pgrep -x ZipGo >/dev/null; then
    printf '请先在 ZipGo 中正常退出，处理完进行中的任务或未提交的设置，再重新安装。\n' >&2
    exit 1
fi
[[ -w /Applications && ! -L "$app" ]]
if [[ -e "$app" ]]; then
    [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")" == local.zipgo.app ]]
fi
./Scripts/verify-app.sh "$candidate"
backup_root="$HOME/Library/Application Support/ZipGo/Backups"
mkdir -p "$backup_root"
stage="$(mktemp -d /Applications/.zipgo-install.XXXXXX)"
backup=""
committed=false
replacing=false
enabled=false
if /usr/bin/pluginkit -m -i "$plugin" | /usr/bin/grep -q '^+'; then enabled=true; fi

register_extension() {
    for attempt in 1 2 3 4; do
        /usr/bin/pluginkit -a "$ext"
        if /usr/bin/pluginkit -m -A -D -v -i "$plugin" | /usr/bin/grep -F "$ext" >/dev/null; then
            if [[ "$enabled" == true ]]; then /usr/bin/pluginkit -e use -i "$plugin"; fi
            return 0
        fi
        sleep 1
    done
    return 1
}

cleanup() {
    if [[ "$committed" != true && "$replacing" == true ]]; then
        if [[ -d "$app" ]]; then
            /usr/bin/pluginkit -r "$ext" || true
            mv "$app" "$stage/ZipGo.failed" || return
        fi
        if [[ -d "$stage/ZipGo.saved" ]]; then
            mv "$stage/ZipGo.saved" "$app" || return
            register_extension || printf '旧版已恢复，请重新启用访达扩展。\n' >&2
        fi
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
/usr/bin/ditto "$candidate" "$stage/incoming"
./Scripts/verify-app.sh "$stage/incoming"
if pgrep -x ZipGo >/dev/null; then
    printf 'ZipGo 已重新打开，请正常退出后重试。\n' >&2
    exit 1
fi
if [[ -e "$app" ]]; then
    /usr/bin/pluginkit -r "$ext"
    if ! mv "$app" "$stage/ZipGo.saved"; then
        register_extension || true
        exit 1
    fi
fi
replacing=true
mv "$stage/incoming" "$app"
./Scripts/verify-app.sh "$app"
register_extension
if [[ -d "$stage/ZipGo.saved" ]]; then
    backup="$(mktemp -d "$backup_root/backup.XXXXXX")"
    mv "$stage/ZipGo.saved" "$backup/ZipGo.saved"
fi
committed=true
printf '已安装 %s\n' "$app"
if [[ -n "$backup" ]]; then printf '上一版备份 %s/ZipGo.saved\n' "$backup"; fi
