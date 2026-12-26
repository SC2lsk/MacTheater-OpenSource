// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: CLI.swift · 责任: `MacTheater state` 子命令（只读部分）

import ContractKit
import CoreKit
import Foundation

/// M14 状态引擎的命令行入口。
///
/// 由 `MacTheater state <子命令>` 调用；`Scripts/mt-state` 只是壳。
/// 本文件不写系统设置，未知命令返回非 0 并给出明确提示。
public enum StateCLI {
    /// 执行一次 CLI 调用。
    ///
    /// - Parameter arguments: `state` 之后的参数。
    /// - Returns: 进程退出码；0 成功，2 运行时错误，3 未实现的写操作。
    @discardableResult
    public static func run(_ arguments: [String]) -> Int32 {
        MTLog.configure(module: "M14", minLevel: .info)
        defer { MTLog.flush() }

        var parsed = Arguments(arguments)
        var root: URL?
        if let path = parsed.takeOption("--state-dir") {
            root = URL(fileURLWithPath: path, isDirectory: true)
        }
        guard let command = parsed.takeFirst() else {
            Out.write(usage)
            return 0
        }
        do {
            let service = try MTStateService(paths: MTStatePaths(root: root))
            defer { service.close() }
            switch command {
            case "snapshot":
                return try runSnapshot(&parsed, service: service)
            case "list":
                return try runList(&parsed, service: service)
            case "show":
                return try runShow(&parsed, service: service)
            case "tree":
                return try runTree(service: service)
            case "diff":
                return try runDiff(&parsed, service: service)
            case "keys":
                return try runKeys(&parsed)
            case "verify-baseline":
                return try runVerifyBaseline(&parsed, service: service)
            case "baseline":
                return try runBaseline(&parsed, service: service)
            case "export":
                return try runExport(&parsed, service: service)
            case "import":
                return try runImport(&parsed, service: service)
            case "verify":
                return try runVerify(&parsed, service: service)
            case "restore", "apply", "repair":
                return try runRestore(&parsed, service: service, command: command)
            case "freeze":
                return try runFreeze(&parsed, service: service)
            case "tune":
                return try runTune(&parsed, service: service)
            case "exit":
                return try runExit(&parsed, service: service)
            case "help", "--help", "-h":
                Out.write(usage)
                return 0
            default:
                throw MTError(code: .badRequest, message: "未知子命令", detail: command)
            }
        } catch {
            return Out.failure(error)
        }
    }

    // MARK: - 子命令

    private static func runSnapshot(_ arguments: inout Arguments, service: MTStateService) throws -> Int32 {
        let stage = arguments.takeOption("--stage") ?? "manual"
        let note = arguments.takeOption("--note")
        let parent = arguments.takeOption("--parent")
        let noBaseline = arguments.takeFlag("--no-baseline")
        let json = arguments.takeFlag("--json")
        guard arguments.remaining.isEmpty else {
            throw MTError(
                code: .badRequest, message: "snapshot 有多余参数",
                detail: arguments.remaining.joined(separator: " "))
        }
        if noBaseline {
            // 诊断模式：只采集并输出，不写正式快照库、不登记索引。
            let snapshot = service.diagnosticSnapshot(stage: stage, note: note)
            if json {
                try Out.json(
                    SnapshotSummary(
                        id: snapshot.id, seq: snapshot.seq, stage: snapshot.stage, parent: nil,
                        digest: snapshot.digest, keys: snapshot.values.count,
                        captureMs: snapshot.metrics?.captureMs ?? 0, path: nil, persisted: false))
            } else {
                Out.line(
                    "diagnostic \(snapshot.id) stage=\(snapshot.stage) keys=\(snapshot.values.count) "
                        + "capture=\(snapshot.metrics?.captureMs ?? 0)ms (not persisted)")
                Out.line("digest \(snapshot.digest)")
            }
            return 0
        }
        let result = try service.snapshot(stage: stage, note: note, parent: parent)
        if json {
            try Out.json(
                SnapshotSummary(
                    id: result.snapshot.id, seq: result.snapshot.seq, stage: result.snapshot.stage,
                    parent: result.snapshot.parent, digest: result.snapshot.digest,
                    keys: result.snapshot.values.count,
                    captureMs: result.snapshot.metrics?.captureMs ?? 0,
                    path: result.file.path, persisted: true))
        } else {
            Out.line(
                "snapshot \(result.snapshot.id) seq=\(result.snapshot.seq) stage=\(result.snapshot.stage) "
                    + "keys=\(result.snapshot.values.count) capture=\(result.snapshot.metrics?.captureMs ?? 0)ms"
            )
            Out.line("file \(result.file.path)")
            Out.line("digest \(result.snapshot.digest)")
        }
        return 0
    }

