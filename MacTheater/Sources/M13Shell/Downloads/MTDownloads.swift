// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: MTDownloads.swift · 责任: 宿主下载引擎在中性外壳中的任务快照与受限操作
import Combine
import ContractKit
import Foundation

/// 单条下载任务的只读展示快照。引擎的字节/状态由宿主映射，外壳不自行推算完成度。
public struct MTDownloadTaskView: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let progress: Double
    public let sizeBytes: Int64
    public let downloadedBytes: Int64
    public let rateBytesPerSecond: Int64
    public let stateText: String
    public let isActive: Bool
    public let isPaused: Bool
    public let isSeeding: Bool
    public let isFinished: Bool
    public let errorText: String?

    public init(id: String, name: String, progress: Double, sizeBytes: Int64,
                downloadedBytes: Int64, rateBytesPerSecond: Int64, stateText: String,
                isActive: Bool, isPaused: Bool, isSeeding: Bool, isFinished: Bool,
                errorText: String? = nil) {
        self.id = id; self.name = name; self.progress = progress
        self.sizeBytes = sizeBytes; self.downloadedBytes = downloadedBytes
        self.rateBytesPerSecond = rateBytesPerSecond; self.stateText = stateText
        self.isActive = isActive; self.isPaused = isPaused; self.isSeeding = isSeeding
        self.isFinished = isFinished; self.errorText = errorText
    }

    public var detail: String {
        let done = ByteCountFormatter.string(fromByteCount: max(0, downloadedBytes), countStyle: .file)
        let total = sizeBytes > 0 ? ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file) : "未知"
        let percent = sizeBytes > 0 ? "\(Int((min(max(progress, 0), 1) * 100).rounded()))% · " : ""
        let rate = isActive && rateBytesPerSecond > 0
            ? " · " + ByteCountFormatter.string(fromByteCount: rateBytesPerSecond, countStyle: .file) + "/s"
            : ""
        return percent + done + " / " + total + rate
    }
}

/// 宿主下载引擎（M10）向外壳暴露的最小集合。所有方法必须幂等；失败写进任务错误或抛出。
@MainActor public protocol MTDownloadControlling: AnyObject {
    var onChange: (() -> Void)? { get set }
    /// 新任务的暂存目录；宿主负责确认该目录在本地读写授权范围内。
    var downloadDirectory: String { get }
    var removeCompletedSeedFiles: Bool { get }
    func setRemoveCompletedSeedFiles(_ enabled: Bool)
    func setDownloadDirectory(_ path: String) async throws
    func snapshot() -> [MTDownloadTaskView]
    func start() async
    func stop() async
    func refresh() async
    func pause(id: String) async
    func resume(id: String) async
    func remove(id: String, deleteFiles: Bool) async
    func addTorrentFile(_ url: URL) async throws
    /// Import a seed from the fixed Torrents directory and record it for optional cleanup.
    func addManagedTorrentFile(_ url: URL) async throws
    func addTorrentData(_ data: Data, name: String) async throws
    func addMagnet(_ text: String) async throws
    func setPausedAll(_ paused: Bool) async
}

/// 手柄友好的下载任务页。列表 + 四个动作；返回键退出，菜单键仍交给快捷菜单。
@MainActor public final class CinemaDownloadsPage: ObservableObject {
    public enum Action: String, CaseIterable, Sendable {
        case toggle, remove, add, settings
        public var title: String {
            switch self { case .toggle: "暂停 / 继续"; case .remove: "删除任务"; case .add: "添加种子文件…"; case .settings: "BT 设置…" }
        }
        public var icon: String {
            switch self { case .toggle: "pause.circle"; case .remove: "trash"; case .add: "plus.circle"; case .settings: "gearshape" }
        }
    }

    public let control: any MTDownloadControlling
    private let torrentAccess: (any MTLocalFileAccessControlling)?
    private let browserDirectory: URL?
    @Published private(set) var torrentPicker: CinemaTorrentPicker?
    enum SettingAction: CaseIterable {
        case cleanup, back
    }
    @Published private(set) var settingsOpen = false
    @Published private(set) var settingSelection = 0
    @Published private(set) var removeCompletedSeedFiles: Bool
    @Published public private(set) var rows: [MTDownloadTaskView] = []
    @Published public private(set) var selection = 0
    @Published public private(set) var action = 0
    @Published public private(set) var busy = false
    @Published public private(set) var message: String?
    private var started = false
    private var stopped = false

    public init(control: any MTDownloadControlling,
                torrentAccess: (any MTLocalFileAccessControlling)? = nil,
                browserDirectory: URL? = nil) {
        self.control = control
        self.torrentAccess = torrentAccess
        self.browserDirectory = browserDirectory
        self.removeCompletedSeedFiles = control.removeCompletedSeedFiles
        control.onChange = { [weak self] in self?.controlChanged() }
    }

    public var actions: [Action] { Action.allCases }
    public var selectedRow: MTDownloadTaskView? {
        rows.indices.contains(selection) ? rows[selection] : nil
    }

    public func start() {
        guard !started, !stopped else { return }
        started = true
        refresh()
        Task { [weak self] in
            guard let self else { return }
            await control.start()
            await control.refresh()
            guard !stopped else { return }
            refresh()
        }
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        control.onChange = nil
        Task { await control.stop() }
    }

