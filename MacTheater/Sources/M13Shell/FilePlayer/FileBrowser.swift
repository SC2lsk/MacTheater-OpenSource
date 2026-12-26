// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: FileBrowser.swift · 责任: 目录栈、行焦点、视口和取消过期的异步目录读取
import Combine
import Foundation

/// id 是目录中的行标识，不可作为媒体库的稳定 ID。此类型不携带挂载后的本地路径。
struct FileMediaEntry: Identifiable, Sendable {
    let id: String
    let title: String
    let uri: String
    let sizeBytes: Int64
    let mtime: Date
    let share: String?

    /// Display only the selected directory entry's own metadata; never use library duration, addedAt or Date.now.
    var playbackFileDetails: String {
        let size = sizeBytes < 0 ? "未知" : sizeBytes < 1_000 ? "\(sizeBytes) 字节" : ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
        let date: String
        if mtime.timeIntervalSince1970.isFinite && mtime > .distantPast && mtime < .distantFuture {
            date = mtime.formatted(date: .numeric, time: .standard)
        } else { date = "未知" }
        return "修改时间：\(date)　·　文件大小：\(size)"
    }
}

enum FileBrowserRow: Identifiable, Sendable {
    case directory(id: String, title: String, mtime: Date? = nil), media(FileMediaEntry)
    var id: String {
        switch self { case .directory(let id, _, _): id; case .media(let entry): entry.id }
    }
    var title: String {
        switch self { case .directory(_, let title, _): title; case .media(let entry): entry.title }
    }
    var modifiedText: String { modifiedLabel(withTime:false) }
    func modifiedLabel(withTime: Bool) -> String {
        let date: Date? = switch self { case .directory(_, _, let mtime): mtime; case .media(let e): e.mtime }
        guard let date, date.timeIntervalSince1970.isFinite, date > .distantPast, date < .distantFuture else { return "—" }
        let day = date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day().dateSeparator(.dash))
        guard withTime else { return day }
        let time = Calendar.current.dateComponents([.hour,.minute], from:date)
        return day + String(format:" %02d:%02d",time.hour ?? 0,time.minute ?? 0)
    }
    var typeText: String {
        switch self {
        case .directory: return "文件夹"
        case .media(let e):
            let ext = (e.title as NSString).pathExtension
            return ext.isEmpty ? "文件" : ext.uppercased()
        }
    }
    var sizeText: String {
        guard case .media(let e) = self, e.sizeBytes >= 0 else { return "—" }
        return e.sizeBytes < 1_000 ? "\(e.sizeBytes) B" : ByteCountFormatter.string(fromByteCount: e.sizeBytes, countStyle: .file)
    }
}

@MainActor final class FileBrowser: ObservableObject {
    private enum LoadState { case pending, loading, ready, failed }
    private struct Frame {
        let id: String, title: String
        var rows: [FileBrowserRow], state: LoadState
        var index = 0, first = 0
        /// Row to focus when this frame first loads (watch-history restore); cleared after use.
        var anchor: String? = nil
    }
    private var capacity = 3 // Bootstrap only; the rendered list supplies its measured capacity.
    @Published private var stack: [Frame]
    @Published private var available: Bool
    private let children: ((String) -> [FileBrowserRow])?
    private let fetch: (@MainActor (String) async throws -> [FileBrowserRow])?
    private var request: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var active = false

    init(root: String, title: String, children: @escaping (String) -> [FileBrowserRow]) {
        self.children = children; fetch = nil; available = true
        stack = [Frame(id: root, title: title, rows: children(root), state: .ready)]
    }
    init(root: String, title: String, fetch: @escaping @MainActor (String) async throws -> [FileBrowserRow]) {
        children = nil; self.fetch = fetch; available = false
        stack = [Frame(id: root, title: title, rows: [], state: .pending)]
    }
    private var page: Frame { stack[stack.count - 1] }
    var directoryID: String { page.id }
    /// Root-to-current directory stack (browse URIs and titles), for the watch history.
    var path: [(id: String, title: String)] { stack.map { ($0.id, $0.title) } }
    /// Rebuild the directory stack below the root and focus `focus` in the last folder once it loads.
    /// `chain` excludes the root. Never opens the video. Only before the first load.
    @discardableResult func restore(chain: [(id: String, title: String)], focus: String) -> Bool {
        guard fetch != nil, stack.count == 1, !active, !chain.isEmpty else { return false }
        var frames = [stack[0]]
        frames[0].anchor = chain[0].id
        for (i, folder) in chain.enumerated() {
            let child = i + 1 < chain.count ? chain[i + 1].id : focus
            frames.append(Frame(id: folder.id, title: folder.title, rows: [], state: .pending, anchor: child))
        }
        stack = frames
        return true
    }
    /// The video sits directly in the root folder: focus it once the root loads.
    @discardableResult func restoreFocus(_ id: String) -> Bool {
        guard fetch != nil, stack.count == 1, !active else { return false }
        stack[0].anchor = id
        return true
    }
    var title: String { page.title }
    var first: Int { page.first }
    var rows: [FileBrowserRow] { page.rows }
    func visible(capacity: Int) -> ArraySlice<FileBrowserRow> {
        rows.dropFirst(DirectoryDensity.start(count: rows.count, selected: page.index, first: first, capacity: capacity)).prefix(capacity)
    }
    func resize(capacity newValue: Int) {
        guard newValue > 0, capacity != newValue else { return }
        capacity = newValue
        stack = stack.map { frame in
            var f = frame
            f.first = DirectoryDensity.start(count: f.rows.count, selected: f.index, first: f.first, capacity: newValue)
            return f
        }
    }
    var selected: FileBrowserRow? { rows.indices.contains(page.index) ? rows[page.index] : nil }
    /// The range describes the measured viewport in directory order, including unavailable rows.
    var visibleRange: Range<Int> {
        let start = DirectoryDensity.start(count: rows.count, selected: page.index, first: first, capacity: capacity)
        return start..<(start + min(capacity, rows.count - start))
    }
    var canGoBack: Bool { stack.count > 1 }
    var canBrowse: Bool { available && page.state == .ready }
    var loading: Bool { page.state == .loading }
    var loadFailed: Bool { page.state == .failed }

