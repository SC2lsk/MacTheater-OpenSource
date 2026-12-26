// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: StateService.swift · 责任: 状态引擎 A 编排（采集/基线/谱系/导入导出）

import ContractKit
import CoreKit
import Foundation

/// 两个快照之间的单键差异。
public struct MTStateDiffEntry: Codable, Sendable, Equatable {
    /// 差异类型。
    public enum Kind: String, Codable, Sendable {
        case changed
        case added
        case removed
    }

    public let key: String
    public let stateClass: MTStateClass
    public let kind: Kind
    public let from: MTStateRecord?
    public let to: MTStateRecord?

    public init(key: String, stateClass: MTStateClass, kind: Kind, from: MTStateRecord?, to: MTStateRecord?) {
        self.key = key
        self.stateClass = stateClass
        self.kind = kind
        self.from = from
        self.to = to
    }

    private enum CodingKeys: String, CodingKey {
        case key, stateClass = "class", kind, from, to
    }
}

/// 快照差异。
public struct MTStateDiff: Codable, Sendable, Equatable {
    public let from: String
    public let to: String
    public let entries: [MTStateDiffEntry]

    public init(from: String, to: String, entries: [MTStateDiffEntry]) {
        self.from = from
        self.to = to
        self.entries = entries
    }

    /// 是否零差异。
    public var isEmpty: Bool { entries.isEmpty }

    /// 仅返回键名，便于日志与断言。
    public var changedKeys: [String] { entries.map(\.key) }
}

/// `verify-baseline` 的结果。
public struct MTStateBaselineReport: Codable, Sendable, Equatable {
    public let id: String
    public let seq: Int
    public let digest: String
    public let hostFingerprint: String
    public let keys: Int
    public let createdAt: String

    public init(id: String, seq: Int, digest: String, hostFingerprint: String, keys: Int, createdAt: String) {
        self.id = id
        self.seq = seq
        self.digest = digest
        self.hostFingerprint = hostFingerprint
        self.keys = keys
        self.createdAt = createdAt
    }
}

/// 状态引擎 A：只读采集、快照谱系、S0 校验、导入导出。
///
/// 本类不写系统设置；写路径在 T06 交付。
public final class MTStateService: @unchecked Sendable {
    /// 状态目录。
    public let paths: MTStatePaths
    /// 快照仓库。
    public let store: SnapshotStore
    private let capture = StateCapture()

    /// 打开服务并确保目录与索引可用。
    ///
    /// - Parameter paths: 目录布局；测试可注入临时目录。
    /// - Throws: `MT-14-008`：目录或索引不可用。
    public init(paths: MTStatePaths = MTStatePaths()) throws {
        self.paths = paths
        store = try SnapshotStore(paths: paths)
    }

    /// 关闭底层索引。
    public func close() { store.close() }

    // MARK: - 采集与快照

    /// 当前状态的内存快照，不落盘；供 `diff ... now` 使用。
    public func currentSnapshot() -> MTStateSnapshot {
        let result = capture.capture()
        var snapshot = MTStateSnapshot(
            id: "now", seq: 0, stage: "now", parent: nil, host: result.host,
            values: result.values, metrics: result.metrics)
        snapshot.seal()
        return snapshot
    }

    /// 采集一份诊断快照，不落盘、不登记索引。
    ///
    /// 供 `snapshot --no-baseline` 使用：没有 S0 时可以看当前状态，但不能污染正式快照库。
    /// - Parameters:
    ///   - stage: 诊断标签。
    ///   - note: 备注，按正式规则过滤。
    /// - Returns: 内存快照，id 以 `diag_` 开头。
    public func diagnosticSnapshot(stage: String, note: String? = nil) -> MTStateSnapshot {
        let result = capture.capture()
        var snapshot = MTStateSnapshot(
            id: "diag_" + MTULID.generate(), seq: 0, stage: stage, parent: nil, host: result.host,
            note: Self.sanitize(note: note), values: result.values, metrics: result.metrics)
        snapshot.seal()
        return snapshot
    }

