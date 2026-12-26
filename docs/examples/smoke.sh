#!/bin/bash
# Creates only a fresh scratch directory; never opens the real extensions store.
set -eu
here=$(cd "$(dirname "$0")" && pwd -P)
src="$here/../../MacTheater/Sources/M14Ops"
base=${MT_TEST_TMPDIR:-${TMPDIR:-/tmp}}
work=$(mktemp -d "$base/mt-module-smoke.XXXXXXXX")
mkdir -p "$work/fixtures"
cp "$here/example.bigfont-1.0.0.mtmod" "$work/fixtures/base.mtmod"
python3 "$here/fixtures.py" "$work/fixtures"
swiftc -swift-version 6 -module-cache-path "${MT_TEST_MODULE_CACHE:-$work/cache}" "$src/ModulePackage.swift" "$src/ModuleLibrary.swift" "$src/ModuleSnapshot.swift" "$here/ModuleSmoke.swift" -o "$work/test"
"$work/test" "$work"
