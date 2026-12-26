// SPDX-License-Identifier: GPL-3.0-or-later
//
// M08 · 1006.27: B 站顶栏「动态」小窗的游戏手柄交互回归。
//
// 覆盖三个用户可见问题：
// 1. 摇杆停在小窗入口（悬停）必须打开小窗（合成 hover 链路在真实 WKWebView 上送达页面）；
// 2. 一次 A 键必须打开小窗内的卡片，不需要连按；
// 3. 站点在按下与打开之间追加跟踪参数（spm_id_from）时仍按同一次可信点击放行。
#if M08_ISOLATED_TESTS && M08_HEADLESS_WEBKIT
import AppKit
import Foundation
import Testing
import WebKit
@testable import M08Browser

private func dynamicPopoverFixtureHTML(cardHref: String, openHref: String) -> String {
    """
    <!doctype html><title>dynamic-popover-fixture</title>
    <style>body{margin:0;background:#111}
    .right-entry__item-trigger{position:absolute;left:1000px;top:20px;display:block;width:40px;height:40px;background:#333;color:#fff}
    .dynamic-panel-popover{position:absolute;left:860px;top:80px;width:360px;height:320px;background:#222}
    .dyn-card{position:absolute;left:12px;top:12px;display:block;width:300px;height:90px;background:#444;color:#fff}
    </style>
    <div class="dynamic-entry"><div class="v-popover-wrap right-entry__item">
    <a class="right-entry__item-trigger" href="//t.bilibili.com/" target="_blank">动态</a></div></div>
    <script>
    window.__popoverOpened = 0;
    window.__popoverClosed = 0;
    const trigger = document.querySelector('.right-entry__item-trigger');
    trigger.addEventListener('mouseenter', () => {
      if (document.querySelector('.dynamic-panel-popover')) return;
      window.__popoverOpened += 1;
      const panel = document.createElement('div');
      panel.className = 'dynamic-panel-popover';
      panel.innerHTML = '<a id="dyn-card" class="dyn-card" href="' + \(BrowserScripts.jsString(cardHref)) + '" target="_blank">card</a>';
      panel.querySelector('#dyn-card').addEventListener('click', event => {
        event.preventDefault();
        window.open(\(BrowserScripts.jsString(openHref)), '_blank');
      });
      document.body.appendChild(panel);
    });
    trigger.addEventListener('mouseleave', () => { window.__popoverClosed += 1; });
    </script>
    """
}

@MainActor
private func runDynamicPopoverPress(cardHref: String, openHref: String,
                                   expectedPathPrefix: String) async throws {
    _ = NSApplication.shared
    let engine = WKWebEngine(websiteDataStore: .nonPersistent())
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    let size = CGSize(width: 1280, height: 800)
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = engine.view
    window.setFrameOrigin(NSPoint(x: -3000, y: -2000))
    window.orderBack(nil)
    WKWebEngine.debugPermitInactiveNativeClick = true
    defer {
        WKWebEngine.debugPermitInactiveNativeClick = false
        controller.shutdown()
        window.close()
    }
    controller.setViewportSize(size)
    let base = URL(string: "https://www.bilibili.com/")!
    engine.loadHTML(dynamicPopoverFixtureHTML(cardHref: cardHref, openHref: openHref), baseURL: base)
    let deadline = ContinuousClock.now + .seconds(10)
    var loaded = false
    while ContinuousClock.now < deadline {
        if engine.currentTitle == "dynamic-popover-fixture", !engine.isLoading, engine.currentURL == base {
            loaded = true
            break
        }
        try? await Task.sleep(for: .milliseconds(30))
    }
    try #require(loaded)
    try #require(engine.currentURL == base)

    // 1) Hover the header entry: the page's mouseenter handler must open the popover.
    controller.hover(at: CGPoint(x: 1020, y: 40))
    let openedDeadline = ContinuousClock.now + .seconds(5)
    var opened = false
    while ContinuousClock.now < openedDeadline {
        if (try? await engine.evaluate("String(window.__popoverOpened)")) == "1",
           (try? await engine.evaluate("String(!!document.querySelector('.dynamic-panel-popover'))")) == "true" {
            opened = true
            break
        }
        try? await Task.sleep(for: .milliseconds(40))
    }
    #expect(opened, "悬停必须打开动态小窗")

    // 2) Move onto the card inside the popover, then press A once.
    controller.hover(at: CGPoint(x: 1020, y: 130))
    try? await Task.sleep(for: .milliseconds(150))
    controller.debugSetCursor(position: CGPoint(x: 1020, y: 130), visible: true)
    #expect(await controller.handle(.confirm) == .clicked)

    let navDeadline = ContinuousClock.now + .seconds(8)
    var navigated = false
    while ContinuousClock.now < navDeadline {
        if engine.currentURL?.path.hasPrefix(expectedPathPrefix) == true { navigated = true; break }
        try? await Task.sleep(for: .milliseconds(80))
    }
    #expect(navigated, "一次 A 键必须打开小窗里的卡片；blocked=\(controller.telemetry.popupsBlocked)")
    #expect(controller.telemetry.popupsBlocked == 0)
}

@Test(.timeLimit(.minutes(2))) @MainActor func hoverOpensDynamicPopoverAndOnePressOpensVideoCard() async throws {
    // The site decorates the trustworthy click with an spm tracking parameter.
    try await runDynamicPopoverPress(
        cardHref: "https://www.bilibili.com/video/BV1uKCxz7EpL",
        openHref: "https://www.bilibili.com/video/BV1uKCxz7EpL/?spm_id_from=333.1007.top_right_bar_window_dynamic.content.click",
        expectedPathPrefix: "/video/BV1uKCxz7EpL")
}

@Test(.timeLimit(.minutes(2))) @MainActor func hoverOpensDynamicPopoverAndOnePressOpensSpaceCard() async throws {
    try await runDynamicPopoverPress(
        cardHref: "https://space.bilibili.com/12345678/dynamic",
        openHref: "https://space.bilibili.com/12345678/dynamic?spm_id_from=333.1007.0.0",
        expectedPathPrefix: "/12345678/dynamic")
}
#endif
