#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$(pwd -P)
base=$(cd "${TMPDIR:-/tmp}" && pwd -P)
work=$(mktemp -d "$base/m10-ownership.XXXXXXXX")
cleanup() {
  if [[ -d "$work" && ! -L "$work" && "$(cd "$work" && pwd -P)" == "$work" && "$work" == "$base"/m10-ownership.???????? ]]; then
    rm -rf -- "$work"
  fi
}
trap cleanup EXIT
flags=(-swift-version 6 -parse-as-library -module-cache-path "$work/modules")
swiftc "${flags[@]}" -emit-library -emit-module -module-name ContractKit -emit-module-path "$work/ContractKit.swiftmodule" \
    Sources/ContractKit/*.swift -o "$work/libContractKit.dylib"
swiftc "${flags[@]}" -I "$work" -L "$work" -lContractKit -Xlinker -rpath -Xlinker "$work" \
    Sources/M10Download/*.swift Tests/DownloadOwnership/Checks.swift -o "$work/check"
cd "$work"
"$work/check" "$work"
if [[ ${1:-} == --t20 ]]; then
  cd "$root"
  swiftc "${flags[@]}" -emit-library -emit-module -module-name M10Download -emit-module-path "$work/M10Download.swiftmodule" \
    -I "$work" -L "$work" -lContractKit Sources/M10Download/*.swift -o "$work/libM10Download.dylib"
  swiftc "${flags[@]}" -I "$work" -L "$work" -lContractKit -lM10Download -Xlinker -rpath -Xlinker "$work" \
    Tests/T20Download/Check.swift -o "$work/t20"
  cd "$work"
  TMPDIR="$work" "$work/t20" "$work/t20-fixtures"
fi
