#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# T21 · M04 LocalFileAccess + 外置卷自动只读 独立隔离验收（1006.17）
#
# 只读被测源码；所有构建/运行产物都在临时目录（默认 mktemp），不写仓库 .build，
# 也不写用户真实 Application Support。测试进程只使用临时目录中的 grants.json。
#
# 用法（任意 cwd）：
#   bash Tests/T21LocalAccess/check.sh
# 可选环境变量：
#   T21_SCRATCH=/path   复用指定 scratch 目录（保留，不自动删除）
#   T21_KEEP=1          保留默认 mktemp scratch（路径会打印）
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"

if [[ ! -f Package.swift || ! -f Sources/M04Storage/LocalFileAccess.swift ]]; then
    echo "T21: not running inside the MacTheater candidate checkout: $root" >&2
    exit 2
fi

if [[ -n "${T21_SCRATCH:-}" ]]; then
    scratch=$T21_SCRATCH
    mkdir -p "$scratch"
    keep_scratch=1
else
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/t21-localaccess.XXXXXX")
    keep_scratch=0
fi

cleanup() {
    if [[ "$keep_scratch" -eq 0 && "${T21_KEEP:-0}" != "1" ]]; then
        rm -rf "$scratch"
    else
        echo "T21: scratch preserved at $scratch"
    fi
}
trap cleanup EXIT

mkdir -p "$scratch/clang"
export CLANG_MODULE_CACHE_PATH="$scratch/clang"
package="$scratch/package"

echo "== T21 M04LocalFileAccess isolated verification =="
echo "project:  $root"
echo "scratch:  $scratch"
echo "swift:    $(swift --version 2>/dev/null | head -1)"

echo
echo "-- [1/3] swift build --disable-sandbox --target M04Storage"
swift build --disable-sandbox --scratch-path "$package" --target M04Storage

bin=$(swift build --disable-sandbox --scratch-path "$package" --show-bin-path)
echo "bin: $bin"

echo
echo "-- [2/3] swiftc Check.swift (links CoreKit.o / ContractKit.o / M04Storage.o)"
swiftc \
    -target "$(uname -m)-apple-macosx14.0" \
    -swift-version 6 \
    -parse-as-library \
    -Onone \
    -package-name mactheater \
    -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
    -I "$bin" \
    "$bin/CoreKit.o" "$bin/ContractKit.o" "$bin/M04Storage.o" \
    Tests/T21LocalAccess/Check.swift \
    -o "$scratch/check"

echo
echo "-- [3/3] run isolated checks"
set +e
"$scratch/check"
status=$?
set -e

echo
echo "== T21 exit: $status =="
exit "$status"
