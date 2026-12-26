// SPDX-License-Identifier: GPL-3.0-or-later
//
// M08 · 1006.28：浏览器「禁用 B 键后退」会话内开关。
//
// 行为契约：
// - 只在当前浏览器会话内有效；再次切换开关或重新打开浏览器后恢复。
// - 禁用时 B 不后退网页历史、不退出浏览器；但视频全屏退出与提示确认仍可按 B 安全返回。
// - 快捷菜单的“上一页/下一页”（goBackInHistory/goForwardInHistory）不受该开关影响。
// - 不写任何配置键（不持久化）。
#if M08_ISOLATED_TESTS
import Foundation
import Testing
@testable import M08Browser

@Test(.timeLimit(.minutes(2))) @MainActor func backButtonLockBlocksHistoryAndBrowserExitUntilRestored() async {
    let fixture = makeFixture()
    fixture.engine.canGoBack = true
    #expect(!fixture.controller.isBackButtonDisabled, "new browser session must start with B back enabled")

    #expect(fixture.controller.toggleBackButtonDisabled() == true)
    #expect(fixture.controller.isBackButtonDisabled)
    let locked = await fixture.controller.handle(.back)
    #expect(locked == .ignored)
    #expect(fixture.engine.goBackCount == 0, "locked B must not navigate back")

    // The quick-menu entries keep working independently of the B-button lock.
    #expect(fixture.controller.goBackInHistory())
    #expect(fixture.engine.goBackCount == 1)

    #expect(fixture.controller.toggleBackButtonDisabled() == false)
    #expect(!fixture.controller.isBackButtonDisabled)
    let restored = await fixture.controller.handle(.back)
    #expect(restored == .wentBackPage)
    #expect(fixture.engine.goBackCount == 2)
}

@Test(.timeLimit(.minutes(2))) @MainActor func backButtonLockSuppressesExitWithoutHistory() async {
    let fixture = makeFixture()
    let stream = fixture.controller.events()
    _ = fixture.controller.toggleBackButtonDisabled()
    let locked = await fixture.controller.handle(.back)
    #expect(locked == .ignored, "locked B at the last page must not exit the browser")

    _ = fixture.controller.toggleBackButtonDisabled()
    let restored = await fixture.controller.handle(.back)
    #expect(restored == .exitRequested)
    var events: [MTBrowserEvent] = []
    for await event in stream.prefix(1) { events.append(event) }
    #expect(events == [.exitRequested], "only the restored press emits an exit request")
}

@Test(.timeLimit(.minutes(2))) @MainActor func backButtonLockStillEscapesVideoFullscreen() async {
    let fixture = makeFixture()
    fixture.engine.postBridge(#"{"type":"fullscreen","active":true}"#)
    #expect(fixture.controller.presentation().isVideoFullscreen)
    _ = fixture.controller.toggleBackButtonDisabled()
    let outcome = await fixture.controller.handle(.back)
    #expect(outcome == .fullscreenExited, "fullscreen escape is a safety action, not page history")
}

#endif
