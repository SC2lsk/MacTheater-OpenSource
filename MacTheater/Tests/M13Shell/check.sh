#!/bin/bash
# Run from any directory. Default: offscreen verification only. --window is opt-in.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
mkdir -p .build
scratch=$(mktemp -d "$PWD/.build/m13-home.XXXXXX")
printf 'ARTIFACTS=%s\n' "$scratch"
mkdir -p "$scratch/clang"
export CLANG_MODULE_CACHE_PATH="$scratch/clang"
package="$scratch/package"
swift build --disable-sandbox --scratch-path "$package" --target CoreKit
bin=$(swift build --disable-sandbox --scratch-path "$package" --show-bin-path)
features=()
for dir in Navigation/Screens Onboarding Overlay StatusBar; do
    while IFS= read -r source; do features+=("$source"); done < <(/usr/bin/find "Sources/M13Shell/$dir" -type f -name '*.swift' | sort)
done
swiftc -target "$(uname -m)-apple-macosx14.0" -swift-version 6 -parse-as-library -O -package-name mactheater -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
    -I "$bin" "$bin/CoreKit.o" "$bin/ContractKit.o" \
    Sources/M13Shell/{App,Design,Screens,Focus,Navigation,Contracts,Input,FilePlayer,ImageReader,Downloads}/*.swift "${features[@]}" Sources/M13Shell/Design/Components/*.swift \
    Sources/M13Shell/MediaMap.swift Sources/M13Shell/MediaMapCenter.swift \
    Sources/M13Shell/Strings.swift Tests/M13Shell/*.swift -o "$scratch/check"
if [[ $# -eq 0 ]]; then
    for check in --check-file-route --check-watch-history --check-local-download --check-ai-tools --check-home-visibility --check-home-voice-focus --check-field-ui-events --check-management-entry --check-media-map; do
        printf '\n===== %s =====\n' "$check"
        "$scratch/check" "$check"
    done
    exit 0
fi
"$scratch/check" "$@"
