// SPDX-License-Identifier: GPL-3.0-or-later
//
// 1.3.1 · 新版本首次启动的两级 NAS 预授权探测（`NASNetworkVolumeLaunchProbe`）。
//
// 行为契约（见 1.3.1 协作说明 §E / docs/29）：
// - 仅对卷列表中**首个非本地卷**做两级只读列目录：第 1 级列卷根，第 2 级列第 1 级中前 3 个目录。
// - 本地卷跳过；没有非本地卷时不尝试、不标记版本（下次启动再试）。
// - 第 1/2 级列目录失败均容错、不抛出；找到非本地卷并尝试后（无论成功失败）才记录版本。
// - 版本门控：仅“已同意 in-app 说明 + 当前 CFBundleVersion 非空 + 该版本尚未探测”时探测；
//   每个新版本首次启动探测一次，已同意说明的用户仍探测但不重复弹 in-app 说明。
// - 结果/日志只含层级、计数与错误类别（NSError.domain#code），不含卷名、共享名或路径。
//
// 全部用例只调用纯逻辑（注入卷列表/是否本地/列目录闭包），不触碰真实挂载卷、不触发 TCC。
import Foundation
import M05Nas
import Testing

private func directoryURL(_ path: String) -> URL {
    URL(fileURLWithPath: path, isDirectory: true)
}

private func dir(_ parent: URL, _ name: String) -> URL {
    parent.appendingPathComponent(name, isDirectory: true)
}

private func directoryEntry(_ url: URL) -> NASNetworkVolumeLaunchProbe.Entry {
    .init(url: url, isDirectory: true)
}

private func fileEntry(_ url: URL) -> NASNetworkVolumeLaunchProbe.Entry {
    .init(url: url, isDirectory: false)
}

private func probeError(_ code: Int, domain: String = "nas-probe-test") -> NSError {
    NSError(domain: domain, code: code)
}

private let rootURL = directoryURL("/Volumes/NetShare")

// MARK: - 两级探测

@Test func probesTwoLevelsInOrderAndCapsSecondLevel() {
    let d1 = dir(rootURL, "d1"), d2 = dir(rootURL, "d2"), d3 = dir(rootURL, "d3")
    let d4 = dir(rootURL, "d4"), d5 = dir(rootURL, "d5")
    let f1 = rootURL.appendingPathComponent("f1.txt"), f2 = rootURL.appendingPathComponent("f2.txt")
    // 第 1 级混入普通文件；只有目录才进入第 2 级，且最多前 3 个目录（d1/d2/d3）。
    let entries: [URL: [NASNetworkVolumeLaunchProbe.Entry]] = [
        rootURL: [fileEntry(f1), directoryEntry(d1), directoryEntry(d2), fileEntry(f2),
                  directoryEntry(d3), directoryEntry(d4), directoryEntry(d5)],
        d1: [directoryEntry(dir(d1, "child"))],
        d2: [],
        d3: [directoryEntry(dir(d3, "child"))],
    ]
    var listed: [URL] = []
    let result = NASNetworkVolumeLaunchProbe.probe(
        volumes: [rootURL], isLocal: { _ in false },
        listDirectory: { url in
            listed.append(url)
            return entries[url] ?? []
        })

    #expect(result.attempted)
    #expect(result.level1Succeeded)
    #expect(result.level1EntryCount == 7)
    #expect(result.level2Attempted == 3)
    #expect(result.level2Succeeded == 3)
    #expect(result.level1Failure == nil)
    #expect(result.level2Failure == nil)
    #expect(result.recordsProbedVersion)
    #expect(listed == [rootURL, d1, d2, d3], "先列卷根，再按顺序列前 3 个子目录；文件与后续目录不列")
    #expect(result.logFields["level1"] == "ok")
    #expect(result.logFields["level1Entries"] == "7")
    #expect(result.logFields["level2Attempted"] == "3")
    #expect(result.logFields["level2Succeeded"] == "3")
    #expect(result.logFields["error"] == "none")
}

