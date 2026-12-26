#!/bin/bash
# SetupPermissions 独立纯逻辑检查：只编译 Foundation-only 的 SetupPermissionRequests.swift 与检查 main，
# 不依赖主工程 .build、AppKit、TCC 或真实系统权限（不会弹任何授权提示；参考 Tests/ManagementEntry/check.sh）。
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build
work=$(mktemp -d "$PWD/.build/setup-permissions.XXXXXX")
printf 'ARTIFACTS=%s\n' "$work"
swiftc -swift-version 6 -parse-as-library -warnings-as-errors \
  -module-cache-path "$PWD/.build/setup-permissions-modules" \
  Sources/MTApp/SetupPermissionRequests.swift \
  Tests/SetupPermissions/Checks.swift -o "$work/check"
"$work/check"
