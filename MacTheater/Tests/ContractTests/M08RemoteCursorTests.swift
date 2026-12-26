// SPDX-License-Identifier: GPL-3.0-or-later
//
// M08 · 1.3.6 触摸板 cursorMove 的浏览器侧隔离测试。
//
// 覆盖：归一化位移 → 视口点 × 灵敏度 1.2、clamp、守卫（文本输入/standby/shutdown/原生视频全屏）、
// 一次性移动必须发布 presentation（摇杆 60Hz 路径仍不发布）与虚拟光标窗口坐标映射。
// 与既有 M08 隔离测试一样由 `M08IsolatedCheck.sh` 门控（`M08_ISOLATED_TESTS`）；复用
// `M08BrowserContractTests` 的 FakeBrowserEngine / makeFixture。

#if M08_ISOLATED_TESTS
import AppKit
import Foundation
import Testing
@testable import M08Browser

@MainActor
private func makeCursorWindow() -> NSWindow {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    return window
}

// MARK: - 归一化位移 → 虚拟光标

@Test(.timeLimit(.minutes(1))) @MainActor func normalizedCursorMoveScalesByViewportAndGain() {
    let fixture = makeFixture()
    defer { fixture.controller.shutdown() }
    let viewport = CGSize(width: 800, height: 600)
    fixture.controller.setViewportSize(viewport)
    // 尚未有光标位置：与摇杆一致从视口中心 (400, 300) 出现。
    // 位移：dx 0.1 × 800 × 1.2 = 96；dy 0.05 × 600 × 1.2 = 36。
    #expect(fixture.controller.advanceCursorNormalized(dx: 0.1, dy: 0.05))
    let cursor = fixture.controller.presentation().cursor
    #expect(cursor.isVisible)
    #expect(abs(cursor.position.x - 496) < 0.001)
    #expect(abs(cursor.position.y - 336) < 0.001)
    // 第二次从当前位置累加：0.01 × 800 × 1.2 = 9.6；-0.02 × 600 × 1.2 = -14.4。
    #expect(fixture.controller.advanceCursorNormalized(dx: 0.01, dy: -0.02))
    let moved = fixture.controller.presentation().cursor.position
    #expect(abs(moved.x - 505.6) < 0.001)
    #expect(abs(moved.y - 321.6) < 0.001)
}

@Test(.timeLimit(.minutes(1))) @MainActor func normalizedCursorMoveClampsInsideViewport() {
    let fixture = makeFixture()
    defer { fixture.controller.shutdown() }
    fixture.controller.setViewportSize(CGSize(width: 800, height: 600))
    // ±4 归一化位移远超视口：仍由既有 clampCursor 收敛到 [0.5, 视口-0.5]（与摇杆/方向键一致）。
    #expect(fixture.controller.advanceCursorNormalized(dx: 4, dy: 4))
    #expect(fixture.controller.presentation().cursor.position == CGPoint(x: 799.5, y: 599.5))
    #expect(fixture.controller.advanceCursorNormalized(dx: -4, dy: -4))
    #expect(fixture.controller.presentation().cursor.position == CGPoint(x: 0.5, y: 0.5))
    // 零位移与非有限值不被接受，也不移动光标。
    #expect(!fixture.controller.advanceCursorNormalized(dx: 0, dy: 0))
    #expect(!fixture.controller.advanceCursorNormalized(dx: .nan, dy: 0.1))
    #expect(!fixture.controller.advanceCursorNormalized(dx: 0.1, dy: .infinity))
    #expect(fixture.controller.presentation().cursor.position == CGPoint(x: 0.5, y: 0.5))
}

// MARK: - 一次性移动必须发布 presentation（摇杆 60Hz 路径保持不发布）

@Test(.timeLimit(.minutes(1))) @MainActor func normalizedCursorMovePublishesPresentationForOverlay() async throws {
    let fixture = makeFixture()
    defer { fixture.controller.shutdown() }
    fixture.controller.setViewportSize(CGSize(width: 800, height: 600))
    let stream = fixture.controller.events()
    #expect(fixture.controller.advanceCursorNormalized(dx: 0.1, dy: 0.05))
    let expected = fixture.controller.presentation().cursor
    var published: MTBrowserPresentation?
    for await event in stream.prefix(1) {
        if case .presentationChanged(let presentation) = event { published = presentation }
    }
    let snapshot = try #require(published)
    #expect(snapshot.cursor.position == expected.position)
    #expect(snapshot.cursor.isVisible)
}

