#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# M10 下载模块隔离验收：只用本机回环（127.0.0.1），不访问外网、不开窗口、不碰 1006.15 构建产物。
#
# 流程（参考 Tests/M13Shell/check.sh）：
#   1. 在私有 scratch 目录 swift build --target M10Download（不改仓库 Package.swift）
#   2. 取 --show-bin-path，用 swiftc 链接 ContractKit.o/CoreKit.o/M10Download.o + Check.swift
#   3. 运行验收；失败退出码非 0，并保留 scratch/数据目录便于排查。
#
# 可用 T20_KEEP=1 在成功时也保留 scratch/数据目录。
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
cd "$root"

artifacts="$root/Tests/T20Download/.artifacts"
mkdir -p "$artifacts"
scratch=$(mktemp -d "$artifacts/build.XXXXXX")
data=$(mktemp -d "$artifacts/data.XXXXXX")

cleanup() {
    local status=$?
    if [[ "${T20_KEEP:-0}" == "1" || $status -ne 0 ]]; then
        echo "ARTIFACTS kept: scratch=$scratch data=$data"
    else
        rm -rf "$scratch" "$data"
    fi
}
trap cleanup EXIT

export CLANG_MODULE_CACHE_PATH="$scratch/clang"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
echo "ARTIFACTS=$scratch"

swift build --disable-sandbox --scratch-path "$scratch/package" --target M10Download
bin=$(swift build --disable-sandbox --scratch-path "$scratch/package" --show-bin-path)

swiftc -target "$(uname -m)-apple-macosx14.0" -swift-version 6 -parse-as-library -O \
    -package-name mactheater -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
    -I "$bin" "$bin/ContractKit.o" "$bin/CoreKit.o" "$bin/M10Download.o" \
    Tests/T20Download/Check.swift -o "$scratch/t20check"

"$scratch/t20check" "$data"
