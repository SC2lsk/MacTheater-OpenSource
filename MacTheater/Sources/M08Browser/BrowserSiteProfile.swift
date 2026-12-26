// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserSiteProfile.swift · 责任: 专属网站优化档案（匹配规则、动作、持久化、应用/回退）

import ContractKit
import CoreKit
import Foundation

/// 站点匹配规则：主机后缀（含子域）+ 可选路径前缀。
///
/// - Note: 纯值类型。`hosts` 里写 `maj-soul.com` 会匹配 `game.maj-soul.com`；
///   写 `game.maj-soul.com` 只匹配该主机及其子域。
public struct MTBrowserSitePattern: Codable, Sendable, Equatable {
    public var hosts: [String]
    public var pathPrefix: String?

    public init(hosts: [String], pathPrefix: String? = nil) {
        self.hosts = hosts
        self.pathPrefix = pathPrefix
    }

    /// 地址是否命中该规则。
    public func matches(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        let matchedHost = hosts.contains { raw in
            let rule = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !rule.isEmpty else { return false }
            return host == rule || host.hasSuffix("." + rule)
        }
        guard matchedHost else { return false }
        if let prefix = pathPrefix, !prefix.isEmpty, !url.path.hasPrefix(prefix) { return false }
        return true
    }

    /// 规则是否合法（至少一个非空主机）。
    public var isValid: Bool {
        hosts.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

/// 专属网站优化动作。所有字段可选；`nil` 表示不改变该行为。
public struct MTBrowserSiteActions: Codable, Sendable, Equatable {
    /// 进入该站点时自动应用的缩放百分比（25…500）。
    public var zoomPercent: Int?
    /// 进入该站点自动开启/关闭阅读模式。
    public var readingMode: Bool?
    /// 覆盖方向键焦点导航开关；`nil` 跟随全局设置。
    public var focusNavigation: Bool?
    /// 站点级注入样式（document start 起对该站点所有页面生效）。
    public var injectCSS: String?
    /// 站点级注入脚本（document start 起生效；只允许本机可信配置写入）。
    public var injectJS: String?
    /// 用 CSS 强制隐藏的选择器（展开为 `display:none!important`）。
    public var hideSelectors: [String]?
    /// 备注（给配置/插件界面展示，不参与行为）。
    public var notes: String?

    public init(zoomPercent: Int? = nil, readingMode: Bool? = nil, focusNavigation: Bool? = nil,
                injectCSS: String? = nil, injectJS: String? = nil,
                hideSelectors: [String]? = nil, notes: String? = nil) {
        self.zoomPercent = zoomPercent
        self.readingMode = readingMode
        self.focusNavigation = focusNavigation
        self.injectCSS = injectCSS
        self.injectJS = injectJS
        self.hideSelectors = hideSelectors
        self.notes = notes
    }

    /// 是否包含任何会改变页面的动作。
    public var isNoOp: Bool {
        zoomPercent == nil && readingMode == nil && focusNavigation == nil
            && (injectCSS?.isEmpty ?? true) && (injectJS?.isEmpty ?? true)
            && (hideSelectors?.isEmpty ?? true)
    }
}

/// 一份专属网站优化档案。
///
/// - Note: 这是 1005.7 预留的“专属网站优化操作接口”的数据形态：宿主、配置或未来的
///   web 插件都可以注册它；M08 在导航/文档开始时应用，并在设置变化时立即对当前页重放。
public struct MTBrowserSiteProfile: Codable, Sendable, Equatable, Identifiable {
    /// 稳定标识；同 id 后写入者覆盖先写入者。
    public var id: String
    /// 展示名。
    public var name: String
    /// 是否启用。
    public var enabled: Bool
    /// 匹配规则（任一命中即应用）。
    public var patterns: [MTBrowserSitePattern]
    /// 优化动作。
    public var actions: MTBrowserSiteActions
    /// 来源标记：`builtin` / `user` / 插件 id；仅用于展示与调试。
    public var source: String?

    public init(id: String, name: String, enabled: Bool = true,
                patterns: [MTBrowserSitePattern], actions: MTBrowserSiteActions,
                source: String? = nil) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.patterns = patterns
        self.actions = actions
        self.source = source
    }

    /// 地址是否命中（需 enabled）。
    public func matches(_ url: URL) -> Bool {
        guard enabled else { return false }
        return patterns.contains { $0.matches(url) }
    }

    /// 基本合法性：id 非空、规则合法、缩放范围合法、注入体积有上限。
    public func validationError() -> String? {
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty, trimmedID.count <= 80 else { return "id 为空或过长" }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "name 为空" }
        guard patterns.contains(where: \.isValid) else { return "没有合法的站点匹配规则" }
        guard patterns.count <= 32 else { return "匹配规则过多" }
        if let zoom = actions.zoomPercent, !MTBrowserSettings.zoomRange.contains(zoom) { return "zoomPercent 超出 25…500" }
        if let css = actions.injectCSS, css.utf8.count > 256 * 1024 { return "injectCSS 超过 256KB" }
        if let js = actions.injectJS, js.utf8.count > 256 * 1024 { return "injectJS 超过 256KB" }
        if let selectors = actions.hideSelectors {
            guard selectors.count <= 64, selectors.allSatisfy({ !$0.isEmpty && $0.count <= 200 }) else {
                return "hideSelectors 非法"
            }
        }
        return nil
    }
}

