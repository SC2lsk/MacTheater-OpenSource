#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# 模块: M14 · 文件: Tests/VolumeMapping/hal-check.sh
# 责任: 在真实默认输出上验证 M14 journaled 绝对写入：0 档=0%、15 档=50%、30 档=100%。
#
# 只写系统音量；状态 journal 用临时 MT_STATE_DIR，不碰用户状态目录与配置。
# 运行前记录当前百分比，结束时恢复。默认输出没有可写硬件音量时跳过（退出码 2）。
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD
mkdir -p .build
work=$(mktemp -d "$root/.build/hal-check.XXXXXX")
printf 'ARTIFACTS=%s\n' "$work"
mkdir -p "$work/Sources/ContractKit" "$work/Sources/CoreKit" "$work/Sources/M14Ops" "$work/Sources/HALCheck"
cp "$root/Sources/ContractKit/"*.swift "$work/Sources/ContractKit/"
cp "$root/Sources/CoreKit/"*.swift "$work/Sources/CoreKit/"
cp "$root/Sources/M14Ops/"*.swift "$work/Sources/M14Ops/"
cp "$root/Tests/VolumeMapping/HALCheck.swift" "$work/Sources/HALCheck/main.swift"

cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version:6.0
import PackageDescription
let package = Package(
    name: "HALCheck",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "ContractKit"),
        .target(name: "CoreKit", dependencies: ["ContractKit"]),
        .target(name: "M14Ops", dependencies: ["ContractKit", "CoreKit"]),
        .executableTarget(name: "HALCheck", dependencies: ["M14Ops", "CoreKit", "ContractKit"]),
    ]
)
SWIFT

export MT_STATE_DIR="$work/state"
export CLANG_MODULE_CACHE_PATH="$work/clang"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
swift build --disable-sandbox --package-path "$work" -j 4 -c release 2>&1 | tail -5
bin=$(swift build --disable-sandbox --package-path "$work" -c release --show-bin-path)
"$bin/HALCheck" 2>&1 | tee "$work/hal-check.log"
status=${PIPESTATUS[0]}
if [[ $status -eq 2 ]]; then
    echo "SKIP: 当前默认输出没有可写硬件音量（与播放器软件音量回退路径一致）"
    exit 0
fi
exit "$status"
