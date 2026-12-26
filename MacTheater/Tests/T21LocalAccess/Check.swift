// SPDX-License-Identifier: GPL-3.0-or-later
// T21 · M04 本地文件授权与外置卷自动只读（LocalFileAccess / MountedVolumes / ExternalVolumeAccess）
//       独立隔离验收 + 只读安全审查
//
// 被测：Sources/M04Storage/LocalFileAccess.swift、MountedVolumes.swift、ExternalVolumeAccess.swift
// 约束：只使用临时目录（FileManager.temporaryDirectory），只通过显式 fileURL 构造存储/登记表，
//       外置卷用注入的固定列表模拟（不依赖真实外置盘），不访问真实 Application Support，
//       不读写真实媒体文件。
//
// 输出：[PASS]/[FAIL] 行；ACCEPTANCE 为验收语义，SECURITY 为安全审查断言；
//       [NOTE] 为低风险观察（不计入失败）。任一 FAIL → 退出码 1。
import Foundation
import Darwin
import M04Storage

// MARK: - Harness

enum CheckKind: String {
    case acceptance = "ACC"
    case security = "SEC"
}

final class Harness: @unchecked Sendable {
    private let lock = NSLock()
    private var group = ""
    private var accPass = 0
    private var accFail = 0
    private var secPass = 0
    private var secFail = 0
    private var notes = 0
    private var failures: [String] = []

    func begin(_ title: String) {
        lock.lock(); group = title; lock.unlock()
        print("\n== \(title) ==")
    }

    @discardableResult
    func check(_ kind: CheckKind, _ name: String, _ condition: Bool,
               _ detail: @autoclosure () -> String = "") -> Bool {
        lock.lock()
        let g = group
        if condition {
            if kind == .acceptance { accPass += 1 } else { secPass += 1 }
            lock.unlock()
            print("[PASS] \(kind.rawValue).\(g).\(name)")
            return true
        }
        let text = detail()
        if kind == .acceptance { accFail += 1 } else { secFail += 1 }
        failures.append("\(kind.rawValue).\(g).\(name)\(text.isEmpty ? "" : " — \(text)")")
        lock.unlock()
        print("[FAIL] \(kind.rawValue).\(g).\(name)\(text.isEmpty ? "" : " — \(text)")")
        return false
    }

    func note(_ name: String, _ detail: String) {
        lock.lock(); notes += 1; lock.unlock()
        print("[NOTE] \(name) — \(detail)")
    }

    func summary() -> Int32 {
        lock.lock(); defer { lock.unlock() }
        print("\n===== SUMMARY (T21 M04LocalFileAccess) =====")
        print("ACCEPTANCE: \(accPass) passed, \(accFail) failed")
        print("SECURITY:   \(secPass) passed, \(secFail) failed")
        print("NOTES:      \(notes)")
        if !failures.isEmpty {
            print("\nFAILED CHECKS:")
            for f in failures { print("  - \(f)") }
        }
        if accFail == 0 && secFail == 0 {
            print("\nRESULT: PASS (acceptance + security)")
            return 0
        }
        print("\nRESULT: FAIL (\(accFail) acceptance, \(secFail) security finding(s))")
        return 1
    }
}

final class ConcurrentErrors: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

// MARK: - Fixture

nonisolated(unsafe) let fm = FileManager.default

final class Fixture {
    let root: URL

    init() throws {
        root = fm.temporaryDirectory.appendingPathComponent("t21-localaccess-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func url(_ relative: String) -> URL { root.appendingPathComponent(relative) }
    func path(_ relative: String) -> String { url(relative).path }
    func exists(_ relative: String) -> Bool { fm.fileExists(atPath: path(relative)) }

    @discardableResult
    func dir(_ relative: String) throws -> URL {
        let u = url(relative)
        try fm.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    @discardableResult
    func file(_ relative: String, _ contents: String = "fixture") throws -> URL {
        let u = url(relative)
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.data(using: .utf8)!.write(to: u)
        return u
    }

    @discardableResult
    func symlink(_ relative: String, to destination: URL) throws -> URL {
        let u = url(relative)
        try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: u, withDestinationURL: destination)
        return u
    }

    func store(_ relative: String) -> M04LocalFileAccess {
        M04LocalFileAccess(fileURL: url(relative))
    }

    func storeURL(_ relative: String) -> URL { url(relative) }

    func mode(_ relative: String) -> Int? {
        guard let attrs = try? fm.attributesOfItem(atPath: path(relative)),
              let number = attrs[.posixPermissions] as? NSNumber else { return nil }
        return number.intValue & 0o777
    }

    func cleanup() {
        // A read-only intermediate directory would make removal fail; normalise any leftover modes.
        let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil)
        while let item = enumerator?.nextObject() as? URL {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: item.path)
        }
        try? fm.removeItem(at: root)
    }
}

// MARK: - Small helpers

func lastPathComponent(_ path: String) -> String { (path as NSString).lastPathComponent }

func accessErrorName(_ error: Error?) -> String {
    guard let e = error as? M04LocalFileAccess.AccessError else {
        return "other(\(String(describing: error)))"
    }
    switch e {
    case .invalidPath: return "invalidPath"
    case .notDirectory: return "notDirectory"
    case .tooManyGrants: return "tooManyGrants"
    case .persistenceFailed: return "persistenceFailed"
    }
}

func isSortedBySpecificity(_ grants: [M04LocalGrant]) -> Bool {
    for i in 1..<grants.count {
        let previous = grants[i - 1].path
        let current = grants[i].path
        if previous.count < current.count { return false }
        if previous.count == current.count && previous > current { return false }
    }
    return true
}

func writeData(_ data: Data, to url: URL) -> Bool {
    (try? data.write(to: url)) != nil
}

// MARK: - Entry point

@main
struct T21LocalAccessChecks {
    static func main() {
        let harness = Harness()
        do {
            let fixture = try Fixture()
            defer { fixture.cleanup() }
            print("T21 M04LocalFileAccess isolated verification")
            print("fixture root: \(fixture.root.path)")
            try runAcceptance(harness, fixture)
            try runExternalVolumeAcceptance(harness, fixture)
            runIntegrationWiring(harness)
            try runSecurityAudit(harness, fixture)
        } catch {
            print("[FATAL] uncaught error: \(error)")
            exit(2)
        }
        exit(harness.summary())
    }
}

// MARK: - ACCEPTANCE

func runAcceptance(_ h: Harness, _ fx: Fixture) throws {
    try a01FreshStore(h, fx)
    try a02GrantAllReadOnly(h, fx)
    try a03GrantAllReadWrite(h, fx)
    try a04GrantRootAliases(h, fx)
    try a05SingleGrant(h, fx)
    try a06SymlinkSemantics(h, fx)
    try a07LongestMatch(h, fx)
    try a08Revoke(h, fx)
    try a09RestartPersistence(h, fx)
    try a10CorruptRecords(h, fx)
    try a11PathValidation(h, fx)
    try a12MaxGrants(h, fx)
    try a13PersistenceFailures(h, fx)
    try a14Concurrency(h, fx)
    try a15PublicAPI(h, fx)
}

func a01FreshStore(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A01-fresh-store")
    let store = fx.store("a01/store/grants.json")
    let tempChild = fx.path("a01/somewhere/file.txt")
    h.check(.acceptance, "fresh-store-grants-empty", store.grants().isEmpty)
    h.check(.acceptance, "fresh-store-loaderror-nil", store.loadError == nil,
            "loadError=\(store.loadError ?? "nil")")
    h.check(.acceptance, "fresh-store-no-file-written", !fx.exists("a01/store/grants.json"))
    h.check(.acceptance, "fresh-store-denies-read", !store.canRead("/etc/hosts"))
    h.check(.acceptance, "fresh-store-denies-write", !store.canWrite(tempChild))
    h.check(.acceptance, "fresh-store-effective-mode-nil", store.effectiveMode(for: "/etc/hosts") == nil)
    h.check(.acceptance, "fresh-store-rejects-relative-check", !store.canRead("relative/path"))
    h.check(.acceptance, "fresh-store-rejects-empty-check", !store.canRead(""))
}

func a02GrantAllReadOnly(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A02-grantAll-readOnly")
    let store = fx.store("a02/store/grants.json")
    let tempChild = fx.path("a02/media/clip.mkv")
    let grants = try store.grantAll(mode: .readOnly)
    guard let rootGrant = grants.first else {
        h.check(.acceptance, "grantAll-readOnly-returns-root", false, "empty grants")
        return
    }
    h.check(.acceptance, "grantAll-readOnly-returns-single-root",
            grants.count == 1 && rootGrant.path == "/" && rootGrant.mode == .readOnly,
            "grants=\(grants.map { "\($0.path):\($0.mode.rawValue)" })")
    h.check(.acceptance, "grantAll-readOnly-read-etc-hosts", store.canRead("/etc/hosts"))
    h.check(.acceptance, "grantAll-readOnly-not-write-etc-hosts", !store.canWrite("/etc/hosts"))
    h.check(.acceptance, "grantAll-readOnly-read-temp", store.canRead(tempChild))
    h.check(.acceptance, "grantAll-readOnly-not-write-temp", !store.canWrite(tempChild))
    h.check(.acceptance, "grantAll-readOnly-root-readable", store.canRead("/"))
    h.check(.acceptance, "grantAll-readOnly-root-not-writable", !store.canWrite("/"))
    h.check(.acceptance, "grantAll-readOnly-display-name",
            rootGrant.displayName == "全部本地文件", "displayName=\(rootGrant.displayName)")
}

func a03GrantAllReadWrite(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A03-grantAll-readWrite")
    let store = fx.store("a03/store/grants.json")
    let tempChild = fx.path("a03/media/clip.mkv")
    let grants = try store.grantAll(mode: .readWrite)
    h.check(.acceptance, "grantAll-readWrite-returns-root",
            grants.count == 1 && grants[0].path == "/" && grants[0].mode == .readWrite)
    h.check(.acceptance, "grantAll-readWrite-write-temp", store.canWrite(tempChild))
    h.check(.acceptance, "grantAll-readWrite-read-temp", store.canRead(tempChild))
    h.check(.acceptance, "grantAll-readWrite-write-etc-hosts-mode", store.canWrite("/etc/hosts"))
}

func a04GrantRootAliases(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A04-grant-root-aliases")
    let store = fx.store("a04/store/grants.json")
    let dirA = try fx.dir("a04/dirA")
    _ = try store.grant(path: dirA.path, mode: .readOnly)
    let afterSlash = try store.grant(path: "/", mode: .readWrite)
    h.check(.acceptance, "grant-slash-behaves-like-grantAll",
            afterSlash.count == 1 && afterSlash[0].path == "/" && afterSlash[0].mode == .readWrite,
            "grants=\(afterSlash.map { "\($0.path):\($0.mode.rawValue)" })")
    let afterDoubleSlash = try store.grant(path: "//", mode: .readOnly)
    h.check(.acceptance, "grant-double-slash-canonicalises-to-root",
            afterDoubleSlash.count == 1 && afterDoubleSlash[0].path == "/" && afterDoubleSlash[0].mode == .readOnly,
            "grants=\(afterDoubleSlash.map { "\($0.path):\($0.mode.rawValue)" })")
    h.check(.acceptance, "grant-all-replaces-existing-grants",
            store.grants().count == 1 && store.grants()[0].path == "/")
}

