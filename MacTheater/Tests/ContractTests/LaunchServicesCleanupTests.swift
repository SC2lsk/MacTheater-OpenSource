// SPDX-License-Identifier: GPL-3.0-or-later
// 1.5.0.31：新版本首次启动自动清理旧版本 LaunchServices 登记（纯逻辑）。
import Foundation
import Testing
@testable import M14Ops

private let sampleDump = """
--------------------------------------------------------------------------------
bundle id:                  MacTheater 1.5.0.31（开发版） (0x2448)
container:                  / (0x4)
path:                       /Users/example/MacTheater-Development/1.5.0.31/MacTheater 1.5.0.31（开发版）.app (0x35c0)
directory:                  ~
name:                       MacTheater 1.5.0.31（开发版）
infoDictionary:             2 values (1 (0x1))
                            {
                                CFBundleIdentifier = "com.mactheater.cinema.development";
                                identifier: not-a-top-level-field;
                            }
identifier:                 com.mactheater.cinema.development
sequenceNum:                9288
--------------------------------------------------------------------------------
bundle id:                  MacTheater 1.5.0.1（开发版） (0x1)
path:                       /Volumes/old/1.5.0.1/MacTheater 1.5.0.1（开发版）.app (0x2)
identifier:                 com.mactheater.cinema.development
--------------------------------------------------------------------------------
bundle id:                  MacTheater 1.5.0.1（开发版） (0x1)
path:                       /Volumes/old/1.5.0.1/MacTheater 1.5.0.1（开发版）.app (0x2)
identifier:                 com.mactheater.cinema.development
--------------------------------------------------------------------------------
bundle id:                  MacTheater V1.0 (0x3)
path:                       /Users/example/Documents/old/MacTheater.app (0x4)
identifier:                 com.mactheater.cinema
--------------------------------------------------------------------------------
bundle id:                  MacTheater 1.4.0 (0x5)
path:                       /Volumes/old/1.4.0/MacTheater 1.4.0.app (0x6)
identifier:                 com.mactheater.cinema
--------------------------------------------------------------------------------
bundle id:                  SomeOtherApp (0x7)
path:                       /Applications/SomeOtherApp.app (0x8)
identifier:                 com.example.someotherapp
--------------------------------------------------------------------------------
"""

@Test func launchServicesDumpParsingUsesIdentifierAndPathOnly() throws {
    let current = "/Users/example/MacTheater-Development/1.5.0.31/MacTheater 1.5.0.31（开发版）.app"
    let records = LaunchServicesCleanup.records(inDump: sampleDump)
    #expect(records.count == 4) // duplicate dev block collapsed, other bundle excluded
    #expect(LaunchServicesCleanup.targetBlockCount(inDump: sampleDump) == 5) // raw blocks, not deduped paths
    #expect(records.filter { $0.identifier == "com.mactheater.cinema.development" }.count == 2)
    #expect(records.filter { $0.identifier == "com.mactheater.cinema" }.count == 2)
    #expect(!records.contains { $0.path.contains("SomeOtherApp") })
    // Path suffix " (0x…)" is stripped so it can be passed to `lsregister -u`.
    #expect(records.allSatisfy { !$0.path.contains("(0x") && $0.path.hasPrefix("/") })
    // Display name (`bundle id: MacTheater V1.0`) is never mistaken for the bundle identifier.
    #expect(records.allSatisfy { LaunchServicesCleanup.targetBundleIDs.contains($0.identifier) })
    #expect(records.contains { $0.path == "/Users/example/Documents/old/MacTheater.app" })

    let stale = LaunchServicesCleanup.stalePaths(inDump: sampleDump, keeping: current)
    #expect(stale.count == 3) // old dev, old snapshot, old 1.4.0; current excluded
    #expect(stale.contains("/Users/example/Documents/old/MacTheater.app"))
    #expect(stale.contains("/Volumes/old/1.4.0/MacTheater 1.4.0.app"))
    #expect(!stale.contains(current))
    // Dedupe is by canonical path: the duplicated block appears only once.
    #expect(stale.filter { $0.contains("1.5.0.1") }.count == 1)
    // Missing (ghost) paths are still returned so `lsregister -u` can remove those records too.
    #expect(stale.allSatisfy { !FileManager.default.fileExists(atPath: $0) })
}

