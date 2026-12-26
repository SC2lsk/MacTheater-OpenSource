// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: MTApp · 文件: SetupPermissionRequests.swift · 责任: 1.5.0.18「测试设置环境」的权限清单与纯策略
//
// 用户反馈：管理菜单里点「测试设置环境」时，应把后面可能用到的麦克风录音、辅助功能（操作电脑）、
// 输入监控等权限一并测试/引导，让用户一次授权完，而不是等首页语音 / AI 操作电脑用到时再零散弹窗。
//
// 本文件只 import Foundation，不调用系统权限 API、不弹窗：把「权限清单、状态 → 是否应请求授权的决策、
// 状态 → 结果项（✅/⚠️ 文案）、系统设置深链、一次性补全指引」抽成纯函数，既给 SetupEnvironmentCheck
// 使用，也能单独编译做无 UI 检查（见 Tests/SetupPermissions/check.sh）。
// 真正的 TCC 探测与请求在 SetupEnvironmentCheck.swift 的 SetupPermissionProbe 里，只在用户点
// 「测试设置环境」时执行（启动时不调用这些请求 API）。
//
// 未纳入本清单的 TCC 项：
//   - 自动化（Apple Events）：按目标 App 逐个授权，当前代码不发送 Apple Events，也没有固定目标可预问；
//   - 完全磁盘访问、钥匙串：与影院功能无关且属高敏权限，不主动请求；本地文件授权已有独立检查项。
import Foundation

/// 「测试设置环境」需要一次性检查/引导的系统权限。
///
/// 清单顺序即结果弹窗里的顺序：屏幕录制（既有项）→ 麦克风录音 → 辅助功能（操作电脑）→ 输入监控。
/// 后三项是 1.5.0.18 新补的：首页语音、AI 操作电脑、全局键鼠监听后续都会用到。
enum SetupPermissionKind: String, CaseIterable, Sendable {
    case screenRecording
    case microphone
    case accessibility
    case inputMonitoring

    /// 自检结果与「打开系统设置…」选择器里显示的名称（可读中文，不写英文权限名）。
    var title: String {
        switch self {
        case .screenRecording: return "屏幕录制"
        case .microphone: return "麦克风录音"
        case .accessibility: return "辅助功能（操作电脑）"
        case .inputMonitoring: return "输入监控"
        }
    }

    /// 系统设置里的位置。macOS 27 改了部分面板的显示名（本机 zh_CN 实测），这里把新旧名字都写上，
    /// 避免用户按旧名字找不到开关；旧版 macOS 直接认括号前的旧称。
    var settingsLocation: String {
        switch self {
        case .screenRecording:
            return "系统设置 → 隐私与安全性 → 屏幕录制（macOS 27 中名为「录屏与系统录音」）"
        case .microphone:
            return "系统设置 → 隐私与安全性 → 麦克风"
        case .accessibility:
            return "系统设置 → 隐私与安全性 → 辅助功能（macOS 27 中名为「设备控制和数据访问」）"
        case .inputMonitoring:
            return "系统设置 → 隐私与安全性 → 输入监控"
        }
    }

    /// 这项权限为什么需要，写在未就绪说明里，避免用户不知道为什么开。
    var purpose: String {
        switch self {
        case .screenRecording: return "手机遥控看画面、AI 读屏"
        case .microphone: return "首页语音指令、本机语音转写"
        case .accessibility: return "AI 操作电脑（模拟鼠标键盘、控制其他应用）"
        case .inputMonitoring: return "监听全局键盘鼠标（AI 操作电脑、全局快捷键）"
        }
    }

    /// 发起系统授权前的进度文案（自检浮层会显示，避免用户以为界面卡住）。
    var requestProgressText: String {
        switch self {
        case .screenRecording: return "正在请求屏幕录制授权（登记到系统设置）…"
        case .microphone: return "正在请求麦克风…"
        case .accessibility: return "正在请求辅助功能（操作电脑）…"
        case .inputMonitoring: return "正在请求输入监控…"
        }
    }

    /// 请求返回后的进度文案。
    var requestReturnedProgressText: String {
        switch self {
        case .screenRecording: return "屏幕录制授权请求已返回，继续检查…"
        case .microphone: return "麦克风授权请求已返回，继续检查…"
        case .accessibility: return "辅助功能授权提示已发出，继续检查…"
        case .inputMonitoring: return "输入监控授权请求已返回，继续检查…"
        }
    }

    /// 「打开系统设置…」选择器里的按钮标题。
    var settingsButtonTitle: String {
        switch self {
        case .screenRecording: return "打开「屏幕录制」设置"
        case .microphone: return "打开「麦克风」设置"
        case .accessibility: return "打开「辅助功能」设置"
        case .inputMonitoring: return "打开「输入监控」设置"
        }
    }

