// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ContractKit
import Foundation

extension MTPlaybackPhase {
    var remoteLabel: String {
        switch self {
        case .idle: "idle"
        case .loading: "loading"
        case .buffering: "buffering"
        case .playing: "playing"
        case .paused: "paused"
        case .ended: "ended"
        case .failed: "failed"
        }
    }
}

/// 手机网页送入前台的原始手势。坐标始终是相对影院画面的归一化位置，原点在左上。
/// M13 不依赖 M14，网页协议在 MTApp 中解码后转成此类型。
public enum RemoteGesture: Sendable {
    public enum PointerPhase: Sendable { case down, up, drag, click }
    /// 归一化画面坐标 → AppKit 逻辑点。Retina backing scale 不参与换算。
    public static func point(x: Double, y: Double, in size: CGSize) -> NSPoint? {
        guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y),
              size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        return NSPoint(x: x * size.width, y: (1 - y) * size.height)
    }

    /// 手机画面只覆盖 `crop` 时的换算。`crop` 与 `point(in:)` 同一套逻辑点：左下原点、y 向上。
    /// 画面左上角对应 `crop` 的上沿。整窗时 `crop` 为 `(0, 0, width, height)`，结果与 `point(in:)` 相同。
    public static func point(x: Double, y: Double, in crop: CGRect) -> NSPoint? {
        guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y),
              crop.width.isFinite, crop.height.isFinite, crop.width > 1, crop.height > 1,
              crop.origin.x.isFinite, crop.origin.y.isFinite else { return nil }
        return NSPoint(x: crop.minX + x * crop.width, y: crop.maxY - y * crop.height)
    }

    /// 窗口基坐标（左下原点）里的矩形，换成 contentView 的逻辑点矩形。
    public static func logicalRect(_ windowRect: CGRect, in content: NSView) -> CGRect? {
        guard windowRect.width > 1, windowRect.height > 1 else { return nil }
        let a = content.convert(CGPoint(x: windowRect.minX, y: windowRect.minY), from: nil)
        let b = content.convert(CGPoint(x: windowRect.maxX, y: windowRect.maxY), from: nil)
        let inContent = CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                               width: abs(b.x - a.x), height: abs(b.y - a.y))
        guard inContent.width > 1, inContent.height > 1 else { return nil }
        let bounds = content.bounds
        if content.isFlipped {
            let logicalY = bounds.height - (inContent.maxY - bounds.minY)
            return CGRect(x: inContent.minX - bounds.minX, y: logicalY,
                          width: inContent.width, height: inContent.height)
        }
        return CGRect(x: inContent.minX - bounds.minX, y: inContent.minY - bounds.minY,
                      width: inContent.width, height: inContent.height)
    }
    case pointer(x: Double, y: Double, phase: PointerPhase)
    /// 手机点按画面内容（1.3.1）：x/y 为内容区归一化坐标（左上原点）。网页/光标界面=虚拟光标
    /// 移到该点再按 A；原生界面=该点直接点击。黑边点击由页面忽略。
    case tap(x: Double, y: Double)
    case text(String, backspaces: Int, completion: @MainActor @Sendable (Bool) -> Void)
    case submit(completion: @MainActor @Sendable (Bool) -> Void)
    case seek(Int64)
    case volumeDelta(Double)
}

// MARK: - 远程输入缓冲（input 探针按标记抽取；保持只依赖 Foundation）
//
// 手机手势原先走 AsyncStream.bufferingOldest(64)：缓冲满时 yield 返回 .dropped 并丢弃新事件，
// 既可能丢 pointer ended（鼠标停在按下状态），也可能丢 text/submit 导致 withCheckedContinuation
// 永不 resume（WS 无 ack / HTTP 408）。这里用自管有界队列替代手势 AsyncStream：
// - pointer drag move 合并/替换（相邻 drag 直接覆盖；满队列时淘汰最旧 drag 把最新位置放到队尾）；
// - pointer began/ended/click 与 text/submit 是受保护事件，永不静默丢弃：满时先淘汰最旧 drag/普通事件，
//   全是受保护事件时允许逐级超额，到达 protectedLimit 硬上限后才拒绝新保护事件并回 false；
// - 普通事件（seek 等）满时丢弃新事件，入队方据此回 ack false；
// - finish() 收尾时，仍在队列中的事件经 onAbandon 回执（text/submit → completion(false)）。
@MainActor public final class RemoteEventQueue<Element: Sendable> {
    /// 入队语义：control/completion 为受保护事件；drag 可合并；normal 满时丢弃。
    public enum Role: Sendable { case normal, drag, control, completion }
    public enum EnqueueResult: Equatable, Sendable { case enqueued, coalesced, dropped, closed }