@Test func launchServicesGateRunsOncePerNewBuildOrPath() {
    let build = "1.5.0#1.5.0#dev31"
    let path = "/Users/example/MacTheater-Development/1.5.0.31/MacTheater 1.5.0.31（开发版）.app"
    #expect(LaunchServicesCleanup.needsCleanup(lastBuild: nil, lastPath: nil,
                                               currentBuild: build, currentPath: path))
    #expect(!LaunchServicesCleanup.needsCleanup(lastBuild: build, lastPath: path,
                                                currentBuild: build, currentPath: path))
    // New dev snapshot revision → run again; this is the “every new version” requirement.
    #expect(LaunchServicesCleanup.needsCleanup(lastBuild: "1.5.0#1.5.0#dev30", lastPath: path,
                                               currentBuild: build, currentPath: path))
    // Moved/reinstalled app on the same build → run again (path in marker).
    #expect(LaunchServicesCleanup.needsCleanup(lastBuild: build,
                                               lastPath: "/tmp/old/MacTheater.app",
                                               currentBuild: build, currentPath: path))
    // Case-insensitive canonical comparison: same path differing only in case is the same path.
    #expect(!LaunchServicesCleanup.needsCleanup(lastBuild: build, lastPath: path.uppercased(),
                                                currentBuild: build, currentPath: path))
    // Empty build/path never triggers; no version marker could be stored reliably.
    #expect(!LaunchServicesCleanup.needsCleanup(lastBuild: nil, lastPath: nil,
                                                currentBuild: "", currentPath: path))
    #expect(!LaunchServicesCleanup.needsCleanup(lastBuild: nil, lastPath: nil,
                                                currentBuild: build, currentPath: ""))
}

@Test func launchServicesBuildTokenDistinguishesDevSnapshotsFromProd() throws {
    let dev: [String: Any] = ["CFBundleShortVersionString": "1.5.0", "CFBundleVersion": "1.5.0",
                              "MTDevelopmentRevision": 31]
    #expect(LaunchServicesCleanup.buildToken(info: dev) == "1.5.0#1.5.0#dev31")
    let prod: [String: Any] = ["CFBundleShortVersionString": "1.5.0", "CFBundleVersion": "1.5.0"]
    #expect(LaunchServicesCleanup.buildToken(info: prod) == "1.5.0#1.5.0")
    #expect(LaunchServicesCleanup.buildToken(info: [:]) == nil)
    #expect(LaunchServicesCleanup.buildToken(info: ["CFBundleShortVersionString": " "]) == nil)
    // A newer snapshot token is always distinct, so the next launch triggers cleanup again.
    let dev32: [String: Any] = ["CFBundleShortVersionString": "1.5.0", "CFBundleVersion": "1.5.0",
                               "MTDevelopmentRevision": NSNumber(value: 32)]
    #expect(LaunchServicesCleanup.buildToken(info: dev32) != LaunchServicesCleanup.buildToken(info: dev))
    // Same formal version but a different CFBundleVersion also differs.
    let formalNext: [String: Any] = ["CFBundleShortVersionString": "1.5.0", "CFBundleVersion": "1.5.0.1"]
    #expect(LaunchServicesCleanup.buildToken(info: formalNext) == "1.5.0#1.5.0.1")
}

@Test func launchServicesResolutionCheckCatchesReRegisteredOldCopies() {
    let current = "/Users/example/MacTheater-Development/1.5.0.31/MacTheater 1.5.0.31（开发版）.app"
    let currentID = "com.mactheater.cinema.development"
    let good: [String: String?] = [currentID: current, "com.mactheater.cinema": nil]
    #expect(!LaunchServicesCleanup.resolutionsNeedCleanup(
        resolved: good, currentBundleID: currentID, currentAppPath: current))
    // 当前 dev id 仍解析到旧 1.5.0.30 → 必须重清。
    let oldDev: [String: String?] = [
        currentID: "/Users/example/MacTheater-Development/1.5.0.30/MacTheater 1.5.0.30（开发版）.app",
        "com.mactheater.cinema": nil,
    ]
    #expect(LaunchServicesCleanup.resolutionsNeedCleanup(
        resolved: oldDev, currentBundleID: currentID, currentAppPath: current))
    // 旧正式版/旧快照的 cinema 登记回来了（AppleScript 名称解析会命中）→ 必须重清。
    let oldCinema: [String: String?] = [
        currentID: current,
        "com.mactheater.cinema": "/Users/example/Documents/old/MacTheater.app",
    ]
    #expect(LaunchServicesCleanup.resolutionsNeedCleanup(
        resolved: oldCinema, currentBundleID: currentID, currentAppPath: current))
    // 当前 bundle id 没有登记（nil）也算异常 → 重新 -f 登记。
    let missing: [String: String?] = [currentID: nil, "com.mactheater.cinema": nil]
    #expect(LaunchServicesCleanup.resolutionsNeedCleanup(
        resolved: missing, currentBundleID: currentID, currentAppPath: current))
}
