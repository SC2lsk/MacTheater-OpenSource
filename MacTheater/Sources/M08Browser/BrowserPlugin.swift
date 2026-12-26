// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserPlugin.swift · 责任: 未来 web 插件预留接口（清单/能力/生命周期/注册表/站点贡献）

import ContractKit
import CoreKit
import Foundation

/// 插件能力声明。宿主只按声明放行对应操作，未声明能力调用会被拒绝并记审计日志。
public enum MTBrowserPluginCapability: String, Codable, Sendable, CaseIterable {
    /// 注入站点级 CSS（必须同时声明 `sitePatterns`）。
    case siteStyles
    /// 注入站点级 JS（必须同时声明 `sitePatterns`）。
    case siteScripts
    /// 注册专属网站优化档案（`MTBrowserSiteProfile`）。
    case siteProfile
    /// 未来的页面提示/轻量 UI 扩展位（当前只允许写审计日志，不渲染任意 UI）。
    case pageHints
}

/// 插件清单。注册时校验，并作为能力边界的唯一凭据。
public struct MTBrowserPluginManifest: Codable, Sendable, Equatable {
    /// 插件 API 版本；当前只支持 1。
    public var apiVersion: Int
    /// 稳定 id（小写字母/数字/点/横线），同时是数据与配置命名空间。
    public var id: String
    public var name: String
    public var version: String
    public var capabilities: [MTBrowserPluginCapability]
    /// 插件作用的站点范围；样式/脚本只能落在这些站点上。
    public var sitePatterns: [MTBrowserSitePattern]
    public var summary: String?
    public var author: String?

    public init(apiVersion: Int = 1, id: String, name: String, version: String,
                capabilities: [MTBrowserPluginCapability], sitePatterns: [MTBrowserSitePattern],
                summary: String? = nil, author: String? = nil) {
        self.apiVersion = apiVersion
        self.id = id
        self.name = name
        self.version = version
        self.capabilities = capabilities
        self.sitePatterns = sitePatterns
        self.summary = summary
        self.author = author
    }

    /// 清单合法性。
    public func validationError() -> String? {
        guard apiVersion == 1 else { return "不支持的插件 API 版本 \(apiVersion)" }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
        let id = self.id
        guard !id.isEmpty, id.count <= 80,
              id.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              !id.hasPrefix("."), !id.hasSuffix(".") else {
            return "插件 id 非法（仅小写字母/数字/点/横线，≤80）"
        }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 80 else {
            return "插件 name 非法"
        }
        guard !version.isEmpty, version.count <= 40 else { return "插件 version 非法" }
        guard !capabilities.isEmpty else { return "插件没有声明任何能力" }
        if capabilities.contains(where: { $0 == .siteStyles || $0 == .siteScripts }) {
            guard sitePatterns.contains(where: \.isValid) else {
                return "声明样式/脚本能力必须提供合法 sitePatterns"
            }
        }
        guard sitePatterns.count <= 64 else { return "sitePatterns 过多" }
        return nil
    }
}

/// 插件可用的宿主能力。插件只能通过它改浏览器，不能直接接触 WKWebView。
@MainActor
public protocol MTBrowserPluginContext: AnyObject {
    /// 当前插件 id。
    var pluginID: String { get }
    /// 注册/覆盖一份专属网站优化档案（id 会自动加上插件前缀隔离）。
    func registerSiteProfile(_ profile: MTBrowserSiteProfile) throws
    /// 追加站点级样式；只对清单声明过 `sitePatterns` 的站点生效。
    func addStyle(_ css: String) throws
    /// 追加站点级脚本；只对清单声明过 `sitePatterns` 的站点生效。
    func addScript(_ js: String) throws
    /// 写一条审计日志（内容不得包含凭据/页面数据）。
    func note(_ message: String)
}

/// 未来 web 插件的原生侧协议。
///
/// - Note: 1005.7 只做预留：插件由宿主代码注册（不加载外部动态库、不做插件市场）。
///   动态安装/沙箱/签名校验留给后续版本，接口形态在此固定。
@MainActor
public protocol MTBrowserPlugin: AnyObject {
    var manifest: MTBrowserPluginManifest { get }
    /// 注册成功后调用；抛错则注册失败（不影响其它插件）。
    func activate(context: MTBrowserPluginContext) throws
    /// 禁用/卸载时调用；必须幂等。
    func deactivate()
}