    private static func runList(_ arguments: inout Arguments, service: MTStateService) throws -> Int32 {
        let limit = Int(arguments.takeOption("--limit") ?? "") ?? 100
        let json = arguments.takeFlag("--json")
        let entries = try service.list(limit: limit)
        if json {
            var rows: [SnapshotSummary] = []
            for entry in entries {
                let snapshot = try? service.store.load(id: entry.id)
                rows.append(
                    SnapshotSummary(
                        id: entry.id, seq: entry.seq, stage: entry.stage, parent: entry.parent,
                        digest: entry.digest, keys: snapshot?.values.count ?? 0,
                        captureMs: snapshot?.metrics?.captureMs ?? 0, path: entry.path, persisted: true))
            }
            try Out.json(rows)
            return 0
        }
        Out.line("SEQ\tID\tSTAGE\tCREATED\tKEYS\tBYTES")
        for entry in entries {
            let snapshot = try? service.store.load(id: entry.id)
            let keys = snapshot?.values.count ?? 0
            Out.line(
                "\(entry.seq)\t\(entry.id)\t\(entry.stage)\t\(MTISO8601.string(from: entry.createdAt))"
                    + "\t\(keys)\t\(entry.bytes)")
        }
        return 0
    }

    private static func runShow(_ arguments: inout Arguments, service: MTStateService) throws -> Int32 {
        guard let reference = arguments.takeFirst() else {
            throw MTError(code: .badRequest, message: "show 需要快照 id 或 stage")
        }
        _ = arguments.takeFlag("--json")
        let snapshot = try service.resolve(reference)
        let data = try SnapshotStore.encode(snapshot)
        Out.write(String(decoding: data, as: UTF8.self))
        if !data.isEmpty, data.last != 0x0a { Out.write("\n") }
        return 0
    }

    private static func runTree(service: MTStateService) throws -> Int32 {
        let entries = try service.list(limit: 1_000)
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let roots = entries.filter { entry in
            guard let parent = entry.parent else { return true }
            return byID[parent] == nil
        }
        var visited: Set<String> = []
        func printEntry(_ entry: MTSnapshotIndexEntry, depth: Int) {
            guard !visited.contains(entry.id) else { return }
            visited.insert(entry.id)
            let indent = String(repeating: "  ", count: depth)
            Out.line("\(indent)\(entry.seq) \(entry.id) \(entry.stage)")
            let children = entries.filter { $0.parent == entry.id }.sorted { $0.seq < $1.seq }
            for child in children { printEntry(child, depth: depth + 1) }
        }
        for root in roots.sorted(by: { $0.seq < $1.seq }) { printEntry(root, depth: 0) }
        return 0
    }

    private static func runDiff(_ arguments: inout Arguments, service: MTStateService) throws -> Int32 {
        guard let from = arguments.takeFirst(), let to = arguments.takeFirst() else {
            throw MTError(code: .badRequest, message: "diff 需要两个快照引用，例如 diff S0 now")
        }
        let json = arguments.takeFlag("--json")
        let includeFootprint = arguments.takeFlag("--include-footprint")
        let diff = try service.diff(from, to, includeFootprint: includeFootprint)
        if json {
            try Out.json(diff)
            return 0
        }
        guard !diff.isEmpty else { return 0 }
        Out.line("KEY\tCLASS\tKIND\tFROM\tTO")
        for entry in diff.entries {
            Out.line(
                "\(entry.key)\t\(entry.stateClass.rawValue)\t\(entry.kind.rawValue)"
                    + "\t\(entry.from?.summary ?? "-")\t\(entry.to?.summary ?? "-")")
        }
        return 0
    }

