#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p ../验证记录/N1
parent=$(cd ../验证记录/N1 && pwd -P)
work=$(mktemp -d "$parent/mt-nas-archive.XXXXXX")
work=$(cd "$work" && pwd -P)
cleanup() {
  if [[ "$work" == "$parent"/mt-nas-archive.?????? && ! -L "$work" && "$(cd "$work" && pwd -P)" == "$work" ]]; then
    rm -rf -- "$work"
  fi
}
trap cleanup EXIT
flags=(-swift-version 6 -parse-as-library -warnings-as-errors -module-cache-path "$work/modules")
swiftc "${flags[@]}" -module-name M05Nas -emit-module -emit-module-path "$work/M05Nas.swiftmodule" \
  -emit-object Sources/M05Nas/Write/M05AddOnlyService.swift -o "$work/M05Nas.o"
swiftc "${flags[@]}" -I "$work" "$work/M05Nas.o" Sources/MTApp/Organizer/LocalArchive.swift \
  Sources/MTApp/NASArchive/NASArchiveBridge.swift Tests/NASArchive/Checks.swift -o "$work/check"
"$work/check" "$work"
