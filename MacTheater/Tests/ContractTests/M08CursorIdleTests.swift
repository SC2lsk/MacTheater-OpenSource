// SPDX-License-Identifier: GPL-3.0-or-later
//
// M08 · 虚拟光标空闲自动隐藏隔离测试（1006.17）。
//
// 用户要求：浏览器页面鼠标/虚拟光标在输入不活跃时自动隐藏。节奏分两种：
// 普通网页在最后一次光标相关输入后约 13 秒隐藏（1006.29：5 秒 + 8 秒，仅浏览器）；视频全屏保留 1006.16 的 2.5 秒快隐藏。
// 本文件复用 M08BrowserContractTests 的 FakeBrowserEngine / makeFixture（同为隔离测试目标），
// 并通过 DEBUG 钩子把普通页时长缩短到 0.4 秒，避免每个用例真实等待 13 秒；
// 视频全屏 2.5 秒用例不注入钩子，按产品真实时长验证。

#if M08_ISOLATED_TESTS
import AppKit
import Foundation
import Testing
@testable import M08Browser

/// 普通页测试用空闲隐藏时长：短到不拖慢隔离检查，又给主线程调度留足余量。
private let fastIdleSeconds: Double = 0.4

@MainActor
private func makeCursorFixture() -> Fixture {
    let fixture = makeFixture()
    fixture.controller.debugSetCursorIdleSeconds(fastIdleSeconds)
    return fixture
}