    private static func runKeys(_ arguments: inout Arguments) throws -> Int32 {
        let json = arguments.takeFlag("--json")
        let filter = arguments.takeOption("--class")
        let keys = MTStateRegistry.all.filter { key in
            guard let filter else { return true }
            return key.`class`.rawValue.caseInsensitiveCompare(filter) == .orderedSame
        }.sorted { $0.name < $1.name }
        if json {
            try Out.json(keys)
            return 0
        }
        for key in keys {
            var line =
                "\(key.name)\tdomain=\(key.domain)\ttype=\(key.type.rawValue)\tclass=\(key.`class`.rawValue)"
                + "\troot=\(key.requiresRoot ? "yes" : "no")\tportable=\(key.portable ? "yes" : "no")"
                + "\tphase=\(key.phase)\tsource=\(key.source)"
            if let subkeys = key.subkeys { line += "\tsubkeys=" + subkeys.joined(separator: ",") }
            if let reason = key.reason { line += "\treason=\(reason)" }
            if key.`class` == .c { line += "\tsupported=no" }
            Out.line(line)
        }
        let counts = MTStateClass.allCases.map { "\($0.rawValue)=\(MTStateRegistry.count(of: $0))" }
        Out.line("# 共 \(MTStateRegistry.all.count) 键：" + counts.joined(separator: " "))
        return 0
    }

    private static func runVerifyBaseline(_ arguments: inout Arguments, service: MTStateService) throws -> Int32 {
        let json = arguments.takeFlag("--json")
        let report = try service.verifyBaseline()
        if json {
            try Out.json(report)
        } else {
            Out.line(
                "S0 OK id=\(report.id) seq=\(report.seq) keys=\(report.keys) digest=\(report.digest) "
                    + "host=\(report.hostFingerprint) createdAt=\(report.createdAt)")
        }
        return 0
    }

    private static func runBaseline(_ arguments: inout Arguments, service: MTStateService) throws -> Int32 {
        let action = arguments.takeFirst() ?? "verify"
        switch action {
        case "init":
            if arguments.takeFlag("--force") {
                throw MTError(
                    code: "MT-14-002", message: "不支持覆盖已有 S0；请从已核验副本恢复",
                    retryable: false)
            }
            let note = arguments.takeOption("--note")
            let snapshot = try service.initializeBaseline(note: note)
            Out.line("S0 \(snapshot.id) seq=\(snapshot.seq) keys=\(snapshot.values.count) digest=\(snapshot.digest)")
            return 0
        case "verify":
            return try runVerifyBaseline(&arguments, service: service)
        case "seal":
            let url = try service.sealBaseline()
            Out.line("sealed \(url.path)")
            return 0
        case "show":
            let data = try SnapshotStore.encode(try service.store.loadBaseline())
            Out.write(String(decoding: data, as: UTF8.self) + "\n")
            return 0
        default:
            throw MTError(code: .badRequest, message: "baseline 只支持 init/verify/show", detail: action)
        }
    }

    private static func runRestore(
        _ arguments: inout Arguments, service: MTStateService, command: String
    ) throws -> Int32 {
        let reference = arguments.takeOption("--to") ?? (command == "apply" ? "P1-A" : nil)
        guard let reference else {
            throw MTError(code: .badRequest, message: "\(command) 需要 --to <快照引用>")
        }
        let dryRun = arguments.takeFlag("--dry-run")
        let json = arguments.takeFlag("--json")
        guard arguments.remaining.isEmpty else {
            throw MTError(
                code: .badRequest, message: "\(command) 有多余参数",
                detail: arguments.remaining.joined(separator: " "))
        }
        let target = try service.resolve(reference)
        let current = service.currentSnapshot()
        let plan = MTStatePlanBuilder.build(current: current, target: target)
        if json {
            try Out.json(plan)
        } else {
            Out.line("TARGET \(target.stage) \(target.id)")
            Out.line("CURRENT \(current.stage) \(current.id)")
            for change in plan.changes {
                let before = change.before?.summary ?? "-"
                let after = change.after?.summary ?? "-"
                Out.line(
                    "\(change.action.rawValue.uppercased())\t\(change.key)\tclass=\(change.stateClass.rawValue)"
                        + "\troot=\(change.requiresRoot ? "yes" : "no")\tbefore=\(before)\tafter=\(after)")
            }
            for skip in plan.skipped {
                Out.line("SKIP\t\(skip.key)\t\(skip.reason.rawValue)\t\(skip.detail ?? "")")
            }
            Out.line("SUMMARY changes=\(plan.changes.count) unchanged=\(plan.unchanged) skipped=\(plan.skipped.count)")
        }
        guard dryRun else {
            Out.write("首切片只支持 --dry-run 的计划输出；真实写路径尚未接入，未修改系统设置。\n")
            return 3
        }
        return 0
    }