@Test func probesOnlyFirstNonLocalVolumeAndSkipsLocalVolumes() {
    let local = directoryURL("/Volumes/LocalDisk")
    let net1 = directoryURL("/Volumes/FirstNAS")
    let net2 = directoryURL("/Volumes/SecondNAS")
    let sub = dir(net1, "sub")
    var listed: [URL] = []
    var localityChecks: [URL] = []
    let result = NASNetworkVolumeLaunchProbe.probe(
        volumes: [local, net1, net2],
        isLocal: { url in
            localityChecks.append(url)
            return url == local
        },
        listDirectory: { url in
            listed.append(url)
            return url == net1 ? [directoryEntry(sub)] : []
        })

    #expect(result.attempted)
    #expect(result.level1Succeeded)
    #expect(result.level2Attempted == 1)
    #expect(result.level2Succeeded == 1)
    #expect(listed == [net1, sub], "本地卷跳过，且只对首个非本地卷做两级；第二个非本地卷不触碰")
    #expect(!localityChecks.contains(net2), "找到首个非本地卷后不再检查后续卷")
    #expect(result.recordsProbedVersion)
}

@Test func noNetworkVolumeDoesNotAttemptOrMark() {
    let local1 = directoryURL("/Volumes/Local1"), local2 = directoryURL("/Volumes/Local2")
    var listed: [URL] = []
    let allLocal = NASNetworkVolumeLaunchProbe.probe(
        volumes: [local1, local2], isLocal: { _ in true },
        listDirectory: { url in
            listed.append(url)
            return []
        })
    #expect(!allLocal.attempted)
    #expect(!allLocal.level1Succeeded)
    #expect(allLocal.level1EntryCount == 0)
    #expect(allLocal.level2Attempted == 0)
    #expect(allLocal.level2Succeeded == 0)
    #expect(allLocal.level1Failure == nil && allLocal.level2Failure == nil)
    #expect(!allLocal.recordsProbedVersion, "没有非本地卷时不记录 probedVersion，下次启动再试")
    #expect(listed.isEmpty)
    #expect(allLocal.logFields["attempted"] == "false")

    var emptyListed: [URL] = []
    let empty = NASNetworkVolumeLaunchProbe.probe(
        volumes: [], isLocal: { _ in false },
        listDirectory: { url in
            emptyListed.append(url)
            return []
        })
    #expect(!empty.attempted)
    #expect(!empty.recordsProbedVersion)
    #expect(emptyListed.isEmpty)
}

@Test func noSubdirectoriesStillCountsAsAttemptAndRecordsVersion() {
    let f1 = rootURL.appendingPathComponent("a.txt"), f2 = rootURL.appendingPathComponent("b.txt")
    var listed: [URL] = []
    let result = NASNetworkVolumeLaunchProbe.probe(
        volumes: [rootURL], isLocal: { _ in false },
        listDirectory: { url in
            listed.append(url)
            return [fileEntry(f1), fileEntry(f2)]
        })
    #expect(result.attempted)
    #expect(result.level1Succeeded)
    #expect(result.level1EntryCount == 2)
    #expect(result.level2Attempted == 0)
    #expect(result.level2Succeeded == 0)
    #expect(result.recordsProbedVersion, "已找到非本地卷并尝试第 1 级；即使没有子目录也记录版本")
    #expect(listed == [rootURL])
}

// MARK: - 错误容错