    // 只读目录刷新不自动选片。保留焦点锚点，以成功返回的新列表找回同一行。
    func setAvailable(_ value: Bool) {
        guard fetch != nil, available != value else { return }
        available = value
        if value { load() } else {
            supersede()
            stack = stack.map { var old = $0; old.state = .pending; return old }
        }
    }
    func startLoadIfNeeded() { active = true; load() }
    func cancelLoad() {
        active = false; supersede()
        if page.state == .loading { stack[stack.count - 1].state = .pending }
    }
    func retry() {
        guard loadFailed else { return }
        stack[stack.count - 1].state = .pending; load()
    }
    private func supersede() { generation &+= 1; request?.cancel(); request = nil }
    private func load() {
        guard active, available, let fetch, page.state == .pending else { return }
        supersede(); let ticket = generation, id = page.id
        stack[stack.count - 1].state = .loading
        request = Task { [weak self] in
            do {
                let result = try await fetch(id)
                guard let self, generation == ticket, !Task.isCancelled else { return }
                var next = page
                let anchor = next.anchor ?? selected?.id; next.rows = result; next.state = .ready; next.anchor = nil
                next.index = result.firstIndex { $0.id == anchor } ?? min(next.index, max(0, result.count - 1))
                next.first = min(max(0, result.count - capacity), min(next.index, max(next.first, next.index - capacity + 1)))
                stack[stack.count - 1] = next; request = nil
            } catch {
                guard let self, generation == ticket, !Task.isCancelled else { return }
                stack[stack.count - 1].state = .failed; request = nil
            }
        }
    }
    func move(by step: Int) {
        guard !rows.isEmpty else { return }
        var next = page
        next.index = min(max(next.index + step.signum(), 0), next.rows.count - 1)
        next.first = min(next.index, max(next.first, next.index - capacity + 1))
        stack[stack.count - 1] = next
    }
    @discardableResult func focus(rowID: String) -> Bool {
        guard let index = rows.firstIndex(where: { $0.id == rowID }) else { return false }
        return focus(at: index, first: first)
    }
    /// Advance one measured viewport, keeping the row's relative slot when possible.
    /// Skip unavailable rows in the intended direction and clamp at the last reachable row.
    func page(by direction: Int, canFocus: (FileBrowserRow) -> Bool) -> Bool {
        guard canBrowse, rows.indices.contains(page.index), direction != 0 else { return false }
        let step = direction.signum(), current = page.index, count = rows.count
        // Bounding the distance before adding protects even an unbounded resize input.
        let distance = min(capacity, step > 0 ? count - 1 - current : current)
        let target = current + step * distance
        guard target != current else { return false }
        let destination: Int?
        if step > 0 {
            destination = (target..<count).first { canFocus(rows[$0]) }
                ?? ((current + 1)..<target).last { canFocus(rows[$0]) }
        } else {
            destination = (0...target).last { canFocus(rows[$0]) }
                ?? ((target + 1)..<current).first { canFocus(rows[$0]) }
        }
        guard let destination else { return false }
        let viewportShift = min(capacity, step > 0 ? max(0, count - capacity - first) : first)
        return focus(at: destination, first: first + step * viewportShift)
    }
    private func focus(at index: Int, first: Int) -> Bool {
        guard index != page.index else { return false }
        var next = page
        next.index = index
        next.first = DirectoryDensity.start(count: rows.count, selected: index, first: first, capacity: capacity)
        stack[stack.count - 1] = next
        return true
    }
    func enter() -> FileMediaEntry? {
        guard canBrowse else { return nil }
        switch selected {
        case .directory(let id, let title, _):
            stack.append(Frame(id: id, title: title, rows: children?(id) ?? [], state: fetch == nil ? .ready : .pending))
            load(); return nil
        case .media(let entry): return entry
        case nil: return nil
        }
    }
    func back() { if canGoBack { supersede(); stack.removeLast(); load() } }
    deinit { request?.cancel() }
}
