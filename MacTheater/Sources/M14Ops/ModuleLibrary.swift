import Darwin
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import SQLite3

// SQLite is provided by macOS; no third-party archive tool or package code is executed.
private final class ModuleDB {
  private var handle: OpaquePointer?
  private let err = MTModuleError(208, "模块数据库不可用或有未决事务；请保留现场并恢复备份")
  init(_ url: URL) throws {
    guard
      sqlite3_open_v2(
        url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil)
        == SQLITE_OK
    else {
      sqlite3_close(handle)
      throw err
    }
    try exec("PRAGMA synchronous=FULL")
    try exec("CREATE TABLE IF NOT EXISTS state(k TEXT PRIMARY KEY,v BLOB NOT NULL)")
    try exec(
      "CREATE TABLE IF NOT EXISTS ops(token TEXT PRIMARY KEY,subject TEXT NOT NULL,status TEXT NOT NULL)"
    )
    guard
      try query("PRAGMA quick_check").first.flatMap({ String(data: $0, encoding: .utf8) }) == "ok"
    else { throw err }
  }
  deinit { sqlite3_close(handle) }
  func query(_ sql: String, _ params: [Data] = []) throws -> [Data] {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { throw err }
    defer { sqlite3_finalize(stmt) }
    for (i, d) in params.enumerated() {
      let rc = d.withUnsafeBytes {
        sqlite3_bind_blob(
          stmt, Int32(i + 1), $0.baseAddress, Int32($0.count),
          unsafeBitCast(-1, to: sqlite3_destructor_type.self))
      }
      guard rc == SQLITE_OK else { throw err }
    }
    var rows: [Data] = []
    while true {
      let rc = sqlite3_step(stmt)
      if rc == SQLITE_DONE { return rows }
      guard rc == SQLITE_ROW, let p = sqlite3_column_blob(stmt, 0) else { throw err }
      rows.append(Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, 0))))
    }
  }
  func exec(_ sql: String, _ args: [Data] = []) throws { _ = try query(sql, args) }
}
private struct ModuleGrant: Codable, Equatable {
  let device: Int32
  let inode: UInt64
}
private func grantIdentity(_ u: URL) throws -> ModuleGrant {
  _ = try safeLocal(u)
  var st = stat()
  guard lstat(u.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
    throw MTModuleError(210, "目录离线或已替换")
  }
  return ModuleGrant(device: st.st_dev, inode: st.st_ino)
}
private struct ModuleState: Codable {
  var grants: [String: ModuleGrant] = [:]
  var directories: [String] = []
  var records: [String: MTModuleRecord] = [:]
  var history: [String: [MTModuleRecord]] = [:]
}
private func utf(_ s: String) -> Data { Data(s.utf8) }
private var fs: FileManager { FileManager.default }
private func safeLocal(_ url: URL) throws -> URL {
  let u = url.standardizedFileURL
  guard url.isFileURL, !url.pathComponents.contains(".."),
    u.path == u.resolvingSymlinksInPath().standardizedFileURL.path
  else { throw MTModuleError(203, "目录包含链接或非法路径") }
  var s = statfs()
  guard statfs(u.path, &s) == 0, s.f_flags & UInt32(MNT_LOCAL) != 0 else {
    throw MTModuleError(210, "目录离线或不是本地授权目录")
  }
  return u
}
private func regularBytes(_ url: URL, beneath dir: URL, grant: ModuleGrant? = nil) throws -> Data {
  let parts = url.pathComponents.dropFirst(dir.pathComponents.count)
  guard url.pathComponents.starts(with: dir.pathComponents), !parts.isEmpty, !parts.contains(".."),
    !parts.contains(".")
  else { throw MTModuleError(210, "包不在授权目录") }
  // Open every component from / without following links, including the grant itself.
  var fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
  defer { if fd >= 0 { close(fd) } }
  let path = url.pathComponents.dropFirst()
  for (i, part) in path.enumerated() {
    let next = openat(
      fd, part,
      O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (i == path.count - 1 ? 0 : O_DIRECTORY))
    close(fd)
    fd = next
    guard fd >= 0 else { throw MTModuleError(203, "无法安全打开模块文件") }
    if let grant, i >= dir.pathComponents.count - 2 {
      var g = stat()
      guard fstat(fd, &g) == 0, g.st_dev == grant.device,
        i != dir.pathComponents.count - 2 || g.st_ino == grant.inode
      else { throw MTModuleError(210, "目录身份已改变或包跨设备") }
    }
  }
  var st = stat()
  var mount = statfs()
  guard fstat(fd, &st) == 0, fstatfs(fd, &mount) == 0, mount.f_flags & UInt32(MNT_LOCAL) != 0,
    st.st_mode & S_IFMT == S_IFREG, st.st_size > 0, st.st_size <= 50 * 1024 * 1024
  else { throw MTModuleError(201, "包类型或大小超限") }
  var result = Data(count: Int(st.st_size))
  let size = result.count
  try result.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
    var offset = 0
    while offset < size {
      try Task.checkCancellation()
      let n = Darwin.read(fd, p.baseAddress! + offset, min(65536, size - offset))
      guard n > 0 else { throw MTModuleError(201, "包读取失败") }
      offset += n
    }
  }
  return result
}