@Test func levelOneFailureIsToleratedAndStillCountsAsAttempt() {
    let netA = directoryURL("/Volumes/FirstNAS"), netB = directoryURL("/Volumes/SecondNAS")
    var listed: [URL] = []
    let result = NASNetworkVolumeLaunchProbe.probe(
        volumes: [netA, netB], isLocal: { _ in false },
        listDirectory: { url in
            listed.append(url)
            throw probeError(257, domain: "NSCocoaErrorDomain")
        })
    #expect(result.attempted)
    #expect(!result.level1Succeeded)
    #expect(result.level1EntryCount == 0)
    #expect(result.level2Attempted == 0)
    #expect(result.level2Succeeded == 0)
    #expect(result.level1Failure == "NSCocoaErrorDomain#257")
    #expect(result.level2Failure == nil)
    #expect(result.recordsProbedVersion, "找到非本地卷并尝试后记录版本，即使第 1 级列目录失败")
    #expect(listed == [netA], "第 1 级失败不回退到第二个非本地卷")
    #expect(result.logFields["level1"] == "failed")
    #expect(result.logFields["error"] == "NSCocoaErrorDomain#257")
}

@Test func levelTwoFailuresAreToleratedAndRemainingDirectoriesStillListed() {
    let a = dir(rootURL, "a"), b = dir(rootURL, "b"), c = dir(rootURL, "c"), d = dir(rootURL, "d")
    var listed: [URL] = []
    let result = NASNetworkVolumeLaunchProbe.probe(
        volumes: [rootURL], isLocal: { _ in false },
        listDirectory: { url in
            listed.append(url)
            switch url {
            case rootURL: return [directoryEntry(a), directoryEntry(b), directoryEntry(c), directoryEntry(d)]
            case a: throw probeError(13)
            case b: return [directoryEntry(dir(b, "ok"))]
            case c: throw probeError(2)
            default: return []
            }
        })
    #expect(result.attempted)
    #expect(result.level1Succeeded)
    #expect(result.level1EntryCount == 4)
    #expect(result.level2Attempted == 3, "上限 3：只列 a/b/c，d 不列")
    #expect(result.level2Succeeded == 1, "a 失败后仍继续列 b、c；b 成功")
    #expect(result.level1Failure == nil)
    #expect(result.level2Failure == "nas-probe-test#13", "记录首个第 2 级错误类别")
    #expect(result.recordsProbedVersion)
    #expect(listed == [rootURL, a, b, c])
    #expect(result.logFields["level2Attempted"] == "3")
    #expect(result.logFields["level2Succeeded"] == "1")
    #expect(result.logFields["error"] == "nas-probe-test#13")
}

// MARK: - 第 2 级上限

@Test func secondLevelCapIsConfigurableAndZeroOrNegativeSkipsIt() {
    let d1 = dir(rootURL, "d1"), d2 = dir(rootURL, "d2"), d3 = dir(rootURL, "d3")
    let cases: [(cap: Int, expected: [URL], attempted: Int)] = [
        (0, [rootURL], 0),
        (-1, [rootURL], 0),
        (1, [rootURL, d1], 1),
        (2, [rootURL, d1, d2], 2),
        (10, [rootURL, d1, d2, d3], 3),
    ]
    for item in cases {
        var listed: [URL] = []
        let result = NASNetworkVolumeLaunchProbe.probe(
            volumes: [rootURL], isLocal: { _ in false }, maxLevel2Directories: item.cap,
            listDirectory: { url in
                listed.append(url)
                return url == rootURL
                    ? [directoryEntry(d1), directoryEntry(d2), directoryEntry(d3)]
                    : []
            })
        #expect(listed == item.expected, "cap=\(item.cap) 的列目录顺序/数量")
        #expect(result.level2Attempted == item.attempted)
        #expect(result.level2Succeeded == item.attempted)
        #expect(result.attempted && result.recordsProbedVersion)
    }
}

// MARK: - 版本门控与默认值键

