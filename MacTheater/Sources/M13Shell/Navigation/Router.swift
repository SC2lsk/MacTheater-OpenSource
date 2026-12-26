// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · mock 导航与页面内焦点；不访问 NAS、解码器或显示接口。
import Combine
import ContractKit
import Foundation

enum ShellPage: Hashable {
    case home, list(category: Int), directory(category: Int), detail(category: Int, item: Int), playback(category: Int, item: Int)

    var scopeID: String {
        switch self {
        case .home: "home"
        case .list(let c): "list.\(c)"
        case .directory(let c): "nas.\(c)"
        case .detail(let c, let i): "detail.\(c).\(i)"
        case .playback(let c, let i): "playback.\(c).\(i)"
        }
    }
}

struct ShellTarget: Identifiable, Hashable {
    let id: String
    let title: String
    fileprivate let action: Action
    fileprivate enum Action: Hashable { case push(ShellPage), alert }
}

@MainActor final class Router: ObservableObject {
    static let visibleRows = 3
    private struct Frame {
        let page: ShellPage
        let items: [ShellTarget]
        var focus: FocusEngine
    }
    // 每个栈帧独立持有实际焦点及 viewport；pop 不重新创建上页。重复进入时也恢复同一 scope 的状态。
    private var memory: [ShellPage: Frame] = [:]
    @Published private var stack: [Frame]
    @Published private(set) var toast: String?
    @Published private(set) var overlay: String?
    @Published private(set) var boundaryPulse: UInt = 0
    private let playback: NullPlaybackObserver
    private var toastIsDisposable = false, overlayIsDisposable = false
    private var toastExpiry: Task<Void, Never>?

    init(playback: NullPlaybackObserver = NullPlaybackObserver()) {
        self.playback = playback
        stack = [Self.makeFrame(.home)]
    }

    private var frame: Frame { stack[stack.count - 1] }
    var page: ShellPage { frame.page }
    var items: [ShellTarget] { frame.items }
    var focusedID: String? { frame.focus.currentID }
    var focusedIndex: Int? { items.firstIndex { $0.id == focusedID } }
    private var firstVisibleIndex: Int {
        Int((frame.focus.scopes.first?.viewport.minY ?? 0).rounded(.down))
    }
    var firstVisibleID: String? {
        items.indices.contains(firstVisibleIndex) ? items[firstVisibleIndex].id : nil
    }
    /// 二级页只渲染焦点引擎的可视行，不再另外维护一个 SwiftUI 滚动位置。
    var visibleListItems: ArraySlice<ShellTarget> {
        items.dropFirst(firstVisibleIndex).prefix(Self.visibleRows)
    }
    var title: String {
        switch page {
        case .home: return Strings.homeTitle
        case .list(let c): return c == 0 ? Strings.Navigation.movies : Strings.entries[c]
        case .directory: return Strings.Navigation.directory
        case .detail(let c, let i): return Strings.Navigation.detail(Self.itemTitle(c, i))
        case .playback(let c, let i): return Strings.Navigation.playback(Self.itemTitle(c, i))
        }
    }
    private static func itemTitle(_ c: Int, _ i: Int) -> String {
        i >= 100 ? Strings.Navigation.collection(i - 99) : Strings.Navigation.selection(Strings.entries[c], i + 1)
    }
    private static func makeFrame(_ page: ShellPage) -> Frame {
        var items: [ShellTarget] = []
        func add(_ suffix: String, _ title: String, _ action: ShellTarget.Action) {
            items.append(.init(id: page.scopeID + "." + suffix, title: title, action: action))
        }
        switch page {
        case .home:
            for (c, title) in Strings.entries.enumerated() { add("c\(c)", title, .push(.list(category: c))) }
        case .list(let c):
            if c != 5 { // 家庭影像为空，Esc 可退回。
                for i in 0..<(c == 0 ? 4 : 2) {
                    add("i\(i)", itemTitle(c, i), .push(.detail(category: c, item: i)))
                    if c == 0 && i == 0 { add("nas", Strings.Navigation.directory, .push(.directory(category: c))) }
                }
            }
        case .directory(let c):
            for i in 100...101 { add("i\(i)", itemTitle(c, i), .push(.detail(category: c, item: i))) }
        case .detail(let c, let i): add("play", Strings.Navigation.play, .push(.playback(category: c, item: i)))
        case .playback: add("alert", Strings.Navigation.demoAlert, .alert)
        }
        let grid = page == .home, cols = grid ? 3 : 1, rows = grid ? 2 : visibleRows
        let nodes = items.enumerated().map { n, item in
            FocusItem(id: item.id, scopeID: page.scopeID, frame: CGRect(x: n % cols, y: n / cols, width: 1, height: 1))
        }
        let scope = FocusScope(id: page.scopeID, viewport: CGRect(x: 0, y: 0, width: cols, height: rows),
                               contentBounds: CGRect(x: 0, y: 0, width: cols, height: max(rows, (items.count + cols - 1) / cols)),
                               scrollAxis: items.count > rows * cols ? .vertical : nil)
        return Frame(page: page, items: items, focus: FocusEngine(items: nodes, scopes: [scope], preferredID: items.first?.id))
    }

