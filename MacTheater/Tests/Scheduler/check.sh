#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
base=$(cd "${TMPDIR:-/tmp}" && pwd -P)
work=$(mktemp -d "$base/mt-scheduler.XXXXXXXX")
cleanup() {
  if [[ -d "$work" && ! -L "$work" && "$(cd "$work" && pwd -P)" == "$work" && "$work" == "$base"/mt-scheduler.???????? ]]; then
    rm -rf -- "$work"
  fi
}
trap cleanup EXIT
swiftc -swift-version 6 -warnings-as-errors -parse-as-library -module-cache-path "$work/modules" \
    Sources/MTApp/Scheduler/ArchiveScanScheduler.swift Tests/Scheduler/Checks.swift -o "$work/check"
"$work/check" "$work"
