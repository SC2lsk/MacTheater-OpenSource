// SPDX-License-Identifier: GPL-3.0-or-later
// 1.3.7 手机滚动：原生滚动视图直接驱动（替代无效的合成滚轮事件）与浏览器 window.scrollBy JS。
import AppKit
import Foundation
import Testing

@testable import M08Browser
@testable import M13Shell

/// 原生界面：RemoteScroll 按落点找到最近的 NSScrollView 并直接移动 clipView（1.3.7 修复合成滚轮无效）。
@MainActor @Test func remoteScrollDrivesNearestNativeScrollView() throws {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 420, height: 320),
                          styleMask: [.titled], backing: .buffered, defer: false)
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 320))
    scroll.hasVerticalScroller = true
    let document = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 2400))
    scroll.documentView = document
    window.contentView = scroll
    window.orderFront(nil)
    scroll.layoutSubtreeIfNeeded()

    let start = scroll.contentView.bounds.origin.y
    // fingerDY 负 = 手指上滑 = 内容向上（向下滚动）；落点在滚动区内。
    RemoteScroll.send(fingerDY: -120, in: window, windowPoint: NSPoint(x: 210, y: 160))
    let afterDown = scroll.contentView.bounds.origin.y
    #expect(afterDown > start + 50, "native scroll down: \(start) -> \(afterDown)")

    // fingerDY 正 = 手指下滑 = 内容向下（向上滚动）。
    RemoteScroll.send(fingerDY: 60, in: window, windowPoint: NSPoint(x: 210, y: 160))
    let afterUp = scroll.contentView.bounds.origin.y
    #expect(afterUp < afterDown - 20, "native scroll up: \(afterDown) -> \(afterUp)")

    // 落点在滚动区外：不改滚动位置。
    let beforeOutside = scroll.contentView.bounds.origin.y
    RemoteScroll.send(fingerDY: -120, in: window, windowPoint: NSPoint(x: 210, y: 500))
    #expect(scroll.contentView.bounds.origin.y == beforeOutside)
    window.orderOut(nil)
}

/// 浏览器：按像素滚动走 window.scrollBy 脚本（WKWebView 不响应 App 内合成滚轮）。
@Test func browserScrollByPixelsScript() {
    #expect(BrowserScripts.scrollByPixels(120) == "window.scrollBy(0, 120);")
    #expect(BrowserScripts.scrollByPixels(-45.5) == "window.scrollBy(0, -45.50);")
}

/// 真实影院 contentView（`FieldHostingView`/`NSHostingView`）是 flipped；`NSView.hitTest` 入参是**父视图
/// 坐标**，直接传自身坐标会上下镜像（O-137-16）。1.3.7：非中心落点必须命中视觉上对应位置的滚动视图，
/// 上下两个 NSScrollView 互不误滚。
@MainActor @Test func remoteScrollHitsFlippedContainerAtNonCenterPoint() throws {
    final class FlippedContainer: NSView { override var isFlipped: Bool { true } }
    final class FlippedDocument: NSView { override var isFlipped: Bool { true } }
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 600),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.orderOut(nil) }
    let content = FlippedContainer(frame: NSRect(x: 0, y: 0, width: 400, height: 600))
    window.contentView = content

    func makeScroll(y: CGFloat) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: y, width: 400, height: 300))
        scroll.hasVerticalScroller = true
        scroll.documentView = FlippedDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 2400))
        content.addSubview(scroll)
        return scroll
    }
    // flipped content 自身坐标：y=0..300 是视觉上半区（top），y=300..600 是视觉下半区（bottom）。
    let top = makeScroll(y: 0)
    let bottom = makeScroll(y: 300)
    window.orderFront(nil)
    content.layoutSubtreeIfNeeded()
    top.layoutSubtreeIfNeeded()
    bottom.layoutSubtreeIfNeeded()
    #expect(content.isFlipped)

    // 窗口基坐标（左下原点）：y=100 在视觉下方 → 应命中 bottom；不得镜像命中 top。
    let topStart = top.contentView.bounds.origin.y
    let bottomStart = bottom.contentView.bounds.origin.y
    RemoteScroll.send(fingerDY: -120, in: window, windowPoint: NSPoint(x: 200, y: 100))
    let bottomAfterLower = bottom.contentView.bounds.origin.y
    #expect(bottomAfterLower > bottomStart + 50,
            "lower non-center point should drive bottom scroll: \(bottomStart) -> \(bottomAfterLower)")
    #expect(top.contentView.bounds.origin.y == topStart,
            "lower point must not move top scroll (mirrored hitTest)")

    // 窗口基坐标 y=500 在视觉上方 → 应命中 top；bottom 保持不变。
    RemoteScroll.send(fingerDY: -80, in: window, windowPoint: NSPoint(x: 200, y: 500))
    let topAfterUpper = top.contentView.bounds.origin.y
    #expect(topAfterUpper > topStart + 30,
            "upper non-center point should drive top scroll: \(topStart) -> \(topAfterUpper)")
    #expect(bottom.contentView.bounds.origin.y == bottomAfterLower,
            "upper point must not move bottom scroll")
}

/// 真实 SwiftUI `ScrollView`/`List` 的 `HostingScrollView` 文档是 flipped：clip `origin.y` 增大 = 向下滚/
/// 内容跟手。1.3.7（O-137-17 方向口径）：fingerDY 负（手指上滑）→ pixels 正 → origin.y 增大；正 → 减小。
@MainActor @Test func remoteScrollFlippedDocumentFollowsFingerDirection() throws {
    final class FlippedDocument: NSView { override var isFlipped: Bool { true } }
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.orderOut(nil) }
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 320))
    scroll.hasVerticalScroller = true
    scroll.documentView = FlippedDocument(frame: NSRect(x: 0, y: 0, width: 420, height: 2400))
    window.contentView = scroll
    window.orderFront(nil)
    scroll.layoutSubtreeIfNeeded()
    #expect(scroll.documentView?.isFlipped == true)

    let start = scroll.contentView.bounds.origin.y
    // 手指上滑（fingerDY 负）→ 内容向上/向下滚动 → flipped 文档 clip origin.y 增大。
    RemoteScroll.send(fingerDY: -120, in: window, windowPoint: NSPoint(x: 210, y: 160))
    let afterDown = scroll.contentView.bounds.origin.y
    #expect(afterDown > start + 50,
            "flipped document: finger up should scroll down: \(start) -> \(afterDown)")

    // 手指下滑（fingerDY 正）→ 内容向下/向上滚动 → origin.y 减小。
    RemoteScroll.send(fingerDY: 60, in: window, windowPoint: NSPoint(x: 210, y: 160))
    let afterUp = scroll.contentView.bounds.origin.y
    #expect(afterUp < afterDown - 20,
            "flipped document: finger down should scroll up: \(afterDown) -> \(afterUp)")
    #expect(afterUp >= 0)
}