/// Single writer per extensions root. Construction has no I/O. All contributions come from approved immutable local copies.
/// Shared async boundary; M13 and M08 do not need to import the concrete store.
public protocol MTModuleImportService: Actor {
  func authorizeDirectory(_ url: URL) throws
  func revokeDirectory(_ url: URL) throws
  func authorizedDirectories() throws -> [URL]
  func scan() throws -> [MTModulePackage]
  func inspect(_ package: MTModulePackage) throws -> MTModuleInstallPreview
  func list() throws -> [MTModuleRecord]
  func install(_ package: MTModulePackage, approval: MTModuleApproval, operationID: UUID) throws
    -> MTModuleRecord
  func update(_ package: MTModulePackage, approval: MTModuleApproval, operationID: UUID) throws
    -> MTModuleRecord
  func rollback(id: String, operationID: UUID) throws -> MTModuleRecord
  func uninstall(id: String, removeData: Bool, operationID: UUID) throws
  func setEnabled(_ enabled: Bool, id: String, operationID: UUID) throws
  func contributions() throws -> [MTModuleContribution]
  func events() -> AsyncStream<MTModuleEvent>
}
public actor MTModuleLibrary: MTModuleImportService {
  public let root: URL
  private var listeners: [UUID: AsyncStream<MTModuleEvent>.Continuation] = [:]
  public init(root: URL) { self.root = root.standardizedFileURL }
  public func events() -> AsyncStream<MTModuleEvent> {
    let id = UUID()
    let (stream, continuation) = AsyncStream<MTModuleEvent>.makeStream(
      bufferingPolicy: .bufferingNewest(64))
    listeners[id] = continuation
    continuation.onTermination = { [weak self] _ in Task { await self?.end(id) } }
    return stream
  }
  private func end(_ id: UUID) { listeners[id] = nil }
  private func emit(_ kind: String, _ id: String = "") {
    for c in listeners.values { c.yield(MTModuleEvent(kind: kind, id: id)) }
  }
  private func directory(_ url: URL) throws {
    try fs.createDirectory(
      at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    _ = try safeLocal(url)
  }
  private func withDB<T>(_ body: (ModuleDB, inout ModuleState) throws -> T) throws -> T {
    do {
      try directory(root)
      let lock = open(
        root.appendingPathComponent(".lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard lock >= 0 else { throw MTModuleError(208, "无法锁定模块目录") }
      defer { close(lock) }
      guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw MTModuleError(208, "另一模块操作正在进行") }
      let db = try ModuleDB(root.appendingPathComponent("journal.sqlite"))
      let raw = try db.query("SELECT v FROM state WHERE k='catalog'").first
      var state = ModuleState()
      if let raw {
        guard let s = try? JSONDecoder().decode(ModuleState.self, from: raw) else {
          throw MTModuleError(208, "模块索引损坏")
        }
        state = s
      } else {
        try directory(root.appendingPathComponent("inbox"))
        let inbox = root.appendingPathComponent("inbox")
        state.directories = [inbox.path]
        state.grants[inbox.path] = try grantIdentity(inbox)
        try db.exec("INSERT INTO state VALUES('catalog',?)", [try JSONEncoder().encode(state)])
      }
      return try body(db, &state)
    } catch {
      emit("failed")
      if error is MTModuleError || error is CancellationError { throw error }
      throw MTModuleError(208, "模块存储操作失败")
    }
  }
  private func healthy(_ db: ModuleDB) throws {
    guard try db.query("SELECT token FROM ops WHERE status='pending' LIMIT 1").isEmpty else {
      throw MTModuleError(208, "存在未决事务；模块服务已进入只读模式")
    }
  }
  private func mutate(
    _ op: String, _ id: String, _ key: UUID, _ intent: String,
    _ body: (inout ModuleState) throws -> Void
  ) throws {
    try withDB { db, s in
      try healthy(db)
      try Task.checkCancellation()
      let k = utf(key.uuidString)
      let subject = utf(op + ":" + id + ":" + intent)
      if let prior = try db.query("SELECT subject FROM ops WHERE token=?", [k]).first {
        guard prior == subject,
          try !db.query("SELECT token FROM ops WHERE token=? AND status='done'", [k]).isEmpty
        else { throw MTModuleError(207, "幂等键冲突或操作已失败") }
        return
      }
      try db.exec("INSERT INTO ops VALUES(?,?,'pending')", [k, subject])
      do {
        try body(&s)
        let raw = try JSONEncoder().encode(s)
        try db.exec("BEGIN IMMEDIATE")
        do {
          try db.exec("UPDATE state SET v=? WHERE k='catalog'", [raw])
          try db.exec("UPDATE ops SET status='done' WHERE token=?", [k])
          try db.exec("COMMIT")
        } catch {
          try? db.exec("ROLLBACK")
          throw error
        }
        emit(op, id)
      } catch {
        try? db.exec("UPDATE ops SET status='failed' WHERE token=?", [k])
        throw error
      }
    }
  }
  public func authorizedDirectories() throws -> [URL] {
    try withDB { _, s in s.directories.map { URL(fileURLWithPath: $0, isDirectory: true) } }
  }
  public func authorizeDirectory(_ url: URL) throws {
    let u = try safeLocal(url)
    guard u.path != "/", (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    else { throw MTModuleError(210, "请选择本地目录") }
    try mutate("authorized", "", UUID(), mtSHA(utf(u.path))) { s in
      s.grants[u.path] = try grantIdentity(u)
      if !s.directories.contains(u.path) { s.directories.append(u.path) }
    }
  }
  public func revokeDirectory(_ url: URL) throws {
    let p = url.standardizedFileURL.path
    try mutate("revoked", "", UUID(), mtSHA(utf(p))) {
      $0.directories.removeAll { $0 == p }
      $0.grants[p] = nil
    }
  }
  public func scan() throws -> [MTModulePackage] {
    let grants = try withDB { _, s in s.grants }
    var found: [MTModulePackage] = []
    var seen = Set<URL>()
    var visited = 0
    for (path, g) in grants {
      let dir = URL(fileURLWithPath: path, isDirectory: true)
      guard try grantIdentity(dir) == g else { throw MTModuleError(210, "目录身份已改变") }
      var failure = false
      guard
        let e = fs.enumerator(
          at: dir,
          includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey],
          options: [.skipsHiddenFiles, .skipsPackageDescendants],
          errorHandler: { _, _ in
            failure = true
            return false
          })
      else { throw MTModuleError(210, "目录不可读取") }
      for case let u as URL in e {
        try Task.checkCancellation()
        visited += 1
        guard visited <= 20000 else { throw MTModuleError(205, "扫描条目超限，请缩小授权范围") }
        if e.level >= 4 { e.skipDescendants() }
        var st = stat()
        guard lstat(u.path, &st) == 0 else { throw MTModuleError(210, "扫描目录发生变化") }
        guard st.st_dev == g.device, st.st_mode & S_IFMT != S_IFLNK else {
          e.skipDescendants()
          continue
        }
        guard st.st_mode & S_IFMT == S_IFREG, u.pathExtension.lowercased() == "mtmod",
          seen.insert(u).inserted
        else { continue }
        let d = try regularBytes(u, beneath: dir, grant: g)
        found.append(MTModulePackage(sourceURL: u, fileSizeBytes: Int64(d.count), sha256: mtSHA(d)))
      }
      if failure { throw MTModuleError(210, "授权目录不可完整读取") }
    }
    emit("scanned")
    return found.sorted { $0.sourceURL.path < $1.sourceURL.path }
  }
  private func load(_ p: MTModulePackage, _ grants: [String: ModuleGrant]) throws -> (
    Data, MTValidatedModule
  ) {
    guard
      let dir = grants.keys.map({ URL(fileURLWithPath: $0) }).first(where: {
        p.sourceURL.pathComponents.starts(with: $0.pathComponents)
      }), let g = grants[dir.path], try grantIdentity(dir) == g
    else { throw MTModuleError(210, "目录授权已撤销或身份已改变") }
    let d = try regularBytes(p.sourceURL, beneath: dir, grant: g)
    guard mtSHA(d) == p.sha256 else { throw MTModuleError(204, "包已变化，请重新扫描确认") }
    return (d, try MTValidatedModule(d))
  }
  public func inspect(_ p: MTModulePackage) throws -> MTModuleInstallPreview {
    try withDB { _, s in preview(try load(p, s.grants).1.manifest) }
  }
  public func inspect(_ snapshot: MTModuleSnapshot) throws -> MTModuleInstallPreview {
    try withDB { _, _ in preview(try MTValidatedModule(snapshot.data).manifest) }
  }
  private func preview(_ m: MTModuleManifest) -> MTModuleInstallPreview {
    emit("validated", m.id)
    return MTModuleInstallPreview(
      manifest: m, signatureStatus: "unsigned", requestedPermissions: m.capabilities,
      warnings: ["未签名，仅在信任该包摘要时安装"]
        + (m.capabilities.contains("siteScripts") ? ["高风险：站点脚本可以访问页面 DOM 和网络"] : []))
  }
  private func archive(_ r: MTModuleRecord) throws -> URL {
    guard mtMatch(r.id, "[a-z0-9][a-z0-9.-]{0,79}"), mtVersion(r.installedVersion) != nil else {
      throw MTModuleError(208, "版本索引非法")
    }
    return root.appendingPathComponent("packages/\(r.id)/\(r.installedVersion)/module.mtmod")
  }
  private func recheck(_ r: MTModuleRecord) throws -> MTModuleContribution {
    let d = try regularBytes(try archive(r), beneath: root)
    guard mtSHA(d) == r.sha256 else { throw MTModuleError(209, "已安装资源完整性检查失败") }
    return try MTValidatedModule(d).contribution
  }
  @discardableResult public func install(
    _ p: MTModulePackage, approval: MTModuleApproval, operationID: UUID = UUID()
  ) throws -> MTModuleRecord { try put(p, approval, false, operationID) }
  @discardableResult public func update(
    _ p: MTModulePackage, approval: MTModuleApproval, operationID: UUID = UUID()
  ) throws -> MTModuleRecord { try put(p, approval, true, operationID) }
  private func put(_ p: MTModulePackage, _ a: MTModuleApproval, _ updating: Bool, _ op: UUID) throws
    -> MTModuleRecord
  {
    let manifest = try inspect(p).manifest
    return try commit(manifest, p.sha256, p.sourceURL.lastPathComponent, a, updating, op) { s in
      try load(p, s.grants).0
    }
  }
  @discardableResult public func install(
    _ snapshot: MTModuleSnapshot, approval: MTModuleApproval, operationID: UUID = UUID()
  ) throws -> MTModuleRecord { try put(snapshot, approval, false, operationID) }
  @discardableResult public func update(
    _ snapshot: MTModuleSnapshot, approval: MTModuleApproval, operationID: UUID = UUID()
  ) throws -> MTModuleRecord { try put(snapshot, approval, true, operationID) }
  private func put(
    _ snapshot: MTModuleSnapshot, _ a: MTModuleApproval, _ updating: Bool, _ op: UUID
  ) throws -> MTModuleRecord {
    let manifest = try inspect(snapshot).manifest
    return try commit(manifest, snapshot.sha256, snapshot.sourceName, a, updating, op) { _ in
      snapshot.data
    }
  }
  private func commit(
    _ m: MTModuleManifest, _ hash: String, _ source: String, _ a: MTModuleApproval,
    _ updating: Bool, _ op: UUID, bytes: (ModuleState) throws -> Data
  ) throws -> MTModuleRecord {
    guard a.sha256 == hash else { throw MTModuleError(204, "未确认此包的 SHA-256") }
    try mutate(updating ? "updated" : "installed", m.id, op, hash + String(a.enable)) { s in
      let d = try bytes(s)
      if let old = s.records[m.id] {
        if old.sha256 == hash { return }
        guard updating, let from = mtVersion(old.installedVersion), let to = mtVersion(m.version),
          from.lexicographicallyPrecedes(to)
        else { throw MTModuleError(207, "同 ID 版本冲突") }
        _ = try recheck(old)
        s.history[m.id, default: []].append(old)
      } else {
        guard !updating, s.records.count < 100 else { throw MTModuleError(207, "更新目标不存在或数量超限") }
      }
      let r = MTModuleRecord(manifest: m, sha256: hash, source: source, enabled: a.enable)
      let dest = try archive(r)
      let parent = dest.deletingLastPathComponent().deletingLastPathComponent()
      try directory(parent)
      if !fs.fileExists(atPath: dest.path) {
        let stage = parent.appendingPathComponent(".stage-" + UUID().uuidString)
        try directory(stage)
        defer { try? fs.removeItem(at: stage) }
        let tmp = stage.appendingPathComponent("module.mtmod")
        try d.write(to: tmp, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: tmp)
        try file.synchronize()
        try file.close()
        try Task.checkCancellation()
        try fs.moveItem(at: stage, to: dest.deletingLastPathComponent())
      }
      _ = try recheck(r)
      s.records[m.id] = r
    }
    guard let r = try list().first(where: { $0.id == m.id }) else {
      throw MTModuleError(207, "操作已完成但版本不再安装")
    }
    return r
  }
  public func list() throws -> [MTModuleRecord] {
    try withDB { _, s in s.records.values.sorted { $0.id < $1.id } }
  }
  public func setEnabled(_ enabled: Bool, id: String, operationID: UUID = UUID()) throws {
    try mutate(enabled ? "enabled" : "disabled", id, operationID, "") { s in
      guard var r = s.records[id] else { throw MTModuleError(209, "模块未安装") }
      if enabled { _ = try recheck(r) }
      r.enabled = enabled
      if enabled { r.lastError = nil }
      s.records[id] = r
    }
  }
  @discardableResult public func rollback(id: String, operationID: UUID = UUID()) throws
    -> MTModuleRecord
  {
    try mutate("rolledBack", id, operationID, "") { s in
      guard var old = s.history[id]?.popLast() else { throw MTModuleError(207, "没有已验证的历史版本") }
      _ = try recheck(old)
      old.enabled = false
      s.records[id] = old
    }
    guard let r = try list().first(where: { $0.id == id }) else {
      throw MTModuleError(207, "操作已完成但版本不再安装")
    }
    return r
  }
  public func uninstall(id: String, removeData: Bool = false, operationID: UUID = UUID()) throws {
    try mutate("uninstalled", id, operationID, String(removeData)) { s in
      guard mtMatch(id, "[a-z0-9][a-z0-9.-]{0,79}") else { throw MTModuleError(203, "非法模块 ID") }
      if removeData {
        let d = root.appendingPathComponent("data/" + id)
        if fs.fileExists(atPath: d.path) {
          _ = try safeLocal(d)
          try fs.removeItem(at: d)
        }
      }
      s.records[id] = nil
      s.history[id] = nil
    }
  }
  public func reportActivationFailure(id: String, sha256: String) throws {
    try mutate("activationFailed", id, UUID(), sha256) { s in
      guard s.records[id]?.sha256 == sha256 else { throw MTModuleError(207, "版本已变化") }
      s.records[id]?.enabled = false
      s.records[id]?.lastError = "MT-14-209"
    }
  }
  public func contributions() throws -> [MTModuleContribution] {
    let records = try withDB { db, s in
      try healthy(db)
      return s.records.values.sorted { $0.id < $1.id }.filter(\.enabled)
    }
    var active: [MTModuleContribution] = []
    for record in records {
      try Task.checkCancellation()
      do { active.append(try recheck(record)) } catch is CancellationError {
        throw CancellationError()
      } catch {
        try mutate("activationFailed", record.id, UUID(), record.sha256) { s in
          guard s.records[record.id]?.sha256 == record.sha256 else {
            throw MTModuleError(207, "版本已变化")
          }
          s.records[record.id]?.enabled = false
          s.records[record.id]?.lastError = "MT-14-209"
        }
      }
    }
    return active
  }
}
