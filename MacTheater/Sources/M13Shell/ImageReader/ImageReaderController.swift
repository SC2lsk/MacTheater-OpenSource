// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: ImageReaderController.swift · 责任: 一次图片阅读会话的状态与行为（加载/切页/缩放/平移/HUD/输入接线）
//
// 线程模型：控制器与全部 @Published 状态都在主线程（@MainActor）；解码、读文件在后台任务；
// 输入适配器（手柄/键盘）只把语义命令转发进来，不直接改界面状态。

import Combine
import CoreGraphics
import Foundation

@MainActor
public final class ImageReaderController: ObservableObject {
    public enum Phase: Equatable, Sendable {
        case closed
        case loading
        case ready
        case failed(ImageReaderError)
    }

    // MARK: - 对外只读状态

    @Published public private(set) var isOpen = false
    @Published public private(set) var phase: Phase = .closed
    @Published public private(set) var index = 0
    @Published public private(set) var itemCount = 0
    @Published public private(set) var title = ""
    @Published public private(set) var subtitle: String?
    @Published public private(set) var zoomPercent = 100
    @Published public private(set) var hudVisible = false
    @Published public private(set) var notice: String?
    /// 每次缩放/平移/换图/视口变化自增；`ImageReaderSurface` 用它跳过重复提交。
    @Published public private(set) var renderRevision: UInt64 = 0

    public let config: ImageReaderConfig
    public let strings: ImageReaderStrings

    /// 当前几何状态（视口/图片尺寸/缩放/中心）。视图只读。
    public private(set) var model: ImageReaderModel

    /// 当前已解码帧；`nil` 表示正在加载或失败。
    public private(set) var frame: ImageFrame?

    /// 最近一次关闭的单调时间（秒）。宿主用它吞掉“关闭阅读器那个按键”在 M09 语义流里的同一事件：
    /// 手柄 B 同时被本模块的 valueChangedHandler 和 M09 的 pressedChangedHandler 看到，若不设宽限，
    /// 阅读器关闭后 M13 可能再收到一次 back，导致文件页多退一级。
    public private(set) var lastCloseUptime: TimeInterval = 0

    // MARK: - 私有状态

    private var source: ImageReaderSource?
    private let cache = NSCache<NSString, ImageFrame>()
    private var loadTask: Task<Void, Never>?
    private var preloadTasks: [Task<Void, Never>] = []
    private var generation: UInt64 = 0
    private var viewportSize = ImageReaderModel.fallbackViewport
    private var hudTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    private var inputManager: ImageReaderInputManager?

    public init(config: ImageReaderConfig = ImageReaderConfig(),
                strings: ImageReaderStrings = ImageReaderStrings()) {
        self.config = config
        self.strings = strings
        self.model = ImageReaderModel(config: config)
        self.cache.countLimit = max(1, config.cacheCountLimit)
        // 单帧解码上限 4096² ≈ 64MB；缓存总成本留出 3 帧余量，宁少勿挤爆整机预算。
        self.cache.totalCostLimit = max(64 * 1024 * 1024, min(config.maxDecodedPixelSize, 4096) * min(config.maxDecodedPixelSize, 4096) * 4 * 3)
    }

    // MARK: - 会话生命周期

