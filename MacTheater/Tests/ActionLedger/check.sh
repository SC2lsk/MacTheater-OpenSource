#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build
dir=$(mktemp -d "$PWD/.build/ledger.XXXXXX")
swiftc -swift-version 6 -parse-as-library -warnings-as-errors -module-cache-path "$PWD/.build/game-modules" \
  Sources/MTApp/Automation/ActionLedger.swift Tests/ActionLedger/Checks.swift -o "$dir/check"
"$dir/check" "$dir"
