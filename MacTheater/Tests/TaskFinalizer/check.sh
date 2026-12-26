#!/bin/bash
# Compile only the production policy and offscreen host, never MTApp/main.swift.
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build
scratch=$(mktemp -d "$PWD/.build/s07.XXXXXX")
swiftc -swift-version 6 -parse-as-library -warnings-as-errors \
  -module-cache-path "$scratch/modules" Sources/MTApp/TaskFinalizer.swift \
  Tests/TaskFinalizer/Checks.swift -o "$scratch/check"
"$scratch/check"
