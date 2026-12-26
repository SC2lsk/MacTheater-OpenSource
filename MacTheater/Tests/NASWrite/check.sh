#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p ../验证记录/N1
parent=$(cd "${TMPDIR:-/tmp}" && pwd -P)
work=$(mktemp -d "$parent/mt-nas-write.XXXXXX")
work=$(cd "$work" && pwd -P)
cleanup() {
  if [[ "$work" == "$parent"/mt-nas-write.?????? && ! -L "$work" && "$(cd "$work" && pwd -P)" == "$work" ]]; then
    rm -rf -- "$work"
  fi
}
trap cleanup EXIT
swiftc -swift-version 6 -parse-as-library -warnings-as-errors -module-cache-path "$work/modules" \
  Sources/M05Nas/Write/M05AddOnlyService.swift Tests/NASWrite/Checks.swift -o "$work/check"
"$work/check" "$work/receipts"
