#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Standalone RFC 0004 coordination layer checks. Compiles only the coordination
# sources + this directory's drivers with swiftc; it never builds MTApp,
# never reads Package.swift and never touches the main package .build cache.
# Scratch directories and module cache stay under .build/coordination.*.
#
# Usage: bash Tests/Coordination/check.sh [suite ...]
#   suites: registration ownership recovery task-continuity
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1

mkdir -p .build
scratch=$(mktemp -d "$PWD/.build/coordination.XXXXXX") || exit 1
runroot="$scratch/run"
mkdir -p "$runroot" "$scratch/modules" || exit 1

sources=(
  Sources/MTApp/Coordination/CoordPrimitives.swift
  Sources/MTApp/Coordination/CoordProtocol.swift
  Sources/MTApp/Coordination/CoordOwnership.swift
  Sources/MTApp/Coordination/CoordRecovery.swift
  Sources/MTApp/Coordination/CoordTaskContinuity.swift
)

if [[ $# -gt 0 ]]; then
  suites=("$@")
else
  suites=(registration ownership recovery task-continuity)
fi

declare -a suite_names=()
declare -a suite_results=()
declare -a suite_rcs=()
overall=0

run_suite() {
  local name="$1"
  local driver="$2"
  local out="$scratch/$name"
  echo "=== COORDINATION SUITE: $name ==="
  swiftc -swift-version 6 -parse-as-library -warnings-as-errors \
    -module-cache-path "$scratch/modules" \
    "${sources[@]}" Tests/Coordination/CheckSupport.swift "$driver" -o "$out" 2>&1
  local compile_rc=$?
  if [[ $compile_rc -ne 0 ]]; then
    echo "FAIL compile $name (exit $compile_rc)"
    suite_names+=("$name"); suite_results+=("FAIL(compile)"); suite_rcs+=("$compile_rc"); overall=1
    return
  fi
  "$out" "$runroot/$name" 2>&1 | tee "$scratch/$name.log"
  local rc=${PIPESTATUS[0]}
  suite_names+=("$name")
  if [[ $rc -eq 0 ]]; then
    suite_results+=("PASS"); else suite_results+=("FAIL"); overall=1
  fi
  suite_rcs+=("$rc")
}

for suite in "${suites[@]}"; do
  case "$suite" in
    registration) run_suite registration Tests/Coordination/RegistrationChecks.swift ;;
    ownership) run_suite ownership Tests/Coordination/OwnershipChecks.swift ;;
    recovery) run_suite recovery Tests/Coordination/RecoveryChecks.swift ;;
    task-continuity) run_suite task-continuity Tests/Coordination/TaskContinuityChecks.swift ;;
    *) echo "unknown suite: $suite"; exit 64 ;;
  esac
done

echo "=== COORDINATION CHECK SUMMARY ==="
for i in "${!suite_names[@]}"; do
  name="${suite_names[$i]}"
  count=""
  if [[ -f "$scratch/$name.log" ]]; then
    p=$(grep -c '^PASS ' "$scratch/$name.log" || true)
    f=$(grep -c '^FAIL ' "$scratch/$name.log" || true)
    count=" pass=$p fail=$f"
  fi
  echo "SUITE ${suite_results[$i]} $name${count} exit=${suite_rcs[$i]}"
done
echo "scratch=$scratch"
if [[ $overall -eq 0 ]]; then
  echo "COORDINATION CHECK PASS"
else
  echo "COORDINATION CHECK FAIL"
fi
exit "$overall"