    private struct Entry { let element: Element; let role: Role }
    private var entries: [Entry] = []
    private let capacity: Int
    private let protectedLimit: Int
    private var waiter: CheckedContinuation<Element?, Never>?
    private var closed = false
    private let onAbandon: (@MainActor (Element) -> Void)?

    /// - Parameters:
    ///   - capacity: 常规容量；超出后普通事件丢弃、drag 合并、受保护事件淘汰旧的可丢弃事件。
    ///   - protectedLimit: 全为受保护事件时的硬上限（默认 256），避免失焦/卡顿期间无限增长。
    ///   - onAbandon: finish() 收尾时对仍在队列中的事件回调（text/submit 用它回 completion(false)）。
    public init(capacity: Int = 64, protectedLimit: Int = 256,
                onAbandon: (@MainActor (Element) -> Void)? = nil) {
        self.capacity = max(1, capacity)
        self.protectedLimit = max(self.capacity, protectedLimit)
        self.onAbandon = onAbandon
    }

    /// 当前排队事件数（含受保护事件超额部分）。
    public var count: Int { entries.count }
    public var isClosed: Bool { closed }

    private static func isProtected(_ role: Role) -> Bool { role == .control || role == .completion }

    /// 入队并返回明确结果；调用方必须检查返回值（对应原 yield 的 .enqueued/.dropped/.terminated）。
    @discardableResult
    public func enqueue(_ element: Element, role: Role) -> EnqueueResult {
        guard !closed else { return .closed }
        // 1) 相邻 drag 直接替换：最新位置覆盖未消费的上一条 move，不占新槽位，顺序不变。
        if role == .drag, let last = entries.last, last.role == .drag {
            entries[entries.count - 1] = Entry(element: element, role: role)
            return .coalesced
        }
        // 2) 有空位直接入队。
        if entries.count < capacity {
            entries.append(Entry(element: element, role: role))
            resumeWaiterIfNeeded()
            return .enqueued
        }
        // 3) 队列满：受保护事件永不丢。先淘汰最旧 drag，其次最旧普通事件；若全是受保护事件，
        //    在硬上限内短暂超额，达到 protectedLimit 后才拒绝（入队方回 false / completion(false)）。
        if Self.isProtected(role) {
            if let index = entries.firstIndex(where: { $0.role == .drag })
                ?? entries.firstIndex(where: { $0.role == .normal }) {
                entries.remove(at: index)
                entries.append(Entry(element: element, role: role))
                return .enqueued
            }
            guard entries.count < protectedLimit else { return .dropped }
            entries.append(Entry(element: element, role: role))
            return .enqueued
        }
        // 4) drag 在满队列时淘汰最旧 drag，把最新位置放到队尾（保持 began/ended 与其它事件顺序）。
        if role == .drag, let index = entries.firstIndex(where: { $0.role == .drag }) {
            entries.remove(at: index)
            entries.append(Entry(element: element, role: role))
            return .coalesced
        }
        // 5) 普通事件满时丢弃新事件，由 commandHandler 回 ack false。
        return .dropped
    }

    private func resumeWaiterIfNeeded() {
        guard let waiter, !entries.isEmpty else { return }
        self.waiter = nil
        waiter.resume(returning: entries.removeFirst().element)
    }

    /// 取出下一个事件；队列关闭或任务取消时返回 nil（不遗留挂起任务）。
    public func next() async -> Element? {
        if !entries.isEmpty { return entries.removeFirst().element }
        if closed { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Element?, Never>) in
                if closed || Task.isCancelled {
                    continuation.resume(returning: nil)
                } else {
                    waiter = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelWaiter() }
        }
    }

    private func cancelWaiter() {
        guard let waiter else { return }
        self.waiter = nil
        waiter.resume(returning: nil)
    }

    /// 结束队列：唤醒等待者，并把仍在队列中的事件逐个交给 onAbandon（text/submit 回 completion(false)）。
    public func finish() {
        guard !closed else { return }
        closed = true
        let abandoned = entries.map(\.element)
        entries.removeAll()
        if let waiter { self.waiter = nil; waiter.resume(returning: nil) }
        for element in abandoned { onAbandon?(element) }
    }
}