    /// 解析并校验父快照：显式 ID 要读文件本身，缺省取最新一份并读文件。
    ///
    /// - Parameter explicit: 显式父 id；nil 表示取当前最新快照。
    /// - Returns: 已通过文件解码/完整性校验的父快照 id。
    /// - Throws: `MT-14-002`：父快照不存在、文件缺失或损坏；不静默回退到 S0。
    /// - Note: 仅 `initializeBaseline` 首次建 S0 不走此规则。
    private func validatedParent(explicit: String?) throws -> String {
        if let explicit {
            do {
                let parent = try store.load(id: explicit)
                guard parent.id == explicit else {
                    throw MTError(
                        code: "MT-14-002", message: "父快照 id 不匹配", retryable: false,
                        detail: "requested=\(explicit) actual=\(parent.id)")
                }
                return explicit
            } catch let error as MTError {
                throw MTError(
                    code: "MT-14-002", message: "父快照不可读，拒绝写入", retryable: false,
                    detail: "\(explicit): \(error.message)")
            } catch {
                throw MTError(
                    code: "MT-14-002", message: "父快照不可读，拒绝写入", retryable: false,
                    detail: "\(explicit): \(String(describing: error))")
            }
        }
        do {
            return try store.loadLatest().id
        } catch let error as MTError {
            throw MTError(
                code: "MT-14-002", message: "没有可读父快照，拒绝写入", retryable: false,
                detail: error.message)
        } catch {
            throw MTError(
                code: "MT-14-002", message: "没有可读父快照，拒绝写入", retryable: false,
                detail: String(describing: error))
        }
    }

    /// 正式写入前要求存在且通过校验的本地 S0。
    ///
    /// - Throws: `MT-14-002`：S0 不存在、完整性不符或主机不匹配。
    private func ensureValidBaseline() throws {
        guard store.baselineExists else {
            throw MTError(
                code: "MT-14-002", message: "没有有效 S0，拒绝写入正式快照库",
                retryable: false, detail: "请先运行 baseline init 或从已核验副本恢复")
        }
        _ = try verifyBaseline()
    }

    /// 采集并落盘一份新快照。
    ///
    /// - Parameters:
    ///   - stage: 阶段标签，例如 `T02-test`、`gate/g2-before`。
    ///   - note: 备注；会去掉路径分隔符，禁止写入密码/命令。
    ///   - parent: 父快照 id；缺省为当前最新快照（首次为 S0）。
    ///   - autoBaseline: true 时 S0 缺失可先建候选；false 时必须有有效 S0，否则 MT-14-002。正式落盘始终要求有效 S0。
    /// - Returns: 已落盘的快照。
    /// - Throws: `MT-14-002`：父快照/基线缺失或完整性不符；`MT-14-008`：存储不可用。
    public func snapshot(
        stage: String, note: String? = nil, parent: String? = nil, autoBaseline: Bool = true
    ) throws -> (snapshot: MTStateSnapshot, file: URL) {
        if autoBaseline, !store.baselineExists {
            _ = try initializeBaseline(note: "T02 首次只读采集，自动建立 S0")
        }
        // 正式落盘必须有有效本地 S0：不存在、损坏或主机不匹配都拒绝。
        try ensureValidBaseline()
        let result = capture.capture()
        let seq = try store.nextSeq()
        let parentID = try validatedParent(explicit: parent)
        let identifier = "snap_" + MTULID.generate()
        var snapshot = MTStateSnapshot(
            id: identifier, seq: seq, stage: stage, parent: parentID, host: result.host,
            note: Self.sanitize(note: note), values: result.values, metrics: result.metrics)
        snapshot.seal()
        let file = try store.save(snapshot)
        MTLog.info(
            "state.snapshot",
            [
                "id": snapshot.id, "seq": String(snapshot.seq), "stage": stage,
                "keys": String(result.metrics.keys), "skipped": String(result.metrics.skipped),
                "capture_ms": String(result.metrics.captureMs), "digest": String(snapshot.digest.prefix(19)),
            ])
        return (snapshot, file)
    }

