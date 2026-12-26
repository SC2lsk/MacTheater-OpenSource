// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserLocation.swift · 责任: 地址解析、搜索地址构造与首页选择

import AppKit
import CoreGraphics
import Foundation

/// 地址与搜索输入解析。纯函数，无网络访问。
enum MTBrowserLocation {
    /// 把用户输入解析为要打开的地址。
    ///
    /// - Parameters:
    ///   - input: 搜索框文本，可以是网址、域名或搜索词。
    ///   - searchTemplate: 含 `{query}` 占位符的搜索地址模板。
    /// - Returns: 可打开的 http/https 地址；空输入返回 `nil`。
    /// - Throws: 无。
    /// - Note: 纯计算。带 http/https 方案的原样保留；像域名的补 `https://`；其余走搜索模板。
    static func resolve(_ input: String, searchTemplate: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = parseAbsolute(trimmed) { return url }
        if looksLikeHost(trimmed), let url = URL(string: "https://" + trimmed) { return url }
        return searchURL(query: trimmed, template: searchTemplate)
    }

    /// 按模板构造搜索地址。
    ///
    /// - Parameters:
    ///   - query: 搜索词（可含中文）。
    ///   - template: 含 `{query}` 的模板；没有占位符时追加查询串。
    /// - Returns: 搜索地址；模板非法时回退到默认搜索。
    /// - Throws: 无。
    /// - Note: 纯计算；查询词做百分号编码，中文内容不进入日志。
    static func searchURL(query: String, template: String) -> URL? {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let effective = template.contains("{query}") ? template.replacingOccurrences(of: "{query}", with: encoded)
            : template + encoded
        if let url = URL(string: effective), isWebScheme(url) { return url }
        return URL(string: "https://www.bing.com/search?q=" + encoded)
    }

    /// 校验是否为浏览器允许的顶层地址方案。
    ///
    /// - Parameter url: 待校验地址。
    /// - Returns: `http`/`https`/`about` 为 `true`。
    /// - Throws: 无。
    /// - Note: `javascript`、`file` 与外部应用协议一律拒绝，避免把网页变成提权入口。
    static func isAllowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        switch scheme {
        case "http", "https": return url.host?.isEmpty == false
        case "about": return url.absoluteString.lowercased().hasPrefix("about:")
        default: return false
        }
    }

    /// 是否为可记录到最近访问的网页地址。
    ///
    /// - Parameter url: 待判断地址。
    /// - Returns: 仅 http/https 为 `true`。
    /// - Throws: 无。
    /// - Note: 内建首页与 about 页面不写最近访问。
    static func isRecordable(_ url: URL) -> Bool { isWebScheme(url) }

    private static func isWebScheme(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "http" || scheme == "https") && url.host?.isEmpty == false
    }

    private static func parseAbsolute(_ text: String) -> URL? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return nil }
        guard scheme == "http" || scheme == "https" else { return nil }
        guard isAllowed(url) else { return nil }
        return url
    }

    private static func looksLikeHost(_ text: String) -> Bool {
        guard !text.contains(where: { $0.isWhitespace }) else { return false }
        guard let dot = text.firstIndex(of: ".") else { return false }
        let host = String(text[..<dot])
        guard !host.isEmpty, !text.hasPrefix("."), !text.hasSuffix(".") else { return false }
        let tld = String(text[text.index(after: dot)...]).prefix(while: { $0 != "/" && $0 != ":" })
        guard tld.count >= 2 else { return false }
        return true
    }
}

/// 首页选择：配置的 `m08.browser.homeUrl` 为 `about:blank`/空时使用内建大字号首页。
enum MTBrowserHome {
    /// 规整配置字符串：去空白，空串返回 `nil`。
    ///
    /// - Parameter value: 原始配置值。
    /// - Returns: 去空白后的非空字符串，或 `nil`。
    /// - Throws: 无。
    /// - Note: 纯计算。
    static func normalizedString(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 解析配置的首页地址。
    ///
    /// - Parameter settings: 已规整的设置。
    /// - Returns: 可打开的首页地址；`nil` 表示使用内建首页。
    /// - Throws: 无。
    /// - Note: 非法或非 http(s) 配置回退为内建首页，不让坏配置造成白屏。
    static func configuredURL(_ settings: MTBrowserSettings) -> URL? {
        guard let text = normalizedString(settings.homeURLString) else { return nil }
        if text.lowercased().hasPrefix("about:") { return nil }
        guard let url = URL(string: text), MTBrowserLocation.isAllowed(url) else { return nil }
        return url
    }
}

/// 虚拟光标的坐标换算与边界处理。纯函数，便于独立验证。
enum MTBrowserGeometry {
    /// 把光标所在的视图点换算为网页 CSS 像素坐标（elementFromPoint 使用）。
    ///
    /// - Parameters:
    ///   - point: 光标在网页视图内的点，原点左上角。
    ///   - zoomFactor: `WKWebView.pageZoom`，1.0 表示 100%。
    /// - Returns: 网页视口 CSS 坐标，负值向上取整为 0。
    /// - Throws: 无。
    /// - Note: 页面缩放后 CSS 视口变小，必须除以缩放系数，否则点击位置偏移。
    static func validZoom(_ factor: CGFloat) -> CGFloat { factor.isFinite && factor > 0 ? factor : 1 }

