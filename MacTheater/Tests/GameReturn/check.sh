#!/bin/bash
# GameReturn 独立红/绿测：只编译 Foundation-only 源码，不依赖主工程 .build 或 AppKit。
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build
work=$(mktemp -d "$PWD/.build/gamereturn.XXXXXX")
swiftc -swift-version 6 -parse-as-library -warnings-as-errors \
  -module-cache-path "$PWD/.build/game-modules" \
  Sources/M13Shell/App/HomeReturnReceipt.swift \
  Sources/MTApp/GameMode/GameCatalog.swift \
  Sources/MTApp/GameMode/GameSession.swift \
  Sources/MTApp/GameMode/GameLaunch.swift \
  Sources/MTApp/GameMode/SteamGame.swift \
  Sources/MTApp/GameMode/GameCandidateScanner.swift \
  Tests/GameReturn/Checks.swift -o "$work/check"
"$work/check"
