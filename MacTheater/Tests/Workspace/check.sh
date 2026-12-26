#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
records="$PWD/../验证记录/Workspace"
mkdir -p "$records"
work=$(mktemp -d "${TMPDIR:-/tmp}/mt-workspace.XXXXXX")
swiftc -swift-version 6 -parse-as-library -warnings-as-errors -module-cache-path "$work/modules" \
  Sources/MTApp/AIWorkspace/WorkspaceStore.swift Tests/Workspace/Checks.swift -o "$work/check"
"$work/check" "$(realpath "$work")" | tee "$records/check.log"
