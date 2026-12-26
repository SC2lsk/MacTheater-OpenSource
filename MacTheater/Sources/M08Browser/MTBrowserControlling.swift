// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: MTBrowserControlling.swift · 责任: 外壳 → 浏览器的冻结进程内协议
//
// 本文件按《阶段一-MVP实施方案 v0.2》§3.1 冻结：协议方法名、参数类型与 MTBrowserState 字段
// 不得改动。新增能力走 RFC，不得在实现里改语义。

import ContractKit
import Foundation

/// 外壳 → 浏览器。所有方法幂等；`open` 在已有页面时先停旧页。
///
/// - Note: 本协议由 M08 定义并实现；外壳只依赖本协议，不直接依赖 WKWebView。
/// 对外状态见 ``MTBrowserState``；错误一律以 `lastError` 出现，页面失败不弹系统模态。
public protocol MTBrowserControlling: Sendable {
    /// 打开一个网页地址。
    ///
    /// - Parameter url: 仅接受 `http`/`https`/`about` 方案；其他方案以 `MT-00-004` 拒绝并保留当前页。
    /// - Returns: 无；导航过程中经 ``updates()`` 推送状态。
    /// - Throws: 无；失败写入 `MTBrowserState.lastError`。
    /// - Note: 幂等。同一地址重复打开时重新加载，而不是叠加页面。
    func open(_ url: URL) async

    /// 设置页面缩放百分比。
    ///
    /// - Parameter percent: 目标百分比，实现必须钳制到 25…500。
    /// - Returns: 无；实际生效值经 ``updates()`` 不可见的部分由 M08 自检上报。
    /// - Throws: 无；越界值被钳制而不是报错。
    /// - Note: 使用 WKWebView 原生 `pageZoom`，禁止 `transform:scale` 近似。
    func zoom(_ percent: Int) async

    /// 返回：退出视频全屏、退页面历史；无历史时请求外壳退出，不隐藏光标。
    ///
    /// - Returns: 无；页面无历史时经 M08 事件请求外壳退回上级页面。
    /// - Throws: 无。
    /// - Note: 顺序固定为「提示 → 视频全屏 → 页面历史 → 请求外壳退出」。
    func goBack() async

    /// 重新加载当前页面。
    ///
    /// - Returns: 无。
    /// - Throws: 无；失败写入 `MTBrowserState.lastError`。
    /// - Note: 幂等；无当前页时打开首页。
    func reload() async

    /// 订阅浏览器状态。
    ///
    /// - Returns: 每个调用者一条独立流；注册时先收到当前值，流在 ``shutdown()`` 后结束。
    /// - Throws: 无。
    /// - Note: 不轮询；状态由导航、脚本桥与外壳输入驱动。
    func updates() -> AsyncStream<MTBrowserState>
}

/// 浏览器对外状态。`lastError` 非空时页面可能仍在显示，外壳应保留返回路径而不是弹模态。
public struct MTBrowserState: Sendable {
    /// 当前页面地址；首页内建页为 `nil`。
    public let url: URL?
    /// 页面标题；未知时为空串。
    public let title: String
    /// 是否存在上一条页面历史。
    public let canGoBack: Bool
    /// 是否正在加载。
    public let isLoading: Bool
    /// 最近一次导航或脚本错误；成功导航后清空。
    public let lastError: MTError?

    /// 创建浏览器状态。
    ///
    /// - Parameters:
    ///   - url: 当前页面地址。
    ///   - title: 页面标题。
    ///   - canGoBack: 是否存在上一条页面历史。
    ///   - isLoading: 是否正在加载。
    ///   - lastError: 最近一次错误。
    /// - Returns: 新的状态值。
    /// - Throws: 无。
    /// - Note: 纯值类型，可跨线程传递。
    public init(url: URL? = nil, title: String = "", canGoBack: Bool = false,
                isLoading: Bool = false, lastError: MTError? = nil) {
        self.url = url
        self.title = title
        self.canGoBack = canGoBack
        self.isLoading = isLoading
        self.lastError = lastError
    }

    /// 未打开任何页面时的初始状态。
    ///
    /// - Note: 纯常量，无副作用。
    public static let idle = MTBrowserState()
}