@Test(.timeLimit(.minutes(1))) @MainActor func joystickPathStaysUnpublishedWhileTouchpadMovePublishesLatestState() async throws {
    let fixture = makeFixture()
    defer { fixture.controller.shutdown() }
    fixture.controller.setViewportSize(CGSize(width: 800, height: 600))
    let stream = fixture.controller.events()
    // 摇杆路径继续不发布（原有 60Hz 行为）；触摸板一次性移动必须发布。
    #expect(fixture.controller.advanceCursor(dx: 50, dy: 0))
    #expect(fixture.controller.advanceCursorNormalized(dx: 0.1, dy: 0))
    var published: [MTBrowserPresentation] = []
    for await event in stream.prefix(1) {
        if case .presentationChanged(let presentation) = event { published.append(presentation) }
    }
    #expect(published.count == 1)
    // 若 advanceCursor 也发布，首条事件会是 (450, 300)；这里必须是包含两次位移的 (546, 300)。
    #expect(abs((published.first?.cursor.position.x ?? 0) - 546) < 0.001)
    #expect(abs((published.first?.cursor.position.y ?? 0) - 300) < 0.001)
}

// MARK: - 守卫

@Test(.timeLimit(.minutes(1))) @MainActor func normalizedCursorMoveRespectsTextInputStandbyAndShutdown() async {
    let fixture = makeFixture()
    fixture.controller.setViewportSize(CGSize(width: 800, height: 600))

    // 文本输入会话接管：与摇杆 `advanceCursor` 一致拒绝，鼠标指针不出现。
    fixture.controller.textInputActive = { true }
    #expect(!fixture.controller.advanceCursorNormalized(dx: 0.1, dy: 0.1))
    #expect(!fixture.controller.presentation().cursor.isVisible)

    fixture.controller.textInputActive = { false }
    // 待机：拒绝且不创建光标。
    fixture.controller.setStandby(true)
    #expect(!fixture.controller.advanceCursorNormalized(dx: 0.1, dy: 0.1))
    #expect(!fixture.controller.presentation().cursor.isVisible)

    fixture.controller.setStandby(false)
    #expect(fixture.controller.advanceCursorNormalized(dx: 0.1, dy: 0.1))
    let before = fixture.controller.presentation().cursor.position
    #expect(fixture.controller.presentation().cursor.isVisible)

    // 关闭后：拒绝且位置不变。
    fixture.controller.shutdown()
    #expect(!fixture.controller.advanceCursorNormalized(dx: 0.1, dy: 0.1))
    #expect(fixture.controller.presentation().cursor.position == before)
}