func a05SingleGrant(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A05-single-grant")
    let store = fx.store("a05/store/grants.json")
    let dirA = try fx.dir("a05/a")
    let sibling = try fx.dir("a05/ab")
    let child = "\(dirA.path)/clip.mkv"
    let siblingChild = "\(sibling.path)/clip.mkv"
    let grants = try store.grant(path: dirA.path, mode: .readWrite)
    h.check(.acceptance, "single-grant-returns-one", grants.count == 1 && grants[0].mode == .readWrite)
    h.check(.acceptance, "single-grant-identity", grants[0].id == grants[0].path)
    h.check(.acceptance, "single-grant-display-name", grants[0].displayName == "a",
            "displayName=\(grants[0].displayName)")
    h.check(.acceptance, "single-grant-read-child", store.canRead(child))
    h.check(.acceptance, "single-grant-write-child", store.canWrite(child))
    h.check(.acceptance, "single-grant-directory-itself-readable", store.canRead(dirA.path))
    h.check(.acceptance, "single-grant-directory-itself-writable", store.canWrite(dirA.path))
    h.check(.acceptance, "single-grant-prefix-boundary-sibling-denied", !store.canRead(siblingChild))
    h.check(.acceptance, "single-grant-effective-mode", store.effectiveMode(for: child) == .readWrite)
    let regranted = try store.grant(path: dirA.path, mode: .readOnly)
    h.check(.acceptance, "single-grant-regrant-updates-mode-dedupes",
            regranted.count == 1 && regranted[0].mode == .readOnly && !store.canWrite(child),
            "grants=\(regranted.map { "\($0.path):\($0.mode.rawValue)" })")
    let trailing = try store.grant(path: dirA.path + "/", mode: .readOnly)
    h.check(.acceptance, "single-grant-trailing-slash-dedupes", trailing.count == 1)
    let dot = try store.grant(path: dirA.path + "/./", mode: .readOnly)
    h.check(.acceptance, "single-grant-dot-component-dedupes", dot.count == 1)
}

func a06SymlinkSemantics(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A06-symlink-semantics")
    let store = fx.store("a06/store/grants.json")
    let inside = try fx.dir("a06/inside")
    let outsideFile = try fx.file("a06/outside/secret.txt")
    let outsideDir = try fx.dir("a06/outside/dir")
    _ = try fx.file("a06/outside/dir/existing.txt")
    let insideFile = try fx.file("a06/inside/regular.txt")
    _ = try fx.symlink("a06/inside/linkOutsideFile", to: outsideFile)
    let linkOutsideFile = fx.url("a06/inside/linkOutsideFile")
    _ = try fx.symlink("a06/inside/linkOutsideDir", to: outsideDir)
    let linkOutsideDir = fx.url("a06/inside/linkOutsideDir")
    _ = try fx.symlink("a06/inside/linkInsideFile", to: insideFile)
    let linkInsideFile = fx.url("a06/inside/linkInsideFile")
    _ = try store.grant(path: inside.path, mode: .readWrite)
    h.check(.acceptance, "symlink-outside-file-read-denied", !store.canRead(linkOutsideFile.path))
    h.check(.acceptance, "symlink-outside-file-write-denied", !store.canWrite(linkOutsideFile.path))
    h.check(.acceptance, "symlink-outside-dir-existing-child-denied",
            !store.canRead(linkOutsideDir.appendingPathComponent("existing.txt").path))
    h.check(.acceptance, "symlink-inside-file-allowed", store.canRead(insideFile.path) && store.canWrite(insideFile.path))
    h.check(.acceptance, "symlink-inside-link-allowed",
            store.canRead(linkInsideFile.path) && store.canWrite(linkInsideFile.path))
    h.check(.acceptance, "grant-canonicalises-symlinked-directory",
            store.grants().count == 1 && lastPathComponent(store.grants()[0].path) == "inside",
            "grant path=\(store.grants().first?.path ?? "nil")")
    // Granting through a symlink stores the target identity and dedupes with a later real-path grant.
    let linkStore = fx.store("a06b/store/grants.json")
    let real = try fx.dir("a06b/realTarget")
    let link = try fx.symlink("a06b/linkToReal", to: real)
    let viaLink = try linkStore.grant(path: link.path, mode: .readOnly)
    h.check(.acceptance, "grant-via-symlink-stores-target",
            viaLink.count == 1 && lastPathComponent(viaLink[0].path) == "realTarget",
            "stored=\(viaLink.first?.path ?? "nil")")
    let viaReal = try linkStore.grant(path: real.path, mode: .readWrite)
    h.check(.acceptance, "grant-via-symlink-dedupes-with-real-path",
            viaReal.count == 1 && viaReal[0].mode == .readWrite,
            "grants=\(viaReal.map { "\($0.path):\($0.mode.rawValue)" })")
}

func a07LongestMatch(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A07-longest-match")
    // readWrite parent, readOnly child -> child wins for its subtree.
    let store = fx.store("a07/store/grants.json")
    let parent = try fx.dir("a07/parent")
    let child = try fx.dir("a07/parent/protected")
    let other = try fx.dir("a07/parent/public")
    _ = try store.grant(path: parent.path, mode: .readWrite)
    let grants = try store.grant(path: child.path, mode: .readOnly)
    h.check(.acceptance, "longest-match-order", isSortedBySpecificity(grants),
            "grants=\(grants.map(\.path))")
    h.check(.acceptance, "longest-match-first-is-child",
            grants.first.map { lastPathComponent($0.path) == "protected" } == true)
    h.check(.acceptance, "child-readOnly-overrides-parent-readWrite",
            store.canRead("\(child.path)/clip.mkv") && !store.canWrite("\(child.path)/clip.mkv"))
    h.check(.acceptance, "parent-outside-child-stays-readWrite",
            store.canWrite("\(other.path)/clip.mkv"))
    h.check(.acceptance, "existing-file-in-child-not-writable",
            { _ = try? fx.file("a07/parent/protected/existing.txt"); return !store.canWrite("\(child.path)/existing.txt") }())
    // readOnly parent, readWrite child -> child wins.
    let store2 = fx.store("a07b/store/grants.json")
    let parent2 = try fx.dir("a07b/parent")
    let child2 = try fx.dir("a07b/parent/writable")
    _ = try store2.grant(path: parent2.path, mode: .readOnly)
    _ = try store2.grant(path: child2.path, mode: .readWrite)
    h.check(.acceptance, "child-readWrite-overrides-parent-readOnly",
            store2.canWrite("\(child2.path)/clip.mkv")
                && !store2.canWrite("\(parent2.path)/other.mkv")
                && store2.canRead("\(parent2.path)/other.mkv"))
    // root readOnly + child readWrite.
    let store3 = fx.store("a07c/store/grants.json")
    let child3 = try fx.dir("a07c/child")
    _ = try store3.grantAll(mode: .readOnly)
    _ = try store3.grant(path: child3.path, mode: .readWrite)
    h.check(.acceptance, "root-readOnly-child-readWrite",
            store3.canWrite("\(child3.path)/x.mkv")
                && !store3.canWrite("/etc/hosts")
                && store3.canRead("/etc/hosts"))
}

func a08Revoke(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A08-revoke")
    let store = fx.store("a08/store/grants.json")
    let a = try fx.dir("a08/a")
    let b = try fx.dir("a08/b")
    _ = try store.grant(path: a.path, mode: .readWrite)
    _ = try store.grant(path: b.path, mode: .readOnly)
    let afterB = try store.revoke(path: b.path)
    h.check(.acceptance, "revoke-exact-path-removes-only-that-grant",
            afterB.count == 1 && lastPathComponent(afterB[0].path) == "a",
            "grants=\(afterB.map(\.path))")
    h.check(.acceptance, "revoked-path-no-longer-readable", !store.canRead("\(b.path)/clip.mkv"))
    h.check(.acceptance, "unrevoked-grant-preserved", store.canRead("\(a.path)/clip.mkv"))
    let afterA = try store.revoke(path: a.path)
    h.check(.acceptance, "revoke-last-grant-empty", afterA.isEmpty && store.grants().isEmpty)
    let missing = try store.revoke(path: fx.path("a08/does-not-exist"))
    h.check(.acceptance, "revoke-missing-path-is-noop", missing.isEmpty)
    var relativeError: Error?
    do { _ = try store.revoke(path: "relative/path") } catch { relativeError = error }
    h.check(.acceptance, "revoke-relative-path-rejected", relativeError != nil)
    var emptyError: Error?
    do { _ = try store.revoke(path: "") } catch { emptyError = error }
    h.check(.acceptance, "revoke-empty-path-rejected", emptyError != nil)
    _ = try store.grantAll(mode: .readOnly)
    let afterRoot = try store.revoke(path: "/")
    h.check(.acceptance, "revoke-root-grant", afterRoot.isEmpty && !store.canRead("/etc/hosts"))
    let deletedDir = try fx.dir("a08/deleted")
    _ = try store.grant(path: deletedDir.path, mode: .readOnly)
    try fm.removeItem(at: deletedDir)
    let afterDeleted = try store.revoke(path: deletedDir.path)
    h.check(.acceptance, "revoke-deleted-directory", afterDeleted.isEmpty && store.grants().isEmpty,
            "grants=\(afterDeleted.map(\.path))")
    _ = try store.grant(path: a.path, mode: .readWrite)
    let afterAll = try store.revokeAll()
    h.check(.acceptance, "revokeAll-empty", afterAll.isEmpty && store.grants().isEmpty)
    h.check(.acceptance, "revokeAll-denies", !store.canRead("\(a.path)/clip.mkv"))
    let reloaded = M04LocalFileAccess(fileURL: fx.storeURL("a08/store/grants.json"))
    h.check(.acceptance, "revokeAll-persisted", reloaded.loadError == nil && reloaded.grants().isEmpty)
}

