#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# V1.0 developer test bundle; ad-hoc signing is NOT release authorization.
# 开源布局：源码位于 MacTheater/，默认基线产物输出到 build/base/。
# Build a self-contained project bundle (the existing Homebrew libraries stay external).
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$repo"
plist="Resources/AppIcon/Info.plist"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist" 2>/dev/null || true)"
short="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null || true)"
identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist" 2>/dev/null || true)"
display="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$plist" 2>/dev/null || true)"
name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$plist" 2>/dev/null || true)"
parent="$(basename "$(dirname "$repo")")"
# 开发树识别不依赖脚本所在目录名：只要还带开发工具，或 Info.plist 还带开发通道身份，就拒绝。
if [[ -e "$repo/Scripts/development.py" || -L "$repo/Scripts/development.py" ]]; then
    echo '检测到 Scripts/development.py：开发树禁止正式打包；请使用开发通道，或从转正树移除开发工具。' >&2; exit 1
fi
if [[ "$identifier" != "com.mactheater.cinema" ]] \
   || /usr/libexec/PlistBuddy -c 'Print :MTDevelopmentRevision' "$plist" >/dev/null 2>&1 \
   || [[ "$display" == *"开发版"* || "$name" == *"开发版"* ]] \
   || [[ -z "$version" || "$short" != "$version" ]]; then
    echo '拒绝正式打包：Info.plist 带开发标识、bundle ID 非正式或版本号不一致。' >&2; exit 1
fi
# 新布局目录名与 Info.plist 版本必须一致，避免把开发树里的 1.4.0 模板打成 1.4.0 正式包。
if [[ "$parent" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$parent" != "$version" ]]; then
    echo "拒绝正式打包：目录版本 $parent 与 Info.plist 版本 $version 不一致。" >&2; exit 1
fi
if [[ "$parent" == .feature-candidate-* ]]; then
    # 兼容旧开发布局。
    product_root="$(cd "$repo/../.." && pwd -P)"
    default_output="$product_root/构建产物/$version"
elif [[ "$parent" == "$version" ]]; then
    # 1.3.7 起的新布局：源码在 <仓库根>/<版本>/MacTheater，产物在 <仓库根>/<版本>/构建产物。
    product_root="$(cd "$repo/.." && pwd -P)"
    default_output="$product_root/构建产物"
else
    # 开源布局：产物放在源码父目录的 build/base。
    product_root="$(cd "$repo/.." && pwd -P)"
    default_output="$product_root/build/base"
fi
output="${1:-$default_output}"
guide="$repo/../docs/03-模块开发指南.md"
[[ -f "$guide" ]] || { echo "缺少模块开发指南：$guide" >&2; exit 1; }
mkdir -p "$output"
output="$(cd "$output" && pwd -P)"
app="$output/MacTheater $version.app"
if [[ -e "$app" || -L "$app" ]]; then
    echo '输出目录已有同名应用；请用一个新的输出目录。' >&2
    exit 1
fi
prefix="${MT_HOMEBREW_PREFIX:-$(brew --prefix)}"
swift build --disable-sandbox -c release -j 6 -Xswiftc -DMT_PORTABLE_RELEASE -Xcc "-I$prefix/include" -Xlinker "-L$prefix/lib"
bin="$(swift build --disable-sandbox -c release --show-bin-path)"
stage="$(mktemp -d "$output/.mac-theater-v1.XXXXXX")"
cleanup() {
    if [[ -n "${stage:-}" && "$stage" == "$output"/.mac-theater-v1.* ]]; then rm -rf -- "$stage"; fi
}
trap cleanup EXIT
mkdir -p "$stage/Contents/MacOS" "$stage/Contents/Resources"
cp "$bin/MacTheater" "$stage/Contents/MacOS/"
# The release executable can still contain linker debug-map paths in its symbol table.
/usr/bin/strip -S "$stage/Contents/MacOS/MacTheater"
bash Tools/NASCatalog/build.sh "$stage/Contents/MacOS/mt-samba-catalog"
ditto "$bin/MacTheater_M09Input.bundle" "$stage/Contents/Resources/MacTheater_M09Input.bundle"
if [[ ! -d Resources/Speech ]]; then
    echo '缺少 Resources/Speech 内置语音模型资源。' >&2; exit 1
fi
ditto Resources/Speech "$stage/Contents/Resources/Speech"
cp Resources/AppIcon/MacTheater.icns "$stage/Contents/Resources/"
cp "$guide" "$stage/Contents/Resources/ModuleGuide.md"
cp Resources/AppIcon/Info.plist "$stage/Contents/"
/usr/bin/codesign --force --sign - "$stage/Contents/MacOS/mt-samba-catalog"
/usr/bin/codesign --force --sign - "$stage/Contents/Resources/Speech/whisper-cli"
/usr/bin/codesign --force --sign - "$stage"
/usr/bin/codesign --verify --deep --strict "$stage"
[[ ! -e "$app" && ! -L "$app" ]]
# Both source and target were bound to the same checked absolute output directory above.
/bin/mv "$stage" "$app"
trap - EXIT
app_name="$(basename "$app")"
(cd "$output" && shasum -a 256 "$app_name/Contents/MacOS/MacTheater" "$app_name/Contents/MacOS/mt-samba-catalog" "$app_name/Contents/Resources/MacTheater.icns" > SHA256SUMS)
printf '应用已生成：%s\n' "$app"