/// 保证 completion 只回调一次（CheckedContinuation 二次 resume 是运行时错误）。
@MainActor private final class CompletionLatch {
    private var done = false
    func claim() -> Bool {
        guard !done else { return false }
        done = true
        return true
    }
}

extension RemoteEventQueue {
    /// 入队需要回执的事件（text/submit）并等待真实结果。
    /// 队列关闭或到达保护上限被丢弃时立即 `completion(false)` 并返回 false，绝不遗留挂起 continuation。
    public func enqueueAwaitingCompletion(
        role: Role,
        make: @MainActor (@escaping @MainActor @Sendable (Bool) -> Void) -> Element
    ) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let latch = CompletionLatch()
            let completion: @MainActor @Sendable (Bool) -> Void = { value in
                guard latch.claim() else { return }
                continuation.resume(returning: value)
            }
            switch enqueue(make(completion), role: role) {
            case .enqueued, .coalesced:
                break
            case .dropped, .closed:
                completion(false)
            }
        }
    }
}

/// 图片浏览器手势桥。阅读器打开时由外壳绑定；手机左右滑只在这时切图。
@MainActor public final class RemoteImageBridge {
    public init() {}
    /// `true` 下一张，`false` 上一张。未打开阅读器时返回 false，不抛错。
    public var step: (@MainActor (Bool) -> Bool)?
    public var isOpen: (@MainActor () -> Bool)?
    public var window: (@MainActor () -> NSWindow?)?
}

/// 浏览器打开时，手机看到的是网页区域而不是整扇影院窗口。
/// 抓屏和手势都读这里：没在看网页、或网页几乎铺满窗口时返回 nil，按整窗处理。
@MainActor public final class RemoteBrowserBridge {
    public init() {}
    /// 浏览器页正在显示，且没有被快捷菜单等盖住。
    public var isPageVisible: (@MainActor () -> Bool)?
    /// 1.3.6 触摸板单指拖动：把归一化位移（右/下为正）交给浏览器虚拟光标。
    /// 由 `ShellApp` 绑定；仅页面可见且浏览器路由存在时转发，非浏览器/不可用返回 false。
    public var moveCursor: (@MainActor (Double, Double) -> Bool)?
    /// 1.3.6 触摸板双指滚动落点：浏览器虚拟光标在目标窗口中的窗口坐标（左下原点）。
    /// 由 `ShellApp` 绑定；非浏览器、无光标位置或窗口不匹配时返回 `nil`（调用方回退 1.3.5 中心逻辑）。
    public var cursorWindowPoint: (@MainActor (NSWindow) -> CGPoint?)?
    /// 1.3.7 浏览器内按像素滚动网页（正=向下/内容向上）：走 `window.scrollBy` JS。
    /// 由 `ShellApp` 绑定；仅浏览器页可见且浏览器路由存在时返回 true。
    public var scrollBy: (@MainActor (Double) async -> Bool)?
    public private(set) var windowNumber: Int?
    public private(set) var windowRect: CGRect?

    public func note(window: NSWindow, rect: CGRect) {
        windowNumber = window.windowNumber
        windowRect = rect.integral
    }

    public func clear() {
        windowNumber = nil
        windowRect = nil
    }

    /// 要裁进抓屏的窗口基坐标。整窗或对不上当前抓屏窗口时为 nil。
    public func captureCrop(matching window: NSWindow) -> CGRect? {
        guard isPageVisible?() == true, window.windowNumber == windowNumber, let windowRect else { return nil }
        let bounds = CGRect(origin: .zero, size: window.contentRect(forFrameRect: window.frame).size)
        let rect = windowRect.intersection(bounds).integral
        guard rect.width > 8, rect.height > 8 else { return nil }
        if abs(rect.width - bounds.width) < 4, abs(rect.height - bounds.height) < 4 { return nil }
        return rect
    }