func a09RestartPersistence(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A09-restart-persistence")
    let storeRelative = "a09/store/grants.json"
    let fileURL = fx.storeURL(storeRelative)
    let a = try fx.dir("a09/A")
    let b = try fx.dir("a09/B")
    let first = M04LocalFileAccess(fileURL: fileURL)
    _ = try first.grant(path: a.path, mode: .readWrite)
    _ = try first.grant(path: b.path, mode: .readOnly)
    let persisted = first.grants()
    h.check(.acceptance, "persist-file-created", fx.exists(storeRelative))
    h.check(.acceptance, "persist-file-mode-0600", fx.mode(storeRelative) == 0o600,
            "mode=\(fx.mode(storeRelative).map { String($0, radix: 8) } ?? "nil")")
    let storeDirectory = "a09/store"
    h.check(.acceptance, "persist-directory-mode-0700", fx.mode(storeDirectory) == 0o700,
            "mode=\(fx.mode(storeDirectory).map { String($0, radix: 8) } ?? "nil")")
    h.check(.acceptance, "persist-no-temporary-leftovers",
            ((try? fm.contentsOfDirectory(atPath: fx.path(storeDirectory))) ?? []).sorted() == ["grants.json"],
            "entries=\((try? fm.contentsOfDirectory(atPath: fx.path(storeDirectory))) ?? [])")

    // JSON document shape: version == 1, one record per grant, canonical absolute paths, modes as raw values.
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any]
    let jsonGrants = object?["grants"] as? [[String: Any]] ?? []
    h.check(.acceptance, "persist-json-version-1", (object?["version"] as? Int) == 1,
            "version=\(String(describing: object?["version"]))")
    h.check(.acceptance, "persist-json-grant-count", jsonGrants.count == persisted.count)
    let jsonPaths = jsonGrants.compactMap { $0["path"] as? String }
    h.check(.acceptance, "persist-json-order-matches-grants", jsonPaths == persisted.map(\.path),
            "json=\(jsonPaths) memory=\(persisted.map(\.path))")
    h.check(.acceptance, "persist-json-absolute-paths", jsonPaths.allSatisfy { $0.hasPrefix("/") })
    let jsonModes = jsonGrants.compactMap { $0["mode"] as? String }
    h.check(.acceptance, "persist-json-modes",
            jsonModes == persisted.map { $0.mode.rawValue }, "jsonModes=\(jsonModes)")
    let jsonDates = jsonGrants.compactMap { $0["grantedAt"] as? Double }
    h.check(.acceptance, "persist-json-grantedAt-roundtrip",
            jsonDates.count == persisted.count
                && zip(jsonDates, persisted).allSatisfy { abs($0 - $1.grantedAt.timeIntervalSinceReferenceDate) < 1.0 },
            "json=\(jsonDates)")

    // New instance (simulated restart) sees the same grants and semantics.
    let second = M04LocalFileAccess(fileURL: fileURL)
    let reloaded = second.grants()
    h.check(.acceptance, "restart-loaderror-nil", second.loadError == nil,
            "loadError=\(second.loadError ?? "nil")")
    h.check(.acceptance, "restart-grant-count", reloaded.count == 2, "count=\(reloaded.count)")
    h.check(.acceptance, "restart-modes-preserved", {
        let map = Dictionary(uniqueKeysWithValues: reloaded.map { (lastPathComponent($0.path), $0.mode) })
        return map["A"] == .readWrite && map["B"] == .readOnly
    }(), "grants=\(reloaded.map { "\(lastPathComponent($0.path)):\($0.mode.rawValue)" })")
    h.check(.acceptance, "restart-order-by-specificity", isSortedBySpecificity(reloaded))
    h.check(.acceptance, "restart-canRead-canWrite",
            second.canRead("\(a.path)/clip.mkv") && second.canWrite("\(a.path)/clip.mkv")
                && second.canRead("\(b.path)/clip.mkv") && !second.canWrite("\(b.path)/clip.mkv"))

    // An update from the reloaded instance persists for a third instance.
    _ = try second.revoke(path: b.path)
    let third = M04LocalFileAccess(fileURL: fileURL)
    h.check(.acceptance, "restart-after-revoke", third.loadError == nil && third.grants().count == 1,
            "count=\(third.grants().count)")

    // Rewriting an existing record must keep the restrictive file mode.
    _ = try third.grant(path: b.path, mode: .readOnly)
    _ = try third.revoke(path: b.path)
    h.check(.acceptance, "persist-file-mode-0600-after-rewrites", fx.mode(storeRelative) == 0o600,
            "mode=\(fx.mode(storeRelative).map { String($0, radix: 8) } ?? "nil")")
}

func a10CorruptRecords(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A10-corrupt-records")
    // Invalid JSON: loadError must be surfaced; grants must stay empty (never silently "all revoked").
    let garbageRelative = "a10-garbage/store/grants.json"
    try fx.file(garbageRelative, "{this is not json")
    let garbageURL = fx.storeURL(garbageRelative)
    let garbageBefore = try Data(contentsOf: garbageURL)
    let garbageStore = M04LocalFileAccess(fileURL: garbageURL)
    h.check(.acceptance, "corrupt-json-loaderror", garbageStore.loadError != nil,
            "loadError=\(garbageStore.loadError ?? "nil")")
    h.check(.acceptance, "corrupt-json-grants-empty", garbageStore.grants().isEmpty)
    h.check(.acceptance, "corrupt-json-denies", !garbageStore.canRead("/etc/hosts"))
    h.check(.acceptance, "corrupt-json-not-rewritten", (try? Data(contentsOf: garbageURL)) == garbageBefore)

    // Empty file behaves like an unreadable record.
    let emptyRelative = "a10-empty/store/grants.json"
    try fx.file(emptyRelative, "")
    let emptyStore = M04LocalFileAccess(fileURL: fx.storeURL(emptyRelative))
    h.check(.acceptance, "empty-record-loaderror", emptyStore.loadError != nil && emptyStore.grants().isEmpty)

    // Wrong JSON shape.
    let shapeRelative = "a10-shape/store/grants.json"
    try fx.file(shapeRelative, #"{"version":1,"grants":{"path":"/tmp"}}"#)
    let shapeStore = M04LocalFileAccess(fileURL: fx.storeURL(shapeRelative))
    h.check(.acceptance, "wrong-shape-loaderror", shapeStore.loadError != nil && shapeStore.grants().isEmpty)

    // Oversized record (> 64 KiB) is rejected as unreadable.
    let bigRelative = "a10-big/store/grants.json"
    let bigURL = try fx.file(bigRelative, "{}")
    try Data(repeating: 0x20, count: 70_000).write(to: bigURL)
    let bigStore = M04LocalFileAccess(fileURL: bigURL)
    h.check(.acceptance, "oversized-record-loaderror", bigStore.loadError != nil && bigStore.grants().isEmpty)

    // A syntactically valid record with one bad entry: good entries load, bad ones are dropped.
    let invalidRelative = "a10-invalid/store/grants.json"
    let now = Date().timeIntervalSinceReferenceDate
    let validDir = try fx.dir("a10-invalid/good")
    let json = """
    {"version":1,"grants":[
      {"path":"relative/path","mode":"readOnly","grantedAt":\(now)},
      {"path":"\(validDir.path)","mode":"readWrite","grantedAt":\(now)},
      {"path":"\(validDir.path)","mode":"readOnly","grantedAt":\(now)}
    ]}
    """
    try fx.file(invalidRelative, json)
    let invalidStore = M04LocalFileAccess(fileURL: fx.storeURL(invalidRelative))
    h.check(.acceptance, "invalid-entry-filtered",
            invalidStore.loadError != nil
                && invalidStore.grants().count == 1
                && invalidStore.grants()[0].mode == .readWrite,
            "loadError=\(invalidStore.loadError ?? "nil") grants=\(invalidStore.grants().map { "\($0.path):\($0.mode.rawValue)" })")
}

func a11PathValidation(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A11-path-validation")
    let store = fx.store("a11/store/grants.json")
    let dirA = try fx.dir("a11/dirA")
    let fileA = try fx.file("a11/plain.txt")
    let emptyError = captureError { _ = try store.grant(path: "", mode: .readOnly) }
    h.check(.acceptance, "grant-empty-path-rejected", accessErrorName(emptyError) == "invalidPath",
            "error=\(accessErrorName(emptyError))")
    let relativeError = captureError { _ = try store.grant(path: "relative/dir", mode: .readOnly) }
    h.check(.acceptance, "grant-relative-path-rejected", accessErrorName(relativeError) == "invalidPath",
            "error=\(accessErrorName(relativeError))")
    let nulError = captureError { _ = try store.grant(path: "/tmp/a\u{0}b", mode: .readOnly) }
    h.check(.acceptance, "grant-nul-path-rejected", accessErrorName(nulError) == "invalidPath",
            "error=\(accessErrorName(nulError))")
    let longPath = "/" + String(repeating: "a", count: 5000)
    let longError = captureError { _ = try store.grant(path: longPath, mode: .readOnly) }
    h.check(.acceptance, "grant-overlong-path-rejected", accessErrorName(longError) == "invalidPath",
            "error=\(accessErrorName(longError))")
    let fileError = captureError { _ = try store.grant(path: fileA.path, mode: .readOnly) }
    h.check(.acceptance, "grant-non-directory-rejected", accessErrorName(fileError) == "notDirectory",
            "error=\(accessErrorName(fileError))")
    let symlinkToFile = try fx.symlink("a11/link-to-file", to: fileA)
    let symlinkFileError = captureError { _ = try store.grant(path: symlinkToFile.path, mode: .readOnly) }
    h.check(.acceptance, "grant-symlink-to-file-rejected", accessErrorName(symlinkFileError) == "notDirectory",
            "error=\(accessErrorName(symlinkFileError))")
    let missingError = captureError { _ = try store.grant(path: fx.path("a11/missing-dir"), mode: .readOnly) }
    h.check(.acceptance, "grant-missing-directory-rejected", accessErrorName(missingError) == "invalidPath",
            "error=\(accessErrorName(missingError))")
    h.check(.acceptance, "check-nul-path-denied", !store.canRead("/tmp/a\u{0}b"))
    h.check(.acceptance, "check-overlong-path-denied", !store.canRead(longPath))
    h.check(.acceptance, "check-relative-path-denied", !store.canRead("relative/path"))
    h.check(.acceptance, "check-empty-path-denied", !store.canRead(""))
    _ = try store.grant(path: dirA.path, mode: .readOnly)
    h.check(.acceptance, "grant-directory-with-trailing-slash",
            (try? store.grant(path: dirA.path + "/", mode: .readOnly))?.count == 1)
    h.note("unused-notDirectory-error",
           "AccessError.notDirectory is declared but never thrown: canonicalDirectory() failures (missing path, regular file, symlink to file) all map to .invalidPath. Either throw .notDirectory for existing non-directories or remove the case.")
}

func a12MaxGrants(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A12-max-grants")
    let store = fx.store("a12/store/grants.json")
    var directories: [URL] = []
    for index in 0..<64 {
        directories.append(try fx.dir(String(format: "a12/dir-%02d", index)))
    }
    for directory in directories {
        _ = try store.grant(path: directory.path, mode: .readOnly)
    }
    h.check(.acceptance, "max-grants-64-accepted", store.grants().count == 64, "count=\(store.grants().count)")
    let overflowDir = try fx.dir("a12/overflow")
    let overflow = captureError { _ = try store.grant(path: overflowDir.path, mode: .readOnly) }
    h.check(.acceptance, "max-grants-65th-rejected", accessErrorName(overflow) == "tooManyGrants",
            "error=\(accessErrorName(overflow))")
    h.check(.acceptance, "max-grants-cache-unchanged", store.grants().count == 64)
    _ = try store.revoke(path: directories[0].path)
    let refilled = captureError { _ = try store.grant(path: directories[0].path, mode: .readOnly) }
    h.check(.acceptance, "max-grants-after-revoke-accepts", refilled == nil && store.grants().count == 64,
            "error=\(accessErrorName(refilled))")
    let all = try store.grantAll(mode: .readOnly)
    h.check(.acceptance, "grantAll-overrides-max", all.count == 1)
}

func a13PersistenceFailures(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A13-persistence-failures")
    // Grant cannot be persisted when the store directory cannot be created.
    let readOnlyParent = try fx.dir("a13/readonly")
    let store = M04LocalFileAccess(fileURL: readOnlyParent.appendingPathComponent("sub/grants.json"))
    let allowed = try fx.dir("a13/granted")
    try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: readOnlyParent.path)
    let grantError = captureError { _ = try store.grant(path: allowed.path, mode: .readOnly) }
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: readOnlyParent.path)
    h.check(.acceptance, "grant-persistence-failure-thrown",
            accessErrorName(grantError) == "persistenceFailed", "error=\(accessErrorName(grantError))")
    h.check(.acceptance, "grant-persistence-failure-keeps-cache-empty",
            store.grants().isEmpty && !store.canRead("\(allowed.path)/clip.mkv"))

    // Failed revoke persistence must not mutate the in-memory cache. Simulate the failure by
    // replacing the record directory with a regular file after the record was written (chmod(0500)
    // cannot work: persist() itself re-applies the 0700 directory mode before writing).
    let store2 = M04LocalFileAccess(fileURL: fx.storeURL("a13b/store/grants.json"))
    let granted = try fx.dir("a13b/granted")
    _ = try store2.grant(path: granted.path, mode: .readWrite)
    let recordDirectory = fx.url("a13b/store")
    try fm.removeItem(at: recordDirectory)
    try "blocking".write(to: recordDirectory, atomically: false, encoding: .utf8)
    let revokeError = captureError { _ = try store2.revoke(path: granted.path) }
    try fm.removeItem(at: recordDirectory)
    h.check(.acceptance, "revoke-persistence-failure-thrown",
            accessErrorName(revokeError) == "persistenceFailed", "error=\(accessErrorName(revokeError))")
    h.check(.acceptance, "revoke-persistence-failure-keeps-cache",
            store2.grants().count == 1 && store2.canWrite("\(granted.path)/clip.mkv"))
}