/// 插件贡献聚合结果：给核心在加载页面时使用。
struct MTBrowserPluginContributions {
    var profiles: [MTBrowserSiteProfile] = []
    var css: [String] = []
    var js: [String] = []
    var isEmpty: Bool { profiles.isEmpty && css.isEmpty && js.isEmpty }
}

/// 插件注册表：能力校验、错误隔离、启用状态持久化、站点贡献聚合。
///
/// - Note: 持久化只保存“被禁用的插件 id”（`m08.browser.plugins.disabled`）；
///   插件本体仍由宿主运行时注册。这样升级后插件代码消失时不会留下悬空配置。
@MainActor
public final class MTBrowserPluginRegistry {
    static let disabledConfigKey = "m08.browser.plugins.disabled"

    public struct PluginStatus: Sendable, Equatable {
        public var manifest: MTBrowserPluginManifest
        public var enabled: Bool
        public var error: String?
    }

    private struct Record {
        let plugin: MTBrowserPlugin
        var enabled: Bool
        var style: String?
        var script: String?
        var profiles: [MTBrowserSiteProfile] = []
    }

    private let config: (any ConfigClient)?
    private var records: [String: Record] = [:]
    private var disabledIDs: Set<String> = []
    /// 贡献变化（注册/禁用/样式变更）时由核心重新安装文档级脚本。
    var onContributionsChanged: (() -> Void)?

    init(config: (any ConfigClient)?) {
        self.config = config
        if let disabled: [String] = config?.value(Self.disabledConfigKey, default: []) {
            disabledIDs = Set(disabled)
        }
    }

    /// 已注册插件状态（按 id 排序）。
    public var statuses: [PluginStatus] {
        records.values.sorted { $0.plugin.manifest.id < $1.plugin.manifest.id }.map {
            PluginStatus(manifest: $0.plugin.manifest, enabled: $0.enabled, error: nil)
        }
    }

    /// 注册插件（重复 id 会先注销旧实例）。
    ///
    /// - Returns: 实际是否启用。
    /// - Throws: 清单非法时抛出；`activate` 抛错时插件不会留在注册表里。
    @discardableResult
    public func register(_ plugin: MTBrowserPlugin, enabled: Bool = true) throws -> Bool {
        let manifest = plugin.manifest
        if let error = manifest.validationError() {
            MTLog.warn("browser.plugin.rejected", ["reason": "manifest"])
            throw MTError(code: .badRequest, message: "插件清单不合法", detail: error)
        }
        let id = manifest.id
        if let existing = records[id] {
            existing.plugin.deactivate()
            records[id] = nil
        }
        let shouldEnable = enabled && !disabledIDs.contains(id)
        let record = Record(plugin: plugin, enabled: false)
        records[id] = record
        let context = PluginContext(registry: self, manifest: manifest)
        do {
            try plugin.activate(context: context)
        } catch {
            plugin.deactivate()
            records[id] = nil
            MTLog.warn("browser.plugin.activateFailed", ["plugin": id])
            throw MTError(code: .internalError, message: "插件初始化失败", detail: id)
        }
        records[id]?.enabled = shouldEnable
        MTLog.info("browser.plugin.registered", ["plugin": id, "enabled": shouldEnable ? "1" : "0"])
        onContributionsChanged?()
        return shouldEnable
    }

    /// 宿主关闭浏览器时注销全部插件（幂等）。
    func deactivateAll() {
        for record in records.values { record.plugin.deactivate() }
        records.removeAll()
    }

    /// 注销插件。
    public func unregister(id: String) {
        guard let record = records.removeValue(forKey: id) else { return }
        record.plugin.deactivate()
        MTLog.info("browser.plugin.unregistered", ["plugin": id])
        onContributionsChanged?()
    }

    /// 启用/禁用插件；禁用会立即撤销其站点贡献并持久化。
    public func setEnabled(_ isEnabled: Bool, id: String) async throws {
        guard var record = records[id] else {
            throw MTError(code: .notFound, message: "插件不存在", detail: id)
        }
        guard record.enabled != isEnabled else { return }
        record.enabled = isEnabled
        records[id] = record
        if isEnabled {
            disabledIDs.remove(id)
        } else {
            disabledIDs.insert(id)
        }
        if let config {
            do { try await config.set(Self.disabledConfigKey, Array(disabledIDs).sorted()) }
            catch { MTLog.warn("browser.plugin.persistFailed", ["plugin": id]) }
        }
        MTLog.info("browser.plugin.toggled", ["plugin": id, "enabled": isEnabled ? "1" : "0"])
        onContributionsChanged?()
    }

    /// 某插件是否启用。
    public func isEnabled(id: String) -> Bool { records[id]?.enabled == true }