    /// 与抓屏同一块区域的逻辑点矩形，供点按和滚轮换算。
    public func logicalCrop(in window: NSWindow) -> CGRect? {
        guard let crop = captureCrop(matching: window), let content = window.contentView else { return nil }
        return RemoteGesture.logicalRect(crop, in: content)
    }
}

/// 手机水平滑动桥（1.3.7）：文件列表/首页翻页与浏览器前进/后退。
/// 由 `main.swift` 创建并传给 `ShellApp`；`ShellApp` 调 `bind(to:)` 绑定到当前会话。
@MainActor public final class RemotePageBridge {
    public init() {}
    /// 文件列表/首页翻页：`true` 下一页/下翻，`false` 上一页/上翻。
    /// 已消费返回 true（含到边界与无翻页语义页面，静默 no-op，避免手机回 ack false 弹「操作失败」）。
    public var stepPage: (@MainActor (Bool) -> Bool)?
    /// 浏览器历史：`true` 前进，`false` 后退；仅浏览器路由且页面未被覆盖时消费并返回 true。
    public var browserHistory: (@MainActor (Bool) -> Bool)?

    /// 绑定到当前会话（`ShellApp` 在启动时调用；独立成方法便于用真实 `ShellPageSession` 单测同一判定）。
    ///
    /// - `stepPage`：仅 `browser == nil && coversPage != true` 时消费——`files != nil` → `pageFromTrigger`，
    ///   `showingHome` → `changeHomePage`，其余无翻页语义的页面（播放器/下载/观看记录/NAS 根/连接手机）
    ///   静默 no-op 并返回 true；到边界同样返回 true，不弹错误。
    /// - `browserHistory`：仅 `browser != nil && coversPage != true` 时异步调用 `browser.command(.forward/.back)`。
    func bind(to session: ShellPageSession) {
        stepPage = { [weak session] forward in
            guard let session, session.browser == nil, session.workspace?.coversPage != true else { return false }
            if session.files != nil {
                _ = session.pageFromTrigger(forward ? .down : .up)
                return true
            }
            if session.showingHome {
                _ = session.changeHomePage(forward ? 1 : -1)
                return true
            }
            // 手机端 route 只有 browser/player/home/files；下载/观看记录/NAS 根/连接手机等页面无翻页语义，
            // 静默消费返回 true，避免回 ack false 让手机弹「操作失败」。
            return true
        }
        browserHistory = { [weak session] forward in
            guard let session, session.browser != nil, session.workspace?.coversPage != true,
                  let browser = session.browser else { return false }
            Task { @MainActor in await browser.command(forward ? .forward : .back) }
            return true
        }
    }
}

/// 手机命令入队前查询的影院输入目标可用性。ShellApp 用 `remoteInputTarget() != nil` 绑定，
/// 与 `/api/state` 的 `inputAvailable` 共用同一判定；管理窗口/sheet/modal/standby/浏览器全屏
/// 导致目标不可用时，commandHandler 对 action/pointer/text/seek/volumeDelta 回 ack false。
@MainActor public final class RemoteInputAvailability {
    private var provider: (@MainActor () -> Bool)?
    public init() {}
    public func bind(_ provider: @escaping @MainActor () -> Bool) { self.provider = provider }
    public var isAvailable: Bool { provider?() ?? false }
}
// MARK: - 远程输入缓冲结束

/// 触屏事件通过窗口自己的 hit-test/responder 链执行，不移动系统鼠标，也不申请辅助功能权限。
@MainActor enum RemoteGestureRouter {
    private static var eventNumber = 0
    private static var lastClick: Date?
    private static var lastClickPoint: NSPoint?
    private static var clickCount = 1

    /// 更新双击计数：仅当与上次按下在 0.32s 内**且位置相近（≤4pt）**时递增，否则从 1 开始。
    /// AppKit 会把 clickCount>1 的鼠标事件送回上一次点击的视图（即使位置不同），因此不同位置的
    /// 快速点按必须重新从 1 计数，否则会点到上一个控件（手机快速点两处 UI 的真实场景）。
    private static func registerClick(at windowPoint: NSPoint) -> Int {
        let now = Date()
        if let lastClick, let lastClickPoint, now.timeIntervalSince(lastClick) < 0.32,
           hypot(windowPoint.x - lastClickPoint.x, windowPoint.y - lastClickPoint.y) <= 4 {
            clickCount = min(clickCount + 1, 3)
        } else {
            clickCount = 1
        }
        lastClick = now
        self.lastClickPoint = windowPoint
        return clickCount
    }

