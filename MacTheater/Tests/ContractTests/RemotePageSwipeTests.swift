// SPDX-License-Identifier: GPL-3.0-or-later
// 1.3.7 手机水平滑动：新增 action 白名单/编解码 + RemotePageBridge 会话绑定行为。
import CoreKit
import Foundation
import M14Ops
import SwiftUI
import Testing

@testable import M13Shell

// MARK: - action 白名单与编解码

/// 1.3.7：新增 pageNext/pagePrev/browserBack/browserForward 进入 action 白名单；校验/编码形状不变。
@Test func remoteSwipeActionsAreAcceptedByWhitelist() throws {
    for action in ["pageNext", "pagePrev", "browserBack", "browserForward"] {
        let command = CinemaRemoteCommand.action(action)
        let encoded = try JSONEncoder().encode(command)
        let decoded = try JSONDecoder().decode(CinemaRemoteCommand.self, from: encoded)
        #expect(decoded == command)
        #expect(try decoded.validated() == command)
        // 水平滑动是离散动作（240 次/分钟档），不属于连续档。
        #expect(!command.isContinuous)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["type"] as? String == "action")
        #expect(object["action"] as? String == action)
        // 原始 JSON 线格式（页面发送形状）。
        let raw = Data(#"{"type":"action","action":"\#(action)","requestID":"sw-1"}"#.utf8)
        let wire = try JSONDecoder().decode(CinemaRemoteCommand.self, from: raw)
        #expect(wire == command)
        #expect(try wire.validated() == wire)
    }
    // 白名单仍拒绝任意未注册 action（没有放宽成任意字符串）。
    #expect(throws: CinemaRemoteError.self) { try CinemaRemoteCommand.action("pageNext2").validated() }
    #expect(throws: CinemaRemoteError.self) { try CinemaRemoteCommand.action("browserReload").validated() }
}

// MARK: - RemotePageBridge：首页翻页

/// 2 个固定网站 + 5 个内置卡片 = 7 项 → 首页 2 页（每页 6 格）；`productionHome` 才允许翻页。
@MainActor
private func makeHomePagingSession() throws -> ShellPageSession {
    let links = CinemaWebLinks(fileURL: nil)
    try links.setPinned(true, url: URL(string: "https://a.example/")!, title: "站点 A")
    try links.setPinned(true, url: URL(string: "https://b.example/")!, title: "站点 B")
    let session = ShellPageSession(webLinks: links) { _ in nil }
    session.openNAS = {}
    return session
}

/// 1.3.7：首页左右滑 → pageNext/pagePrev（stepPage）；到边界静默已消费返回 true，不弹错。
@Test @MainActor func remotePageBridgeStepsHomePagesAndConsumesBoundariesSilently() throws {
    let session = try makeHomePagingSession()
    let bridge = RemotePageBridge()
    bridge.bind(to: session)
    #expect(session.homePageCount == 2)
    #expect(session.homePage == 0)

    // 右滑 → pagePrev → stepPage(false)：已在第一页 → 静默已消费（返回 true），不弹错。
    #expect(bridge.stepPage?(false) == true)
    #expect(session.homePage == 0)
    // 左滑 → pageNext → stepPage(true)：下一页。
    #expect(bridge.stepPage?(true) == true)
    #expect(session.homePage == 1)
    // 最后一页再左滑：到边界仍返回 true（已消费），页面不变。
    #expect(bridge.stepPage?(true) == true)
    #expect(session.homePage == 1)
    #expect(bridge.stepPage?(false) == true)
    #expect(session.homePage == 0)
}

/// 1.3.7：手机端 route 只有 browser/player/home/files；连接手机等无翻页语义的覆盖页静默消费返回 true；
/// 非浏览器路由时 browserHistory 返回 false。
@Test @MainActor func remotePageBridgeConsumesSwipeSilentlyOnPagesWithoutPaging() throws {
    let session = ShellPageSession(webLinks: CinemaWebLinks(fileURL: nil)) { _ in nil }
    session.makePhonePage = { _ in AnyView(EmptyView()) }
    let bridge = RemotePageBridge()
    bridge.bind(to: session)
    session.showPhonePage()
    #expect(session.phone != nil)
    #expect(!session.showingHome)
    // 无翻页语义的覆盖页：静默已消费，避免手机回 ack false 弹「操作失败」。
    #expect(bridge.stepPage?(true) == true)
    #expect(bridge.stepPage?(false) == true)
    // 非浏览器路由：历史动作不消费。
    #expect(bridge.browserHistory?(true) == false)
    #expect(bridge.browserHistory?(false) == false)
    // 关闭覆盖页回到首页后恢复翻页语义（仍按已消费处理）。
    session.closePhone()
    #expect(session.showingHome)
    #expect(bridge.stepPage?(true) == true)
}

// MARK: - RemotePageBridge：浏览器历史

/// 1.3.7：浏览器路由下左滑 → browserForward(true)，右滑 → browserBack(false)，异步调用
/// `browser.command(.forward/.back)`；浏览器路由不响应 pageNext/pagePrev；离开浏览器后返回 false。
@Test @MainActor func remotePageBridgeDrivesBrowserHistoryAndRejectsPagingOnBrowserRoute() async throws {
    let session = ShellPageSession(webLinks: CinemaWebLinks(fileURL: nil)) { _ in nil }
    var exitBrowser: (@MainActor () -> Void)?
    var commands: [MTBrowserCommand] = []
    session.makeBrowser = { _, onExit in
        exitBrowser = onExit
        return MTBrowserPage(view: AnyView(EmptyView()), handle: { _ in false },
                             command: { command in commands.append(command) }, shutdown: {})
    }
    let bridge = RemotePageBridge()
    bridge.bind(to: session)
    #expect(session.browser == nil)
    #expect(bridge.browserHistory?(true) == false)

    session.activateHome(1) // 首页第 2 格 = 内置浏览器
    #expect(session.browser != nil)
    // 浏览器路由：翻页动作不消费；历史动作已消费并异步下发。
    #expect(bridge.stepPage?(true) == false)
    #expect(bridge.stepPage?(false) == false)
    #expect(bridge.browserHistory?(true) == true)
    #expect(bridge.browserHistory?(false) == true)
    let deadline = ContinuousClock.now + .seconds(3)
    while commands.count < 2, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    #expect(commands == [.forward, .back])

    // 离开浏览器后历史动作不再消费。
    exitBrowser?()
    #expect(session.browser == nil)
    #expect(bridge.browserHistory?(true) == false)
    #expect(bridge.browserHistory?(false) == false)
}

// MARK: - RemotePageBridge：覆盖页面时拒绝

/// 1.3.7：快捷菜单/设置/退出等覆盖页面（`coversPage`）时，翻页与浏览器历史都不消费；退出覆盖后恢复。
@Test @MainActor func remotePageBridgeRespectsCoveringWorkspacePages() throws {
    let session = try makeHomePagingSession()
    let settings = T18ShellModel(defaults: nil)
    let workspace = CinemaWorkspace(settings: settings, exit: T19ExitFlow {})
    session.installWorkspace(workspace)
    let bridge = RemotePageBridge()
    bridge.bind(to: session)

    // 设置页覆盖：首页翻页与浏览器历史都不消费。
    settings.openSettings()
    #expect(workspace.coversPage)
    #expect(bridge.stepPage?(true) == false)
    #expect(bridge.stepPage?(false) == false)
    #expect(bridge.browserHistory?(true) == false)
    #expect(bridge.browserHistory?(false) == false)

    // 退出设置页：覆盖解除，首页翻页恢复。
    _ = settings.handle(.back)
    #expect(!workspace.coversPage)
    #expect(bridge.stepPage?(true) == true)
    #expect(session.homePage == 1)
    #expect(bridge.stepPage?(false) == true)
    #expect(session.homePage == 0)

    // 浏览器路由 + 设置覆盖：历史动作不消费；退出覆盖后恢复。
    session.makeBrowser = { _, _ in
        MTBrowserPage(view: AnyView(EmptyView()), handle: { _ in false }, shutdown: {})
    }
    session.activateHome(1)
    #expect(session.browser != nil)
    settings.openSettings()
    #expect(workspace.coversPage)
    #expect(bridge.browserHistory?(true) == false)
    _ = settings.handle(.back)
    #expect(!workspace.coversPage)
    #expect(bridge.browserHistory?(true) == true)
}
