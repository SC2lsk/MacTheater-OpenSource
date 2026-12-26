#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build
work=$(mktemp -d "$PWD/.build/chord.XXXXXX")
swiftc -swift-version 6 -parse-as-library -warnings-as-errors -module-cache-path "$PWD/.build/game-modules" \
  Sources/M09Input/Gamepad/ReturnChord.swift Tests/ReturnChord/Checks.swift -o "$work/test"
"$work/test"