    public func refresh() {
        let configuredCleanup = control.removeCompletedSeedFiles
        if configuredCleanup != removeCompletedSeedFiles { removeCompletedSeedFiles = configuredCleanup }
        let next = control.snapshot()
        guard next != rows else { return }
        let previousID = selectedRow?.id
        let nextSelection = previousID.flatMap { id in next.firstIndex { $0.id == id } }
            ?? min(selection, max(0, next.count - 1))
        rows = next
        if selection != nextSelection { selection = nextSelection }
    }

    private func controlChanged() {
        guard !stopped else { return }
        refresh()
    }

    public func moveSelection(_ delta: Int) {
        guard !rows.isEmpty else { return }
        selection = min(rows.count - 1, max(0, selection + delta))
    }

    public func moveAction(_ delta: Int) {
        let count = actions.count
        guard count > 0 else { return }
        action = (action + delta + count) % count
    }

    func runAction(at index: Int) async {
        guard !stopped, !busy, torrentPicker == nil, !settingsOpen, actions.indices.contains(index) else { return }
        action = index
        await runSelectedAction()
    }

    public func runSelectedAction() async {
        guard !stopped, !busy, torrentPicker == nil, !settingsOpen else { return }
        switch actions.indices.contains(action) ? actions[action] : .toggle {
        case .toggle:
            guard let row = selectedRow else { message = "还没有下载任务。"; return }
            busy = true; defer { busy = false }
            if row.isPaused { await control.resume(id: row.id); message = "已继续：" + row.name }
            else { await control.pause(id: row.id); message = "已暂停：" + row.name }
        case .remove:
            guard let row = selectedRow else { message = "还没有下载任务。"; return }
            busy = true; defer { busy = false }
            await control.remove(id: row.id, deleteFiles: false)
            message = "已删除任务（保留下载文件）：" + row.name
        case .add:
            let picker = CinemaTorrentPicker(access: torrentAccess, browserDirectory: browserDirectory)
            message = picker.initialError
            torrentPicker = picker
        case .settings:
            message = nil
            refresh()
            settingSelection = 0
            settingsOpen = true
        }
        refresh()
    }

    func activateSetting(at index: Int) {
        guard settingsOpen, !stopped, SettingAction.allCases.indices.contains(index) else { return }
        settingSelection = index
        switch SettingAction.allCases[index] {
        case .cleanup:
            control.setRemoveCompletedSeedFiles(!control.removeCompletedSeedFiles)
            refresh()
        case .back:
            settingsOpen = false
        }
    }

    func closeSettings() { settingsOpen = false }

    func chooseTorrentRow(_ index: Int) async {
        guard let picker = torrentPicker, !busy, picker.rows.indices.contains(index) else { return }
        picker.select(index)
        await confirmTorrentRow()
    }

    func backFromTorrentPicker() {
        guard let picker = torrentPicker, !busy else { return }
        message = nil
        if picker.back() { objectWillChange.send() } else { torrentPicker = nil }
    }

    private func confirmTorrentRow() async {
        guard let picker = torrentPicker, let entry = picker.selected, !busy else { return }
        message = nil
        do {
            if entry.folder {
                try picker.enter(entry)
                objectWillChange.send()
            } else {
                busy = true; defer { busy = false }
                guard !stopped else { return }
                if entry.managed {
                    try await control.addManagedTorrentFile(entry.url)
                } else {
                    let data = try await picker.read(entry)
                    guard !stopped else { return }
                    try await control.addTorrentData(data, name: entry.title)
                }
                guard !stopped else { return }
                message = "已添加种子：" + entry.title
                torrentPicker = nil
                refresh()
            }
        } catch { message = "未完成：" + error.localizedDescription }
    }

    /// 返回 false 表示页面关闭（由 ShellPageSession 移除路由）。其余按键在这页内消费。
    public func handle(_ event: MTInputEvent) async -> Bool {
        if settingsOpen {
            switch event {
            case .move(.up), .key(.up): settingSelection = max(0, settingSelection - 1)
            case .move(.down), .key(.down): settingSelection = min(SettingAction.allCases.count - 1, settingSelection + 1)
            case .confirm, .key(.enter): activateSetting(at: settingSelection)
            case .back, .key(.escape), .key(.backspace): closeSettings()
            case .stop: return false
            default: break
            }
            return true
        }
        if let picker = torrentPicker {
            switch event {
            case .move(.up), .key(.up): if !busy { picker.move(-1); objectWillChange.send() }
            case .move(.down), .key(.down): if !busy { picker.move(1); objectWillChange.send() }
            case .confirm, .key(.enter): await confirmTorrentRow()
            case .back, .key(.escape), .key(.backspace): backFromTorrentPicker()
            case .stop: return false
            default: break
            }
            return true
        }
        switch event {
        case .move(.up), .key(.up): moveSelection(-1)
        case .move(.down), .key(.down): moveSelection(1)
        case .move(.left), .key(.left): moveAction(-1)
        case .move(.right), .key(.right): moveAction(1)
        case .confirm, .key(.enter): await runSelectedAction()
        case .back, .key(.escape), .key(.backspace): return false
        case .stop: return false
        default: break
        }
        return true
    }
}
