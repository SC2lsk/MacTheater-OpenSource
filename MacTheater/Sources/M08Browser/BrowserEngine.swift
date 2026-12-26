// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserEngine.swift · 责任: 网页引擎抽象、引擎事件与错误映射

import AppKit
import ContractKit
import Foundation

/// 网页引擎事件。真实实现由 WKWebView 委托与 KVO 产生，测试用假实现保持确定性。
enum MTBrowserEngineEvent: Sendable {
    case started(URL?)
    case committed(URL?)
    case finished(url: URL?, title: String)
    case failed(url: URL?, error: MTError)
    /// Navigation intentionally stopped by browser policy (not a network or WebKit failure).
    case navigationCancelled
    case titleChanged(String)
    case urlChanged(URL?)
    case loadingChanged(Bool, canGoBack: Bool)
    case fullscreenChanged(Bool)
    case message(name: String, body: String)
    case decisionsChanged
    case downloadStatus(String, String)
    case unsupported(String)
    case processTerminated
    case popupBlocked
    case blockedLink(URL)
    case dialog(kind: String, message: String)
}

/// 网页引擎的最小接口。
///
/// - Note: 全部方法在主线程调用；实现不得轮询，事件必须来自 WebKit 委托/KVO 或脚本桥。
@MainActor
protocol MTBrowserEngine: AnyObject {
    /// 网页视图本体，由 `BrowserView` 嵌入。
    var view: NSView { get }
    var currentURL: URL? { get }
    var currentTitle: String { get }
    var canGoBack: Bool { get }
    /// 是否存在下一页网页历史（1005 快捷菜单「下一页」）。
    var canGoForward: Bool { get }
    var isLoading: Bool { get }
    var zoomFactor: CGFloat { get }
    var eventHandler: (@MainActor (MTBrowserEngineEvent) -> Void)? { get set }

    func load(_ url: URL)
    func loadHTML(_ html: String, baseURL: URL?)
    func reload()
    /// 绕过 HTTP 缓存重新加载（加载挂起/坏缓存自愈用）。
    func reloadIgnoringCache()
    /// 挂起恢复：停止旧请求后按 URL 重新发起一条绕过缓存的新导航。
    func recoverLoad(_ url: URL)
    func goBack()
    /// 前进一页网页历史。
    func goForward()
    func suspendMedia()
    func resumeMedia()
    func closePresentations()
    func stopLoading()
    func applyZoom(_ factor: CGFloat)
    /// 把影院输出音量（0…1）写到当前网页的媒体元素。硬件音量设备传 1，静音传 0。
    func applyOutputGain(_ level: Double)
    func evaluate(_ script: String) async throws -> String?
    func callAsync(_ body: String) async throws -> String?
    func addUserScript(_ source: String, atDocumentStart: Bool)
    /// 注入到主框架与所有子框架（跨域 iframe 的视频/焦点/全屏事件需要）。
    func addUserScriptToAllFrames(_ source: String, atDocumentStart: Bool)
    /// 页面世界、所有框架。音量脚本要能转发到 iframe，不能放在隔离世界。
    func addPageScriptToAllFrames(_ source: String, atDocumentStart: Bool)
    func removeAllUserScripts()
    func addMessageHandler(_ name: String, handler: @escaping @MainActor (String) -> Void)
    func removeMessageHandler(_ name: String)
    /// 把文本作为网页键盘输入送给页面焦点元素/画布（Unity/WebGL 兜底）。
    func typeText(_ text: String) async -> Bool
    /// 屏幕键盘呼出前把焦点交给网页视图。
    func focusForKeyboard()
    func tearDown()
}

// 以上能力必须是协议要求（而不是只在 extension 里）：`BrowserCore` 通过
// `any MTBrowserEngine` 调用，extension-only 成员会静态派发到默认实现，
// 真实 WKWebEngine 的实现就永远不会被用上。这里保留默认实现，兼容只支持
// 后退/不支持屏幕键盘兜底的假引擎与旧引擎。
extension MTBrowserEngine {
    func suspendMedia() {}
    func resumeMedia() {}
    func closePresentations() {}
    var canGoForward: Bool { false }
    /// 旧引擎/假引擎默认只注入主框架。
    func addUserScriptToAllFrames(_ source: String, atDocumentStart: Bool) {
        addUserScript(source, atDocumentStart: atDocumentStart)
    }
    func addPageScriptToAllFrames(_ source: String, atDocumentStart: Bool) {
        addUserScript(source, atDocumentStart: atDocumentStart)
    }
    func goForward() {}
    /// 假引擎/旧引擎默认退化为普通重载。
    func reloadIgnoringCache() { reload() }
    /// 假引擎/旧引擎默认退化为普通加载。
    func recoverLoad(_ url: URL) { load(url) }
    /// 假引擎/旧引擎默认不支持屏幕键盘兜底输入。
    func typeText(_ text: String) async -> Bool { false }
    /// 屏幕键盘呼出前把焦点交给网页视图；假引擎/旧引擎无需焦点处理。
    func focusForKeyboard() {}
    /// 假引擎没有网页媒体，音量仍由影院绑定负责。
    func applyOutputGain(_ level: Double) {}
}

/// 导航错误到契约错误码的映射。
enum MTBrowserErrorMapping {
    /// 把 WebKit/URLLoading 错误映射为 `MTError`。
    ///
    /// - Parameter error: 委托回调里的原始错误。
    /// - Returns: 契约错误；用户主动取消导航时返回 `nil`，不打扰界面。
    /// - Throws: 无。
    /// - Note: 只暴露错误类别与码，不把完整 URL 或系统描述写入面向用户的 message。
    static func navigationError(_ error: Error) -> MTError? {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorCancelled:
                return nil
            case NSURLErrorTimedOut:
                return MTError(code: .timeout, message: BrowserStrings.Error.timeout,
                               detail: BrowserStrings.Error.timeoutDetail)
            case NSURLErrorNotConnectedToInternet, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                 NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed, NSURLErrorSecureConnectionFailed:
                return MTError(code: .dependencyUnavailable, message: BrowserStrings.Error.network,
                               detail: BrowserStrings.Error.networkDetail)
            default:
                return MTError(code: .internalError, message: BrowserStrings.Error.loadFailed,
                               detail: "URLLoading:\(nsError.code)")
            }
        }
        return MTError(code: .internalError, message: BrowserStrings.Error.loadFailed, detail: "web")
    }

    /// 脚本执行错误到契约错误的映射。
    ///
    /// - Parameter error: `evaluateJavaScript` 抛出或返回的错误。
    /// - Returns: `MT-00-008`，重试无意义但可观测。
    /// - Throws: 无。
    /// - Note: 脚本错误不改变页面展示，只记录到状态与日志。
    static func scriptError(_ error: Error) -> MTError {
        MTError(code: .internalError, message: BrowserStrings.Error.scriptFailed, detail: "script")
    }
}
