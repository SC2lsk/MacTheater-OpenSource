#!/bin/bash
# ManagementEntry 独立纯逻辑检查：只编译 Foundation-only 的 ManagementEntryPolicy.swift 与检查 main，
# 不依赖主工程 .build、AppKit 或 MTApp/main.swift（参考 Tests/TaskFinalizer/check.sh）。
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build
work=$(mktemp -d "$PWD/.build/management-entry.XXXXXX")
printf 'ARTIFACTS=%s\n' "$work"
swiftc -swift-version 6 -parse-as-library -warnings-as-errors \
  -module-cache-path "$PWD/.build/management-entry-modules" \
  Sources/MTApp/ManagementEntryPolicy.swift \
  Tests/ManagementEntry/Checks.swift -o "$work/check"
"$work/check"
