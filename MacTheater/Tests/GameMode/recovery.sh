#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build
dir=$(mktemp -d "$PWD/.build/game-recovery.XXXXXX")
swiftc -swift-version 6 -parse-as-library -warnings-as-errors -module-cache-path "$PWD/.build/game-modules" \
  Sources/MTApp/GameMode/GameRecovery.swift Tests/GameMode/Recovery.swift -o "$dir/recovery"
"$dir/recovery" "$dir"
