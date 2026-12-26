import AppKit
import CoreKit
import Foundation
import Testing
@testable import M08Browser

// 1005：浏览器不再有独立菜单/网站管理面板。
// 顶部「网站管理」按钮与独立面板已删除，菜单键不再打开面板；收藏/网站管理改由 M13 快捷菜单的
// 「网站与收藏」二级菜单通过 CinemaWebLinks 数据 API 完成。原 1003 的断言（左边缘 Dock 已删、
// 面板仍由菜单键开关）随面板一起作废。
@Test @MainActor func cinemaBrowserHasNoStandaloneSitePanelOrMenuKey() async throws {
    _ = NSApplication.shared
    let controller = BrowserController()
    defer { controller.shutdown() }
    let page = BrowserPageContent(controller: controller, textInput: nil,
                                  dockedKeyboard: nil, secureDockedKeyboard: nil,
                                  onExit: {}, keyboardFallback: false, submitOnInsert: true)
    defer { page.detach() }
    // 顶部状态条不再有「网站管理」按钮，页面里也没有任何收藏/管理面板按钮。
    let buttons = BrowserPageContentTestSupport.buttons(in: page)
    #expect(!buttons.contains { $0.title.contains("网站管理") })
    #expect(!buttons.contains { $0.title.contains("收藏") })
    // 菜单键（keyCode 122）不再映射为打开网站管理面板；确认/返回等既有兜底映射保留。
    #expect(BrowserPageContent.fallbackAction(for: try #require(keyEvent(122))) == nil)
    #expect(BrowserPageContent.fallbackAction(for: try #require(keyEvent(36)))
        == BrowserPageContent.FallbackAction.input(.confirm))
    #expect(BrowserPageContent.fallbackAction(for: try #require(keyEvent(53)))
        == BrowserPageContent.FallbackAction.input(.back))
    // 迁移期兼容入口无副作用：不再打开任何面板，输入事件被忽略。
    await controller.toggleSitePanel()
    #expect(await controller.handle(.toggleSitePanel) == .ignored)
}

@MainActor
private enum BrowserPageContentTestSupport {
    static func buttons(in view: NSView) -> [NSButton] {
        var found: [NSButton] = []
        if let button = view as? NSButton { found.append(button) }
        for subview in view.subviews { found += buttons(in: subview) }
        return found
    }
}

@MainActor
private func keyEvent(_ keyCode: UInt16) -> NSEvent? {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                     context: nil, characters: "", charactersIgnoringModifiers: "",
                     isARepeat: false, keyCode: keyCode)
}

// 历史缓存匹配规则保留：1004.1 只清当前网站（含子域）网页缓存的能力仍是迁移期兜底入口。
@Test @MainActor func cinemaSiteCacheClearIsScopedToCurrentSite() async throws {
    #expect(WKWebEngine.cacheRecord("maj-soul.com", belongsTo: "game.maj-soul.com"))
    #expect(WKWebEngine.cacheRecord("maj-soul.com", belongsTo: "maj-soul.com"))
    #expect(WKWebEngine.cacheRecord("Bilibili.com", belongsTo: "www.bilibili.com."))
    #expect(!WKWebEngine.cacheRecord("soul.com", belongsTo: "game.maj-soul.com"))
    #expect(!WKWebEngine.cacheRecord("bilibili.com", belongsTo: "maj-soul.com"))
    #expect(!WKWebEngine.cacheRecord("", belongsTo: "maj-soul.com"))
    _ = NSApplication.shared
    let controller = BrowserController()
    defer { controller.shutdown() }
    // 起始页上没有 http(s) 页面，迁移期兼容入口不可用也不动作。
    #expect(!controller.canClearSiteCache)
    #expect(!(await controller.clearSiteCacheAndReload()))
}

@Test @MainActor func cinemaWebsiteShortcutsPersistIndependently() throws {
    let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".test-artifacts/\(UUID().uuidString)")
    let file = base.appendingPathComponent("links.json")
    let site = try #require(URL(string: "https://example.com/show?q=1"))
    let store = CinemaWebLinks(fileURL: file)
    try store.setFavorite(true, url: site, title: " 示例 ")
    try store.setFavorite(true, url: site, title: "节目")
    try store.setPinned(true, url: site, title: "入口")
    let reload = CinemaWebLinks(fileURL: file)
    #expect(reload.favorites.map(\.title) == ["节目"])
    #expect(reload.pinnedSites.map(\.title) == ["入口"])
    try reload.setFavorite(false, url: site, title: "")
    #expect(reload.favorites.isEmpty)
    #expect(CinemaWebLinks(fileURL: file).pinnedSites.map(\.url) == [site])
    let unsafe = try #require(URL(string: "https://user:secret@example.com/"))
    #expect(throws: CinemaWebLinks.StoreError.self) { try reload.setPinned(true, url: unsafe, title: "") }
    #expect(reload.pinnedSites.map(\.url) == [site])
}

@Test @MainActor func cinemaShortcutAvoidsCreatingStartPageHistory() async throws {
    _ = NSApplication.shared
    let site = try #require(URL(string: "http://127.0.0.1:1/"))
    let controller = BrowserController(config: nil, recentsURL: URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".test-artifacts/\(UUID().uuidString)/recents.json"), initialURL: site)
    defer { controller.shutdown() }
    let original = controller.surfaceView()
    #expect(original != nil)
    #expect(!controller.currentState().canGoBack)
    controller.closePage()
    #expect(controller.surfaceView() !== original)
    #expect(controller.currentState().url == nil)
    #expect(!controller.currentState().canGoBack)
    // 快捷菜单「后退」只走网页历史：没有上一页时什么都不做，也不请求退出浏览器。
    #expect(!controller.goBackInHistory())
}
