#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build
dir=$(mktemp -d "$PWD/.build/game-check.XXXXXX")
swiftc -swift-version 6 -parse-as-library -warnings-as-errors -module-cache-path "$PWD/.build/game-modules" \
  Sources/MTApp/GameMode/{GameCatalog,GameSession,GameLaunch,SteamGame}.swift Tests/GameMode/Checks.swift -o "$dir/check"
"$dir/check" "$dir"