    /// macOS 13+ 的 Privacy & Security ExtensionKit 深链在前，旧版 `com.apple.preference.security`
    /// 深链兜底。锚点名已在本机 macOS 27 的 SecurityPrivacyExtension 资源里核对：
    /// Privacy_ScreenCapture / Privacy_Microphone / Privacy_Accessibility / Privacy_ListenEvent。
    var settingsURLStrings: [String] {
        let anchor: String
        switch self {
        case .screenRecording: anchor = "Privacy_ScreenCapture"
        case .microphone: anchor = "Privacy_Microphone"
        case .accessibility: anchor = "Privacy_Accessibility"
        case .inputMonitoring: anchor = "Privacy_ListenEvent"
        }
        return [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)",
            "x-apple.systempreferences:com.apple.preference.security?\(anchor)",
        ]
    }

    var settingsURLs: [URL] { settingsURLStrings.compactMap(URL.init(string:)) }
}

/// 权限状态。与 AVAuthorizationStatus 对齐，另加 bool-only 预检 API 的 `notGranted`。
///
/// Accessibility / 输入监控 / 屏幕录制的系统 API 只有「当前是否已授权」的布尔值
/// （AXIsProcessTrusted / CGPreflightListenEventAccess / CGPreflightScreenCaptureAccess），
/// 无法区分「还没问过」与「用户已拒绝」，统一记为 `notGranted`；详情里用「是否已经请求过」
/// 来区分文案。
enum SetupPermissionState: String, Sendable, Equatable {
    case authorized
    case notDetermined
    case denied
    case restricted
    case notGranted
}

/// 用户点一下「测试设置环境」后，对某一项权限下一步该做什么。
enum SetupPermissionAction: String, Sendable, Equatable {
    /// 已授权：不再请求，结果里直接 ✅。
    case alreadyAuthorized
    /// 尚未决定（或尚未请求过）：在用户点按钮后的这次自检里调用一次系统授权 API。
    case request
    /// 已拒绝、被系统限制，或本进程已请求过仍未授权：不再弹系统提示，只给系统设置深链和说明。
    case guideToSettings
}

/// 一条权限自检结果（`ok == false` 时弹窗里用 ⚠️ 并告诉用户怎么补）。
struct SetupPermissionItem: Equatable, Sendable {
    let kind: SetupPermissionKind
    let ok: Bool
    let title: String
    let detail: String
}

/// 权限自检的纯策略（无副作用，可独立编译测试）。
enum SetupPermissionPolicy {
    /// 点一次「测试设置环境」时系统授权请求的固定顺序，也是结果弹窗里新权限项的排列顺序：
    /// 麦克风（系统框直接允许/拒绝）→ 辅助功能提示 → 输入监控 → 屏幕录制登记（最后，会打开系统设置）。
    static let requestOrder: [SetupPermissionKind] = [.microphone, .accessibility, .inputMonitoring, .screenRecording]

    /// 是否应调用系统授权 API 的决策。
    ///
    /// - 已授权 → 不请求；
    /// - 已拒绝 / 被限制 → 绝不重复请求，直接给设置指引；
    /// - `notDetermined`（麦克风）与 `notGranted`（辅助功能 / 输入监控 / 屏幕录制只有布尔预检）
    ///   仅当本进程还没为它弹过系统提示时请求；已经请求过仍没开 → 直接给指引，避免反复弹窗。
    static func action(for state: SetupPermissionState, alreadyRequested: Bool) -> SetupPermissionAction {
        switch state {
        case .authorized:
            return .alreadyAuthorized
        case .denied, .restricted:
            return .guideToSettings
        case .notDetermined, .notGranted:
            return alreadyRequested ? .guideToSettings : .request
        }
    }

    /// 本次点「测试设置环境」实际要发起的系统授权请求（已按固定顺序排好）。
    /// 已授权、已拒绝/被限制、或本进程已请求过的一律不在其中 —— 调用方只需按列表逐项请求。
    static func requestPlan(states: [SetupPermissionKind: SetupPermissionState],
                            alreadyRequested: Set<SetupPermissionKind>) -> [SetupPermissionKind] {
        requestOrder.filter {
            action(for: states[$0] ?? .notGranted, alreadyRequested: alreadyRequested.contains($0)) == .request
        }
    }

    /// 状态 → 结果项。`alreadyRequested` 表示本进程已经为该权限发起过一次系统授权提示
    /// （所以文案会说「已发起系统授权提示」，并且不会再有弹窗）。
    /// `verifiedDetail` 仅供屏幕录制：传真实抓屏结果（如「实际抓屏成功（JPEG 12 KB）」）；
    /// 不传且已授权时用「已授权（未实际抓屏）」。
    static func item(for kind: SetupPermissionKind,
                     state: SetupPermissionState,
                     alreadyRequested: Bool,
                     verifiedDetail: String? = nil) -> SetupPermissionItem {
        let title = kind.title
        switch kind {
        case .screenRecording:
            if state == .authorized {
                return SetupPermissionItem(kind: kind, ok: true, title: title,
                                           detail: verifiedDetail ?? "已授权（未实际抓屏）")
            }
        case .microphone, .accessibility, .inputMonitoring:
            if state == .authorized {
                return SetupPermissionItem(kind: kind, ok: true, title: title,
                                           detail: authorizedDetail(for: kind))
            }
        }
        return SetupPermissionItem(kind: kind, ok: false, title: title,
                                   detail: guidance(for: kind, state: state, alreadyRequested: alreadyRequested))
    }

