// SPDX-License-Identifier: GPL-3.0-or-later
// 1.3.6 触摸板协议（cursorMove）、浏览器虚拟光标归一化换算、双指滚动落点与浏览器路由状态刷新。
//
// 本文件只做可在默认 `swift test` 直接运行的纯逻辑 / 闭包注入测试；需要假网页引擎与
// BrowserCore 守卫的测试在 `M08RemoteCursorTests.swift`（M08IsolatedCheck.sh 门控）。
import AppKit
import CoreKit
import Foundation
import SwiftUI
import Testing

@testable import M08Browser
@testable import M13Shell
@testable import M14Ops

// MARK: - cursorMove 线格式 / 校验 / 限流档位

/// 1.3.6：`{"type":"cursorMove","dx":..,"dy":..}` 编解码、requestID 透传、边界与拒绝条件。
@Test func remoteCursorMoveCommandWireFormatAndBoundaries() throws {
    // 编码形状：type=cursorMove、dx/dy 为归一化比例，不带 pointer 的 phase 或 scroll 的单独 dy。
    let move = CinemaRemoteCommand.cursorMove(dx: 0.25, dy: -0.5)
    let encoded = try JSONEncoder().encode(move)
    let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    #expect(object["type"] as? String == "cursorMove")
    #expect((object["dx"] as? Double) == 0.25)
    #expect((object["dy"] as? Double) == -0.5)
    #expect(object["phase"] == nil)
    #expect(Set(object.keys) == ["type", "dx", "dy"])
    let decoded = try JSONDecoder().decode(CinemaRemoteCommand.self, from: encoded)
    #expect(decoded == move)
    #expect(try decoded.validated() == move)

    // 页面直接 POST 的原始 JSON：requestID 不在命令体里，解码不受影响；
    // service 从原始 payload 里另取 requestID 并在 ack 中原样回带（见 CinemaRemoteTests 的 HTTP 用例）。
    let raw = Data(#"{"type":"cursorMove","dx":0.5,"dy":-0.25,"requestID":"c-1"}"#.utf8)
    let command = try JSONDecoder().decode(CinemaRemoteCommand.self, from: raw)
    #expect(command == .cursorMove(dx: 0.5, dy: -0.25))
    #expect(try command.validated() == command)

    // 边界：0.5 与 ±4 均合法，原样往返（Mac 不做取整；0.5 不会丢精度）。
    let samples: [(Double, Double)] = [
        (0.0, 0.0), (0.5, 0.5), (-0.5, 0.5), (0.5, -0.5),
        (4.0, 4.0), (-4.0, -4.0), (4.0, -4.0), (-4.0, 4.0),
        (0.001, -0.002), (0.15, 0.25)
    ]
    for (dx, dy) in samples {
        let raw = Data(#"{"type":"cursorMove","dx":\#(dx),"dy":\#(dy),"requestID":"r1"}"#.utf8)
        let decoded = try JSONDecoder().decode(CinemaRemoteCommand.self, from: raw)
        #expect(decoded == .cursorMove(dx: dx, dy: dy))
        #expect(try decoded.validated() == decoded)
        let roundTrip = try JSONDecoder().decode(CinemaRemoteCommand.self, from: JSONEncoder().encode(decoded))
        #expect(roundTrip == decoded)
    }

    // 越界 / 非有限值拒绝（有限且 abs <= 4，逐轴判定）。
    let invalid: [CinemaRemoteCommand] = [
        .cursorMove(dx: 4.0001, dy: 0), .cursorMove(dx: 0, dy: -4.0001),
        .cursorMove(dx: 5, dy: 0), .cursorMove(dx: 0, dy: 5),
        .cursorMove(dx: 4, dy: 4.0001), .cursorMove(dx: -4.0001, dy: -4),
        .cursorMove(dx: .nan, dy: 0), .cursorMove(dx: 0, dy: .nan),
        .cursorMove(dx: .infinity, dy: 0), .cursorMove(dx: 0, dy: -.infinity),
        .cursorMove(dx: .infinity, dy: .infinity)
    ]
    for bad in invalid {
        #expect(throws: CinemaRemoteError.self) { try bad.validated() }
    }

    // 缺字段 / 类型错误拒绝解码（与 tap 同一套严格线格式）。
    #expect(throws: (any Error).self) {
        try JSONDecoder().decode(CinemaRemoteCommand.self, from: Data(#"{"type":"cursorMove","dx":0.5}"#.utf8))
    }
    #expect(throws: (any Error).self) {
        try JSONDecoder().decode(CinemaRemoteCommand.self, from: Data(#"{"type":"cursorMove","dy":0.5}"#.utf8))
    }
    #expect(throws: (any Error).self) {
        try JSONDecoder().decode(CinemaRemoteCommand.self, from: Data(#"{"type":"cursorMove","dx":"0.5","dy":0.5}"#.utf8))
    }
    #expect(throws: (any Error).self) {
        try JSONDecoder().decode(CinemaRemoteCommand.self, from: Data(#"{"type":"cursorMove"}"#.utf8))
    }
}

/// 1.3.6：`cursorMove` 与 pointer moved / scroll 同属连续档（3600 次/分钟，WS 不逐条回 ack）。
@Test func remoteCursorMoveUsesContinuousRateTier() throws {
    let continuous: [CinemaRemoteCommand] = [
        .cursorMove(dx: 0.25, dy: -0.25),
        .cursorMove(dx: 4, dy: -4),
        .scroll(dy: 120),
        .pointer(x: 0.5, y: 0.5, phase: "moved")
    ]
    for command in continuous {
        #expect(command.isContinuous, "expected continuous: \(command)")
    }

    // 非连续档保持原分类：非 moved 的 pointer、点按、动作、文本、seek、音量、静音。
    let discrete: [CinemaRemoteCommand] = [
        .action("confirm"), .action("up"),
        .pointer(x: 0.5, y: 0.5, phase: "began"), .pointer(x: 0.5, y: 0.5, phase: "ended"),
        .tap(x: 0.5, y: 0.5),
        .text("你好", backspaces: 0), .text("", backspaces: 1),
        .seek(10_000), .volumeDelta(0.05),
        .setPhoneMuted(true), .setMacMuted(false)
    ]
    for command in discrete {
        #expect(!command.isContinuous, "expected discrete: \(command)")
    }

    // 解码后的 cursorMove 同样属于连续档。
    let decoded = try JSONDecoder().decode(
        CinemaRemoteCommand.self, from: Data(#"{"type":"cursorMove","dx":0.1,"dy":0.2}"#.utf8))
    #expect(decoded.isContinuous)
}

/// 1.3.6：service 的 continuous 分类（HTTP 与 WS 命令路径共用；WS 据此不逐条回 ack）。
/// cursorMove 与 pointer moved / scroll 同档（3600 次/分钟）；其余命令保持离散档（240 次/分钟）。
@MainActor @Test func remoteCursorMoveUsesContinuousTierInService() {
    for continuous in [CinemaRemoteCommand.cursorMove(dx: 0.25, dy: -0.25),
                       .cursorMove(dx: 4, dy: -4),
                       .pointer(x: 0.5, y: 0.5, phase: "moved"),
                       .scroll(dy: 120)] {
        #expect(CinemaRemoteService.continuous(continuous), "expected continuous: \(continuous)")
    }
    for discrete in [CinemaRemoteCommand.action("confirm"), .pointer(x: 0.5, y: 0.5, phase: "began"),
                     .pointer(x: 0.5, y: 0.5, phase: "ended"), .tap(x: 0.5, y: 0.5),
                     .text("x", backspaces: 0), .seek(10_000), .volumeDelta(0.05),
                     .setPhoneMuted(true), .setMacMuted(false)] {
        #expect(!CinemaRemoteService.continuous(discrete), "expected discrete: \(discrete)")
    }
}

// MARK: - 浏览器虚拟光标：归一化位移换算与 clamp 契约

/// 1.3.6：`dx × 视口宽 × 1.2`、`dy × 视口高 × 1.2`；右/下为正；横纵分别按宽/高缩放。
@Test func remoteCursorMotionConvertsNormalizedDeltaByViewportAndGain() throws {
    #expect(RemoteCursorMotion.gain == 1.2)
    let viewport = CGSize(width: 800, height: 600)

    let delta = try #require(RemoteCursorMotion.delta(dx: 0.1, dy: 0.05, viewport: viewport))
    #expect(abs(delta.dx - 96) < 0.0001)   // 0.1 × 800 × 1.2
    #expect(abs(delta.dy - 36) < 0.0001)   // 0.05 × 600 × 1.2

    // 左/上为负；±4 边界同样线性换算。
    let negative = try #require(RemoteCursorMotion.delta(dx: -0.5, dy: -0.25, viewport: viewport))
    #expect(abs(negative.dx + 480) < 0.0001)
    #expect(abs(negative.dy + 180) < 0.0001)
    let boundary = try #require(RemoteCursorMotion.delta(dx: 4, dy: -4, viewport: viewport))
    #expect(abs(boundary.dx - 3840) < 0.0001)
    #expect(abs(boundary.dy + 2880) < 0.0001)

    // 视口变化：横纵分别用宽/高，不混用。
    let wide = try #require(RemoteCursorMotion.delta(dx: 0.5, dy: 0.5, viewport: CGSize(width: 1280, height: 720)))
    #expect(abs(wide.dx - 768) < 0.0001)
    #expect(abs(wide.dy - 432) < 0.0001)

    // 零位移换算为 0（是否接受由 advanceCursor 的零位移守卫决定，见 M08RemoteCursorTests）。
    let zero = try #require(RemoteCursorMotion.delta(dx: 0, dy: 0, viewport: viewport))
    #expect(zero == .zero)
}

/// 非有限输入、无效视口与换算溢出都返回 nil，不会把 NaN/无穷送进 clampCursor。
@Test func remoteCursorMotionRejectsInvalidInputAndViewport() {
    let viewport = CGSize(width: 800, height: 600)
    #expect(RemoteCursorMotion.delta(dx: .nan, dy: 0, viewport: viewport) == nil)
    #expect(RemoteCursorMotion.delta(dx: 0, dy: .nan, viewport: viewport) == nil)
    #expect(RemoteCursorMotion.delta(dx: .infinity, dy: 0, viewport: viewport) == nil)
    #expect(RemoteCursorMotion.delta(dx: 0, dy: -.infinity, viewport: viewport) == nil)
    #expect(RemoteCursorMotion.delta(dx: 0.1, dy: 0.1, viewport: .zero) == nil)
    #expect(RemoteCursorMotion.delta(dx: 0.1, dy: 0.1, viewport: CGSize(width: 1, height: 600)) == nil)
    #expect(RemoteCursorMotion.delta(dx: 0.1, dy: 0.1, viewport: CGSize(width: 800, height: 1)) == nil)
    #expect(RemoteCursorMotion.delta(dx: 0.1, dy: 0.1, viewport: CGSize(width: CGFloat.nan, height: 600)) == nil)
    #expect(RemoteCursorMotion.delta(dx: 0.1, dy: 0.1, viewport: CGSize(width: 800, height: CGFloat.infinity)) == nil)
    // 极大归一化值换算溢出为无穷 → 拒绝。
    #expect(RemoteCursorMotion.delta(dx: .greatestFiniteMagnitude, dy: 0, viewport: viewport) == nil)
    #expect(RemoteCursorMotion.delta(dx: 0, dy: -.greatestFiniteMagnitude, viewport: viewport) == nil)
}

/// 归一化位移换算后仍走既有 `clampCursor`：从视口中心出现并收敛到 [0.5, 视口-0.5] 的点击热区。
@Test func remoteCursorClampMatchesExistingJoystickBounds() throws {
    let viewport = CGSize(width: 800, height: 600)
    func target(from start: CGPoint, dx: Double, dy: Double) throws -> CGPoint {
        let delta = try #require(RemoteCursorMotion.delta(dx: dx, dy: dy, viewport: viewport))
        return MTBrowserGeometry.clampCursor(CGPoint(x: start.x + delta.dx, y: start.y + delta.dy), viewport: viewport)
    }
    let center = CGPoint(x: 400, y: 300)
    let moved = try target(from: center, dx: 0.1, dy: 0.05)
    #expect(abs(moved.x - 496) < 0.0001)
    #expect(abs(moved.y - 336) < 0.0001)
    // 边界：±4 归一化位移远超视口时收敛到与摇杆/方向键一致的边缘热区。
    #expect(try target(from: center, dx: 4, dy: 4) == CGPoint(x: 799.5, y: 599.5))
    #expect(try target(from: center, dx: -4, dy: -4) == CGPoint(x: 0.5, y: 0.5))
}

// MARK: - MTBrowserPage 默认/注入的触摸板闭包

/// 默认未绑定时 `moveCursor` 一律 false（非浏览器/旧调用方安全），注入后原样转发。
@Test @MainActor func browserPageRemoteCursorClosuresDefaultAndInjected() {
    let plain = MTBrowserPage(view: AnyView(EmptyView()), handle: { _ in false }, shutdown: {})
    #expect(plain.moveCursor(0.1, 0.2) == false)
    #expect(plain.moveCursor(0, 0) == false)

    var calls: [(Double, Double)] = []
    let page = MTBrowserPage(view: AnyView(EmptyView()), handle: { _ in false },
                             moveCursor: { dx, dy in calls.append((dx, dy)); return true },
                             shutdown: {})
    #expect(page.moveCursor(0.25, -0.5))
    #expect(calls.count == 1)
    #expect(calls.first?.0 == 0.25)
    #expect(calls.first?.1 == -0.5)
}

// MARK: - 视口点 → 窗口坐标（BrowserSurfaceContainer 注入给 BrowserView 的双指滚动落点换算）

/// 1.3.6：`BrowserSurfaceContainer.windowPoint(forViewportPoint:in:)` 用
/// `MTBrowserGeometry.localPoint` + `web.convert(local, to: nil)` 把虚拟光标视口点（左上原点）
/// 换算成窗口坐标（左下原点）；与既有 `windowPointToViewport` 互逆，窗口不匹配/未挂网返回 nil。
/// 本用例不依赖 WKWebView 或 `M08_HEADLESS_WEBKIT`，在默认 `swift test` 直接执行。
@Test @MainActor func surfaceContainerMapsViewportPointToWindowCoordinates() {
    _ = NSApplication.shared
    final class FlippedWebView: NSView { override var isFlipped: Bool { true } }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                         styleMask: [.borderless], backing: .buffered, defer: false)
    other.isReleasedWhenClosed = false
    defer { window.close(); other.close() }

    let content = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    window.contentView = content
    // 网页容器位于窗口下部（顶部预留 56pt 浏览器顶栏），与 BrowserPageContent 布局一致。
    let container = BrowserSurfaceContainer(frame: NSRect(x: 0, y: 56, width: 800, height: 544))
    content.addSubview(container)
    let web = FlippedWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 544))
    container.attach(web)

    // 视口点 (100, 50)（左上原点）→ 窗口基坐标（左下原点）：x=100，y=56+(544-50)=550。
    #expect(container.windowPoint(forViewportPoint: CGPoint(x: 100, y: 50), in: window) == CGPoint(x: 100, y: 550))
    // 与既有 windowPointToViewport 互逆（手机点按的换算不回归）。
    #expect(container.windowPointToViewport(CGPoint(x: 100, y: 550), in: window) == CGPoint(x: 100, y: 50))
    // 窗口不匹配、点非有限、网页未挂窗 → nil（调用方回退 1.3.5 裁剪中心/内容中心）。
    #expect(container.windowPoint(forViewportPoint: CGPoint(x: 100, y: 50), in: other) == nil)
    #expect(container.windowPoint(forViewportPoint: CGPoint(x: CGFloat.nan, y: 50), in: window) == nil)
    #expect(container.windowPoint(forViewportPoint: CGPoint(x: 100, y: CGFloat.nan), in: window) == nil)
    container.detach()
    #expect(container.windowPoint(forViewportPoint: CGPoint(x: 100, y: 50), in: window) == nil)
}

// MARK: - 手机双指滚动落点

/// 1.3.6：有虚拟光标窗口点时投在光标处；拿不到时回退 1.3.5 的裁剪中心；整窗回退内容中心。
@Test func remoteScrollPlacementPrefersCursorWindowPointAndFallsBackToCropCenter() {
    let cursor = CGPoint(x: 321, y: 123)
    let crop = CGRect(x: 0, y: 56, width: 800, height: 544)
    #expect(RemoteScrollPlacement.resolve(cursorWindowPoint: cursor, crop: crop) == .cursorWindowPoint(cursor))
    // 1.3.5 回退：无光标（无光标位置/非浏览器/映射失败）→ 浏览器裁剪区域中心。
    #expect(RemoteScrollPlacement.resolve(cursorWindowPoint: nil, crop: crop) == .logicalPoint(CGPoint(x: 400, y: 328)))
    // 非浏览器/整窗：裁剪为 nil → 内容中心（1.3.5 行为）。
    #expect(RemoteScrollPlacement.resolve(cursorWindowPoint: nil, crop: nil) == .logicalPoint(nil))
    // 非有限/退化输入不产生坏落点：光标非有限按无光标回退；裁剪退化按 nil 回退。
    #expect(RemoteScrollPlacement.resolve(cursorWindowPoint: CGPoint(x: CGFloat.nan, y: 10), crop: crop)
            == .logicalPoint(CGPoint(x: 400, y: 328)))
    #expect(RemoteScrollPlacement.resolve(cursorWindowPoint: CGPoint(x: 10, y: CGFloat.infinity), crop: crop)
            == .logicalPoint(CGPoint(x: 400, y: 328)))
    #expect(RemoteScrollPlacement.resolve(cursorWindowPoint: nil, crop: CGRect(x: 0, y: 0, width: 0, height: 0))
            == .logicalPoint(nil))
    #expect(RemoteScrollPlacement.resolve(cursorWindowPoint: nil, crop: CGRect(x: CGFloat.nan, y: 0, width: 100, height: 100))
            == .logicalPoint(nil))
}

// MARK: - 浏览器路由切换 → 手机状态刷新（自动切触摸板 / 手柄）

/// 1.3.6：打开/关闭内置浏览器时 `ShellPageSession` 触发路由变化；`RemoteBrowserBridge.isPageVisible`
/// 与 `/api/state` 的 `route` 判定（`session.browser != nil`）同步切换，手机才能自动切触摸板/手柄。
/// `ShellApp` 在 `onRouteChange` 中调用 `onRemoteStateDirty`（由 main.swift 异步 `broadcastState()`）。
@Test @MainActor func browserRouteTransitionsFlipPageVisibilityAndNotifyRouteChange() throws {
    let session = ShellPageSession(webLinks: CinemaWebLinks(fileURL: nil)) { _ in nil }
    let bridge = RemoteBrowserBridge()
    bridge.isPageVisible = { [weak session] in
        session?.browser != nil && session?.phone == nil && session?.workspace?.coversPage != true
    }
    // 与 ShellApp 的绑定同形：仅页面可见且浏览器路由存在时转发。
    bridge.moveCursor = { [weak session, weak bridge] dx, dy in
        guard bridge?.isPageVisible?() == true, let browser = session?.browser else { return false }
        return browser.moveCursor(dx, dy)
    }
    bridge.cursorWindowPoint = { [weak session, weak bridge] window in
        guard bridge?.isPageVisible?() == true, let browser = session?.browser else { return nil }
        return browser.cursorWindowPoint(window)
    }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }

    var forwardedMoves: [(Double, Double)] = []
    var exitBrowser: (@MainActor () -> Void)?
    session.makeBrowser = { _, onExit in
        exitBrowser = onExit
        return MTBrowserPage(view: AnyView(EmptyView()), handle: { _ in false },
                             moveCursor: { dx, dy in forwardedMoves.append((dx, dy)); return true },
                             cursorWindowPoint: { target in target === window ? CGPoint(x: 12, y: 34) : nil },
                             shutdown: {})
    }
    var routes: [String] = []
    var dirtyCount = 0
    // 对应 ShellApp：刷新 showingHome，并调用 onRemoteStateDirty（此处计数）。
    session.onRouteChange = { [weak session] in
        guard let session else { return }
        let stateRoute = session.browser != nil ? "browser" : (session.showingHome ? "home" : "files")
        routes.append(stateRoute)
        dirtyCount += 1
    }

    // 初始：首页、非浏览器，触摸板命令不被接受，也没有滚动落点。
    #expect(bridge.isPageVisible?() == false)
    #expect(bridge.moveCursor?(0.1, 0.2) == false)
    #expect(bridge.cursorWindowPoint?(window) == nil)
    #expect(forwardedMoves.isEmpty)

    // 打开内置浏览器（首页第 2 格 = .browser）：路由变化 → 手机状态需刷新，页面变可见。
    session.activateHome(1)
    #expect(session.browser != nil)
    #expect(bridge.isPageVisible?() == true)
    #expect(routes.last == "browser")
    #expect(dirtyCount >= 1)
    let dirtyAfterOpen = dirtyCount
    #expect(bridge.moveCursor?(0.1, 0.2) == true)
    #expect(forwardedMoves.count == 1)
    #expect(forwardedMoves.first?.0 == 0.1 && forwardedMoves.first?.1 == 0.2)
    #expect(bridge.cursorWindowPoint?(window) == CGPoint(x: 12, y: 34))

    // 关闭浏览器：再次路由变化 → 手机回到原生界面（手柄），触摸板命令立即失效。
    exitBrowser?()
    #expect(session.browser == nil)
    #expect(bridge.isPageVisible?() == false)
    #expect(routes.last == "home")
    #expect(dirtyCount > dirtyAfterOpen)
    #expect(bridge.moveCursor?(0.1, 0.2) == false)
    #expect(bridge.cursorWindowPoint?(window) == nil)
    #expect(forwardedMoves.count == 1)
}