@MainActor
private func waitUntilCursorVisible(_ controller: BrowserController, _ visible: Bool,
                                    timeout: Duration = .seconds(3)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if controller.presentation().cursor.isVisible == visible { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return controller.presentation().cursor.isVisible == visible
}

// MARK: - 产品时长契约

@Test(.timeLimit(.minutes(1))) @MainActor func idleDurationsMatchProductContract() {
    // 普通网页 13 秒（1006.29 在 5 秒基础上加 8 秒）；视频全屏保留既有 2.5 秒。
    #expect(BrowserCore.cursorIdleSeconds == 13)
    #expect(BrowserCore.fullscreenCursorIdleSeconds == 2.5)
}

// MARK: - 普通页面空闲隐藏

@Test(.timeLimit(.minutes(1))) @MainActor func normalPageCursorHidesWhenInputStops() async {
    let fixture = makeCursorFixture()
    defer { fixture.controller.shutdown() }
    _ = await fixture.controller.handle(.move(.right))
    #expect(fixture.controller.presentation().cursor.isVisible)
    #expect(await waitUntilCursorVisible(fixture.controller, false))
    // 隐藏后不会自己回来（没有输入就没有新活动）。
    try? await Task.sleep(for: .milliseconds(100))
    #expect(!fixture.controller.presentation().cursor.isVisible)
}

@Test(.timeLimit(.minutes(1))) @MainActor func moveAfterIdleStartsFromHiddenPosition() async {
    let fixture = makeCursorFixture()
    defer { fixture.controller.shutdown() }
    let viewport = CGSize(width: 800, height: 600)
    fixture.controller.setViewportSize(viewport)
    _ = await fixture.controller.handle(.move(.right))
    _ = await fixture.controller.handle(.move(.down))
    let hiddenPosition = fixture.controller.presentation().cursor.position
    #expect(await waitUntilCursorVisible(fixture.controller, false))
    // 空闲隐藏只停止绘制：位置不变，再次按方向键从隐藏位置继续。
    #expect(fixture.controller.presentation().cursor.position == hiddenPosition)
    _ = await fixture.controller.handle(.move(.right))
    let step = MTBrowserGeometry.delta(.right, step: MTBrowserSettings().cursorStepPoints)
    let expected = MTBrowserGeometry.clampCursor(
        CGPoint(x: hiddenPosition.x + step.dx, y: hiddenPosition.y + step.dy), viewport: viewport)
    #expect(fixture.controller.presentation().cursor.position == expected)
    #expect(fixture.controller.presentation().cursor.position != CGPoint(x: viewport.width / 2, y: viewport.height / 2))
}

@Test(.timeLimit(.minutes(1))) @MainActor func joystickAfterIdleStartsFromHiddenPosition() async {
    let fixture = makeCursorFixture()
    defer { fixture.controller.shutdown() }
    fixture.controller.setViewportSize(CGSize(width: 800, height: 600))
    fixture.controller.advanceCursor(dx: 50, dy: 0)
    let hiddenPosition = fixture.controller.presentation().cursor.position
    fixture.controller.cursorSteeringStopped()
    #expect(await waitUntilCursorVisible(fixture.controller, false))
    fixture.controller.advanceCursor(dx: 20, dy: 0)
    #expect(fixture.controller.presentation().cursor.position == CGPoint(x: hiddenPosition.x + 20, y: hiddenPosition.y))
    #expect(fixture.controller.presentation().cursor.position != CGPoint(x: 420, y: 300))
}

@Test(.timeLimit(.minutes(1))) @MainActor func joystickCursorHidesWhenSteeringStops() async {
    let fixture = makeCursorFixture()
    defer { fixture.controller.shutdown() }
    fixture.controller.advanceCursor(dx: 24, dy: 0)
    #expect(fixture.controller.presentation().cursor.isVisible)
    // 摇杆停止后从最后一帧活动起算空闲隐藏。
    fixture.controller.cursorSteeringStopped()
    #expect(await waitUntilCursorVisible(fixture.controller, false))
}

@Test(.timeLimit(.minutes(1))) @MainActor func pageStateChangesDoNotRefreshIdleTimer() async {
    let fixture = makeCursorFixture()
    defer { fixture.controller.shutdown() }
    _ = await fixture.controller.handle(.move(.right))
    // 页面事件/状态广播不是用户活动：持续上报也不能把光标“续命”到永不隐藏。
    let deadline = ContinuousClock.now + .seconds(2)
    while ContinuousClock.now < deadline, fixture.controller.presentation().cursor.isVisible {
        fixture.engine.emit(.titleChanged("页面标题更新"))
        try? await Task.sleep(for: .milliseconds(40))
    }
    #expect(!fixture.controller.presentation().cursor.isVisible)
}

// MARK: - 输入重新显示并重新计时

@Test(.timeLimit(.minutes(1))) @MainActor func nextMoveAfterIdleShowsCursorAndRestartsCountdown() async {
    let fixture = makeCursorFixture()
    defer { fixture.controller.shutdown() }
    _ = await fixture.controller.handle(.move(.right))
    #expect(await waitUntilCursorVisible(fixture.controller, false))
    _ = await fixture.controller.handle(.move(.down))
    // 方向键是真实输入：立即显示，并从这一刻重新计时。
    #expect(fixture.controller.presentation().cursor.isVisible)
    #expect(await waitUntilCursorVisible(fixture.controller, false))
}

@Test(.timeLimit(.minutes(1))) @MainActor func focusJumpAfterIdleShowsCursorAtTarget() async {
    let fixture = makeCursorFixture()
    defer { fixture.controller.shutdown() }
    _ = await fixture.controller.handle(.move(.right))
    #expect(await waitUntilCursorVisible(fixture.controller, false))
    fixture.engine.evaluateResults = [("window.__mtFocusNode", #"{"hit":true,"x":120,"y":80}"#)]
    let outcome = await fixture.controller.handle(.focus(.right))
    #expect(outcome == .focusMoved)
    #expect(fixture.controller.presentation().cursor.isVisible)
    #expect(fixture.controller.presentation().cursor.position == CGPoint(x: 120, y: 80))
    #expect(await waitUntilCursorVisible(fixture.controller, false))
}

@Test(.timeLimit(.minutes(1))) @MainActor func buttonPressRefreshesIdleCountdown() async {
    let fixture = makeCursorFixture()
    defer { fixture.controller.shutdown() }
    _ = await fixture.controller.handle(.move(.right))
    #expect(fixture.controller.presentation().cursor.isVisible)
    // Wait most of the 0.4 s window, then press a button without moving the cursor.
    try? await Task.sleep(for: .milliseconds(220))
    _ = await fixture.controller.handle(.triggerPage(.down))
    // 0.22 s after the button press the refreshed window must still be open.
    try? await Task.sleep(for: .milliseconds(220))
    #expect(fixture.controller.presentation().cursor.isVisible, "any gamepad press must refresh the idle countdown")
    #expect(await waitUntilCursorVisible(fixture.controller, false))
}

@Test(.timeLimit(.minutes(1))) @MainActor func backButtonAlsoRefreshesIdleCountdown() async {
    let fixture = makeCursorFixture()
    defer { fixture.controller.shutdown() }
    _ = await fixture.controller.handle(.move(.right))
    #expect(fixture.controller.presentation().cursor.isVisible)
    try? await Task.sleep(for: .milliseconds(220))
    _ = await fixture.controller.handle(.back)
    try? await Task.sleep(for: .milliseconds(220))
    #expect(fixture.controller.presentation().cursor.isVisible)
    #expect(await waitUntilCursorVisible(fixture.controller, false))
}

@Test(.timeLimit(.minutes(1))) @MainActor func confirmAfterIdleClicksOnceAtRetainedPosition() async {
    let fixture = makeCursorFixture()
    defer { fixture.controller.shutdown() }
    _ = await fixture.controller.handle(.move(.right))
    #expect(await waitUntilCursorVisible(fixture.controller, false))
    let position = fixture.controller.presentation().cursor.position
    fixture.engine.evaluateResults = [(BrowserScripts.controllerClickMarker, "button")]
    #expect(await fixture.controller.handle(.confirm) == .clicked)
    #expect(fixture.controller.presentation().cursor.position == position)
    #expect(fixture.engine.evaluated.filter { $0.contains(BrowserScripts.controllerClickMarker) }.count == 1)
    #expect(fixture.controller.presentation().cursor.isVisible)
}

// MARK: - 返回/会话不唤醒也不误隐藏

@Test(.timeLimit(.minutes(1))) @MainActor func backKeyDoesNotRevealHiddenCursor() async {
    let fixture = makeCursorFixture()
    defer { fixture.controller.shutdown() }
    fixture.engine.canGoBack = true
    _ = await fixture.controller.handle(.move(.right))
    #expect(await waitUntilCursorVisible(fixture.controller, false))
    #expect(await fixture.controller.handle(.back) == .wentBackPage)
    try? await Task.sleep(for: .milliseconds(60))
    #expect(!fixture.controller.presentation().cursor.isVisible)
}

@Test(.timeLimit(.minutes(1))) @MainActor func textInputSessionPausesIdleHiding() async {
    let fixture = makeCursorFixture()
    defer { fixture.controller.shutdown() }
    _ = await fixture.controller.handle(.move(.right))
    #expect(fixture.controller.presentation().cursor.isVisible)
    fixture.engine.postBridge(#"{"type":"focus","active":true,"tag":"input","inputType":"text","label":"搜索"}"#)
    #expect(fixture.controller.presentation().textFieldFocused)
    // 输入会话接管后取消倒计时：超过普通页空闲时长仍保持可见。
    try? await Task.sleep(for: .milliseconds(900))
    #expect(fixture.controller.presentation().cursor.isVisible)
}

@Test(.timeLimit(.minutes(1))) @MainActor func standbyCancelsIdleHiding() async {
    let fixture = makeCursorFixture()
    defer { fixture.controller.shutdown() }
    _ = await fixture.controller.handle(.move(.right))
    fixture.controller.setStandby(true)
    // 待机时取消倒计时，不因隐藏窗口后台计时改动光标状态。
    try? await Task.sleep(for: .milliseconds(700))
    #expect(fixture.controller.presentation().cursor.isVisible)
}

// MARK: - 视频全屏保留 2.5 秒

@Test(.timeLimit(.minutes(1))) @MainActor func videoFullscreenStillHidesAfterTwoPointFiveSeconds() async {
    let fixture = makeFixture() // 不注入短钩子：视频全屏按产品真实 2.5 秒验证。
    defer { fixture.controller.shutdown() }
    _ = await fixture.controller.handle(.confirm)
    #expect(fixture.controller.presentation().cursor.isVisible)
    let started = ContinuousClock.now
    fixture.engine.postBridge(#"{"type":"fullscreen","active":true}"#)
    #expect(fixture.controller.presentation().isVideoFullscreen)
    // 2.5 秒快隐藏仍然保留：从全屏开始计时的隐藏不能早于约 2 秒发生。
    #expect(await waitUntilCursorVisible(fixture.controller, false, timeout: .seconds(4)))
    #expect(started.duration(to: .now) >= .milliseconds(2000))
    // 退出全屏后回到普通页：可见光标保持可见，B 键不会把它藏起来。
    _ = await fixture.controller.handle(.move(.right))
    #expect(fixture.controller.presentation().cursor.isVisible)
    #expect(await fixture.controller.handle(.back) == .fullscreenExited)
    #expect(fixture.controller.presentation().cursor.isVisible)
}

@Test(.timeLimit(.minutes(1))) @MainActor func leavingFullscreenDoesNotRevealHiddenCursor() async {
    let fixture = makeFixture()
    defer { fixture.controller.shutdown() }
    fixture.engine.postBridge(#"{"type":"fullscreen","active":true}"#)
    #expect(!fixture.controller.presentation().cursor.isVisible)
    // 隐藏光标时按 B 只退出全屏，不显示光标（返回语义不变）。
    #expect(await fixture.controller.handle(.back) == .fullscreenExited)
    #expect(!fixture.controller.presentation().cursor.isVisible)
}

#endif
