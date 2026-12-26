// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin
import SQLite3
import M14Ops
import M13Shell

/// Read the *existing* M14 index; MTStateService.init would create/migrate a missing store.
struct WorkspaceStateReader: Sendable {
    enum Failure: LocalizedError {
        case missing, corrupt, foreign, stage
        var errorDescription: String? { switch self {
        case .missing: "缺少可读的状态索引或目标快照；没有新建快照。"
        case .corrupt: "状态索引或快照完整性不符，未生成计划。"
        case .foreign: "快照不属于本机。"
        case .stage: "未指定本阶段入口快照。"
        } }
    }
    let paths: MTStatePaths, stageEntry: String?
    let capture: @Sendable () -> MTStateSnapshot
    init(paths: MTStatePaths = .init(), stageEntry: String? = nil,
         capture: @escaping @Sendable () -> MTStateSnapshot = {
             let r = StateCapture().capture()
             return MTStateSnapshot(id: "now", seq: 0, stage: "now", parent: nil, host: r.host, values: r.values, metrics: r.metrics)
         }) { self.paths = paths; self.stageEntry = stageEntry; self.capture = capture }

    private func snapshot(_ stage: String?) throws -> MTStateSnapshot {
        var db: OpaquePointer?
        guard sqlite3_open_v2(paths.indexFile.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
            sqlite3_close(db); throw Failure.missing
        }
        defer { sqlite3_close(db) }
        let sql = "SELECT id, stage, seq, digest FROM snapshots " + (stage == nil ? "" : "WHERE stage=? ") + "ORDER BY seq DESC LIMIT 1"
        var q: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &q, nil) == SQLITE_OK else { throw Failure.corrupt }
        defer { sqlite3_finalize(q) }
        if let stage { sqlite3_bind_text(q, 1, stage, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        guard sqlite3_step(q) == SQLITE_ROW else { throw Failure.missing }
        guard let a = sqlite3_column_text(q, 0), let b = sqlite3_column_text(q, 1), let c = sqlite3_column_text(q, 3) else { throw Failure.corrupt }
        let id = String(cString:a), label = String(cString:b), digest = String(cString:c), seq = Int(sqlite3_column_int64(q, 2))
        guard !id.isEmpty, id.utf8.count <= 128, id.utf8.allSatisfy({(48...57).contains($0)||(65...90).contains($0)||(97...122).contains($0)||$0==45||$0==95}) else { throw Failure.corrupt }
        let url = label == "S0" ? paths.baselineFile : paths.snapshotFile(seq: seq, stage: label, id: id)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.missing }; let h = FileHandle(fileDescriptor:fd, closeOnDealloc:true); defer { try? h.close() }
        var st = stat(); guard fstat(fd,&st)==0, st.st_mode & S_IFMT == S_IFREG, st.st_size > 0, st.st_size <= 16*1024*1024 else { throw Failure.corrupt }
        let data = try h.read(upToCount: Int(st.st_size)+1) ?? Data(); guard data.count == st.st_size else { throw Failure.corrupt }
        let s = try SnapshotStore.decode(data); try s.verify()
        guard s.id == id, s.stage == label, s.seq == seq, s.digest == digest else { throw Failure.corrupt }; return s
    }
    func verify() throws -> T18StateReport {
        let target = try snapshot("P1-A"), latest = try snapshot(nil), current = capture()
        guard current.host.serialHash == target.host.serialHash, latest.host.serialHash == current.host.serialHash else { throw Failure.foreign }
        let r = MTStateVerifier.verify(current:current,target:target)
        return .init(checked:r.checked, skipped:r.skipped.count, latestSnapshot:latest.id, drifts:r.drifts.map(\.key))
    }
    private static func display(_ record: MTStateRecord?) -> String {
        guard let record else { return "unset" }
        guard record.status == .ok, let value = record.value else { return record.status.rawValue }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding:$0,as:UTF8.self) } ?? record.summary
    }
    func preview(_ which: T19Target) throws -> T19Plan {
        let session = try snapshot("session-pre"), target: MTStateSnapshot
        switch which { case .session: target = session; case .stage: guard let stageEntry, !stageEntry.isEmpty else { throw Failure.stage }; target = try snapshot(stageEntry) }
        let current = capture(); guard current.host.serialHash == session.host.serialHash, target.host.serialHash == current.host.serialHash else { throw Failure.foreign }
        let plan = MTStatePlanBuilder.build(current: current, target: target)
        let skipped = Set(plan.skipped.map(\.key)); let ordered = target.values.keys.sorted()
        let rows = ordered.compactMap { name -> T19Key? in
            guard !skipped.contains(name), MTStateRegistry.key(for:name)?.class == .a, let goal = target.values[name] else { return nil }
            return T19Key(name,current:Self.display(current.values[name]),expected:Self.display(goal))
        }
        return .init(sessionID:session.id,snapshotID:target.id,target:which,keys:rows,
                     preservedB:ordered.filter { MTStateRegistry.key(for:$0)?.class == .b },
                     manualC:ordered.filter { MTStateRegistry.key(for:$0)?.class == .c })
    }
}

@MainActor enum WorkspaceHost {
    static func configure(_ settings: T18ShellModel, _ exit: T19ExitFlow, reader: WorkspaceStateReader = .init()) {
        settings.backend = T18StateBackend(verify: { try await Task.detached(priority:.utility) { try reader.verify() }.value })
        var ports = T19ExitPorts.unavailable
        ports.prepare = { target in try await Task.detached(priority:.utility) { try reader.preview(target) }.value }
        exit.install(ports:ports)
    }
    /// Only ENOENT means first launch; a dangling symlink, permissions error or wrong type is not "missing".
    static func isFirstLaunch(_ url: URL) -> Bool { var st = stat(); return lstat(url.path,&st) == -1 && errno == ENOENT }
}
