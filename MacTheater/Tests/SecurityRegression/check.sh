#!/bin/bash
# P0 security regression for WorkspacePanelModel root switching / grant invalidation.
# Builds a disposable package from the current tree (never touches the real .build products),
# runs the Swift Testing cases and requires every expected case name in the xunit report.
set -euo pipefail
cd "$(dirname "$0")/../.."
records="$PWD/../验证记录/SecurityRegression"
mkdir -p "$records"
work=$(mktemp -d "$PWD/.build/security.XXXXXX")
echo "ARTIFACTS=$work"
mkdir -p "$work/Sources/M11AI" "$work/Sources/PanelSupport" "$work/Tests/SecurityRegressionTests"
cp -R Sources/M11AI/. "$work/Sources/M11AI/"
cp Sources/MTApp/Automation/ActionLedger.swift Sources/MTApp/AIWorkspace/WorkspaceStore.swift \
   Sources/MTApp/AIManagement/WorkspacePanel.swift "$work/Sources/PanelSupport/"
cp Tests/SecurityRegression/*.swift "$work/Tests/SecurityRegressionTests/"
cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version:6.0
import PackageDescription
let package = Package(name: "SecurityRegression", platforms: [.macOS(.v14)], targets: [
    .target(name: "M11AI"),
    .target(name: "PanelSupport", dependencies: ["M11AI"]),
    .testTarget(name: "SecurityRegressionTests", dependencies: ["M11AI", "PanelSupport"]),
])
SWIFT
set -o pipefail
swift test --disable-sandbox --package-path "$work" --scratch-path "$PWD/.build/security-cache" \
  --disable-xctest --no-parallel -j 4 -Xswiftc -load-plugin-library \
  -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib" \
  --xunit-output "$work/result.xml" 2>&1 | tee "$records/workspace-panel.log"
python3 - "$work/result.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
r = ET.parse(sys.argv[1]); names = {c.get('name').split('(')[0] for c in r.findall('.//testcase')}
required = {
    'switchingRootRejectsOldGrantsAndNeverTouchesNewRoot',
    'revokeAndRootSwitchRejectStaleGrantReads',
    'manageQueuedBeforeSwitchIsRejectedAndNewRootIsUsed',
    'takeGrantIsSingleUseAndClearedByEdits',
    'workspaceQuotaPersistsAppliesAndRebuildsStore',
    'workspaceFullAccessUsesLiveRootWithoutPerTurnApproval',
}
if not required <= names or any(r.findall('.//'+t) for t in ('failure', 'error', 'skipped')):
    sys.exit('SecurityRegression suite incomplete: ' + str(required - names))
print('Verified SecurityRegression tests:', len(names))
PY