    /// 归一化内容点（左下原点，`RemoteGesture.point` 的结果）→ 目标窗口 contentView 自身坐标。
    /// 真实影院 contentView（FieldHostingView / NSHostingView）`isFlipped == true`（顶左原点），
    /// 翻转时 y 取 `height - logical.y`；非 flipped 视图保持左下坐标。该点用于 bounds 检查与
    /// `convert` 到窗口/父视图坐标（不能直接传给 `hitTest`，见 `hitTestCoordinate`）。
    static func contentCoordinate(forLogical logical: NSPoint, in content: NSView) -> NSPoint {
        let bounds = content.bounds
        return NSPoint(x: bounds.minX + logical.x,
                       y: content.isFlipped ? bounds.minY + (bounds.height - logical.y) : bounds.minY + logical.y)
    }

    /// contentView 自身坐标 → 窗口坐标（左下原点），供 `NSEvent.mouseEvent(location:)` 使用。
    static func windowCoordinate(forContent contentPoint: NSPoint, in content: NSView) -> NSPoint {
        content.convert(contentPoint, to: nil)
    }

    /// contentView 自身坐标 → `NSView.hitTest(_:)` 所需坐标。
    /// AppKit 的 `hitTest` 入参是接收者**父视图**坐标系（真实影院 contentView 的父视图是未翻转的
    /// 窗口 frame view）；实测把翻转 contentView 的自身坐标直接传给 `content.hitTest` 会上下镜像
    /// 命中（点视觉上方却命中下方控件）。因此这里换算到父视图坐标（等价于窗口坐标）。
    static func hitTestCoordinate(forContent contentPoint: NSPoint, in content: NSView) -> NSPoint {
        if let superview = content.superview { return content.convert(contentPoint, to: superview) }
        return content.convert(contentPoint, to: nil)
    }