func a14Concurrency(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A14-concurrency")
    let storeRelative = "a14/store/grants.json"
    let store = fx.store(storeRelative)
    var directories: [URL] = []
    for index in 0..<24 {
        directories.append(try fx.dir(String(format: "a14/dir-%02d", index)))
    }
    let grantErrors = ConcurrentErrors()
    let grantDirs = directories
    DispatchQueue.concurrentPerform(iterations: grantDirs.count) { index in
        do {
            _ = try store.grant(path: grantDirs[index].path,
                                mode: index % 2 == 0 ? .readWrite : .readOnly)
        } catch {
            grantErrors.append("grant \(index): \(error)")
        }
    }
    h.check(.acceptance, "concurrent-grants-no-errors", grantErrors.all.isEmpty,
            "\(grantErrors.all.prefix(3))")
    h.check(.acceptance, "concurrent-grants-all-visible", store.grants().count == grantDirs.count,
            "count=\(store.grants().count)")
    let reloaded = M04LocalFileAccess(fileURL: fx.storeURL(storeRelative))
    h.check(.acceptance, "concurrent-grants-all-persisted",
            reloaded.loadError == nil && reloaded.grants().count == grantDirs.count,
            "count=\(reloaded.grants().count) loadError=\(reloaded.loadError ?? "nil")")

    // Concurrent readers must observe a consistent snapshot (no torn/temporary modes).
    let readMismatches = ConcurrentErrors()
    let readStore = store
    DispatchQueue.concurrentPerform(iterations: 400) { iteration in
        let index = iteration % grantDirs.count
        let directory = grantDirs[index]
        let expectedWrite = index % 2 == 0
        let canWrite = readStore.canWrite(directory.appendingPathComponent("probe.mkv").path)
        let canRead = readStore.canRead(directory.appendingPathComponent("probe.mkv").path)
        let mode = readStore.effectiveMode(for: directory.path)
        if canWrite != expectedWrite || !canRead || mode == nil {
            readMismatches.append("iteration \(iteration): canWrite=\(canWrite) expected=\(expectedWrite) canRead=\(canRead) mode=\(String(describing: mode))")
        }
        if readStore.grants().count != grantDirs.count {
            readMismatches.append("iteration \(iteration): grants count \(readStore.grants().count)")
        }
    }
    h.check(.acceptance, "concurrent-readers-consistent", readMismatches.all.isEmpty,
            "\(readMismatches.all.prefix(3))")

    let revokeErrors = ConcurrentErrors()
    DispatchQueue.concurrentPerform(iterations: grantDirs.count) { index in
        do {
            _ = try store.revoke(path: grantDirs[index].path)
        } catch {
            revokeErrors.append("revoke \(index): \(error)")
        }
    }
    h.check(.acceptance, "concurrent-revokes-no-errors", revokeErrors.all.isEmpty,
            "\(revokeErrors.all.prefix(3))")
    h.check(.acceptance, "concurrent-revokes-empty", store.grants().isEmpty)
    let emptyReload = M04LocalFileAccess(fileURL: fx.storeURL(storeRelative))
    h.check(.acceptance, "concurrent-revokes-persisted", emptyReload.grants().isEmpty)

    // Two instances writing the same record concurrently must not corrupt it (last-writer-wins).
    let sharedRelative = "a14b/store/grants.json"
    let instanceA = M04LocalFileAccess(fileURL: fx.storeURL(sharedRelative))
    let instanceB = M04LocalFileAccess(fileURL: fx.storeURL(sharedRelative))
    let dirA = try fx.dir("a14b/a")
    let dirB = try fx.dir("a14b/b")
    let multiErrors = ConcurrentErrors()
    DispatchQueue.concurrentPerform(iterations: 2) { which in
        do {
            if which == 0 {
                _ = try instanceA.grant(path: dirA.path, mode: .readWrite)
            } else {
                _ = try instanceB.grant(path: dirB.path, mode: .readWrite)
            }
        } catch {
            multiErrors.append("multi-instance \(which): \(error)")
        }
    }
    let sharedReload = M04LocalFileAccess(fileURL: fx.storeURL(sharedRelative))
    h.check(.acceptance, "multi-instance-write-record-not-corrupted",
            sharedReload.loadError == nil && sharedReload.grants().count == 1,
            "errors=\(multiErrors.all) loadError=\(sharedReload.loadError ?? "nil") count=\(sharedReload.grants().count)")
    h.note("cross-instance-unsynchronised",
           "Concurrent writes from two M04LocalFileAccess instances for the same grants.json are atomic but unlocked: the last writer wins, the other instance's cache diverges, and the non-winning atomicWrite can throw persistenceFailed (observed errors=\(multiErrors.all)). Fine for the single-instance UI; document single-instance ownership or add inter-process locking if multi-process use is intended.")
}

func a15PublicAPI(_ h: Harness, _ fx: Fixture) throws {
    h.begin("A15-public-api")
    h.check(.acceptance, "mode-isWritable", M04LocalGrant.Mode.readOnly.isWritable == false
                && M04LocalGrant.Mode.readWrite.isWritable)
    h.check(.acceptance, "mode-title", M04LocalGrant.Mode.readOnly.title == "只读"
                && M04LocalGrant.Mode.readWrite.title == "读写")
    let nested = M04LocalGrant(path: "/tmp/movies/clip.mkv", mode: .readOnly)
    h.check(.acceptance, "grant-display-name-last-component", nested.displayName == "clip.mkv")
    h.check(.acceptance, "grant-id-is-path", nested.id == "/tmp/movies/clip.mkv")
    let now = Date()
    h.check(.acceptance, "grant-equatable",
            M04LocalGrant(path: "/tmp/a", mode: .readOnly, grantedAt: now)
                == M04LocalGrant(path: "/tmp/a", mode: .readOnly, grantedAt: now))
    let store = fx.store("a15/store/grants.json")
    let a = try fx.dir("a15/a")
    _ = try store.grant(path: a.path, mode: .readOnly)
    h.check(.acceptance, "grants-view-is-sorted-array", isSortedBySpecificity(store.grants()))
}

func captureError(_ body: () throws -> Void) -> Error? {
    do { try body(); return nil } catch { return error }
}

// MARK: - SECURITY AUDIT

func runSecurityAudit(_ h: Harness, _ fx: Fixture) throws {
    try s02SymlinkNonexistentChildEscape(h, fx)
    try s03DanglingSymlinkEscape(h, fx)
    try s04ReadOnlyOverrideViaSymlinkAlias(h, fx)
    try s05ReadOnlyOverrideViaCaseVariant(h, fx)
    try s06DotDotAfterSymlinkEscape(h, fx)
    try s07RevokeAfterSymlinkReplacement(h, fx)
    try securityNotes(h, fx)
}

/// The documented invariant is "path is canonical (symlinks resolved) so later access checks cannot
/// be redirected by replacing a component with a link". For paths that do not exist yet (the normal
/// download-target case) Foundation's resolvingSymlinksInPath() returns the input unchanged, so an
/// intermediate symlink inside a granted folder is NOT resolved. Write access is granted for a path
/// that the kernel will resolve outside the grant.
func s02SymlinkNonexistentChildEscape(_ h: Harness, _ fx: Fixture) throws {
    h.begin("S02-symlink-nonexistent-child")
    let store = fx.store("s02/store/grants.json")
    let granted = try fx.dir("s02/granted")
    let outside = try fx.dir("s02/outside")
    let link = try fx.symlink("s02/granted/linkToOutside", to: outside)
    _ = try store.grant(path: granted.path, mode: .readWrite)
    let intended = link.appendingPathComponent("created.txt")
    let allowed = store.canWrite(intended.path)
    var escaped = false
    if allowed && writeData(Data("escape".utf8), to: intended) {
        escaped = fx.exists("s02/outside/created.txt")
    }
    h.check(.security, "nonexistent-path-through-dir-symlink-denied", !allowed,
            "canWrite=\(allowed) (expected false): write through granted-dir symlink actually lands outside grant=\(escaped); canonicalisation does not resolve symlinks for not-yet-existing paths")
}

/// A dangling symlink planted inside a granted folder resolves to nothing, so the check treats it as
/// an ordinary path inside the grant. Writing through it creates the file at the link target, which is
/// outside the granted tree (e.g. ~/Library/LaunchAgents/*.plist).
func s03DanglingSymlinkEscape(_ h: Harness, _ fx: Fixture) throws {
    h.begin("S03-dangling-symlink")
    let store = fx.store("s03/store/grants.json")
    let granted = try fx.dir("s03/granted")
    let outside = try fx.dir("s03/outside")
    let target = outside.appendingPathComponent("created-by-symlink.txt")
    let evil = try fx.symlink("s03/granted/evil", to: target)
    _ = try store.grant(path: granted.path, mode: .readWrite)
    let allowed = store.canWrite(evil.path)
    var escaped = false
    if allowed && writeData(Data("escape".utf8), to: evil) {
        escaped = fx.exists("s03/outside/created-by-symlink.txt")
    }
    h.check(.security, "dangling-symlink-target-create-denied", !allowed,
            "canWrite=\(allowed) (expected false): dangling link target outside grant; write created target outside=\(escaped)")
}