    // MARK: - 站点贡献（核心加载页面时读取）

    /// 聚合某地址的插件贡献（档案/样式/脚本）。
    func contributions(for url: URL?) -> MTBrowserPluginContributions {
        var result = MTBrowserPluginContributions()
        guard let url else { return result }
        for record in records.values where record.enabled {
            let manifest = record.plugin.manifest
            let matches = manifest.sitePatterns.contains { $0.matches(url) }
            guard matches else { continue }
            if let css = record.style, !css.isEmpty { result.css.append(css) }
            if let js = record.script, !js.isEmpty { result.js.append(js) }
            result.profiles += record.profiles
        }
        return result
    }

    /// 所有启用插件的站点档案（去重，插件优先于用户配置）。
    func siteProfiles() -> [MTBrowserSiteProfile] {
        records.values.filter(\.enabled).flatMap(\.profiles)
    }

    /// 启用插件的样式/脚本规则（文档开始注入用）。
    func siteRules() -> [BrowserScripts.SiteRule] {
        records.values.filter(\.enabled).compactMap { record in
            let manifest = record.plugin.manifest
            let css = record.style
            let js = record.script
            guard (css?.isEmpty == false) || (js?.isEmpty == false) else { return nil }
            return BrowserScripts.SiteRule(patterns: manifest.sitePatterns, css: css, js: js,
                                           hideSelectors: nil)
        }
    }

    /// 安装顺序中是否包含任何站点贡献（决定是否注入站点脚本）。
    var hasSiteContributions: Bool {
        records.values.contains { record in
            record.enabled && (record.style != nil || record.script != nil || !record.profiles.isEmpty)
        }
    }

    // MARK: - 上下文实现

    fileprivate func addStyle(_ css: String, manifest: MTBrowserPluginManifest) throws {
        guard manifest.capabilities.contains(.siteStyles) else {
            throw MTError(code: .badRequest, message: "插件未声明 siteStyles 能力", detail: manifest.id)
        }
        guard css.utf8.count <= 256 * 1024 else {
            throw MTError(code: .badRequest, message: "样式超过 256KB", detail: manifest.id)
        }
        records[manifest.id]?.style = css
    }

    fileprivate func addScript(_ js: String, manifest: MTBrowserPluginManifest) throws {
        guard manifest.capabilities.contains(.siteScripts) else {
            throw MTError(code: .badRequest, message: "插件未声明 siteScripts 能力", detail: manifest.id)
        }
        guard js.utf8.count <= 256 * 1024 else {
            throw MTError(code: .badRequest, message: "脚本超过 256KB", detail: manifest.id)
        }
        records[manifest.id]?.script = js
    }

    fileprivate func registerProfile(_ profile: MTBrowserSiteProfile,
                                     manifest: MTBrowserPluginManifest) throws {
        guard manifest.capabilities.contains(.siteProfile) else {
            throw MTError(code: .badRequest, message: "插件未声明 siteProfile 能力", detail: manifest.id)
        }
        var profile = profile
        profile.id = manifest.id + "." + profile.id
        profile.source = "plugin:\(manifest.id)"
        if let error = profile.validationError() {
            throw MTError(code: .badRequest, message: "插件站点档案不合法", detail: error)
        }
        records[manifest.id]?.profiles.append(profile)
    }
}

/// 插件上下文实现：只暴露注册表允许的能力。
@MainActor
private final class PluginContext: MTBrowserPluginContext {
    private weak var registry: MTBrowserPluginRegistry?
    private let manifest: MTBrowserPluginManifest

    var pluginID: String { manifest.id }

    init(registry: MTBrowserPluginRegistry, manifest: MTBrowserPluginManifest) {
        self.registry = registry
        self.manifest = manifest
    }

    func registerSiteProfile(_ profile: MTBrowserSiteProfile) throws {
        guard let registry else { throw MTError(code: .internalError, message: "插件宿主已释放") }
        try registry.registerProfile(profile, manifest: manifest)
    }

    func addStyle(_ css: String) throws {
        guard let registry else { throw MTError(code: .internalError, message: "插件宿主已释放") }
        try registry.addStyle(css, manifest: manifest)
    }

    func addScript(_ js: String) throws {
        guard let registry else { throw MTError(code: .internalError, message: "插件宿主已释放") }
        try registry.addScript(js, manifest: manifest)
    }

    func note(_ message: String) {
        MTLog.info("browser.plugin.note", ["plugin": manifest.id, "message": String(message.prefix(120))])
    }
}