@Test func versionGateProbesOncePerNewVersionAfterConsent() {
    // 首次（未记录）→ 探测；同版本已记录 → 跳过；旧版本已记录而当前版本更新 → 探测。
    #expect(NASNetworkVolumeLaunchProbe.shouldProbe(consented: true, probedVersion: nil, currentVersion: "1.3.1"))
    #expect(NASNetworkVolumeLaunchProbe.shouldProbe(consented: true, probedVersion: "1.3.0", currentVersion: "1.3.1"))
    #expect(NASNetworkVolumeLaunchProbe.shouldProbe(consented: true, probedVersion: "", currentVersion: "1.3.1"))
    #expect(!NASNetworkVolumeLaunchProbe.shouldProbe(consented: true, probedVersion: "1.3.1", currentVersion: "1.3.1"))
    #expect(!NASNetworkVolumeLaunchProbe.shouldProbe(consented: true, probedVersion: " 1.3.1 ", currentVersion: "1.3.1"))
    #expect(NASNetworkVolumeLaunchProbe.shouldProbe(consented: true, probedVersion: "1.3.1", currentVersion: "1.3.2"))
    #expect(NASNetworkVolumeLaunchProbe.shouldProbe(consented: true, probedVersion: nil, currentVersion: " 1.3.1 "))

    // 未同意 in-app 说明：不探测（先走 confirmNetworkVolumeAccess，取消即返回）。
    #expect(!NASNetworkVolumeLaunchProbe.shouldProbe(consented: false, probedVersion: nil, currentVersion: "1.3.1"))
    #expect(!NASNetworkVolumeLaunchProbe.shouldProbe(consented: false, probedVersion: "1.3.0", currentVersion: "1.3.1"))

    // 当前版本取不到：无法做“每版本一次”门控，跳过探测（避免每次启动反复触碰网络卷）。
    #expect(!NASNetworkVolumeLaunchProbe.shouldProbe(consented: true, probedVersion: nil, currentVersion: ""))
    #expect(!NASNetworkVolumeLaunchProbe.shouldProbe(consented: true, probedVersion: "1.3.1", currentVersion: "   "))
}

@Test func defaultsKeysAndLimitsRemainStable() {
    #expect(NASNetworkVolumeLaunchProbe.consentKey == "nas.networkVolume.consented")
    #expect(NASNetworkVolumeLaunchProbe.probedVersionKey == "nas.networkVolume.probedVersion")
    #expect(NASNetworkVolumeLaunchProbe.defaultMaxLevel2Directories == 3)
}

// MARK: - 日志安全：不含卷名/共享名/路径

@Test func logFieldsNeverExposeVolumeNamesOrPaths() {
    let privateRoot = directoryURL("/Volumes/私人共享-SecretShare")
    let sub = dir(privateRoot, "秘密目录")
    var listed: [URL] = []
    let result = NASNetworkVolumeLaunchProbe.probe(
        volumes: [privateRoot], isLocal: { _ in false },
        listDirectory: { url in
            listed.append(url)
            if url == privateRoot { return [directoryEntry(sub)] }
            throw probeError(257, domain: "NSCocoaErrorDomain")
        })
    #expect(result.attempted && result.level1Succeeded && result.level2Attempted == 1)
    let fields = result.logFields
    // 字段集合固定；精确值证明只有层级/计数/错误类别（无卷名、共享名、子目录名、路径）。
    #expect(Set(fields.keys) == ["attempted", "level1", "level1Entries", "level2Attempted", "level2Succeeded", "error"])
    #expect(fields["attempted"] == "true")
    #expect(fields["level1"] == "ok")
    #expect(fields["level1Entries"] == "1")
    #expect(fields["level2Attempted"] == "1")
    #expect(fields["level2Succeeded"] == "0")
    #expect(fields["error"] == "NSCocoaErrorDomain#257")
    for value in fields.values {
        #expect(!value.contains("私人共享"), "日志字段不得包含卷名/共享名")
        #expect(!value.contains("SecretShare"))
        #expect(!value.contains("秘密目录"))
        #expect(!value.contains("/Volumes"), "日志字段不得包含挂载路径")
        #expect(!value.contains("/"), "日志字段值不含路径分隔符（第 2 级计数已拆成独立字段）")
        #expect(!value.contains(":"))
    }
    #expect(!listed.isEmpty)
}