/// A read-only child grant must override a wider read-write parent grant. If the requested (not yet
/// existing) path reaches the protected subtree through a symlink alias, canonicalisation leaves the
/// alias unresolved, the wider parent grant matches first, and the write is authorised into the
/// read-only subtree.
func s04ReadOnlyOverrideViaSymlinkAlias(_ h: Harness, _ fx: Fixture) throws {
    h.begin("S04-readonly-override-via-symlink")
    let store = fx.store("s04/store/grants.json")
    let parent = try fx.dir("s04/parent")
    let protected = try fx.dir("s04/parent/Protected")
    let alias = try fx.symlink("s04/parent/alias", to: protected)
    _ = try store.grant(path: parent.path, mode: .readWrite)
    _ = try store.grant(path: protected.path, mode: .readOnly)
    let directAllowed = store.canWrite(protected.appendingPathComponent("direct.txt").path)
    let viaAlias = alias.appendingPathComponent("created.txt")
    let allowed = store.canWrite(viaAlias.path)
    var escaped = false
    if allowed && writeData(Data("escape".utf8), to: viaAlias) {
        escaped = fx.exists("s04/parent/Protected/created.txt")
    }
    h.check(.security, "readonly-child-bypass-via-symlink-alias", !allowed,
            "direct child canWrite=\(directAllowed) (expected false); via symlink alias canWrite=\(allowed) (expected false), actual write landed in read-only subtree=\(escaped)")
}

/// macOS APFS is case-insensitive: a not-yet-existing path spelled with a different case reaches the
/// same protected directory, but canonicalisation does not normalise case for non-existent paths, so
/// the read-only child grant fails to match and the writable parent grant wins.
func s05ReadOnlyOverrideViaCaseVariant(_ h: Harness, _ fx: Fixture) throws {
    h.begin("S05-readonly-override-via-case")
    let store = fx.store("s05/store/grants.json")
    let parent = try fx.dir("s05/parent")
    let protected = try fx.dir("s05/parent/Protected")
    let caseInsensitive = fm.fileExists(atPath: fx.path("s05/parent/protected"))
    _ = try store.grant(path: parent.path, mode: .readWrite)
    _ = try store.grant(path: protected.path, mode: .readOnly)
    guard caseInsensitive else {
        h.note("case-insensitive-volume-required",
               "S05 skipped: volume is case-sensitive, so the lowercase alias is a different directory.")
        return
    }
    let lowered = fx.url("s05/parent/protected/created.txt")
    let allowed = store.canWrite(lowered.path)
    var escaped = false
    if allowed && writeData(Data("escape".utf8), to: lowered) {
        escaped = fx.exists("s05/parent/Protected/created.txt")
    }
    h.check(.security, "readonly-child-bypass-via-case-variant", !allowed,
            "canWrite(lowercase protected/created.txt)=\(allowed) (expected false); case-insensitive volume means the write lands in the read-only child=\(escaped)")
}

/// standardizedFileURL() collapses ".." lexically *before* symlinks are resolved, while the kernel
/// resolves ".." after following symlinks. A path with ".." after an in-grant symlink is therefore
/// checked as if it were inside the grant but is written outside of it.
func s06DotDotAfterSymlinkEscape(_ h: Harness, _ fx: Fixture) throws {
    h.begin("S06-dotdot-after-symlink")
    let store = fx.store("s06/store/grants.json")
    let granted = try fx.dir("s06/granted")
    let deep = try fx.dir("s06/outside/deep")
    _ = try fx.symlink("s06/granted/linkToDeep", to: deep)
    _ = try store.grant(path: granted.path, mode: .readWrite)
    let tricky = "\(granted.path)/linkToDeep/../escaped.txt"
    let allowed = store.canWrite(tricky)
    var escaped = false
    if allowed && writeData(Data("escape".utf8), to: URL(fileURLWithPath: tricky)) {
        escaped = fx.exists("s06/outside/escaped.txt")
    }
    h.check(.security, "dotdot-after-symlink-escape-denied", !allowed,
            "canWrite=\(allowed) (expected false): lexical '..' aborts the symlink; kernel target is outside the grant, actual write landed outside=\(escaped)")
}

/// revoke(path:) canonicalises the caller string anew. If the originally granted directory has been
/// replaced by a symlink, the canonical form now points at the link target, no stored grant matches,
/// and the stale grant can silently no longer be revoked through its displayed path.
func s07RevokeAfterSymlinkReplacement(_ h: Harness, _ fx: Fixture) throws {
    h.begin("S07-revoke-after-replacement")
    let store = fx.store("s07/store/grants.json")
    let dirX = try fx.dir("s07/dirX")
    let outside = try fx.dir("s07/outside")
    _ = try store.grant(path: dirX.path, mode: .readWrite)
    let before = store.grants().count
    try fm.removeItem(at: dirX)
    _ = try fx.symlink("s07/dirX", to: outside)
    var thrown: Error?
    var after: [M04LocalGrant] = []
    do { after = try store.revoke(path: dirX.path) } catch { thrown = error }
    let stillStored = store.grants().contains { $0.path.hasSuffix("/s07/dirX") }
    h.check(.security, "revoke-still-matches-displayed-path", !stillStored,
            "before=\(before) after=\(after.count) thrown=\(accessErrorName(thrown)) staleGrantStillStored=\(stillStored); revoke() silently no-ops because canonical(path) now resolves to the replacement symlink target")
}