    static func send(_ gesture: RemoteGesture, to window: NSWindow, session: ShellPageSession, crop: CGRect? = nil) async {
        // 入队后到投递前窗口可能失焦/最小化/弹 sheet/modal：早退必须给 text/submit 回执 false，
        // 否则 completion 永不回调（R2-P2-02）。
        guard !window.isMiniaturized, window.isVisible, window.attachedSheet == nil,
              NSApp.modalWindow == nil else { fail(gesture); return }
        switch gesture {
        case .pointer(let x, let y, let phase):
            // 1.3.8 缺陷一：手机来源的按下/点击在浏览器侧标记为远程交互，使随后的 DOM 聚焦
            // 不呼出 Mac 屏幕键盘（改用手机文本框转发）；物理手柄/本机鼠标不经此路径。
            if phase == .down || phase == .click { session.browser?.markRemoteInteraction() }
            guard let content = window.contentView,
                  let logical = point(x, y, content: content, crop: crop) else { return }
            let contentPoint = contentCoordinate(forLogical: logical, in: content)
            guard content.bounds.contains(contentPoint) else { return }
            let target = content.hitTest(hitTestCoordinate(forContent: contentPoint, in: content))
            window.makeFirstResponder(target)
            let windowPoint = windowCoordinate(forContent: contentPoint, in: content)
            if phase == .down || phase == .click { _ = registerClick(at: windowPoint) }
            switch phase {
            case .down, .click: mouse(.leftMouseDown, at: windowPoint, in: window, count: clickCount)
            case .up:
                mouse(.leftMouseUp, at: windowPoint, in: window, count: clickCount)
            case .drag: mouse(.leftMouseDragged, at: windowPoint, in: window, count: clickCount)
            }
            if phase == .click { mouse(.leftMouseUp, at: windowPoint, in: window, count: clickCount) }
        case .tap(let x, let y):
            // 1.3.8 缺陷一：手机点按来源于远程，先标记，让浏览器在点击落到可编辑输入框/画布时
            // 抑制屏幕键盘（手机随后用文本框转发文字）。
            session.browser?.markRemoteInteraction()
            // 点按内容：黑边判定同 pointer（浏览器分支也先做边界检查）。网页/光标界面交给浏览器
            // 把虚拟光标移到点按位置再按 A（不回落原生点击）；原生界面在点按处直接 down/up。
            guard let content = window.contentView,
                  let logical = point(x, y, content: content, crop: crop) else { return }
            let contentPoint = contentCoordinate(forLogical: logical, in: content)
            guard content.bounds.contains(contentPoint) else { return }
            if let browser = session.browser {
                // MTBrowserPage.tap 是 `(CGPoint, NSWindow) async -> Bool` 闭包（CinemaBrowserRoute
                // 注入：按 contentView.isFlipped 换算视口点→移动虚拟光标→按 A）。这里传左下逻辑点
                // （RemoteGesture.point 结果），不传翻转后的 contentView 坐标；浏览器界面不回落原生点击。
                _ = await browser.tap(logical, window)
                return
            }
            let target = content.hitTest(hitTestCoordinate(forContent: contentPoint, in: content))
            window.makeFirstResponder(target)
            let windowPoint = windowCoordinate(forContent: contentPoint, in: content)
            let count = registerClick(at: windowPoint)
            mouse(.leftMouseDown, at: windowPoint, in: window, count: count)
            mouse(.leftMouseUp, at: windowPoint, in: window, count: count)
        case .text(let text, let backspaces, let completion):
            guard !text.isEmpty || backspaces > 0 else { completion(false); return }
            if let view = window.firstResponder as? NSTextView {
                for _ in 0..<min(backspaces, 128) { view.deleteBackward(nil) }
                if !text.isEmpty { view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }
                completion(true)
            } else if let browser = session.browser {
                completion(await browser.insertRemoteText(text, min(backspaces, 128), false))
            } else { completion(false) }
        case .submit(let completion):
            if let browser = session.browser {
                completion(await browser.insertRemoteText("", 0, true))
            } else {
                key(.keyDown, code: 36, characters: "\r", in: window); key(.keyUp, code: 36, characters: "\r", in: window)
                completion(true)
            }
        case .seek(let delta):
            // 1.3.7：图片阅读器打开时，手机 LB/RB/LT/RT（seek 命令经遥控手势队列到达）映射为
            // 上一张/下一张/缩小/放大，不再当视频拖动/快进；覆盖层/overlay 下不消费。
            if let reader = session.files?.slice.imageReader,
               let command = ImageReaderRemoteInput.command(
                   for: .seek(deltaMs: delta), reader: reader,
                   coversPage: session.workspace?.coversPage,
                   overlayPresented: session.workspace?.settings.alerts.current?.surface == .overlay) {
                _ = reader.handle(command)
                return
            }
            guard let files = session.files else { return }
            let current = files.slice.scrubMs ?? files.slice.playback.positionMs
            files.slice.previewSeek(current + delta)
            files.slice.finishSeek(commit: true)
        case .volumeDelta(let delta):
            guard let files = session.files else { return }
            Task { @MainActor in await files.slice.adjustPlaybackVolume(by: delta) }
        }
    }

    /// 所有需回执路径的统一失败出口：只有 text/submit 带 completion；pointer/tap/seek/volume 无回执。
    static func fail(_ gesture: RemoteGesture) {
        switch gesture {
        case .text(_, _, let completion), .submit(let completion): completion(false)
        case .pointer, .tap, .seek, .volumeDelta: break
        }
    }