    @discardableResult func move(_ direction: FocusDirection) -> FocusMove {
        var top = frame
        let result = top.focus.move(direction)
        stack[stack.count - 1] = top
        if case .boundary = result { boundaryPulse &+= 1 }
        return result
    }

    /// 键盘、手柄以及模拟设备都经此单一语义入口；未映射事件不改变焦点。
    @discardableResult func handle(_ event: MTInputEvent) -> Bool {
        switch event {
        case .move(.up), .key(.up): move(.up)
        case .move(.down), .key(.down): move(.down)
        case .move(.left), .key(.left): move(.left)
        case .move(.right), .key(.right): move(.right)
        case .confirm, .key(.enter): confirm()
        case .back, .key(.escape), .key(.backspace): return back()
        default: break
        }
        return true
    }

    private func clearToast() {
        toastExpiry?.cancel()
        toastExpiry = nil
        toast = nil
    }

    // Only these local informational surfaces are disposable. Never synthesize Esc/Return
    // or dismiss an NSPanel/sheet (credentials, save errors and system consent stay intact).
    func clearTransientChromeForWake() {
        if toastIsDisposable { clearToast() }
        if overlayIsDisposable { overlay = nil }
    }

    func confirm() {
        if overlay != nil { overlay = nil; return }
        guard let target = items.first(where: { $0.id == focusedID }) else { return }
        switch target.action {
        case .push(let next):
            clearToast()
            stack.append(memory[next] ?? Self.makeFrame(next))
            if case .playback = next { playback.setMockPlaying(true) }
        case .alert:
            _ = present(MTAlert(id: "mock-alert", severity: .warn, code: "mock.buffer", title: Strings.Navigation.alertTitle,
                                detail: Strings.Navigation.alertDetail, surface: .overlay, dedupeKey: "mock.alert", ttlSec: 3))
        }
    }

    /// false 仅在首页且没有弹层时返回，由窗口决定是否正常退出。
    @discardableResult func back() -> Bool {
        if overlay != nil { overlay = nil; return true }
        guard stack.count > 1 else { return false }
        if case .playback = page { playback.setMockPlaying(false) }
        memory[page] = frame
        stack.removeLast(); clearToast()
        return true
    }

    /// 依真实播放观察口裁决建议 surface，而不是靠当前页面名称判断。
    @discardableResult func present(_ alert: MTAlert) -> MTAlertSurface {
        let surface: MTAlertSurface
        if playback.isPlaying {
            surface = alert.surface == .overlay || (alert.severity == .critical && playback.bufferAheadMs < 3000) ? .toast : .silent
        } else { surface = alert.surface }
        let disposable = alert.severity != .critical && alert.actions.isEmpty
        switch surface {
        case .toast:
            clearToast(); toastIsDisposable = disposable; toast = alert.title
            toastExpiry = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(max(0, alert.ttlSec))) } catch { return }
                self?.clearToast()
            }
        case .overlay:
            clearToast(); overlayIsDisposable = disposable; overlay = alert.title
        case .silent: break
        }
        return surface
    }
}
