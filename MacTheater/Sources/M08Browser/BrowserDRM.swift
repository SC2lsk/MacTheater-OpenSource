// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserDRM.swift · 责任: DRM 站点识别、网页桥消息解析与降级提示构造

import CoreKit
import Foundation

/// 网页桥消息。原生侧只接受字段白名单，不执行网页传入的任何脚本。
enum MTBrowserBridgeMessage: Sendable, Equatable {
    case drm(reason: String)
    case mediaError(code: String)
    case mediaActivity
    case nativeActivation
    case fullscreen(active: Bool)
    case textFocus(active: Bool, label: String)
    /// 页面发生 JS 脚本错误/未处理 Promise（只含类型，不含内容）。
    case jsError(reason: String)
    case unknown

    /// 解析网页桥上报的 JSON。
    ///
    /// - Parameter raw: `postMessage` 传入的字符串。
    /// - Returns: 已知消息；字段缺失或 JSON 非法时为 `.unknown`。
    /// - Throws: 无。
    /// - Note: 只读解析，消息内容不落日志、不进状态文本。
    static func parse(_ raw: String) -> MTBrowserBridgeMessage {
        guard let data = raw.data(using: .utf8),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return .unknown }
        switch payload.type {
        case "drm": return .drm(reason: payload.reason ?? "")
        case "media-error": return .mediaError(code: payload.code ?? "media-error")
        case "media-activity": return .mediaActivity
        case "native-activation": return .nativeActivation
        case "fullscreen": return .fullscreen(active: payload.active ?? false)
        case "focus":
            // Password focus also yields physical keys, but never forwards its label to the UI.
            let allowed = payload.inputType?.lowercased() != "password"
            return .textFocus(active: payload.active ?? false, label: allowed ? (payload.label ?? "") : "")
        case "js-error":
            return .jsError(reason: payload.reason ?? "error")
        default: return .unknown
        }
    }

    private struct Payload: Decodable {
        var type: String
        var reason: String?
        var code: String?
        var active: Bool?
        var tag: String?
        var inputType: String?
        var label: String?
    }
}

/// DRM 相关策略：已知站点名单、媒体错误映射与提示文案。
enum BrowserDRMPolicy {
    /// 已知使用 Widevine/PlayReady 的视频站点主机后缀。
    ///
    /// - Note: 名单只用于「提前解释为什么不能播放」；即使不在名单，`encrypted` 事件也会触发降级提示。
    static let knownHostSuffixes: [String] = [
        "netflix.com", "disneyplus.com", "hbomax.com", "max.com",
        "primevideo.com", "hulu.com", "peacocktv.com", "paramountplus.com",
        "crunchyroll.com", "spotify.com",
    ]

    /// 判断页面是否属于已知 DRM 站点。
    ///
    /// - Parameter url: 页面地址。
    /// - Returns: 命中时返回主机名，否则 `nil`。
    /// - Throws: 无。
    /// - Note: 按主机后缀匹配，不做网络请求。
    static func knownHost(for url: URL) -> String? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        for suffix in knownHostSuffixes {
            if host == suffix || host.hasSuffix("." + suffix) { return host }
        }
        return nil
    }

    /// 构造已知 DRM 站点提示。
    ///
    /// - Parameter host: 站点主机名。
    /// - Returns: 覆盖层提示。
    /// - Throws: 无。
    /// - Note: 提示在页面加载前就显示，避免用户看到白屏才明白原因。
    static func knownSiteNotice(host: String) -> MTBrowserDRMNotice {
        MTBrowserDRMNotice(reason: .knownSite, host: host,
                           title: BrowserStrings.DRM.knownTitle, detail: BrowserStrings.DRM.knownDetail)
    }

    /// 构造加密媒体提示。
    ///
    /// - Parameter host: 站点主机名。
    /// - Returns: 覆盖层提示。
    /// - Throws: 无。
    /// - Note: 由网页 `encrypted` 事件触发。
    static func encryptedNotice(host: String) -> MTBrowserDRMNotice {
        MTBrowserDRMNotice(reason: .encryptedMedia, host: host,
                           title: BrowserStrings.DRM.encryptedTitle, detail: BrowserStrings.DRM.encryptedDetail)
    }

    /// 把媒体错误码映射为提示。
    ///
    /// - Parameters:
    ///   - code: `play()` 拒绝或媒体错误事件的 `name`。
    ///   - host: 站点主机名。
    /// - Returns: 覆盖层提示；非媒体错误返回 `nil`。
    /// - Throws: 无。
    /// - Note: `NotSupportedError` 通常就是 DRM 或编码不支持；其他错误不打扰用户。
    static func mediaErrorNotice(code: String, host: String) -> MTBrowserDRMNotice? {
        let lower = code.lowercased()
        guard lower.contains("notsupported") || lower.contains("not-supported") else {
            return nil
        }
        return MTBrowserDRMNotice(reason: .unsupportedMedia, host: host,
                                  title: BrowserStrings.DRM.mediaTitle, detail: BrowserStrings.DRM.mediaDetail)
    }

    /// 构造外部链接被拦截时的提示。
    ///
    /// - Parameter host: 目标主机名，可为空。
    /// - Returns: 覆盖层提示。
    /// - Throws: 无。
    /// - Note: 用于 `mailto:`/下载等不能在影院里打开的链接。
    static func unsupportedLinkNotice(host: String) -> MTBrowserDRMNotice {
        MTBrowserDRMNotice(reason: .unsupportedLink, host: host,
                           title: BrowserStrings.DRM.unsupportedLinkTitle,
                           detail: BrowserStrings.DRM.unsupportedLinkDetail)
    }

    /// 解析 DRM 能力探测结果。
    ///
    /// - Parameter result: `drmProbe` 脚本返回的 JSON 字符串。
    /// - Returns: 可用密钥系统名集合；解析失败为空。
    /// - Throws: 无。
    /// - Note: 仅用于日志与自检，不影响页面行为。
    static func supportedKeySystems(from result: Any?) -> Set<String> {
        guard let text = result as? String, let data = text.data(using: .utf8),
              let map = try? JSONDecoder().decode([String: Bool].self, from: data) else { return [] }
        return Set(map.compactMap { $0.value ? $0.key : nil })
    }
}