    private static func key(_ type: NSEvent.EventType, code: UInt16, characters: String, in window: NSWindow) {
        eventNumber &+= 1
        guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return }
        NSApp.postEvent(event, atStart: false)
    }

    /// `point` 必须是窗口坐标（左下原点，由 `windowCoordinate(forContent:in:)` 换算），
    /// 不是 flipped contentView 的顶左坐标。
    private static func mouse(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow, count: Int) {
        eventNumber &+= 1
        guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil,
                                             eventNumber: eventNumber, clickCount: count, pressure: 1) else { return }
        NSApp.postEvent(event, atStart: false)
    }

    private static func point(_ x: Double, _ y: Double, content: NSView, crop: CGRect?) -> NSPoint? {
        if let crop { return RemoteGesture.point(x: x, y: y, in: crop) }
        return RemoteGesture.point(x: x, y: y, in: content.bounds.size)
    }

    /// 手机垂直滑动 → 窗口滚轮。`fingerDY` 向下为正。
    /// `CGEvent` 滚轮 axis1 的正值是经典「向上滚」。自然滚动要内容跟着手指：
    /// 手上移（fingerDY 为负）→ 内容上移 → axis1 取正。连续像素，避免按行跳跃。
    /// `logicalPoint` 是滚轮落点（逻辑点）。浏览器把网页单独发给手机时，落在这块网页上。
    static func scroll(fingerDY: Double, in window: NSWindow, logicalPoint: NSPoint? = nil) {
        guard let content = window.contentView else { return }
        let local: NSPoint
        if let logicalPoint {
            local = contentCoordinate(forLogical: logicalPoint, in: content)
        } else {
            local = NSPoint(x: content.bounds.midX, y: content.bounds.midY)
        }
        scroll(fingerDY: fingerDY, in: window, windowPoint: content.convert(local, to: nil))
    }

    /// 1.3.7：滚轮落点直接驱动原生滚动视图（1.3.6 合成 scrollWheel + `NSApp.postEvent` 的路径在真实
    /// AppKit 中实测不滚动任何原生 NSScrollView、SwiftUI ScrollView 或 WKWebView，这是手机画面滑动与
    /// 滚动摇杆「一点都没用」的根因）。
    ///
    /// - 按落点找到最近的 `NSScrollView`（SwiftUI `ScrollView`/`List` 由 `HostingScrollView` 承载），
    ///   直接移动 clipView 的 bounds 并 `reflectScrolledClipView`；到边界时继续向上找外层滚动视图。
    /// - 浏览器路由的 WKWebView 由 `RemoteBrowserBridge.scrollBy` 走 `window.scrollBy` JS（见 main.swift）。
    /// - 找不到滚动视图时退回直接向落点视图 `scrollWheel(with:)`（自定义 AppKit 视图）；不再 postEvent。
    static func scroll(fingerDY: Double, in window: NSWindow, windowPoint: NSPoint) {
        guard fingerDY.isFinite, abs(fingerDY) <= 1_000_000,
              windowPoint.x.isFinite, windowPoint.y.isFinite else { return }
        let pixels = -fingerDY
        guard abs(pixels) >= 0.5, let content = window.contentView else { return }
        let contentPoint = content.convert(windowPoint, from: nil)
        // 真实影院 contentView 是 flipped（FieldHostingView/NSHostingView）；AppKit hitTest 入参是
        // **父视图坐标**，必须与 pointer/tap 一样先经 hitTestCoordinate 换算，否则非中心落点会上下镜像。
        let hit = content.hitTest(hitTestCoordinate(forContent: contentPoint, in: content))
        guard content.bounds.contains(contentPoint), let hit else { return }
        if scrollNativeScrollView(containing: hit, pixels: pixels) { return }
        if let event = scrollEvent(pixels: pixels, in: window, windowPoint: windowPoint) {
            hit.scrollWheel(with: event)
        }
    }

    /// 从落点视图向上找最近的 NSScrollView 并直接滚动；返回是否发生了滚动。
    ///
    /// - Note: 方向按 **flipped 文档**（SwiftUI `HostingScrollView`/`List`、`NSTextView` 等）定义：
    ///   clip `origin.y` 增大 = 向下滚动/内容跟手（`pixels = -fingerDY`：手指上滑 → 正 pixels → origin 增大）。
    ///   真实影院 SwiftUI 滚动视图均为 flipped；若遇到非 flipped 的 AppKit 文档视图，视觉方向会相反，
    ///   属已知限制（O-137-17，未在本次改动行为；参考 `RemoteScrollDeliveryTests` 的 flipped 文档断言）。
    ///   到边界时继续向上找外层滚动视图；找不到任何可滚动视图时由调用方退回 `scrollWheel(with:)`。
    private static func scrollNativeScrollView(containing view: NSView, pixels: Double) -> Bool {
        var current: NSView? = view
        while let candidate = current {
            if let scrollView = candidate as? NSScrollView,
               let clip = scrollView.contentView as? NSClipView {
                let origin = clip.bounds.origin
                let proposed = NSRect(x: origin.x, y: origin.y + CGFloat(pixels),
                                      width: clip.bounds.width, height: clip.bounds.height)
                let constrained = clip.constrainBoundsRect(proposed)
                if abs(constrained.origin.y - origin.y) > 0.01 || abs(constrained.origin.x - origin.x) > 0.01 {
                    clip.scroll(to: constrained.origin)
                    scrollView.reflectScrolledClipView(clip)
                    return true
                }
            }
            current = candidate.superview
        }
        return false
    }

    /// 仅供退回路径/自定义 AppKit 视图使用的滚轮事件（不再经 NSApp.postEvent 投递）。
    private static func scrollEvent(pixels: Double, in window: NSWindow, windowPoint: NSPoint) -> NSEvent? {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                               wheel1: Int32(pixels.rounded()), wheel2: 0, wheel3: 0) else { return nil }
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cg.location = window.convertPoint(toScreen: windowPoint)
        return NSEvent(cgEvent: cg)
    }
}

