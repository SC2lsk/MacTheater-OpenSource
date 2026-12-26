// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: FieldUIEvents.swift · 责任: 仅现场会话的最小 UI 证据
import Darwin
import Foundation

/// 只认记录器预留的空文件。分段 openat（不跟随任何路径组件的链接），每次追加复核目标身份。
/// 不创建、覆盖或修理路径；文件替换、意外已有内容、权限异常或短写时永久停记。
private final class FieldSink {
    private let parent: Int32, name: String, device: dev_t, inode: ino_t
    private var end: off_t = 0
    private var usable = true

    init?(path: String) {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.first == "", parts.count >= 3, !path.utf8.contains(0),
              parts.dropFirst().allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let leaf = parts.last, leaf == "ui.jsonl" else { return nil }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var dir = open("/", flags)
        guard dir >= 0 else { return nil }
        for part in parts.dropFirst().dropLast() {
            let next = openat(dir, String(part), flags); close(dir)
            guard next >= 0 else { return nil }; dir = next
        }
        guard Self.privateDir(dir) else { close(dir); return nil }
        let fd = openat(dir, String(leaf), O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { close(dir); return nil }; defer { close(fd) }
        var s = stat()
        guard Self.check(fd, &s), s.st_size == 0 else { close(dir); return nil }
        parent = dir; name = String(leaf); device = s.st_dev; inode = s.st_ino
    }
    deinit { close(parent) }
    private static func privateDir(_ fd: Int32) -> Bool {
        var s = stat()
        return fstat(fd, &s) == 0 && s.st_uid == geteuid() && s.st_mode & S_IFMT == S_IFDIR && s.st_mode & 0o7777 == 0o700
    }
    private static func check(_ fd: Int32, _ s: inout stat) -> Bool {
        fstat(fd, &s) == 0 && s.st_uid == geteuid() && s.st_mode & S_IFMT == S_IFREG && s.st_mode & 0o7777 == 0o600 && s.st_nlink == 1
    }
    func append(_ data: Data) {
        guard usable else { return }; usable = false
        guard Self.privateDir(parent) else { return }
        let fd = openat(parent, name, O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return }; defer { close(fd) }; var s = stat()
        guard Self.check(fd, &s), s.st_dev == device, s.st_ino == inode, s.st_size == end else { return }
        let n = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        guard n == data.count else { return }; end += off_t(n); usable = true
    }
}

/// 主线程串行推进：屏幕代际隔离迟到的绘制回执；退出是吸收态，与电源租约独立。
@MainActor final class FieldUIEvents {
    private let sink: FieldSink
    private let clock = ISO8601DateFormatter()
    private var ended = false, active = false, visible = false, rendered = false, emitted = false
    private var display: UInt32?, generation: UInt64 = 0

    private var wizardDisplay: UInt32?, wizardGeneration: UInt64 = 0, wizardReported = false
    /// Independent of the home/lease stream: arm only for a visible, key, explicit wizard.
    func updateWizard(on id: UInt32?) -> Bool {
        guard !ended, !wizardReported, id != wizardDisplay else { return false }
        wizardGeneration &+= 1; wizardDisplay = id; return id != nil
    }
    func wizardTicket(on id: UInt32?) -> UInt64? {
        guard !ended, !wizardReported, let id, id == wizardDisplay else { return nil }; return wizardGeneration
    }
    func wizardCommitted(_ ticket: UInt64, on id: UInt32) {
        guard wizardTicket(on: id) == ticket else { return }; wizardReported = true
        append(["type":"wizard", "kind":"first_frame", "ts":clock.string(from:Date()), "pid":getpid(),
                "displayId":id, "visible":true, "frontmost":true, "rendered":true])
    }

    init?(path: String?) {
        guard let path, let sink = FieldSink(path: path) else { return nil }
        self.sink = sink; clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }
    func update(frontmost: Bool, visible: Bool, displayId: UInt32?) {
        guard !ended else { return }
        let changed = !emitted || frontmost != active || visible != self.visible || display != displayId
        if display != displayId { generation &+= 1; rendered = false }
        self.visible = visible; active = frontmost; display = displayId
        if changed { emit("state") }
    }
    func drawTicket(on id: UInt32?) -> UInt64? {
        guard !ended, !rendered, id != nil, id == display else { return nil }; return generation
    }
    func committed(_ ticket: UInt64, on id: UInt32?) {
        guard let current = drawTicket(on: id), current == ticket else { return }; rendered = true; emit("state")
    }
    func finish() {
        guard !ended else { return }; ended = true; visible = false; active = false; rendered = false; display = nil; emit("exit")
    }
    /// May follow UI exit: a release retry can succeed after the terminal window event.
    func leaseSucceeded(home: Bool) {
        append(["ts": clock.string(from: Date()), "type": "lease_action", "source": "app_success",
                "action": home ? "acquire" : "release", "home": home, "pid": getpid()])
    }
    private func emit(_ kind: String) {
        let row: [String: Any] = ["ts": clock.string(from: Date()), "type": "ui", "kind": kind,
                                "pid": getpid(), "displayId": display.map { NSNumber(value: $0) } as Any? ?? NSNull(),
                                "frontmost": active, "visible": visible, "rendered": rendered]
        append(row); emitted = true
    }
    private func append(_ row: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: row) else { return }
        data.append(0x0a); sink.append(data)
    }
}
