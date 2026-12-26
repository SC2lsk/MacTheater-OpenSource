#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p .build
work=$(mktemp -d "$PWD/.build/m11.XXXXXX")
echo "ARTIFACTS=$work"
mkdir -p "$work/Sources" "$work/Tests/M11Checks"
cp -R Sources/{ContractKit,CoreKit,M11AI} "$work/Sources/"
cp Tests/M11Checks/*.swift "$work/Tests/M11Checks/"
cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version:6.0
import PackageDescription
let package = Package(name:"M11Isolation", platforms:[.macOS(.v14)], targets:[
 .target(name:"ContractKit"), .target(name:"CoreKit",dependencies:["ContractKit"]),
 .target(name:"M11AI",dependencies:["CoreKit","ContractKit"]),
 .testTarget(name:"M11Checks",dependencies:["M11AI","ContractKit"])])
SWIFT
swift test --disable-sandbox --package-path "$work" --scratch-path "$PWD/.build/m11-cache" \
  --disable-xctest --no-parallel -j 4 -Xswiftc -load-plugin-library \
  -Xswiftc "$(xcode-select -p)/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib" \
  --xunit-output "$work/result.xml"
python3 - "$work/result.xml" <<'PY'
import sys,xml.etree.ElementTree as ET
r = ET.parse(sys.argv[1]); names = {c.get('name').split('(')[0] for c in r.findall('.//testcase')}
required = {'allProtocolsPreserveSafetyAndFilterTools', 'auditFilterBeforeLimit', 'auditIsMetadataOnly',
    'auditLegacyReadOnly', 'auditRotationBoundary', 'browserSystemAndComputerToolsParseStrictly',
    'browserSearchStateAndFullscreenAreStrict', 'browserAutomationToolsRepeatWithinOneTurn',
    'cancelResponse', 'catalogCoversAllStrictTools', 'claudeEndpointResolvesRootAndFullRequestURLs',
    'contextAndWakeupToolsParseStrictly', 'contextUsageAndCompressionManageThe128kWindow',
    'claudeRoundTrip', 'completeResponse', 'credentialsAreBoundToExactEndpoint',
    'defaultSystemPromptCoversAllToolsAndPolicies', 'downloadActionArgumentsAreStrictAndBounded',
    'endpointResolutionPreservesLegacyCredentialBinding',
    'evictedWriteReceiptNeverExecutesAgainAndCapacityIsExplicit', 'fileVaultStoresAPIKeyWithoutKeychain',
    'fragmentedResponse', 'geminiRoundTrip',
    'geminiRequestURLStaysUnchanged', 'httpStatusFailuresMapToReadableErrors',
    'imageAttachmentFollowsItsToolResultInOrder', 'imageAttachmentsUseProtocolEncoding',
    'imageBodiesExceedTheOld256KiBCapButStayUnder8MiB', 'interruptedResponse',
    'legacyKeyFileStillMatchesConfiguredRootURL', 'longSessionHistoryIsBoundedWithoutWedging',
    'mediaMapToolsParseStrictly', 'mediaMapToolsRepeatInOneTurnButKeepWrites',
    'memoryToolArgumentsAreStrictAndBounded',
    'multipleDataLinesAndUsage', 'nativeRejectsIncompleteOrUnknownTools',
    'newToolsReachTheProviderOnlyWhenAllowed', 'noExecutionOnDisconnectOrDisabledTool',
    'openAIEndpointResolvesRootAndFullRequestURLs',
    'partialToolFailureNeverReturnsDanglingContext',
    'promptRejectsConflicts', 'promptSafeVariables', 'promptVersionRoundTrip', 'providerRejectsRedirects',
    'providersRejectInvalidSystemPrompts', 'providersUseEditableSystemPromptAndSeparatePreferences',
    'rejectMalformedToolArguments', 'rejectTruncatedAndOversizeFrames', 'repeatedCallDoesNotRepeatWrite',
    'requestUsesOnlyApprovedTools', 'seekPlaybackArgumentsAreStrictAndBounded',
    'systemPromptStoreRejectsCorruptOrOversizedFiles', 'systemPromptStoreRejectsInvalidText',
    'systemPromptStoreSavesReloadsAndResets', 'toolAccessDefaultsToAllAndHonoursDisable',
    'toolWaitsForCompleteStream', 'turnDeduplicatesAndBindsContent',
    'workspaceToolArgumentsAreStrictAndRelative', 'writeToolsExecuteOnceWhenAllowedAndAreDeniedWhenDisabled',}
if not required <= names or any(r.findall('.//'+t) for t in ('failure','error','skipped')):
    sys.exit('M11 suite incomplete: '+str(required - names))
print('Verified M11 tests:',len(names))
PY