/// 手机垂直滚动的落点决策（1.3.6 触摸板双指滚动）。
///
/// - 浏览器路由且拿得到虚拟光标窗口坐标 → 滚轮投在光标处；
/// - 否则回退 1.3.5：浏览器裁剪区域中心（`crop` 为逻辑点矩形）；`crop == nil` 时投在内容中心。
public enum RemoteScrollPlacement: Equatable, Sendable {
    case cursorWindowPoint(CGPoint)
    case logicalPoint(CGPoint?)

    /// 纯函数决策：光标窗口点优先；有限且有效时用它，否则回退到裁剪中心（无裁剪则内容中心）。
    public static func resolve(cursorWindowPoint: CGPoint?, crop: CGRect?) -> RemoteScrollPlacement {
        if let cursorWindowPoint, cursorWindowPoint.x.isFinite, cursorWindowPoint.y.isFinite {
            return .cursorWindowPoint(cursorWindowPoint)
        }
        guard let crop, crop.origin.x.isFinite, crop.origin.y.isFinite,
              crop.width.isFinite, crop.height.isFinite, crop.width > 1, crop.height > 1 else {
            return .logicalPoint(nil)
        }
        return .logicalPoint(CGPoint(x: crop.midX, y: crop.midY))
    }
}

/// MTApp 与 M13 不在同一模块，滚轮注入从这里转出去。
@MainActor public enum RemoteScroll {
    public static func send(fingerDY: Double, in window: NSWindow, logicalPoint: NSPoint? = nil) {
        RemoteGestureRouter.scroll(fingerDY: fingerDY, in: window, logicalPoint: logicalPoint)
    }

    /// 1.3.6：滚轮落点用窗口坐标（左下原点）给出（触摸板双指滚动落在虚拟光标处）。
    public static func send(fingerDY: Double, in window: NSWindow, windowPoint: NSPoint) {
        RemoteGestureRouter.scroll(fingerDY: fingerDY, in: window, windowPoint: windowPoint)
    }
}

// MARK: - 手势队列适配（input 探针按标记抽取）
/// 手机手势队列类型：有界、可合并 drag、受保护事件不丢、completion 必回执。
public typealias RemoteGestureQueue = RemoteEventQueue<RemoteGesture>

extension RemoteEventQueue where Element == RemoteGesture {
    /// 手势入队语义：drag 合并/替换；pointer began/ended/click、tap 与 text/submit 受保护；seek 普通。
    @discardableResult
    public func enqueue(_ gesture: RemoteGesture) -> EnqueueResult {
        switch gesture {
        case .pointer(_, _, .drag): enqueue(gesture, role: .drag)
        case .pointer, .tap: enqueue(gesture, role: .control)
        case .text, .submit: enqueue(gesture, role: .completion)
        case .seek, .volumeDelta: enqueue(gesture, role: .normal)
        }
    }

    /// 手机手势队列：finish() 收尾时通过 `RemoteGestureRouter.fail` 给未处理的 text/submit 回执 false。
    public static func gestures(capacity: Int = 64) -> RemoteEventQueue<RemoteGesture> {
        RemoteEventQueue(capacity: capacity, onAbandon: { RemoteGestureRouter.fail($0) })
    }
}
// MARK: - 手势队列适配结束