    /// 采集并写入 S0 基线；已有 S0 或已有历史快照时拒绝重建。
    ///
    /// - Parameter note: 备注。
    /// - Returns: S0 快照。
    /// - Throws: `MT-14-002`：S0 已存在，或项目已有快照但缺少 S0（应从已核验副本恢复）。
    /// - Note: 不支持 `--force` 原地覆盖；`saveBaseline` 也会二次拒绝。
    public func initializeBaseline(note: String? = nil) throws -> MTStateSnapshot {
        if store.baselineExists {
            throw MTError(
                code: "MT-14-002", message: "S0 已存在，拒绝替换", retryable: false,
                detail: paths.baselineFile.path)
        }
        guard try store.list(limit: 1).isEmpty else {
            throw MTError(
                code: "MT-14-002", message: "项目已有快照但缺少 S0，拒绝自动重建",
                retryable: false, detail: "请从已核验副本恢复 S0")
        }
        let result = capture.capture()
        let seq = try store.nextSeq()
        var snapshot = MTStateSnapshot(
            id: "snap_" + MTULID.generate(), seq: seq, stage: "S0", parent: nil, host: result.host,
            note: Self.sanitize(note: note), values: result.values, metrics: result.metrics)
        snapshot.seal()
        _ = try store.saveBaseline(snapshot)
        MTLog.warn(
            "state.baseline.created",
            ["id": snapshot.id, "seq": String(snapshot.seq), "keys": String(result.metrics.keys)])
        return snapshot
    }

    // MARK: - 查询

    /// 列出快照（倒序）。
    public func list(limit: Int = 100) throws -> [MTSnapshotIndexEntry] {
        try store.list(limit: limit)
    }

    /// 按 id、stage、`S0`、`latest` 或 `now` 解析快照。
    ///
    /// - Parameter reference: 引用值。
    /// - Returns: 快照。
    /// - Throws: `MT-14-002`：引用不存在或 S0 不存在。
    public func resolve(_ reference: String) throws -> MTStateSnapshot {
        switch reference {
        case "now":
            return currentSnapshot()
        case "latest":
            return try store.loadLatest()
        case "S0":
            return try store.loadBaseline()
        default:
            if reference.hasPrefix("snap_") {
                return try store.load(id: reference)
            }
            if let snapshot = try? store.load(stage: reference) {
                return snapshot
            }
            return try store.load(id: reference)
        }
    }

    /// 两个引用的差异。
    public func diff(_ from: String, _ to: String, includeFootprint: Bool = false) throws -> MTStateDiff {
        let left = try resolve(from)
        let right = try resolve(to)
        let keys = Set(left.values.keys).union(right.values.keys).sorted()
        var entries: [MTStateDiffEntry] = []
        for key in keys {
            let old = left.values[key]
            let new = right.values[key]
            let stateClass = old?.`class` ?? new?.`class` ?? MTStateRegistry.key(for: key)?.`class` ?? .a
            // D 类是我方足迹，不是设置；默认不参与差异，避免退户校验出现假漂移。
            if stateClass == .d, !includeFootprint { continue }
            switch (old, new) {
            case (nil, nil):
                continue
            case (let old?, nil):
                entries.append(MTStateDiffEntry(key: key, stateClass: stateClass, kind: .removed, from: old, to: nil))
            case (nil, let new?):
                entries.append(MTStateDiffEntry(key: key, stateClass: stateClass, kind: .added, from: nil, to: new))
            case (let old?, let new?):
                if !old.semanticallyEquals(new) {
                    entries.append(
                        MTStateDiffEntry(key: key, stateClass: stateClass, kind: .changed, from: old, to: new))
                }
            }
        }
        return MTStateDiff(from: from, to: to, entries: entries)
    }

    /// 为旧版 S0 建立文件级完整性记录（不改变 S0 文件）。
    public func sealBaseline() throws -> URL {
        try store.sealBaselineSidecar()
    }

    /// 校验 S0：存在、digest 匹配、主机指纹匹配。
    ///
    /// - Returns: 校验报告。
    /// - Throws: `MT-14-002`：S0 缺失或损坏；`MT-14-007`：主机指纹不匹配。
    public func verifyBaseline() throws -> MTStateBaselineReport {
        let baseline = try store.loadBaseline()
        try baseline.verify()
        let current = capture.capture(keys: [])
        guard baseline.host.serialHash == current.host.serialHash else {
            throw MTError(
                code: "MT-14-007", message: "S0 与当前主机指纹不匹配，拒绝使用", retryable: false,
                detail: "S0=\(baseline.host.serialHash.prefix(19)) now=\(current.host.serialHash.prefix(19))")
        }
        MTLog.info(
            "state.baseline.verified",
            ["id": baseline.id, "keys": String(baseline.values.count), "digest": String(baseline.digest.prefix(19))])
        return MTStateBaselineReport(
            id: baseline.id, seq: baseline.seq, digest: baseline.digest,
            hostFingerprint: baseline.host.serialHash, keys: baseline.values.count,
            createdAt: MTISO8601.string(from: baseline.createdAt))
    }