func securityNotes(_ h: Harness, _ fx: Fixture) throws {
    h.begin("S08-audit-notes")
    // /private redirects: Foundation keeps the short spelling (/tmp, /var, /etc) and resolves the
    // long spelling back to it only when the whole path exists. If a caller supplies the long spelling
    // for a not-yet-existing child, the grant no longer matches (false denial, fail-closed).
    let store = fx.store("s08/store/grants.json")
    let granted = try fx.dir("s08/granted")
    _ = try store.grant(path: granted.path, mode: .readWrite)
    let realPath = realpathString(granted.path)
    if realPath != granted.path {
        let longAlias = "/private" + granted.path
        let denied = !store.canWrite(longAlias + "/new.txt")
        if denied {
            h.note("private-prefix-alias-not-canonicalised",
                   "grant stored as \(granted.path) but realpath is \(realPath); a not-yet-existing child requested via \(longAlias) is denied although it is the same directory. canonical() is not alias/realpath-stable for non-existent paths (fail-closed only).")
        } else {
            h.note("private-prefix-alias-canonicalised", "long /private spelling unexpectedly matched \(granted.path)")
        }
    }

    // A pre-existing loose grants.json keeps its old permissions because replaceItemAt preserves the
    // original metadata; only the 0700 directory protects the record.
    let looseRelative = "s08-loose/store/grants.json"
    try fx.file(looseRelative, #"{"version":1,"grants":[]}"#)
    try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fx.path("s08-loose/store/grants.json"))
    let looseStore = M04LocalFileAccess(fileURL: fx.storeURL(looseRelative))
    let looseDir = try fx.dir("s08-loose/granted")
    _ = try looseStore.grant(path: looseDir.path, mode: .readOnly)
    if fx.mode(looseRelative) != 0o600 {
        h.note("persisted-file-mode-not-tightened",
               "pre-existing grants.json with mode \(fx.mode(looseRelative).map { String($0, radix: 8) } ?? "?") is not tightened to 0600: atomicWrite uses replaceItemAt() without .usingNewMetadataOnly, so the original metadata survives. Directory is forced to 0700, limiting exposure. Fix: pass .usingNewMetadataOnly or chmod the final file.")
    }

    // load() does not enforce maxGrants; a crafted/old record can exceed 64 and then blocks new grants.
    let manyRelative = "s08-many/store/grants.json"
    let now = Date().timeIntervalSinceReferenceDate
    let entries = (0..<100).map { #"{"path":"/tmp/t21-nonexistent-\#($0)","mode":"readOnly","grantedAt":\#(now)}"# }
        .joined(separator: ",")
    try fx.file(manyRelative, #"{"version":1,"grants":[\#(entries)]}"#)
    let manyStore = M04LocalFileAccess(fileURL: fx.storeURL(manyRelative))
    if manyStore.grants().count > 64 {
        let blocked = captureError { _ = try manyStore.grant(path: granted.path, mode: .readOnly) }
        h.note("load-does-not-enforce-maxGrants",
               "persisted record with \(manyStore.grants().count) grants loads successfully (load() never caps at 64); subsequent grant() fails with \(accessErrorName(blocked)). Consider capping/flagging over-limit records on load.")
    }

    // Verification vs use race: canonicalisation happens at check time, the caller opens the raw path
    // afterwards. A component can be swapped between the two operations.
    h.note("check-then-use-toctou",
           "canRead/canWrite canonicalise then return; callers must open the canonical path (or use openat/O_NOFOLLOW) to avoid a TOCTOU swap of a path component. The store cannot prevent this alone, but the contract should state that the canonical path returned by the check is what must be used.")

    // loadError is only ever assigned in load(); a successful subsequent persist does not clear it.
    let staleRelative = "s08-stale/store/grants.json"
    try fx.file(staleRelative, "{ broken record")
    let staleStore = M04LocalFileAccess(fileURL: fx.storeURL(staleRelative))
    let staleDir = try fx.dir("s08-stale/granted")
    let recovered = (try? staleStore.grant(path: staleDir.path, mode: .readOnly)) != nil
    let freshLoad = M04LocalFileAccess(fileURL: fx.storeURL(staleRelative))
    if recovered && staleStore.loadError != nil && freshLoad.loadError == nil {
        h.note("stale-loadError-after-recovery",
               "after a corrupt record is loaded (loadError != nil), a successful grant() rewrites a valid record but the in-memory loadError is never cleared; a reloaded instance is clean. UI may keep showing a stale error after recovery. Fix: clear loadError in persist() (or expose a recover/acknowledge API).")
    }

    // The record's version field is decoded but never validated; unknown future versions are applied as v1.
    let versionRelative = "s08-version/store/grants.json"
    let versionDir = try fx.dir("s08-version/granted")
    try fx.file(versionRelative, """
    {"version":99,"grants":[{"path":"\(versionDir.path)","mode":"readWrite","grantedAt":\(now)}]}
    """)
    let versionStore = M04LocalFileAccess(fileURL: fx.storeURL(versionRelative))
    if versionStore.loadError == nil && versionStore.grants().count == 1 {
        h.note("record-version-not-validated",
               "a grants.json with version 99 loads as if it were version 1 (loadError nil, grant applied). Unknown/future versions should arguably fail closed with loadError. Note also that the synthesized Codable requires the version key: a record without it is reported as corrupt (backward-compat hazard for records written by other builds).")
    }

    h.note("default-location-static-review",
           "default init() targets ~/Library/Application Support/MacTheater/LocalFileAccess/grants.json as specified; tests construct records via init(fileURL:) with temporary paths only and never touch the real location.")
}

func realpathString(_ path: String) -> String {
    guard let pointer = realpath(path, nil) else { return path }
    defer { free(pointer) }
    return String(cString: pointer)
}

// MARK: - EXTERNAL VOLUME / AUTO READ-ONLY CHECKS

/// 可变的固定卷列表枚举器：测试模拟「插着/拔掉」外置卷，绝不访问真实 /Volumes。
final class MutableVolumeDetector: M04MountedVolumeDetecting, @unchecked Sendable {
    private let lock = NSLock()
    private var volumes: [M04MountedVolume]
    private let failure: (any Error)?

    init(_ volumes: [M04MountedVolume] = [], failure: (any Error)? = nil) {
        self.volumes = volumes
        self.failure = failure
    }

    func set(_ volumes: [M04MountedVolume]) {
        lock.lock(); self.volumes = volumes; lock.unlock()
    }

    func mountedVolumes() throws -> [M04MountedVolume] {
        lock.lock(); defer { lock.unlock() }
        if let failure { throw failure }
        return volumes
    }
}

func jsonObject(_ url: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: url),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return object
}

func registryEntries(_ url: URL) -> [[String: Any]] {
    (jsonObject(url)?["entries"] as? [[String: Any]]) ?? []
}

/// 自动授权登记表必须独立于 grants.json：授权记录的文件 schema 一条都不能变。
func grantsJSONSchemaIntact(_ url: URL) -> Bool {
    guard let object = jsonObject(url),
          Set(object.keys) == ["version", "grants"],
          let grants = object["grants"] as? [[String: Any]] else { return false }
    return grants.allSatisfy { Set($0.keys) == ["path", "mode", "grantedAt"] }
}

func runExternalVolumeAcceptance(_ h: Harness, _ fx: Fixture) throws {
    try e01VolumeRules(h)
    try e02DetectorInjection(h)
    try e03AutoReadOnlyAdd(h, fx)
    try e04RefreshIdempotent(h, fx)
    try e05NeverDowngrade(h, fx)
    try e06UnplugCleanup(h, fx)
    try e07PreserveUserGrants(h, fx)
    try e08UserUpgrade(h, fx)
    try e09CorruptRegistry(h, fx)
    try e10UnwritableRegistry(h, fx)
    try e11RestartPersistence(h, fx)
    try e12EnumerationFailure(h, fx)
    try e13NoVolumes(h, fx)
    try e14RootVolumeRows(h, fx)
}

// E01: 真实枚举的过滤规则（纯函数，不依赖真实外置盘）。
func e01VolumeRules(_ h: Harness) throws {
    h.begin("E01-volume-rules")
    func eligible(_ path: String, local: Bool = true, browsable: Bool = true,
                  hidden: Bool = false, root: Bool = false) -> Bool {
        M04MountedVolumeRules.isEligible(path: path, isLocal: local, isBrowsable: browsable,
                                         isHidden: hidden, isRootFileSystem: root)
    }
    h.check(.acceptance, "eligible-local-external-volume", eligible("/Volumes/Movies"))
    h.check(.acceptance, "eligible-trailing-slash", eligible("/Volumes/Movies/"))
    h.check(.acceptance, "reject-network-volume", !eligible("/Volumes/NAS", local: false))
    h.check(.acceptance, "reject-non-browsable-volume", !eligible("/Volumes/Sparse", browsable: false))
    h.check(.acceptance, "reject-hidden-volume", !eligible("/Volumes/Movies", hidden: true))
    h.check(.acceptance, "reject-root-file-system", !eligible("/Volumes/Movies", root: true))
    h.check(.acceptance, "reject-system-root", !eligible("/"))
    h.check(.acceptance, "reject-volumes-root", !eligible("/Volumes"))
    h.check(.acceptance, "reject-outside-volumes", !eligible("/Users/someone/Movies"))
    h.check(.acceptance, "reject-relative-path", !eligible("Volumes/Movies"))
    h.check(.acceptance, "reject-dot-volume", !eligible("/Volumes/.timemachine"))
    h.check(.acceptance, "normalized-path-strips-trailing-slashes",
            M04MountedVolumeRules.normalizedPath("/Volumes/Movies///") == "/Volumes/Movies",
            "value=\(String(describing: M04MountedVolumeRules.normalizedPath("/Volumes/Movies///")))")
}

// E02: 注入固定卷列表（含临时目录路径）即可完全模拟外置盘。
func e02DetectorInjection(_ h: Harness) throws {
    h.begin("E02-detector-injection")
    let detector = M04MountedVolumeDetector(volumes: [
        M04MountedVolume(path: "/Volumes/Zeta", isReadOnly: true),
        M04MountedVolume(path: "/Volumes/Alpha", displayName: "", isReadOnly: false),
        M04MountedVolume(path: "/Volumes/Alpha/", displayName: "重复", isReadOnly: false),
    ])
    let volumes = try detector.mountedVolumes()
    h.check(.acceptance, "injected-detector-sorted-deduped",
            volumes.map(\.path) == ["/Volumes/Alpha", "/Volumes/Zeta"],
            "volumes=\(volumes.map(\.path))")
    h.check(.acceptance, "injected-detector-display-name-fallback",
            volumes.first?.displayName == "Alpha", "name=\(volumes.first?.displayName ?? "nil")")
    h.check(.acceptance, "injected-detector-read-only-flag", volumes.last?.isReadOnly == true)
    let fixturePath = fm.temporaryDirectory.appendingPathComponent("t21-injected-volume").path
    let injected = M04MountedVolumeDetector(volumes: [M04MountedVolume(path: fixturePath)])
    h.check(.acceptance, "injected-temp-path-supported",
            (try? injected.mountedVolumes())?.first?.path == fixturePath, "path=\(fixturePath)")
}

// E03: 当前外置卷自动获得只读授权（用户未授权任何目录时页面也能打开）。
func e03AutoReadOnlyAdd(_ h: Harness, _ fx: Fixture) throws {
    h.begin("E03-auto-read-only-add")
    let store = fx.store("e03/store/grants.json")
    let volA = try fx.dir("e03/volumes/A")
    let volB = try fx.dir("e03/volumes/B")
    let detector = MutableVolumeDetector([
        M04MountedVolume(path: volA.path, displayName: "A 盘", isReadOnly: true),
        M04MountedVolume(path: volB.path, displayName: "B 盘", isReadOnly: false),
    ])
    let registryRelative = "e03/registry/auto-volumes.json"
    let coordinator = M04ExternalVolumeAccess(store: store, detector: detector,
                                              registryURL: fx.url(registryRelative))
    let result = coordinator.refresh()
    h.check(.acceptance, "auto-add-no-error", result.error == nil, "error=\(result.error ?? "nil")")
    h.check(.acceptance, "auto-add-two-grants", result.added.count == 2 && store.grants().count == 2,
            "added=\(result.added.count) grants=\(store.grants().count)")
    h.check(.acceptance, "auto-add-always-read-only", store.grants().allSatisfy { $0.mode == .readOnly },
            "modes=\(store.grants().map { $0.mode.rawValue })")
    let childA = volA.appendingPathComponent("movie.mkv").path
    h.check(.acceptance, "auto-add-read-allowed-write-denied",
            store.canRead(childA) && !store.canWrite(childA))
    h.check(.acceptance, "auto-add-auto-volumes", result.autoVolumes.count == 2,
            "autoVolumes=\(result.autoVolumes.map(\.displayName))")
    h.check(.acceptance, "auto-add-registry-file-0600", fx.mode(registryRelative) == 0o600,
            "mode=\(fx.mode(registryRelative).map { String($0, radix: 8) } ?? "nil")")
    h.check(.acceptance, "auto-add-registry-dir-0700", fx.mode("e03/registry") == 0o700,
            "mode=\(fx.mode("e03/registry").map { String($0, radix: 8) } ?? "nil")")
    h.check(.acceptance, "auto-add-registry-version-1",
            (jsonObject(fx.url(registryRelative))?["version"] as? Int) == 1)
    let entryPaths = registryEntries(fx.url(registryRelative)).compactMap { $0["path"] as? String }
    let grantPaths = store.grants().map(\.path)
    h.check(.acceptance, "auto-add-registry-matches-grants",
            entryPaths.count == 2 && Set(entryPaths) == Set(grantPaths),
            "entries=\(entryPaths) grants=\(grantPaths)")
    h.check(.acceptance, "auto-add-grants-json-schema-unchanged",
            grantsJSONSchemaIntact(fx.url("e03/store/grants.json")))
    h.check(.acceptance, "auto-add-auto-granted-paths",
            Set(coordinator.autoGrantedPaths()) == Set(grantPaths))
    let volumeRows = M04ExternalVolumeAccess.rootVolumeRows(volumes: result.volumes,
                                                            grants: store.grants())
    h.check(.acceptance, "auto-add-root-rows-list-read-only-volumes",
            volumeRows.count == 2
                && volumeRows.allSatisfy {
                    $0.isAuthorized && !$0.isWritable && $0.matchingGrantPath != nil
                },
            "rows=\(volumeRows.map { "\($0.displayName):\($0.isWritable):\($0.matchingGrantPath ?? "nil")" })")
}

// E04: 重复 refresh 幂等（授权与登记表都不重写、不重复添加）。
func e04RefreshIdempotent(_ h: Harness, _ fx: Fixture) throws {
    h.begin("E04-refresh-idempotent")
    let store = fx.store("e04/store/grants.json")
    let volumeDir = try fx.dir("e04/volume")
    let detector = MutableVolumeDetector([M04MountedVolume(path: volumeDir.path)])
    let registryRelative = "e04/registry/auto-volumes.json"
    let coordinator = M04ExternalVolumeAccess(store: store, detector: detector,
                                              registryURL: fx.url(registryRelative))
    let first = coordinator.refresh()
    h.check(.acceptance, "idempotent-first-adds", first.added.count == 1 && first.hasAutoVolumes)
    let grantsAfterFirst = store.grants()
    let registryAfterFirst = try Data(contentsOf: fx.url(registryRelative))
    let second = coordinator.refresh()
    h.check(.acceptance, "idempotent-no-grant-changes",
            second.added.isEmpty && second.revoked.isEmpty && second.released.isEmpty,
            "added=\(second.added.count) revoked=\(second.revoked.count) released=\(second.released.count)")
    h.check(.acceptance, "idempotent-no-error", second.error == nil)
    let grantsAfterSecond = store.grants()
    h.check(.acceptance, "idempotent-grants-unchanged",
            grantsAfterSecond.count == grantsAfterFirst.count
                && zip(grantsAfterSecond, grantsAfterFirst).allSatisfy {
                    $0.path == $1.path && $0.mode == $1.mode && $0.grantedAt == $1.grantedAt
                })
    h.check(.acceptance, "idempotent-registry-not-rewritten",
            (try? Data(contentsOf: fx.url(registryRelative))) == registryAfterFirst)
    h.check(.acceptance, "idempotent-auto-volume-still-detected", second.autoVolumes.count == 1)
}

// E05: 用户已有授权（精确/更宽/读写/只读）绝不被降级或覆盖。
func e05NeverDowngrade(_ h: Harness, _ fx: Fixture) throws {
    h.begin("E05-never-downgrade")
    // (a) 精确 readWrite
    let storeA = fx.store("e05a/store/grants.json")
    let volA = try fx.dir("e05a/volume")
    _ = try storeA.grant(path: volA.path, mode: .readWrite)
    let coordA = M04ExternalVolumeAccess(
        store: storeA, detector: MutableVolumeDetector([M04MountedVolume(path: volA.path)]),
        registryURL: fx.url("e05a/registry.json"))
    let resA = coordA.refresh()
    h.check(.acceptance, "exact-readwrite-not-downgraded",
            storeA.canWrite(volA.appendingPathComponent("x.mkv").path) && resA.added.isEmpty,
            "error=\(resA.error ?? "nil") modes=\(storeA.grants().map { $0.mode.rawValue })")
    h.check(.acceptance, "exact-readwrite-not-registered",
            coordA.autoGrantedPaths().isEmpty && resA.autoVolumes.isEmpty)

    // (b) 精确 readOnly：不重复添加、保持原 grantedAt 身份
    let storeB = fx.store("e05b/store/grants.json")
    let volB = try fx.dir("e05b/volume")
    let userGrants = try storeB.grant(path: volB.path, mode: .readOnly)
    let originalGrantedAt = userGrants[0].grantedAt
    let coordB = M04ExternalVolumeAccess(
        store: storeB, detector: MutableVolumeDetector([M04MountedVolume(path: volB.path)]),
        registryURL: fx.url("e05b/registry.json"))
    let resB = coordB.refresh()
    h.check(.acceptance, "exact-readonly-not-replaced",
            storeB.grants().count == 1 && storeB.grants()[0].mode == .readOnly
                && storeB.grants()[0].grantedAt == originalGrantedAt && resB.added.isEmpty,
            "grants=\(storeB.grants().count) error=\(resB.error ?? "nil")")
    h.check(.acceptance, "exact-readonly-not-registered", coordB.autoGrantedPaths().isEmpty)

    // (c) 更宽的根 readWrite 授权不能被只读子授权遮蔽
    let storeC = fx.store("e05c/store/grants.json")
    let volC = try fx.dir("e05c/volume")
    _ = try storeC.grantAll(mode: .readWrite)
    let coordC = M04ExternalVolumeAccess(
        store: storeC, detector: MutableVolumeDetector([M04MountedVolume(path: volC.path)]),
        registryURL: fx.url("e05c/registry.json"))
    let resC = coordC.refresh()
    h.check(.acceptance, "root-readwrite-not-shadowed",
            storeC.grants().count == 1
                && storeC.canWrite(volC.appendingPathComponent("x.mkv").path)
                && resC.added.isEmpty)
    h.check(.acceptance, "root-readwrite-not-registered",
            coordC.autoGrantedPaths().isEmpty && resC.autoVolumes.isEmpty)
    // 被更宽授权覆盖的卷也必须能在根列表显式列出（用户要求：自动识别挂载的外部设备）。
    h.check(.acceptance, "root-readwrite-volume-still-listed",
            resC.hasVolumes && resC.volumes.count == 1 && resC.autoVolumes.isEmpty)
    let coveredRows = M04ExternalVolumeAccess.rootVolumeRows(volumes: resC.volumes,
                                                             grants: storeC.grants())
    h.check(.acceptance, "root-readwrite-volume-row-writable",
            coveredRows.count == 1 && coveredRows[0].isWritable && coveredRows[0].isAuthorized
                && coveredRows[0].matchingGrantPath == nil,
            "rows=\(coveredRows.map { "\($0.displayName):\($0.isWritable)" })")

    // (d) 覆盖挂载点的更宽 readWrite 父目录授权
    let storeD = fx.store("e05d/store/grants.json")
    let parentD = try fx.dir("e05d/media")
    let volD = try fx.dir("e05d/media/mounted")
    _ = try storeD.grant(path: parentD.path, mode: .readWrite)
    let coordD = M04ExternalVolumeAccess(
        store: storeD, detector: MutableVolumeDetector([M04MountedVolume(path: volD.path)]),
        registryURL: fx.url("e05d/registry.json"))
    let resD = coordD.refresh()
    h.check(.acceptance, "parent-readwrite-not-downgraded",
            storeD.canWrite(volD.appendingPathComponent("x.mkv").path) && resD.added.isEmpty)
}

// E06: 卷拔掉后只清理「自动添加」的只读授权。
func e06UnplugCleanup(_ h: Harness, _ fx: Fixture) throws {
    h.begin("E06-unplug-cleanup")
    let store = fx.store("e06/store/grants.json")
    let volA = try fx.dir("e06/volumes/A")
    let volB = try fx.dir("e06/volumes/B")
    let detector = MutableVolumeDetector([M04MountedVolume(path: volA.path),
                                          M04MountedVolume(path: volB.path)])
    let registryRelative = "e06/registry/auto-volumes.json"
    let coordinator = M04ExternalVolumeAccess(store: store, detector: detector,
                                              registryURL: fx.url(registryRelative))
    _ = coordinator.refresh()
    h.check(.acceptance, "unplug-setup-two-auto", store.grants().count == 2)
    detector.set([M04MountedVolume(path: volB.path)])
    let partial = coordinator.refresh()
    h.check(.acceptance, "unplug-partial-revokes-removed",
            partial.revoked.count == 1 && store.grants().count == 1,
            "revoked=\(partial.revoked.count) grants=\(store.grants().map(\.path))")
    h.check(.acceptance, "unplug-partial-access-updated",
            !store.canRead(volA.appendingPathComponent("clip.mkv").path)
                && store.canRead(volB.appendingPathComponent("clip.mkv").path))
    h.check(.acceptance, "unplug-partial-registry-updated",
            coordinator.autoGrantedPaths().count == 1
                && registryEntries(fx.url(registryRelative)).count == 1)
    detector.set([])
    let full = coordinator.refresh()
    h.check(.acceptance, "unplug-full-revokes-all",
            full.revoked.count == 1 && store.grants().isEmpty
                && !store.canRead(volB.appendingPathComponent("clip.mkv").path))
    h.check(.acceptance, "unplug-full-registry-empty",
            coordinator.autoGrantedPaths().isEmpty
                && registryEntries(fx.url(registryRelative)).isEmpty
                && (jsonObject(fx.url(registryRelative))?["version"] as? Int) == 1)
    h.check(.acceptance, "unplug-full-no-auto-volumes", full.autoVolumes.isEmpty)
}

// E07: 清理自动授权时不能碰用户手动授权。
func e07PreserveUserGrants(_ h: Harness, _ fx: Fixture) throws {
    h.begin("E07-preserve-user-grants")
    let store = fx.store("e07/store/grants.json")
    let manual = try fx.dir("e07/manual")
    _ = try store.grant(path: manual.path, mode: .readWrite)
    let vol = try fx.dir("e07/volume")
    let detector = MutableVolumeDetector([M04MountedVolume(path: vol.path)])
    let coordinator = M04ExternalVolumeAccess(store: store, detector: detector,
                                              registryURL: fx.url("e07/registry.json"))
    _ = coordinator.refresh()
    h.check(.acceptance, "preserve-setup",
            store.grants().count == 2 && store.canWrite(manual.appendingPathComponent("x.mkv").path))
    detector.set([])
    let result = coordinator.refresh()
    h.check(.acceptance, "preserve-unplug-revokes-auto-only",
            result.revoked.count == 1 && store.grants().count == 1)
    h.check(.acceptance, "preserve-unplug-keeps-user-grant",
            (store.grants()[0].path as NSString).lastPathComponent == "manual"
                && store.grants()[0].mode == .readWrite
                && store.canWrite(manual.appendingPathComponent("x.mkv").path))
}

// E08: 用户把自动授权改成读写/重新授权后，只移出登记表，绝不撤销用户授权。
func e08UserUpgrade(_ h: Harness, _ fx: Fixture) throws {
    h.begin("E08-user-upgrade")
    let store = fx.store("e08/store/grants.json")
    let vol = try fx.dir("e08/volume")
    let detector = MutableVolumeDetector([M04MountedVolume(path: vol.path)])
    let coordinator = M04ExternalVolumeAccess(store: store, detector: detector,
                                              registryURL: fx.url("e08/registry.json"))
    _ = coordinator.refresh()
    h.check(.acceptance, "upgrade-setup-auto-readonly",
            store.grants().count == 1 && store.grants()[0].mode == .readOnly)
    _ = try store.grant(path: vol.path, mode: .readWrite)
    let released = coordinator.refresh()
    h.check(.acceptance, "upgrade-releases-registry-without-revoke",
            released.released.count == 1 && released.revoked.isEmpty
                && store.grants().count == 1 && store.grants()[0].mode == .readWrite,
            "released=\(released.released.count) revoked=\(released.revoked.count) modes=\(store.grants().map { $0.mode.rawValue })")
    h.check(.acceptance, "upgrade-not-auto-again",
            coordinator.autoGrantedPaths().isEmpty && released.autoVolumes.isEmpty)
    detector.set([])
    let unplug = coordinator.refresh()
    h.check(.acceptance, "upgrade-unplug-keeps-readwrite",
            unplug.revoked.isEmpty && store.canWrite(vol.appendingPathComponent("x.mkv").path))
    detector.set([M04MountedVolume(path: vol.path)])
    let replug = coordinator.refresh()
    h.check(.acceptance, "upgrade-replug-no-downgrade",
            store.canWrite(vol.appendingPathComponent("x.mkv").path)
                && replug.added.isEmpty && replug.autoVolumes.isEmpty)

    // 用户重新授权同路径为只读（grantedAt 变了）：不能被误认成自动授权，拔盘时不能撤销。
    let store2 = fx.store("e08b/store/grants.json")
    let vol2 = try fx.dir("e08b/volume")
    let detector2 = MutableVolumeDetector([M04MountedVolume(path: vol2.path)])
    let coord2 = M04ExternalVolumeAccess(store: store2, detector: detector2,
                                         registryURL: fx.url("e08b/registry.json"))
    _ = coord2.refresh()
    _ = try store2.grant(path: vol2.path, mode: .readOnly)
    let regranted = coord2.refresh()
    h.check(.acceptance, "regrant-readonly-released",
            regranted.released.count == 1 && coord2.autoGrantedPaths().isEmpty)
    detector2.set([])
    let afterUnplug = coord2.refresh()
    h.check(.acceptance, "regrant-readonly-not-revoked",
            afterUnplug.revoked.isEmpty && store2.grants().count == 1
                && store2.grants()[0].mode == .readOnly)
}

// E09: 登记表损坏/版本不支持/超大时降级：报告错误但页面仍可用（自动授权照常添加）。
func e09CorruptRegistry(_ h: Harness, _ fx: Fixture) throws {
    h.begin("E09-corrupt-registry")
    let registryRelative = "e09/registry/auto-volumes.json"
    try fx.file(registryRelative, "{this is not json")
    let store = fx.store("e09/store/grants.json")
    let vol = try fx.dir("e09/volume")
    let coordinator = M04ExternalVolumeAccess(
        store: store, detector: MutableVolumeDetector([M04MountedVolume(path: vol.path)]),
        registryURL: fx.url(registryRelative))
    let result = coordinator.refresh()
    h.check(.acceptance, "corrupt-registry-reported", result.error != nil,
            "error=\(result.error ?? "nil")")
    h.check(.acceptance, "corrupt-registry-page-still-usable",
            result.added.count == 1 && result.hasAutoVolumes
                && store.canRead(vol.appendingPathComponent("clip.mkv").path))
    h.check(.acceptance, "corrupt-registry-rewritten-best-effort",
            (jsonObject(fx.url(registryRelative))?["version"] as? Int) == 1
                && registryEntries(fx.url(registryRelative)).count == 1)
    let second = coordinator.refresh()
    h.check(.acceptance, "corrupt-registry-recovers",
            second.error == nil && store.grants().count == 1 && second.autoVolumes.count == 1)

    // 不支持的版本号同样降级
    let versionRelative = "e09b/registry/auto-volumes.json"
    try fx.file(versionRelative, #"{"version":99,"entries":[]}"#)
    let store2 = fx.store("e09b/store/grants.json")
    let vol2 = try fx.dir("e09b/volume")
    let coord2 = M04ExternalVolumeAccess(
        store: store2, detector: MutableVolumeDetector([M04MountedVolume(path: vol2.path)]),
        registryURL: fx.url(versionRelative))
    let versionResult = coord2.refresh()
    h.check(.acceptance, "unsupported-registry-version-degrades",
            versionResult.error != nil && store2.grants().count == 1)

    // 超大登记表同样降级
    let bigRelative = "e09c/registry/auto-volumes.json"
    let bigURL = try fx.file(bigRelative, "{}")
    try Data(repeating: 0x20, count: 70_000).write(to: bigURL)
    let store3 = fx.store("e09c/store/grants.json")
    let vol3 = try fx.dir("e09c/volume")
    let coord3 = M04ExternalVolumeAccess(
        store: store3, detector: MutableVolumeDetector([M04MountedVolume(path: vol3.path)]),
        registryURL: fx.url(bigRelative))
    let bigResult = coord3.refresh()
    h.check(.acceptance, "oversized-registry-degrades",
            bigResult.error != nil && store3.grants().count == 1)
}

// E10: 登记表不可写时降级为「仅本次运行有效」，页面照常打开，不重复添加。
func e10UnwritableRegistry(_ h: Harness, _ fx: Fixture) throws {
    h.begin("E10-unwritable-registry")
    let blocker = try fx.file("e10/blocked", "not a directory")
    let registryURL = blocker.appendingPathComponent("auto-volumes.json")
    let store = fx.store("e10/store/grants.json")
    let vol = try fx.dir("e10/volume")
    let detector = MutableVolumeDetector([M04MountedVolume(path: vol.path)])
    let coordinator = M04ExternalVolumeAccess(store: store, detector: detector,
                                              registryURL: registryURL)
    let first = coordinator.refresh()
    h.check(.acceptance, "unwritable-registry-reported", first.error != nil,
            "error=\(first.error ?? "nil")")
    h.check(.acceptance, "unwritable-registry-page-still-usable",
            first.added.count == 1 && first.hasAutoVolumes
                && store.canRead(vol.appendingPathComponent("clip.mkv").path))
    h.check(.acceptance, "unwritable-registry-no-file", !fm.fileExists(atPath: registryURL.path))
    h.check(.acceptance, "unwritable-registry-last-error", coordinator.lastError() != nil)
    let second = coordinator.refresh()
    h.check(.acceptance, "unwritable-registry-in-memory-idempotent",
            second.added.isEmpty && second.revoked.isEmpty
                && store.grants().count == 1 && second.hasAutoVolumes)
    h.check(.acceptance, "unwritable-registry-retries-next-refresh",
            second.error != nil && coordinator.lastError() != nil)
}

// E11: 重启（新 store + 新协调器）后仍能识别并清理自动授权。
func e11RestartPersistence(_ h: Harness, _ fx: Fixture) throws {
    h.begin("E11-restart-persistence")
    let storeRelative = "e11/store/grants.json"
    let registryRelative = "e11/registry/auto-volumes.json"
    let volA = try fx.dir("e11/A")
    let volB = try fx.dir("e11/B")
    let detector = MutableVolumeDetector([M04MountedVolume(path: volA.path),
                                          M04MountedVolume(path: volB.path)])
    let first = M04ExternalVolumeAccess(store: fx.store(storeRelative), detector: detector,
                                        registryURL: fx.url(registryRelative))
    _ = first.refresh()
    let restartedStore = fx.store(storeRelative)
    let restarted = M04ExternalVolumeAccess(store: restartedStore, detector: detector,
                                            registryURL: fx.url(registryRelative))
    let second = restarted.refresh()
    h.check(.acceptance, "restart-recognises-auto-volumes",
            second.added.isEmpty && second.revoked.isEmpty && second.autoVolumes.count == 2
                && restartedStore.grants().count == 2 && second.error == nil,
            "autoVolumes=\(second.autoVolumes.count) error=\(second.error ?? "nil")")
    detector.set([M04MountedVolume(path: volA.path)])
    let third = restarted.refresh()
    h.check(.acceptance, "restart-cleans-unplugged-volume",
            third.revoked.count == 1 && restartedStore.grants().count == 1
                && restartedStore.canRead(volA.appendingPathComponent("x.mkv").path))
}

// E12: 枚举失败不能被当成「全部拔盘」而误清理（保留现有授权并报告）。
func e12EnumerationFailure(_ h: Harness, _ fx: Fixture) throws {
    h.begin("E12-enumeration-failure")
    let store = fx.store("e12/store/grants.json")
    let manual = try fx.dir("e12/manual")
    _ = try store.grant(path: manual.path, mode: .readOnly)
    let failing = MutableVolumeDetector([], failure: M04MountedVolumeError.enumerationFailed)
    let coordinator = M04ExternalVolumeAccess(store: store, detector: failing,
                                              registryURL: fx.url("e12/registry.json"))
    let result = coordinator.refresh()
    h.check(.acceptance, "enumeration-failure-reported",
            result.error != nil && coordinator.lastError() != nil)
    h.check(.acceptance, "enumeration-failure-keeps-grants",
            store.grants().count == 1 && store.canRead(manual.appendingPathComponent("clip.mkv").path))
    h.check(.acceptance, "enumeration-failure-no-cleanup",
            result.added.isEmpty && result.revoked.isEmpty && result.released.isEmpty
                && result.autoVolumes.isEmpty)

    // 已有自动授权时枚举失败也不撤销
    let store2 = fx.store("e12b/store/grants.json")
    let vol = try fx.dir("e12b/volume")
    let good = MutableVolumeDetector([M04MountedVolume(path: vol.path)])
    let c1 = M04ExternalVolumeAccess(store: store2, detector: good,
                                     registryURL: fx.url("e12b/registry.json"))
    _ = c1.refresh()
    let failing2 = MutableVolumeDetector([], failure: M04MountedVolumeError.enumerationFailed)
    let c2 = M04ExternalVolumeAccess(store: store2, detector: failing2,
                                     registryURL: fx.url("e12b/registry.json"))
    let failed = c2.refresh()
    h.check(.acceptance, "enumeration-failure-no-revoke",
            failed.revoked.isEmpty && failed.error != nil && store2.grants().count == 1)
}

// E13: 没有外置卷且没有授权时是纯 no-op（不创建登记表）。
func e13NoVolumes(_ h: Harness, _ fx: Fixture) throws {
    h.begin("E13-no-volumes")
    let store = fx.store("e13/store/grants.json")
    let coordinator = M04ExternalVolumeAccess(store: store, detector: MutableVolumeDetector([]),
                                              registryURL: fx.url("e13/registry.json"))
    let result = coordinator.refresh()
    h.check(.acceptance, "no-volumes-no-auto-grants",
            store.grants().isEmpty && result.added.isEmpty && result.revoked.isEmpty)
    h.check(.acceptance, "no-volumes-no-registry-file", !fx.exists("e13/registry.json"))
    h.check(.acceptance, "no-volumes-no-error", result.error == nil && !result.hasAutoVolumes)
}

// E14: 根列表合并规则（纯函数）：无论 refresh 是否新增自动授权，当前外置卷都显式列出；
//      已有授权以授权 mode 为准，完全相同的授权路径交给 UI 去重。
func e14RootVolumeRows(_ h: Harness, _ fx: Fixture) throws {
    h.begin("E14-root-volume-rows")
    let volA = try fx.dir("e14/A")
    let volB = try fx.dir("e14/B")
    let volumes = [M04MountedVolume(path: volA.path, displayName: "A 盘"),
                   M04MountedVolume(path: volB.path, displayName: "B 盘")]
    // 没有任何授权时也要列出（自动授权尚未补上的失败路径），按只读展示。
    let bare = M04ExternalVolumeAccess.rootVolumeRows(volumes: volumes, grants: [])
    h.check(.acceptance, "root-rows-list-volumes-without-grants",
            bare.count == 2 && bare.allSatisfy {
                !$0.isAuthorized && !$0.isWritable && $0.matchingGrantPath == nil
            },
            "rows=\(bare.map { "\($0.displayName):\($0.isAuthorized)" })")

    let store = fx.store("e14/store/grants.json")
    _ = try store.grantAll(mode: .readOnly)
    let coveredReadOnly = M04ExternalVolumeAccess.rootVolumeRows(volumes: volumes,
                                                                grants: store.grants())
    h.check(.acceptance, "root-rows-readonly-root-coverage",
            coveredReadOnly.count == 2 && coveredReadOnly.allSatisfy {
                $0.isAuthorized && !$0.isWritable && $0.matchingGrantPath == nil
            })
    _ = try store.grantAll(mode: .readWrite)
    let coveredReadWrite = M04ExternalVolumeAccess.rootVolumeRows(volumes: volumes,
                                                                 grants: store.grants())
    h.check(.acceptance, "root-rows-readwrite-root-coverage",
            coveredReadWrite.count == 2 && coveredReadWrite.allSatisfy {
                $0.isAuthorized && $0.isWritable && $0.matchingGrantPath == nil
            })

    // 精确授权：matchingGrantPath 必须与 grants() 的 path 相同，UI 用它替换授权行、避免重复。
    let store2 = fx.store("e14b/store/grants.json")
    _ = try store2.grant(path: volA.path, mode: .readOnly)
    _ = try store2.grant(path: volB.path, mode: .readWrite)
    let storedGrants = store2.grants()
    let storedA = storedGrants.first { lastPathComponent($0.path) == lastPathComponent(volA.path) }
    let storedB = storedGrants.first { lastPathComponent($0.path) == lastPathComponent(volB.path) }
    let exactRows = M04ExternalVolumeAccess.rootVolumeRows(volumes: volumes, grants: storedGrants)
    let rowA = exactRows.first { $0.displayName == "A 盘" }
    let rowB = exactRows.first { $0.displayName == "B 盘" }
    h.check(.acceptance, "root-rows-exact-grant-matched",
            exactRows.count == 2 && storedA != nil && storedB != nil
                && rowA?.matchingGrantPath == storedA?.path && rowA?.isWritable == false
                && rowB?.matchingGrantPath == storedB?.path && rowB?.isWritable == true,
            "rows=\(exactRows.map { "\($0.displayName):\($0.isWritable):\($0.matchingGrantPath ?? "nil")" })")
}

// MARK: - MTApp WIRING (static)

// MTApp 依赖 AppKit/M13Shell，无法在 T21 的 M04-only 链接单元里实例化 MTFilePage；
// 这里只静态核对装配点存在（行为语义由 E 组在 M04 层覆盖）。
func runIntegrationWiring(_ h: Harness) {
    h.begin("I01-mtapp-wiring")
    let relative = "Sources/MTApp/CinemaLocalFiles.swift"
    guard let source = try? String(contentsOfFile: relative, encoding: .utf8) else {
        h.note("mtapp-wiring-source-unavailable",
               "未在仓库根找到 \(relative)；跳过静态集成检查。")
        return
    }
    h.check(.acceptance, "local-page-refreshes-external-volumes",
            source.contains("refreshExternalVolumes"))
    h.check(.acceptance, "local-page-enters-volume-list-when-volumes",
            source.contains("hasVolumes") && source.contains("rootURI"))
    h.check(.acceptance, "local-page-root-list-merges-volumes",
            source.contains("rootVolumeRows") && source.contains("（只读）"))
    h.note("mtapp-wiring-static-only",
           "MTApp 集成以静态装配点核对；T21 的 M04-only 链接单元不能实例化 MTFilePage。")
}