    static func cssPoint(viewPoint: CGPoint, zoomFactor: CGFloat) -> CGPoint {
        let factor = validZoom(zoomFactor)
        return CGPoint(x: max(0, viewPoint.x / factor), y: max(0, viewPoint.y / factor))
    }

    /// Convert at the AppKit boundary only. Internal cursor points are measured from the
    /// WebView's upper-left corner, not the window, display backing, or SwiftUI host.
    @MainActor static func localPoint(_ viewportPoint: CGPoint, in view: NSView) -> CGPoint {
        let b = view.bounds
        return CGPoint(x: b.minX + viewportPoint.x,
                       y: view.isFlipped ? b.minY + viewportPoint.y : b.maxY - viewportPoint.y)
    }

    @MainActor static func viewportPoint(_ localPoint: CGPoint, in view: NSView) -> CGPoint {
        let b = view.bounds
        return CGPoint(x: localPoint.x - b.minX,
                       y: view.isFlipped ? localPoint.y - b.minY : b.maxY - localPoint.y)
    }

    /// Radial dead zone and a progressive speed curve; diagonals do not get a speed bonus.
    static func stickVelocity(x: Double, y: Double) -> CGVector {
        guard x.isFinite, y.isFinite else { return .zero }
        let x = min(1, max(-1, x)), y = min(1, max(-1, y))
        let magnitude = hypot(x, y), deadZone = 0.16
        guard magnitude > deadZone else { return .zero }
        let amount = (min(1, magnitude) - deadZone) / (1 - deadZone)
        let speed = 950 * (0.30 * amount + 0.70 * amount * amount)
        return CGVector(dx: x / magnitude * speed, dy: -y / magnitude * speed)
    }

    /// 按方向计算一步位移。
    ///
    /// - Parameters:
    ///   - direction: 移动方向。
    ///   - step: 每步点数。
    /// - Returns: 位移向量，y 轴向下为正。
    /// - Throws: 无。
    /// - Note: 纯计算。
    static func delta(_ direction: MTBrowserDirection, step: CGFloat) -> CGVector {
        switch direction {
        case .up: return CGVector(dx: 0, dy: -step)
        case .down: return CGVector(dx: 0, dy: step)
        case .left: return CGVector(dx: -step, dy: 0)
        case .right: return CGVector(dx: step, dy: 0)
        }
    }

    /// Clamp the click hotspot, not the decorative ring. Keep it just inside the right/bottom
    /// edges, which are exclusive for both AppKit hit tests and DOM elementFromPoint.
    static func clampCursor(_ point: CGPoint, viewport: CGSize) -> CGPoint {
        let insetX = min(0.5, viewport.width / 2)
        let insetY = min(0.5, viewport.height / 2)
        return CGPoint(x: min(max(point.x, insetX), viewport.width - insetX),
                       y: min(max(point.y, insetY), viewport.height - insetY))
    }

    /// 光标到视口边缘小于阈值时，给出自动滚动的方向。
    ///
    /// - Parameters:
    ///   - point: 光标位置（视图点）。
    ///   - viewport: 网页视图尺寸。
    ///   - margin: 边缘触发距离。
    /// - Returns: 需要滚动时返回方向，否则 `nil`。
    /// - Throws: 无。
    /// - Note: 纯计算；实际滚动由页面脚本执行。
    static func edgeScrollDirection(_ point: CGPoint, viewport: CGSize, margin: CGFloat) -> MTBrowserDirection? {
        if point.x <= margin { return .left }
        if point.x >= viewport.width - margin { return .right }
        if point.y <= margin { return .up }
        if point.y >= viewport.height - margin { return .down }
        return nil
    }
}
