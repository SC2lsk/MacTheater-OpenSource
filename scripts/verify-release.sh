#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
standalone="$root/build/standalone"
app="$standalone/MacTheater 1.5.1.app"
dmg="$standalone/MacTheater-1.5.1-arm64.dmg"

[[ -d "$app" ]] || { echo "缺少独立安装包：$app" >&2; exit 1; }
[[ -f "$dmg" ]] || { echo "缺少 DMG：$dmg" >&2; exit 1; }
[[ -f "$standalone/SHA256SUMS" ]] || { echo "缺少 SHA256SUMS" >&2; exit 1; }

printf '%s\n' '== SHA256SUMS =='
(cd "$standalone" && shasum -a 256 -c SHA256SUMS)

printf '%s\n' '== codesign =='
/usr/bin/codesign --verify --deep --strict "$app"

printf '%s\n' '== bundle identity =='
/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist"
/usr/bin/lipo -archs "$app/Contents/MacOS/MacTheater"

printf '%s\n' '发布文件校验通过。'
