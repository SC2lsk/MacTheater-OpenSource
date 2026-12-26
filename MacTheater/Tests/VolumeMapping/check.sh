#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# 模块: ContractKit/M07 · 文件: Tests/VolumeMapping/check.sh
# 责任: 用真实 ContractKit + M07Player 音量策略源码建立临时包，验证 0…30 档 ↔ 0…100% 映射。
#
# 为什么不直接 `swift test`：本包冻结的 ContractTests 目标里混有需要单独隔离编译的 M08 测试
# （M08IsolatedCheck.sh），默认测试目标链接 M08Browser 失败，属于 1006.30 起就存在的既有接线。
# 本脚本不改 Package.swift、不新增 target，只在 .build 下生成临时包运行这两个契约测试文件。
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD
mkdir -p .build
work=$(mktemp -d "$root/.build/volume-check.XXXXXX")
printf 'ARTIFACTS=%s\n' "$work"
mkdir -p "$work/Sources/ContractKit" "$work/Sources/M07Policy" "$work/Tests/VolumeChecks"
cp "$root/Sources/ContractKit/"*.swift "$work/Sources/ContractKit/"
cp "$root/Sources/M07Player/CinemaMixPolicy.swift" "$work/Sources/M07Policy/"
cp "$root/Tests/ContractTests/MTVolumeScaleTests.swift" "$work/Tests/VolumeChecks/"
sed 's/^import M07Player$/import M07Policy/' "$root/Tests/ContractTests/CinemaVolumePolicyTests.swift" > "$work/Tests/VolumeChecks/CinemaVolumePolicyTests.swift"

cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version:6.0
import PackageDescription
let package = Package(
    name: "VolumeIsolation",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "ContractKit"),
        .target(name: "M07Policy", dependencies: ["ContractKit"]),
        .testTarget(name: "VolumeChecks", dependencies: ["ContractKit", "M07Policy"]),
    ]
)
SWIFT

plugin=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib
export CLANG_MODULE_CACHE_PATH="$work/clang"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
swift test --disable-sandbox --package-path "$work" -j 4 \
    -Xswiftc -load-plugin-library -Xswiftc "$plugin" 2>&1 | tee "$work/test.log"
status=${PIPESTATUS[0]}
if [[ $status -ne 0 ]]; then exit "$status"; fi
grep -q "Test run with .* passed" "$work/test.log"