    /// 已授权时的说明。
    static func authorizedDetail(for kind: SetupPermissionKind) -> String {
        switch kind {
        case .screenRecording: return "已授权（未实际抓屏）"
        case .microphone: return "已授权（首页语音指令可用）"
        case .accessibility: return "已授权（AI 可操作电脑）"
        case .inputMonitoring: return "已授权（可监听全局键鼠）"
        }
    }

    /// 未就绪时的可读指引：为什么需要、去系统设置哪里开、是否已经请求过、是否要注意「+」添加。
    static func guidance(for kind: SetupPermissionKind,
                         state: SetupPermissionState,
                         alreadyRequested: Bool) -> String {
        let location = kind.settingsLocation
        let reason = kind.purpose
        switch kind {
        case .microphone:
            switch state {
            case .denied:
                return "已拒绝：到 \(location) 打开 MacTheater 的开关（已拒绝后系统不会再弹窗）。（\(reason)）"
            case .restricted:
                return "被系统限制（如屏幕使用时间/描述文件）：到 \(location) 查看。（\(reason)）"
            case .notDetermined, .notGranted:
                if alreadyRequested {
                    return "尚未完成系统授权：到 \(location) 打开 MacTheater 的开关。（\(reason)）"
                }
                return "尚未授权：点「测试设置环境」会弹出系统麦克风授权提示；也可到 \(location) 打开 MacTheater 的开关。（\(reason)）"
            case .authorized:
                return "已授权"
            }
        case .accessibility:
            if alreadyRequested {
                return "尚未授权：已发起系统授权提示（不会重复弹窗）；到 \(location) 打开 MacTheater 的开关。（\(reason)）"
            }
            return "未授权：到 \(location) 打开 MacTheater 的开关。（\(reason)）"
        case .inputMonitoring:
            let addHint = "若列表里没有 MacTheater，点列表下方「+」添加本应用"
            if alreadyRequested {
                return "尚未授权：已发起系统授权提示（不会重复弹窗）；到 \(location) 打开 MacTheater 的开关，\(addHint)。（\(reason)）"
            }
            return "未授权：到 \(location) 打开 MacTheater 的开关，\(addHint)。（\(reason)）"
        case .screenRecording:
            let restartHint = "授权后可能需要重新打开应用"
            if alreadyRequested {
                return "未授权：已发起系统授权登记（不会重复弹窗）；到 \(location) 打开 MacTheater，\(restartHint)。（\(reason)）"
            }
            return "未授权：到 \(location) 打开 MacTheater，\(restartHint)。（\(reason)）"
        }
    }

    /// 未授权的权限种类（按结果弹窗的固定顺序），供补全指引与测试断言使用。
    static func missingKinds(_ states: [SetupPermissionKind: SetupPermissionState]) -> [SetupPermissionKind] {
        SetupPermissionKind.allCases.filter { (states[$0] ?? .notGranted) != .authorized }
    }

    /// 从结果项里取「未就绪的权限项」（按结果顺序）—— 即「打开系统设置…」选择器要提供的 pane 按钮。
    /// 已就绪的权限不列；屏幕录制「系统已授权但真实抓屏失败」仍算未就绪，同样提供 pane。
    static func missingKinds(in items: [SetupPermissionItem]) -> [SetupPermissionKind] {
        items.filter { !$0.ok }.map(\.kind)
    }

    /// 结果弹窗底部的「一次性补全」说明；没有缺失权限时返回空字符串。
    /// 所有缺失项都列出，并告诉用户可在系统设置里一次性完成、回来怎么复核。
    static func completionGuidance(for kinds: [SetupPermissionKind]) -> String {
        guard !kinds.isEmpty else { return "" }
        let titles = kinds.map(\.title).joined(separator: "、")
        var text = "剩余系统权限：\(titles)。\n"
            + "点「打开系统设置…」可逐个打开对应面板：在列表里打开 MacTheater 的开关（若列表里没有 MacTheater，点列表下方「+」添加本应用）。"
            + "全部开好后回到本窗口，再点「测试设置环境」复核"
        if kinds.contains(.screenRecording) {
            text += "；屏幕录制授权后可能需要重新打开应用"
        }
        return text + "。"
    }

    /// 「打开系统设置…」选择器的按钮顺序（与 kinds 一一对应，取消按钮另外追加）。
    static func settingsChooserButtonTitles(for kinds: [SetupPermissionKind]) -> [String] {
        kinds.map(\.settingsButtonTitle)
    }
}
