import Foundation
import SQLite3

@main struct ModuleSmoke {
  static func main() async throws {
    let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
      .resolvingSymlinksInPath()
    let store = dir.appendingPathComponent("extensions")
    let lib = MTModuleLibrary(root: store)
    let fixtures = dir.appendingPathComponent("fixtures")
    try await lib.authorizeDirectory(fixtures)
    let packs = try await lib.scan()
    func pkg(_ s: String) -> MTModulePackage {
      packs.first { $0.sourceURL.deletingPathExtension().lastPathComponent == s }!
    }
    for (name, code) in [
      ("traversal", 203), ("symlink", 203), ("unknown", 201), ("signature", 204), ("scope", 205),
      ("mismatch", 205), ("budget", 201), ("host", 202), ("native", 203), ("duplicate", 203),
    ] {
      do {
        _ = try await lib.inspect(pkg(name))
        fatalError("accepted \(name)")
      } catch let e as MTModuleError { precondition(e.code == "MT-14-\(code)", "\(name): \(e)") }
    }
    print("PASS: 10 malformed/unsafe package cases rejected")
    let p = pkg("base")
    let id = "example.bigfont"
    let enableKey = UUID()
    let upgrade = pkg("upgrade")
    _ = try await lib.inspect(p)
    do {
      _ = try await lib.install(p, approval: .init(sha256: "wrong"))
      fatalError()
    } catch let e as MTModuleError { precondition(e.code == "MT-14-204") }
    let r = try await lib.install(p, approval: .init(sha256: p.sha256))
    precondition(!r.enabled)
    let noContrib = try await lib.contributions()
    precondition(noContrib.isEmpty)
    try await lib.setEnabled(true, id: id, operationID: enableKey)
    try await lib.setEnabled(true, id: id, operationID: enableKey)
    let active = try await lib.contributions()
    precondition(active.count == 1 && active[0].styles[0].contains("125%"))
    print("PASS: digest approval, disabled install, enable replay and scoped CSS")
    let conflict = pkg("conflict")
    do {
      _ = try await lib.update(conflict, approval: .init(sha256: conflict.sha256))
      fatalError()
    } catch let e as MTModuleError { precondition(e.code == "MT-14-207") }
    let updated = try await lib.update(
      upgrade, approval: .init(sha256: upgrade.sha256, enable: true))
    precondition(updated.installedVersion == "1.1.0")
    let rolled = try await lib.rollback(id: id)
    precondition(rolled.installedVersion == "1.0.0" && !rolled.enabled)
    print("PASS: version collision rejected; verified upgrade and disabled rollback")
    try await lib.revokeDirectory(fixtures)
    do {
      _ = try await lib.inspect(p)
      fatalError()
    } catch let e as MTModuleError { precondition(e.code == "MT-14-210") }
    try await lib.uninstall(id: id)
    let reopened = try await MTModuleLibrary(root: store).list()
    precondition(reopened.isEmpty)
    print("PASS: revoke, uninstall, persistent reopen")
    let snapshot = try MTModuleSnapshot(
      data: Data(contentsOf: fixtures.appendingPathComponent("base.mtmod")),
      sourceName: "NAS · base.mtmod")
    _ = try await lib.inspect(snapshot)
    let sr = try await lib.install(snapshot, approval: .init(sha256: snapshot.sha256, enable: true))
    precondition(sr.enabled && sr.source == "NAS · base.mtmod")
    try await lib.reportActivationFailure(id: sr.id, sha256: sr.sha256)
    let failed = try await lib.list()
    precondition(failed[0].lastError == "MT-14-209" && !failed[0].enabled)
    print(
      "PASS: trusted byte snapshot uses same validation; activation failure disables exact digest")
    var db: OpaquePointer?
    precondition(
      sqlite3_open(store.appendingPathComponent("journal.sqlite").path, &db) == SQLITE_OK)
    precondition(
      sqlite3_exec(db, "INSERT INTO ops VALUES('interrupted','test','pending')", nil, nil, nil)
        == SQLITE_OK)
    sqlite3_close(db)
    do {
      try await lib.authorizeDirectory(fixtures)
      fatalError()
    } catch let e as MTModuleError { precondition(e.code == "MT-14-208") }
    print("PASS: interrupted journal rejects writes")
  }
}
