#!/bin/bash
# 1.5.0 AI tools (T084 subset): real M11AI TurnEngine/allowed policy against the real ActionLedger.
# Builds a disposable package from the current tree; never touches .build products or real data.
set -euo pipefail
cd "$(dirname "$0")/../.."
records="$PWD/../验证记录/AITools"
mkdir -p "$records"
work=$(mktemp -d "$PWD/.build/aitools.XXXXXX")
echo "ARTIFACTS=$work"
mkdir -p "$work/Sources/AIToolSupport" "$work/Tests/AIToolsChecks"
cp -R Sources/{ContractKit,CoreKit,M11AI} "$work/Sources/"
cp Sources/MTApp/Automation/ActionLedger.swift "$work/Sources/AIToolSupport/"
cp Tests/AITools/*.swift "$work/Tests/AIToolsChecks/"
cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version:6.0
import PackageDescription
let package = Package(name: "AITools", platforms: [.macOS(.v14)], targets: [
    .target(name: "ContractKit"),
    .target(name: "CoreKit", dependencies: ["ContractKit"]),
    .target(name: "M11AI", dependencies: ["CoreKit", "ContractKit"]),
    .target(name: "AIToolSupport", dependencies: ["M11AI"]),
    .testTarget(name: "AIToolsChecks", dependencies: ["M11AI", "AIToolSupport"]),
])
SWIFT
set -o pipefail
swift test --disable-sandbox --package-path "$work" --scratch-path "$PWD/.build/aitools-cache" \
  --disable-xctest --no-parallel -j 4 -Xswiftc -load-plugin-library \
  -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib" \
  --xunit-output "$work/result.xml" 2>&1 | tee "$records/aitools.log"
python3 - "$work/result.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
r = ET.parse(sys.argv[1]); names = {c.get('name').split('(')[0] for c in r.findall('.//testcase')}
required = {
    'policyControlsWhichNewWritesTheProviderSees',
    'r1GateConflictsCancellationAndUnconfirmedAreConservative',
    'turnEngineSeekChainVerifiesOrStaysUnknown',
}
if not required <= names or any(r.findall('.//'+t) for t in ('failure', 'error', 'skipped')):
    sys.exit('AITools suite incomplete: ' + str(required - names))
print('Verified AITools tests:', len(names))
PY