    /// 打开一次阅读会话。
    ///
    /// - Parameters:
    ///   - source: 有序图片条目与取字节闭包。
    ///   - startIndex: 初始页（越界会夹紧）。
    /// - Returns: 是否打开成功；空列表返回 false 并给出提示。
    @discardableResult
    public func open(source: ImageReaderSource, startIndex: Int = 0) -> Bool {
        noticeTask?.cancel()
        notice = nil
        guard !source.items.isEmpty else {
            // isOpen 仍为 false，无法走 HUD；给出临时提示并自动清除，避免污染下一次会话。
            notice = strings.emptyList
            noticeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2.4))
                guard !Task.isCancelled else { return }
                self?.notice = nil
            }
            return false
        }
        generation &+= 1
        cancelLoads()
        cancelTimers()
        self.source = source
        itemCount = source.items.count
        model = ImageReaderModel(itemCount: source.items.count, config: config)
        model.setViewport(viewportSize)
        _ = model.select(startIndex, resetView: true)
        frame = nil
        cache.removeAllObjects()
        isOpen = true
        phase = .loading
        hudVisible = true
        lastHUDRefresh = 0
        syncMetadata()
        touchRender()
        startInput()
        loadCurrent()
        return true
    }

    /// 宿主是否应该吞掉当前输入（阅读器打开期间）。
    ///
    /// - Note: 关闭后的宽限请用 `shouldSwallowCloseEcho()`，**只用于返回类事件**；
    ///   不要用它吞 A/Menu/方向键等正常输入（0.35s 全部吞掉会形成操作死区）。
    public func shouldSwallowHostInput(graceSeconds: TimeInterval = 0.5) -> Bool {
        if isOpen { return true }
        guard lastCloseUptime > 0 else { return false }
        return ProcessInfo.processInfo.systemUptime - lastCloseUptime < max(0, graceSeconds)
    }

    /// 阅读器关闭后的短窗口内，宿主是否应吞掉**返回类**语义残留。
    ///
    /// 手柄 B 的同一物理事件会被两条独立通道看到（本模块 valueChangedHandler 与 M09 pressedChangedHandler）。
    /// 模块现在在 B **松开**时关闭，正常时序下 M09 的 `.back` 已在阅读器仍打开时被吞掉；
    /// 这个 0.35s 窗口只是兜底极端调度顺序，宿主只应把它用于 `.back`（以及键盘 Escape/Backspace），
    /// 不应吞 A/确认/Menu/方向键。
    public func shouldSwallowCloseEcho(graceSeconds: TimeInterval = 0.35) -> Bool {
        guard !isOpen, lastCloseUptime > 0 else { return false }
        return ProcessInfo.processInfo.systemUptime - lastCloseUptime < max(0, graceSeconds)
    }

    /// 关闭阅读会话，停止输入监听并释放解码缓存。浏览位置由宿主页面自行保持，本模块不动。
    public func close() {
        guard isOpen else { return }
        lastCloseUptime = ProcessInfo.processInfo.systemUptime
        generation &+= 1
        cancelLoads()
        cancelTimers()
        stopInput()
        source = nil
        frame = nil
        cache.removeAllObjects()
        isOpen = false
        phase = .closed
        itemCount = 0
        index = 0
        title = ""
        subtitle = nil
        zoomPercent = 100
        hudVisible = false
        notice = nil
        lastHUDRefresh = 0
        touchRender()
    }

    /// 视图布局变化时上报新的视口尺寸（点）。
    public func setViewport(_ size: CGSize) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        viewportSize = size
        guard isOpen else { return }
        model.setViewport(size)
        touchRender()
    }

    // MARK: - 翻页

    public func next() {
        guard isOpen else { return }
        // 失败态下 A=重试当前页（与失败提示“按 A 重试”一致）；成功态 A=下一张。
        if case .failed = phase { retry(); return }
        showHUD()
        if model.next() {
            syncMetadata()
            loadCurrent()
        } else {
            showNotice(strings.lastImage)
        }
    }

    public func previous() {
        guard isOpen else { return }
        showHUD()
        if model.previous() {
            syncMetadata()
            loadCurrent()
        } else {
            showNotice(strings.firstImage)
        }
    }

    /// 加载失败后重试当前页。
    public func retry() {
        guard isOpen, case .failed = phase else { return }
        loadCurrent()
    }

    // MARK: - 缩放与平移

    public func zoom(byFactor factor: Double) {
        guard isOpen else { return }
        guard model.zoom(byFactor: factor) else { return }
        syncZoom()
        touchRender()
        showHUD()
    }

    public func zoomIn() {
        zoom(byFactor: config.keyboardZoomRatio)
    }

    public func zoomOut() {
        zoom(byFactor: 1 / max(0.01, config.keyboardZoomRatio))
    }

    public func resetView() {
        guard isOpen else { return }
        model.resetView()
        syncZoom()
        touchRender()
        showHUD()
    }

    /// 以视口比例平移。正 dx 向右看、正 dy 向下看。
    public func pan(byViewportFractionX dx: Double, y dy: Double) {
        guard isOpen else { return }
        guard model.pan(byViewportFractionX: dx, y: dy) else { return }
        touchRender()
        showHUD()
    }

    // MARK: - 命令入口（宿主转发 / 演示 / 测试）

    /// 执行一条语义命令；返回是否被消费。宿主可在阅读器打开时直接调用并吞掉原输入。
    @discardableResult
    public func handle(_ command: ImageReaderCommand) -> Bool {
        switch command {
        case .next: next()
        case .previous: previous()
        case .close: close()
        case .zoomIn: zoomIn()
        case .zoomOut: zoomOut()
        case .resetView: resetView()
        case .retry: retry()
        case .panByViewportFraction(let dx, let dy): pan(byViewportFractionX: dx, y: dy)
        case .showHUD: showHUD()
        }
        return true
    }

    // MARK: - HUD

    /// HUD 当前是否应显示。加载中/失败/提示时强制显示。
    public var isHUDVisible: Bool {
        isOpen && (hudVisible || phase != .ready || notice != nil)
    }

    /// 最近一次重置 HUD 自动隐藏计时的时间（节流用：连续缩放/平移每帧调用 showHUD 不应重建 Task）。
    private var lastHUDRefresh: TimeInterval = 0

    public func showHUD() {
        guard isOpen else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // 已显示且 0.35s 内刚刷新过：不重建隐藏 Task，避免 60Hz 连续缩放/平移造成 Task churn。
        if hudVisible, now - lastHUDRefresh < 0.35 { return }
        lastHUDRefresh = now
        if !hudVisible { hudVisible = true }
        hudTask?.cancel()
        let seconds = max(0.5, config.hudAutoHideSeconds)
        hudTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.isOpen else { return }
            guard self.phase == .ready, self.notice == nil else { return }
            self.hudVisible = false
        }
    }

    public func showNotice(_ text: String) {
        guard isOpen, !text.isEmpty else { return }
        notice = text
        // 强制刷新 HUD 隐藏计时，避免节流早退导致 notice 清除后没有重新排 hide Task。
        lastHUDRefresh = 0
        showHUD()
        noticeTask?.cancel()
        noticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled, let self else { return }
            self.notice = nil
            // notice 不再阻止 HUD 隐藏：重新排一次自动隐藏。
            self.lastHUDRefresh = 0
            self.showHUD()
        }
    }

    /// 底部提示条内容，直接映射自 `strings.guideItems`。
    public var guideItems: [(String, String)] { strings.guideItems }

    // MARK: - 加载

    private func loadCurrent() {
        guard isOpen, let source else { return }
        generation &+= 1
        let token = generation
        cancelLoads()
        phase = .loading
        frame = nil
        syncMetadata()
        touchRender()
        showHUD()

        let item = source.items[model.index]
        // 预加载命中：直接使用缓存帧，不再读 NAS/重复解码（这是预加载真正生效的地方）。
        if let cached = cache.object(forKey: item.id as NSString) {
            applyLoadedFrame(cached, for: item, token: token)
            return
        }

        let maxBytes = config.maxSourceBytes
        let maxPixel = config.maxDecodedPixelSize
        loadTask = Task { [weak self] in
            do {
                // 用 withTaskCancellationHandler 把取消传播到 detached 读/解码任务，
                // 快速连按时不会让旧页的 NAS 读取无限堆叠。
                let read = Task.detached(priority: .userInitiated) { try await source.load(item) }
                let data = try await withTaskCancellationHandler {
                    try await read.value
                } onCancel: {
                    read.cancel()
                }
                try Task.checkCancellation()
                guard data.count <= maxBytes else { throw ImageReaderError.tooLarge(bytes: data.count) }
                guard let self, self.generation == token, self.isOpen else { return }

                let decode = Task.detached(priority: .userInitiated) {
                    try ImageDecoder.decode(data: data, maxPixelSize: maxPixel)
                }
                let decoded = try await withTaskCancellationHandler {
                    try await decode.value
                } onCancel: {
                    decode.cancel()
                }
                try Task.checkCancellation()
                self.applyLoadedFrame(decoded, for: item, token: token)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.generation == token, self.isOpen else { return }
                let mapped = (error as? ImageReaderError) ?? .sourceUnavailable
                self.phase = .failed(mapped)
                self.syncMetadata()
                self.touchRender()
                self.showHUD()
            }
        }
    }

    /// 把已解码帧接入界面（缓存命中与异步解码共用同一条状态迁移）。
    private func applyLoadedFrame(_ decoded: ImageFrame, for item: ImageReaderItem, token: UInt64) {
        guard isOpen, generation == token else { return }
        cache.setObject(decoded, forKey: item.id as NSString, cost: decoded.cost)
        frame = decoded
        model.setImagePixelSize(decoded.pixelSize)
        if !config.preserveViewAcrossImages { model.resetView() }
        model.setViewport(viewportSize)
        phase = .ready
        syncMetadata()
        syncZoom()
        touchRender()
        showHUD()
        preloadNeighbors()
    }

    private func preloadNeighbors() {
        guard isOpen, let source, config.preloadNeighborCount > 0, let current = source.items.indices.contains(model.index) ? model.index : nil else { return }
        let token = generation
        let count = source.items.count
        let maxBytes = config.maxSourceBytes
        let maxPixel = config.maxDecodedPixelSize
        for delta in 1...max(1, config.preloadNeighborCount) {
            for target in [current + delta, current - delta] where target >= 0 && target < count && target != current {
                let item = source.items[target]
                if cache.object(forKey: item.id as NSString) != nil { continue }
                let task = Task.detached(priority: .utility) { [weak self] in
                    do {
                        let data = try await source.load(item)
                        guard data.count <= maxBytes,
                              let decoded = try? ImageDecoder.decode(data: data, maxPixelSize: maxPixel) else { return }
                        guard !Task.isCancelled else { return }
                        await self?.cachePreloaded(decoded, forID: item.id, token: token)
                    } catch {
                        return
                    }
                }
                preloadTasks.append(task)
            }
        }
    }

    private func cachePreloaded(_ frame: ImageFrame, forID id: String, token: UInt64) {
        guard isOpen, generation == token else { return }
        cache.setObject(frame, forKey: id as NSString, cost: frame.cost)
    }

    // MARK: - 状态同步与渲染通知

    private func syncMetadata() {
        index = model.index
        itemCount = model.itemCount
        if let source, source.items.indices.contains(model.index) {
            let item = source.items[model.index]
            title = item.title
            subtitle = item.subtitle
        } else {
            title = strings.readerFallbackTitle
            subtitle = nil
        }
        syncZoom()
    }

    private func syncZoom() {
        zoomPercent = model.zoomPercent
    }

    private func touchRender() {
        renderRevision &+= 1
    }

    private func cancelLoads() {
        loadTask?.cancel()
        loadTask = nil
        for task in preloadTasks { task.cancel() }
        preloadTasks.removeAll()
    }

    private func cancelTimers() {
        hudTask?.cancel()
        hudTask = nil
        noticeTask?.cancel()
        noticeTask = nil
    }

    // MARK: - 输入接线

    private func startInput() {
        guard inputManager == nil, config.enableGamepad || config.enableKeyboard else { return }
        let manager = ImageReaderInputManager(controller: self, config: config)
        inputManager = manager
        manager.start()
    }

    private func stopInput() {
        inputManager?.stop()
        inputManager = nil
    }
}