@Test(.timeLimit(.minutes(1))) @MainActor func normalizedCursorMoveBlockedInNativeVideoFullscreen() async {
    let fixture = makeFixture()
    defer { fixture.controller.shutdown() }
    fixture.controller.setViewportSize(CGSize(width: 800, height: 600))
    // 原生/系统视频全屏（非控制器全屏）：与摇杆一致拒绝移动。
    fixture.engine.postBridge(#"{"type":"fullscreen","active":true}"#)
    #expect(fixture.controller.presentation().isVideoFullscreen)
    #expect(!fixture.controller.advanceCursorNormalized(dx: 0.1, dy: 0.1))
    #expect(!fixture.controller.presentation().cursor.isVisible)
}

#if M08_HEADLESS_WEBKIT
/// 控制器级全屏（页内把最大 `<video>` 固定整屏）允许触摸板移动；与上一条原生全屏拒绝成对。
@Test(.timeLimit(.minutes(2))) @MainActor func normalizedCursorMoveAllowedInControllerFullscreen() async throws {
    _ = NSApplication.shared
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    defer { controller.shutdown() }
    controller.setViewportSize(CGSize(width: 800, height: 600))
    engine.loadHTML("""
    <!doctype html><html><head><title>fs-remote</title><style>
    html,body{margin:0;background:#000}video{position:absolute;left:0;top:0;width:640px;height:360px}
    </style></head><body><video id="v" muted></video></body></html>
    """, baseURL: nil)
    let deadline = ContinuousClock.now + .seconds(15)
    while ContinuousClock.now < deadline {
        let state = controller.currentState()
        if state.title == "fs-remote", !state.isLoading { break }
        try? await Task.sleep(for: .milliseconds(40))
    }
    try #require(controller.currentState().title == "fs-remote")
    try #require(await controller.handle(.toggleVideoFullscreen) == .fullscreenEntered)
    #expect(controller.presentation().isVideoFullscreen)
    // 控制器全屏时允许移动：从中心 (400, 300) 右移 0.1×800×1.2 = 96 → (496, 300)。
    #expect(controller.advanceCursorNormalized(dx: 0.1, dy: 0))
    let cursor = controller.presentation().cursor
    #expect(cursor.isVisible)
    #expect(abs(cursor.position.x - 496) < 0.001)
    #expect(abs(cursor.position.y - 300) < 0.001)
}
#endif

// MARK: - 虚拟光标窗口坐标（手机双指滚动落点）

@Test(.timeLimit(.minutes(1))) @MainActor func cursorWindowPointMapsModelCursorAndReturnsNilWhenUnavailable() {
    let fixture = makeFixture()
    defer { fixture.controller.shutdown() }
    let window = makeCursorWindow()
    let other = makeCursorWindow()
    defer { window.close(); other.close() }

    // 无光标位置：即使已注入映射也返回 nil（调用方回退 1.3.5 裁剪中心）。
    fixture.controller.viewportPointToWindow = { point, target in
        target === window ? CGPoint(x: point.x + 10, y: 600 - point.y) : nil
    }
    #expect(fixture.controller.cursorWindowPoint(in: window) == nil)

    fixture.controller.setViewportSize(CGSize(width: 800, height: 600))
    #expect(fixture.controller.advanceCursorNormalized(dx: 0.1, dy: 0.05))
    let cursor = fixture.controller.presentation().cursor.position
    // 视口点 → 窗口坐标：闭包拿到的是模型光标位置（左上原点视口点）。
    #expect(fixture.controller.cursorWindowPoint(in: window) == CGPoint(x: cursor.x + 10, y: 600 - cursor.y))
    // 窗口不匹配（真实闭包要求 web.window === window）→ nil。
    #expect(fixture.controller.cursorWindowPoint(in: other) == nil)

    // 空闲隐藏只停绘制，不丢位置：隐藏后滚动仍落在最后一次真实光标处。
    fixture.controller.debugSetCursor(position: CGPoint(x: 123, y: 45), visible: false)
    #expect(!fixture.controller.presentation().cursor.isVisible)
    #expect(fixture.controller.cursorWindowPoint(in: window) == CGPoint(x: 133, y: 555))
}

@Test(.timeLimit(.minutes(1))) @MainActor func cursorWindowPointNilWithoutInjectedMappingOrAfterShutdown() {
    let fixture = makeFixture()
    let window = makeCursorWindow()
    defer { window.close() }
    fixture.controller.setViewportSize(CGSize(width: 800, height: 600))
    #expect(fixture.controller.advanceCursorNormalized(dx: 0.1, dy: 0.1))
    // BrowserView 尚未挂窗（未注入映射）：nil → 调用方回退裁剪中心。
    #expect(fixture.controller.cursorWindowPoint(in: window) == nil)
    fixture.controller.viewportPointToWindow = { _, target in CGPoint(x: 1, y: 2) }
    #expect(fixture.controller.cursorWindowPoint(in: window) == CGPoint(x: 1, y: 2))
    // 待机/关闭后不再提供滚动落点。
    fixture.controller.setStandby(true)
    #expect(fixture.controller.cursorWindowPoint(in: window) == nil)
    fixture.controller.setStandby(false)
    fixture.controller.shutdown()
    #expect(fixture.controller.cursorWindowPoint(in: window) == nil)
}

#endif