    // MARK: - 导入导出

    /// 导出一份快照到指定路径；文件为 0444。
    public func export(reference: String, to url: URL) throws {
        let snapshot = try resolve(reference)
        let data = try SnapshotStore.encode(snapshot)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        MTLog.info("state.export", ["id": snapshot.id, "bytes": String(data.count)])
    }

    /// 导入一份快照。
    ///
    /// - Parameters:
    ///   - url: 输入文件。
    ///   - allowDifferentHost: 异机导入必须显式打开；打开后跳过不可移植键。
    ///   - stage: 新快照的 stage，默认 `import`。
    /// - Returns: 落盘后的快照。
    /// - Throws: `MT-14-002`：本地无有效 S0 或文件损坏；`MT-14-007`：异机且未授权。
    public func importSnapshot(from url: URL, allowDifferentHost: Bool, stage: String? = nil) throws
        -> MTStateSnapshot
    {
        // 普通导入也是正式落盘入口：本地没有有效 S0、或最新父快照不可读时先拒绝。
        try ensureValidBaseline()
        let parent = try validatedParent(explicit: nil)
        let data = try Data(contentsOf: url)
        let imported = try SnapshotStore.decode(data)
        try imported.verify()
        let current = capture.capture(keys: [])
        let differentHost = imported.host.serialHash != current.host.serialHash
        guard !differentHost || allowDifferentHost else {
            throw MTError(
                code: "MT-14-007",
                message: "拒绝跨机型导入；如确认同机型重装请加 --allow-different-host",
                retryable: false,
                detail: "import=\(imported.host.serialHash.prefix(19)) now=\(current.host.serialHash.prefix(19))")
        }
        var values = imported.values
        var skipped: [String] = []
        if differentHost {
            for (key, record) in Array(values) {
                guard let definition = MTStateRegistry.key(for: key), definition.portable else {
                    values.removeValue(forKey: key)
                    skipped.append(key)
                    continue
                }
                if record.`class` == .c { values.removeValue(forKey: key) }
            }
        }
        let seq = try store.nextSeq()
        var note = imported.note.map { "导入自 \($0)" } ?? "导入快照"
        if !skipped.isEmpty {
            // 键名单独放 importSkipped，避免 note 被 200 字截断或撞上敏感词过滤。
            note += "；跨机型导入，跳过 \(skipped.count) 键"
        }
        var snapshot = MTStateSnapshot(
            id: "snap_" + MTULID.generate(), seq: seq, stage: stage ?? "import", parent: parent,
            host: current.host, note: Self.sanitize(note: note), values: values,
            metrics: MTStateMetrics(
                captureMs: imported.metrics?.captureMs ?? 0, keys: values.count,
                skipped: values.values.filter { $0.status == .skipped }.count,
                unsupported: values.values.filter { $0.status == .unsupported }.count),
            importSkipped: skipped.isEmpty ? nil : skipped.sorted())
        snapshot.seal()
        _ = try store.save(snapshot)
        MTLog.info(
            "state.import",
            [
                "id": snapshot.id, "stage": snapshot.stage, "keys": String(values.count),
                "skipped": String(skipped.count),
            ])
        return snapshot
    }

    // MARK: - 文本

    private static let unsafeNoteMarkers = [
        "password", "passwd", "secret", "token", "api_key", "apikey", "defaults", "pmset",
        "mdutil", "sudo", "chmod", "chown", "curl", "ssh", "exec", "write", "=", "`", "$", ";",
        "|", "&", ">", "<",
    ]

    private static func sanitize(note: String?) -> String? {
        guard let note else { return nil }
        var out = ""
        for character in note {
            switch character {
            case "/":
                out.append("∕")
            case "\\":
                out.append("＼")
            case "\n", "\r", "\t":
                out.append(" ")
            default:
                if let ascii = character.asciiValue, ascii < 0x20 { continue }
                out.append(character)
            }
        }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        let lowered = trimmed.lowercased()
        if unsafeNoteMarkers.contains(where: { lowered.contains($0) }) {
            return "备注已省略（含敏感或命令字样）"
        }
        let punctuation = "-_.:，。、；（）【】《》∕＼ "
        for character in trimmed {
            if character.isLetter || character.isNumber { continue }
            if punctuation.contains(character) { continue }
            return "备注已省略（含不安全字符）"
        }
        return String(trimmed.prefix(120))
    }
}