    private static func runVerify(_ arguments: inout Arguments, service: MTStateService) throws -> Int32 {
        let reference = arguments.takeOption("--against") ?? "P1-A"
        let json = arguments.takeFlag("--json")
        let target = try service.resolve(reference)
        let current = service.currentSnapshot()
        let report = MTStateVerifier.verify(current: current, target: target)
        if json {
            try Out.json(report)
        } else {
            Out.line("TARGET \(target.stage) \(target.id)")
            for drift in report.drifts {
                Out.line(
                    "DRIFT\t\(drift.key)\tclass=\(drift.stateClass.rawValue)"
                        + "\texpected=\(drift.expected.summary)\tactual=\(drift.actual?.summary ?? "-")")
            }
            Out.line(
                "SUMMARY checked=\(report.checked) drifts=\(report.drifts.count) "
                    + "classA=\(report.classADrifts.count) skipped=\(report.skipped.count)")
        }
        return report.classADrifts.isEmpty ? 0 : 1
    }

    private static func runTune(_ arguments: inout Arguments, service: MTStateService) throws -> Int32 {
        let defaults = arguments.takeFlag("--defaults")
        let dryRun = arguments.takeFlag("--dry-run")
        guard defaults else {
            throw MTError(code: .badRequest, message: "tune 需要 --defaults")
        }
        let current = service.currentSnapshot()
        let report = MTStateTuner.dryRun(current: current)
        Out.line("TUNE scope=\(report.scope)")
        Out.line("persistentWrites=[\(report.persistentWrites.joined(separator: ","))]")
        Out.line("changes=\(report.plan.changes.count) skipped=\(report.plan.skipped.count)")
        Out.line(report.note)
        guard dryRun else {
            Out.write("tune v0 只支持 --dry-run；真实执行未接入，未修改系统设置。\n")
            return 3
        }
        return 0
    }

    private static func runExit(_ arguments: inout Arguments, service: MTStateService) throws -> Int32 {
        _ = arguments.takeFlag("--now")
        let modeText = arguments.takeOption("--mode") ?? "restore"
        let mode: MTStateExitMode
        switch modeText {
        case "restore": mode = .restore
        case "keep", "keepSettings": mode = .keepSettings
        case "stage", "stageEntry": mode = .stageEntry
        default:
            throw MTError(code: .badRequest, message: "未知 exit 模式", detail: modeText)
        }
        let target = arguments.takeOption("--entry")
        let dryRun = arguments.takeFlag("--dry-run")
        let engine = MTStateExitEngine(service: service, backend: UnavailableStateBackend())
        let plan = try engine.dryRun(mode: mode, target: target)
        Out.line("EXIT mode=\(mode.rawValue) changes=\(plan.changes.count) skipped=\(plan.skipped.count)")
        for change in plan.changes {
            Out.line("\(change.action.rawValue.uppercased())\t\(change.key)\tclass=\(change.stateClass.rawValue)")
        }
        guard dryRun else {
            Out.write("exit 首切片只支持 --dry-run；真实退户执行体未接入，未修改系统设置。\n")
            return 3
        }
        return 0
    }

    private static func runFreeze(_ arguments: inout Arguments, service: MTStateService) throws -> Int32 {
        guard let name = arguments.takeOption("--name") else {
            throw MTError(code: .badRequest, message: "freeze 需要 --name <目标名>")
        }
        let note = arguments.takeOption("--note")
        let snapshot = try MTStateFreezer.freeze(service: service, name: name, note: note)
        Out.line("frozen \(snapshot.stage) \(snapshot.id) keys=\(snapshot.values.count)")
        return 0
    }

    private static func runExport(_ arguments: inout Arguments, service: MTStateService) throws -> Int32 {
        let reference = arguments.takeOption("--id") ?? arguments.takeFirst()
        let out = arguments.takeOption("--out") ?? arguments.takeFirst()
        guard let reference, let out else {
            throw MTError(code: .badRequest, message: "export 需要 --id <引用> 与 --out <路径>")
        }
        let url = URL(fileURLWithPath: out)
        try service.export(reference: reference, to: url)
        Out.line("exported \(reference) -> \(url.path)")
        return 0
    }

