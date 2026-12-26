// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 无 NSWindow、WindowServer 或系统断言的回执与文件安全检查。
import Darwin
import Foundation

@MainActor enum FieldUIEventChecks {
    private enum Failure: Error { case check(String) }
    static func run() throws {
        let fm = FileManager.default
        // Foundation may abbreviate /private/var back to the /var symlink even after resolvingSymlinksInPath().
        guard let ptr = realpath(fm.temporaryDirectory.path, nil) else { throw Failure.check("canonical temp parent") }
        let base = String(cString: ptr); free(ptr)
        let root = URL(fileURLWithPath: base).appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        func require(_ value: Bool, _ label: String) throws { guard value else { throw Failure.check(label) } }
        let internalPanel = VXScreenCandidate(id: 1, name: "Built-in Retina Display", builtin: true, mirrored: false)
        func vx(_ id: UInt32?, _ name: String = "VX2771-4K-HD", builtin: Bool = false, mirrored: Bool = false) -> VXScreenCandidate {
            VXScreenCandidate(id: id, name: name, builtin: builtin, mirrored: mirrored)
        }
        let panels = [internalPanel, vx(2)]
        func selected(_ value: String, _ screens: [VXScreenCandidate], field: Bool = true) -> Int? {
            VXScreenCandidate.selectedIndex(value, hasFieldSink: field, among: screens)
        }
        try require(selected("2", panels) == 1 && selected("2", [vx(2,"vx2771")]) == 0, "VX explicit ID and series")
        try require(selected("2", panels, field: false) == nil, "secure field sink mandatory")
        for raw in ["", "0", " 2", "+2", "2.0", "4294967296", "1", "3"] { try require(selected(raw, panels) == nil, "invalid/stale/internal ID") }
        for rejected in [[vx(2, builtin: true)], [vx(2, mirrored: true)], [vx(2,"VX27710")], [vx(2,"JMGO")],
                         [vx(nil)], [vx(2), vx(3)], [vx(2), vx(2,"Other")], [internalPanel]] {
            try require(selected("2", rejected) == nil, "reject missing, ambiguous, built-in or mirrored VX")
        }
        print("PASS: VX target exact external ID/name/uniqueness/mirror/private field sink gate; no fallback or window")
        func file(_ n: String, _ mode: mode_t = 0o600) throws -> URL {
            let d = root.appendingPathComponent(n); try fm.createDirectory(at: d, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let f = d.appendingPathComponent("ui.jsonl"); try Data().write(to: f, options: .withoutOverwriting)
            try require(chmod(f.path, mode) == 0, "chmod"); return f
        }
        let f = try file("normal"); guard let e = FieldUIEvents(path: f.path) else { throw Failure.check("valid sink") }
        e.update(frontmost: true, visible: true, displayId: 17)
        guard let t = e.drawTicket(on: 17) else { throw Failure.check("draw ticket") }
        e.committed(t, on: 17); e.committed(t, on: 17)
        e.update(frontmost: false, visible: true, displayId: 17)
        e.update(frontmost: false, visible: false, displayId: nil)
        e.update(frontmost: true, visible: true, displayId: 23)
        e.update(frontmost: true, visible: true, displayId: 17)
        e.committed(t, on: 17) // 同一屏幕重新进入也不能采纳前一代的 completion。
        guard let next = e.drawTicket(on: 17) else { throw Failure.check("new generation") }; e.committed(next, on: 17)
        e.finish(); e.finish(); e.update(frontmost: true, visible: true, displayId: 23); e.committed(next, on: 17)
        let rows = try Data(contentsOf: f).split(separator: 10).map { line -> [String:Any] in
            guard let row = try JSONSerialization.jsonObject(with: Data(line)) as? [String:Any] else { throw Failure.check("JSON") }; return row
        }
        let keys: Set<String> = ["ts", "type", "pid", "kind", "frontmost", "visible", "displayId", "rendered"]
        let fmt = ISO8601DateFormatter(); fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        try require(rows.allSatisfy { Set($0.keys) == keys && $0["type"] as? String == "ui" && $0["pid"] as? Int32 == getpid() && fmt.date(from: $0["ts"] as? String ?? "") != nil }, "schema")
        try require(rows.compactMap { $0["rendered"] as? Bool } == [false,true,true,false,false,false,true,false], "draw receipt/late migration")
        try require(rows[3]["displayId"] is NSNull && rows.last?["kind"] as? String == "exit" && rows.last?["frontmost"] as? Bool == false, "terminal evidence")
        try require(FieldUIEvents(path: nil) == nil && FieldUIEvents(path: f.path) == nil && FieldUIEvents(path: f.path + "x") == nil, "disabled/nonempty/wrong name")
        let mixed = try file("mixed"); guard let events = FieldUIEvents(path: mixed.path) else { throw Failure.check("mixed sink") }
        events.update(frontmost: true, visible: true, displayId: 17); events.leaseSucceeded(home: true)
        guard let ticket = events.drawTicket(on: 17) else { throw Failure.check("pending first draw") }
        events.committed(ticket, on: 17)
        events.update(frontmost: false, visible: true, displayId: 17); events.leaseSucceeded(home: false)
        events.update(frontmost: true, visible: true, displayId: 17); events.leaseSucceeded(home: true)
        events.finish(); events.leaseSucceeded(home: false); events.finish()
        let records = try Data(contentsOf: mixed).split(separator: 10).map { line in
            try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] ?? [:]
        }
        try require(records.map { ($0["kind"] ?? $0["action"]) as? String } == ["state", "acquire", "state", "state", "release", "state", "acquire", "exit", "release"], "serial UI/lease ordering")
        let actions = records.filter { $0["type"] as? String == "lease_action" }
        try require(actions.compactMap { $0["home"] as? Bool } == [true,false,true,false] && actions.allSatisfy {
            Set($0.keys) == ["ts","type","source","action","home","pid"] && $0["pid"] as? Int32 == getpid() && $0["source"] as? String == "app_success" && fmt.date(from: $0["ts"] as? String ?? "") != nil
        }, "success-only receipt schema")
        print("PASS: single serialized sink retains acquire before draw and release after terminal UI exit")
        let wide = try file("wide", 0o644); try require(FieldUIEvents(path: wide.path) == nil, "public file")
        let shared = try file("dir"); try require(chmod(shared.deletingLastPathComponent().path, 0o755) == 0 && FieldUIEvents(path: shared.path) == nil, "public parent")
        let victim = try file("victim"); let linkDir = root.appendingPathComponent("sym");try fm.createSymbolicLink(at: linkDir, withDestinationURL: victim.deletingLastPathComponent());try require(FieldUIEvents(path: linkDir.appendingPathComponent("ui.jsonl").path) == nil, "parent symlink")
        let swap = try file("swap");guard let pinned = FieldUIEvents(path: swap.path) else { throw Failure.check("pin") };
        try fm.moveItem(at: swap, to: swap.appendingPathExtension("backup"));try fm.createSymbolicLink(at: swap, withDestinationURL: victim)
        pinned.update(frontmost: true, visible: true, displayId: 17); try require(try Data(contentsOf: victim).isEmpty, "symlink swap")
        let hard = try file("hard"); try fm.linkItem(at: hard, to: root.appendingPathComponent("second-name")); try require(FieldUIEvents(path: hard.path) == nil, "hard link")
        let repl = try file("replace");guard let before = FieldUIEvents(path: repl.path) else { throw Failure.check("pin for swap") }
        try fm.moveItem(at: repl, to: repl.appendingPathExtension("orig"));try Data().write(to: repl); _ = chmod(repl.path, 0o600)
        before.finish(); try require(try Data(contentsOf: repl).isEmpty, "regular file replacement")
        print("PASS: private precreated UI sink; actual receipt state/foreground/visibility/migration generations/one terminal exit; no window opened")
    }
}
