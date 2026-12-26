#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Usage: bash Tools/BrowserPreview/run.sh <fresh SwiftPM Debug products dir> [session dir]
set -euo pipefail
cd "$(dirname "$0")/../.."
bin=$(cd "${1:?expected the freshly built Debug products directory}" && pwd -P)
mkdir -p .build
work=${2:-$(mktemp -d "$PWD/.build/browser-window.XXXXXX")}
work=$(cd "$work" && pwd -P)
[[ "$work" == "$PWD/.build/browser-window."* && ! -e "$work/input.tsv" ]]
mkdir -p "$work/logs" "$work/cache"
printf 'SESSION=%s\nINPUT_TRACE=%s/input.tsv\n' "$work" "$work"
swiftc -swift-version 6 -parse-as-library -module-cache-path "${CLANG_MODULE_CACHE_PATH:-$work/cache}" -I "$bin" \
    "$bin"/{ContractKit,CoreKit,M08Browser,M09Input,M13Shell,M14Ops}.o \
    Sources/MTApp/{WorkspaceGamepad,CinemaBrowserRoute,CinemaSystemVolume}.swift Tools/BrowserPreview/Preview.swift -o "$work/BrowserPreview"
exec env MT_LOG_DIR="$work/logs" MT_CONFIG_FILE="$work/config.json" "$work/BrowserPreview" "$work"