    private static func runImport(_ arguments: inout Arguments, service: MTStateService) throws -> Int32 {
        let path = arguments.takeOption("--in") ?? arguments.takeFirst()
        let allow = arguments.takeFlag("--allow-different-host")
        let stage = arguments.takeOption("--stage")
        guard let path else {
            throw MTError(code: .badRequest, message: "import 需要输入文件路径")
        }
        let snapshot = try service.importSnapshot(
            from: URL(fileURLWithPath: path), allowDifferentHost: allow, stage: stage)
        Out.line(
            "imported \(snapshot.id) seq=\(snapshot.seq) stage=\(snapshot.stage) keys=\(snapshot.values.count)")
        return 0
    }

    private static let usage =
        """
        用法：MacTheater state <子命令> [选项]
          snapshot --stage <标签> [--note <备注>] [--parent <id>] [--no-baseline] [--json]
            --no-baseline：只采集并输出诊断快照，不写正式快照库
          restore --to <引用> --dry-run [--json]        # T06 首切片：只输出计划
          apply [--to <引用>] --dry-run [--json]        # 默认 P1-A
          verify [--against <引用>] [--json]            # 只读漂移检测
          repair --to <引用> --dry-run [--json]         # 只输出修复计划
          freeze --name <目标名> [--note <备注>]        # 冻结当前状态
          tune --defaults --dry-run                     # v0 空变更，保留现值
          exit --now --mode restore --dry-run            # 只输出退户计划
          list [--limit N] [--json]
          show <id|stage|S0|latest|now>
          tree
          diff <引用A> <引用B> [--include-footprint] [--json]
          keys [--class A|B|C|D] [--json]
          verify-baseline [--json]
          baseline init [--note <备注>] | verify | seal | show   # 已有 S0 不允许覆盖
          export --id <引用> --out <路径>
          import <路径> [--allow-different-host] [--stage <标签>]
          help

        全局：--state-dir <目录>（默认 ~/Library/Application Support/MacTheater/state）

        T02 只读：verify/restore/freeze/tune/repair/exit 属于 T06，本版本拒绝执行。
        """
}

/// 快照摘要，供 `--json` 输出。
private struct SnapshotSummary: Codable {
    let id: String
    let seq: Int
    let stage: String
    let parent: String?
    let digest: String
    let keys: Int
    let captureMs: Int
    let path: String?
    let persisted: Bool
}

/// 简易参数解析；支持 `--flag` 与 `--key value`。
private struct Arguments {
    private var items: [String]

    init(_ items: [String]) { self.items = items }

    var remaining: [String] { items }

    mutating func takeFirst() -> String? {
        guard !items.isEmpty else { return nil }
        return items.removeFirst()
    }

    mutating func takeFlag(_ name: String) -> Bool {
        guard let index = items.firstIndex(of: name) else { return false }
        items.remove(at: index)
        return true
    }

    mutating func takeOption(_ name: String) -> String? {
        guard let index = items.firstIndex(of: name), index + 1 < items.count else { return nil }
        let value = items[index + 1]
        items.removeSubrange(index...(index + 1))
        return value
    }
}

/// CLI 输出。禁止 `print`，统一写标准输出/标准错误。
private enum Out {
    static func write(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    static func line(_ text: String) {
        write(text + "\n")
    }

    static func json<T: Encodable>(_ value: T) throws {
        let encoder = MTJSONCoding.encoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0a]))
    }

    static func failure(_ error: Error) -> Int32 {
        let mtError: MTError
        if let error = error as? MTError {
            mtError = error
        } else {
            mtError = MTError(
                code: .internalError, message: "状态引擎执行失败", detail: String(describing: error))
        }
        let envelope = ErrorEnvelope(
            ok: false, error: mtError, traceId: MTLog.traceId)
        do {
            try json(envelope)
        } catch {
            FileHandle.standardError.write(Data("状态引擎执行失败。\n".utf8))
        }
        return 2
    }
}

private struct ErrorEnvelope: Codable {
    let ok: Bool
    let error: MTError
    let traceId: String
}

/// CLI 未接真实后端时的安全替身：任何写入都拒绝。
private struct UnavailableStateBackend: MTStateBackend {
    func read(_ key: String) throws -> MTStateRecord? { nil }
    func apply(_ change: MTStatePlannedChange) throws {
        throw MTError(code: "MT-14-003", message: "真实写入后端未接入", retryable: false, detail: change.key)
    }
}