/// 专属网站优化档案仓库：内存索引 + `m08.browser.siteProfiles` 配置持久化。
///
/// - Note: 只在主线程使用；写入失败只记日志不回滚内存（下次启动以磁盘为准）。
@MainActor
final class BrowserSiteProfileStore {
    static let configKey = "m08.browser.siteProfiles"
    static let builtInProfiles: [MTBrowserSiteProfile] = [
        MTBrowserSiteProfile(
            id: "builtin.bilibili",
            name: "哔哩哔哩",
            patterns: [MTBrowserSitePattern(hosts: ["bilibili.com"])],
            actions: MTBrowserSiteActions(focusNavigation: true, notes: "方向键焦点跳转在分区页更省力"),
            source: "builtin"),
        MTBrowserSiteProfile(
            id: "builtin.majsoul",
            name: "雀魂",
            patterns: [MTBrowserSitePattern(hosts: ["maj-soul.com"])],
            actions: MTBrowserSiteActions(focusNavigation: false,
                                           injectJS: BrowserScripts.majsoulLoginKeyboardZones,
                                           notes: "Unity 画布页面没有 DOM 焦点，关闭方向键跳转；登录字段点击自动呼出屏幕键盘"),
            source: "builtin"),
    ]

    private let config: (any ConfigClient)?
    private(set) var profiles: [MTBrowserSiteProfile] = []

    init(config: (any ConfigClient)?) {
        self.config = config
        guard let stored: [MTBrowserSiteProfile] = config?.value(Self.configKey,
                                                                 default: [MTBrowserSiteProfile]()),
              !stored.isEmpty else {
            profiles = Self.builtInProfiles
            return
        }
        // 用户档案在前，内置档案只补齐缺失项；命中时用户档案优先于内置档案。
        profiles = Self.mergingBuiltIns(into: stored)
    }

    /// 合并内置档案：用户档案保持原顺序在前，内置档案只补齐同 id 缺失项。
    private static func mergingBuiltIns(into stored: [MTBrowserSiteProfile]) -> [MTBrowserSiteProfile] {
        var result = stored
        for builtin in builtInProfiles where !result.contains(where: { $0.id == builtin.id }) {
            result.append(builtin)
        }
        return result
    }

    /// 当前档案（含内置）。
    var all: [MTBrowserSiteProfile] { profiles }

    /// 当前启用的档案。
    var enabled: [MTBrowserSiteProfile] { profiles.filter(\.enabled) }

    /// 命中地址的启用档案：用户档案优先于内置档案，同一优先级取列表中靠前者。
    func profile(for url: URL?) -> MTBrowserSiteProfile? {
        guard let url else { return nil }
        let matches = enabled.filter { $0.matches(url) }
        return matches.first { $0.source != "builtin" } ?? matches.first
    }

    func profile(id: String) -> MTBrowserSiteProfile? {
        profiles.first { $0.id == id }
    }

    /// 新增或替换档案（同 id 覆盖），并持久化。
    ///
    /// - Returns: 写入后的档案列表。
    /// - Throws: 校验失败或配置写入失败。
    @discardableResult
    func upsert(_ profile: MTBrowserSiteProfile) async throws -> [MTBrowserSiteProfile] {
        if let error = profile.validationError() {
            throw MTError(code: .badRequest, message: "站点优化档案不合法", detail: error)
        }
        var next = profiles
        if let index = next.firstIndex(where: { $0.id == profile.id }) {
            next[index] = profile
        } else {
            next.append(profile)
        }
        try await persist(next)
        profiles = next
        return next
    }

    /// 删除档案（内置档案改为 disabled，避免“删了又回来”）。
    ///
    /// - Returns: 写入后的档案列表。
    /// - Throws: 配置写入失败。
    @discardableResult
    func remove(id: String) async throws -> [MTBrowserSiteProfile] {
        var next = profiles
        if let index = next.firstIndex(where: { $0.id == id }) {
            if next[index].source == "builtin" {
                next[index].enabled = false
            } else {
                next.remove(at: index)
            }
        }
        try await persist(next)
        profiles = next
        return next
    }

    /// 启用/禁用档案。
    @discardableResult
    func setEnabled(_ isEnabled: Bool, id: String) async throws -> [MTBrowserSiteProfile] {
        var next = profiles
        guard let index = next.firstIndex(where: { $0.id == id }) else {
            throw MTError(code: .notFound, message: "站点优化档案不存在", detail: id)
        }
        next[index].enabled = isEnabled
        try await persist(next)
        profiles = next
        return next
    }

    private func persist(_ list: [MTBrowserSiteProfile]) async throws {
        guard let config else { return }
        do {
            try await config.set(Self.configKey, list)
        } catch {
            MTLog.warn("browser.siteProfile.persistFailed", ["reason": "config"])
            throw error
        }
    }
}
