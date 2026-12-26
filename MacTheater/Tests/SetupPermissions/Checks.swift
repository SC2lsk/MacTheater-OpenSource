// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: MTApp · 文件: SetupPermissionRequests.swift
// 责任: 1.5.0.18「测试设置环境」权限清单 / 状态→Item 映射 / 是否请求决策 / 系统设置深链的独立纯逻辑检查。
// 只编译 Foundation-only 的 SetupPermissionRequests.swift 与本检查：不启动 AppKit、不访问 TCC、
// 不弹任何系统授权提示、不需要麦克风/辅助功能等真实权限。
import Foundation

@main
struct SetupPermissionsChecks {
    static func main() {
        var passed = 0
        func expect(_ condition: @autoclosure () -> Bool, _ name: String) {
            guard condition() else {
                FileHandle.standardError.write(Data("FAIL: \(name)\n".utf8))
                exit(1)
            }
            passed += 1
            print("PASS \(name)")
        }

        let kinds = SetupPermissionKind.allCases

        // 1. 权限清单：既有屏幕录制 + 本轮新增的麦克风录音、辅助功能（操作电脑）、输入监控。
        expect(kinds == [.screenRecording, .microphone, .accessibility, .inputMonitoring],
               "checklist is screen recording, microphone, accessibility (computer control), input monitoring in fixed order")
        expect(Set(kinds.map(\.rawValue)).count == 4, "checklist has four distinct permission kinds")
        expect(SetupPermissionKind.screenRecording.title == "屏幕录制",
               "existing screen-recording item keeps its title")
        expect(SetupPermissionKind.microphone.title == "麦克风录音",
               "microphone item is named 麦克风录音")
        expect(SetupPermissionKind.accessibility.title == "辅助功能（操作电脑）",
               "accessibility item is named 辅助功能（操作电脑）")
        expect(SetupPermissionKind.inputMonitoring.title == "输入监控",
               "input-monitoring item is named 输入监控")
        let paneKeywords: [SetupPermissionKind: String] = [
            .screenRecording: "屏幕录制", .microphone: "麦克风",
            .accessibility: "辅助功能", .inputMonitoring: "输入监控",
        ]
        for kind in kinds {
            expect(!kind.title.isEmpty && !kind.settingsLocation.isEmpty && !kind.purpose.isEmpty,
                   "\(kind.rawValue): title, settings location and purpose are readable")
            expect(kind.settingsLocation.contains("系统设置 → 隐私与安全性 → "),
                   "\(kind.rawValue): guidance names the System Settings privacy path")
            expect(kind.settingsLocation.contains(paneKeywords[kind]!),
                   "\(kind.rawValue): guidance mentions the human-facing pane name")
        }

        // 2. 「是否应请求系统授权」的纯决策矩阵（4 种状态 × 请求过/没请求过）。
        func action(_ state: SetupPermissionState, _ alreadyRequested: Bool = false) -> SetupPermissionAction {
            SetupPermissionPolicy.action(for: state, alreadyRequested: alreadyRequested)
        }
        expect(action(.authorized) == .alreadyAuthorized,
               "authorized permission never requests again")
        expect(action(.authorized, true) == .alreadyAuthorized,
               "authorized permission stays alreadyAuthorized even after an earlier request")
        expect(action(.notDetermined) == .request,
               "notDetermined microphone permission is requested once")
        expect(action(.notDetermined, true) == .guideToSettings,
               "already-requested notDetermined permission is not requested again")
        expect(action(.denied) == .guideToSettings,
               "denied microphone permission is NOT re-requested; it only guides to System Settings")
        expect(action(.denied, true) == .guideToSettings,
               "already-requested denied permission also only guides")
        expect(action(.restricted) == .guideToSettings,
               "restricted permission only guides to System Settings")
        expect(action(.notGranted) == .request,
               "bool-only preflight permission (accessibility/input monitoring/screen) asks once by default")
        expect(action(.notGranted, true) == .guideToSettings,
               "bool-only permission already prompted once only guides; no repeat system prompt")
        for state in [SetupPermissionState.authorized, .notDetermined, .denied, .restricted, .notGranted] {
            for asked in [false, true] {
                let expected: SetupPermissionAction
                switch state {
                case .authorized: expected = .alreadyAuthorized
                case .denied, .restricted: expected = .guideToSettings
                case .notDetermined, .notGranted: expected = asked ? .guideToSettings : .request
                }
                expect(action(state, asked) == expected,
                       "request policy: state=\(state.rawValue) alreadyRequested=\(asked) -> \(expected.rawValue)")
            }
        }

        // 2b. 一次点击的请求计划：固定顺序 麦克风 → 辅助功能 → 输入监控 → 屏幕录制；
        //     已拒绝/已限制不 requestAccess（只给指引）；已请求过的不重复弹窗。
        expect(SetupPermissionPolicy.requestOrder == [.microphone, .accessibility, .inputMonitoring, .screenRecording],
               "fixed request order is microphone -> accessibility -> input monitoring -> screen recording")
        let allMissingStates = Dictionary(uniqueKeysWithValues: kinds.map { ($0, SetupPermissionState.notGranted) })
        expect(SetupPermissionPolicy.requestPlan(states: allMissingStates, alreadyRequested: []) == SetupPermissionPolicy.requestOrder,
               "first click on a fresh app requests all four permissions once, in the fixed order")
        var deniedMicStates = allMissingStates
        deniedMicStates[.microphone] = .denied
        expect(SetupPermissionPolicy.requestPlan(states: deniedMicStates, alreadyRequested: []) == [.accessibility, .inputMonitoring, .screenRecording],
               "denied microphone is NOT requested again; the other three are still requested")
        var restrictedStates = allMissingStates
        restrictedStates[.accessibility] = .restricted
        expect(SetupPermissionPolicy.requestPlan(states: restrictedStates, alreadyRequested: []) == [.microphone, .inputMonitoring, .screenRecording],
               "restricted accessibility is NOT requested again; it only gets guidance")
        var partlyGranted = allMissingStates
        partlyGranted[.microphone] = .authorized
        partlyGranted[.accessibility] = .authorized
        expect(SetupPermissionPolicy.requestPlan(states: partlyGranted, alreadyRequested: []) == [.inputMonitoring, .screenRecording],
               "already-authorized permissions are skipped; only missing input monitoring and screen are requested")
        expect(SetupPermissionPolicy.requestPlan(states: allMissingStates, alreadyRequested: [.inputMonitoring]) == [.microphone, .accessibility, .screenRecording],
               "a permission already prompted this process is skipped (no repeat prompt)")
        expect(SetupPermissionPolicy.requestPlan(states: allMissingStates, alreadyRequested: Set(kinds)).isEmpty,
               "after all four were prompted once, a second click sends no requests at all")
        var allGrantedStates = allMissingStates
        for kind in kinds { allGrantedStates[kind] = .authorized }
        expect(SetupPermissionPolicy.requestPlan(states: allGrantedStates, alreadyRequested: []).isEmpty,
               "all authorized -> empty request plan (no system prompts)")
        expect(SetupPermissionPolicy.requestPlan(states: [:], alreadyRequested: []).isEmpty == false,
               "unknown states never silently assume authorization")

        // 3. 麦克风录音：已授权 / 未决定 / 已拒绝 / 被限制的文案。
        let micAuthorized = SetupPermissionPolicy.item(for: .microphone, state: .authorized, alreadyRequested: false)
        expect(micAuthorized.ok && micAuthorized.kind == .microphone && micAuthorized.title == "麦克风录音",
               "microphone authorized -> ✅ with stable title")
        expect(micAuthorized.detail.contains("已授权") && micAuthorized.detail.contains("语音"),
               "microphone authorized detail explains voice use")
        let micUndecided = SetupPermissionPolicy.item(for: .microphone, state: .notDetermined, alreadyRequested: false)
        expect(!micUndecided.ok && micUndecided.detail.contains("系统麦克风授权提示"),
               "microphone notDetermined -> ⚠️ says the button will show the system microphone prompt")
        let micAsked = SetupPermissionPolicy.item(for: .microphone, state: .notDetermined, alreadyRequested: true)
        expect(!micAsked.ok && micAsked.detail.contains("尚未完成系统授权")
               && micAsked.detail.contains("麦克风"),
               "microphone requested-but-unfinished -> ⚠️ points to the Microphone pane")
        let micDenied = SetupPermissionPolicy.item(for: .microphone, state: .denied, alreadyRequested: false)
        expect(!micDenied.ok && micDenied.detail.contains("已拒绝")
               && micDenied.detail.contains("麦克风")
               && micDenied.detail.contains("不会再弹窗"),
               "microphone denied -> ⚠️ says it was denied and will not prompt again")
        expect(!micDenied.detail.contains("会弹出系统麦克风授权提示"),
               "microphone denied guidance never promises another system prompt")
        let micRestricted = SetupPermissionPolicy.item(for: .microphone, state: .restricted, alreadyRequested: false)
        expect(!micRestricted.ok && micRestricted.detail.contains("限制"),
               "microphone restricted -> ⚠️ explains the system restriction")

        // 4. 辅助功能（操作电脑）。
        let axAuthorized = SetupPermissionPolicy.item(for: .accessibility, state: .authorized, alreadyRequested: false)
        expect(axAuthorized.ok && axAuthorized.title == "辅助功能（操作电脑）"
               && axAuthorized.detail.contains("AI 可操作电脑"),
               "accessibility authorized -> ✅ explains AI computer control")
        let axMissing = SetupPermissionPolicy.item(for: .accessibility, state: .notGranted, alreadyRequested: false)
        expect(!axMissing.ok && axMissing.detail.contains("辅助功能")
               && axMissing.detail.contains("设备控制和数据访问")
               && !axMissing.detail.contains("已发起"),
               "accessibility missing -> ⚠️ names both old and macOS 27 pane names")
        let axAsked = SetupPermissionPolicy.item(for: .accessibility, state: .notGranted, alreadyRequested: true)
        expect(!axAsked.ok && axAsked.detail.contains("已发起系统授权提示")
               && axAsked.detail.contains("不会重复弹窗"),
               "accessibility after request -> ⚠️ says prompt was issued and will not repeat")

        // 5. 输入监控（含「+」手工添加提示）。
        let inputAuthorized = SetupPermissionPolicy.item(for: .inputMonitoring, state: .authorized, alreadyRequested: false)
        expect(inputAuthorized.ok && inputAuthorized.title == "输入监控"
               && inputAuthorized.detail.contains("全局键鼠"),
               "input monitoring authorized -> ✅ explains global keyboard/mouse listening")
        let inputMissing = SetupPermissionPolicy.item(for: .inputMonitoring, state: .notGranted, alreadyRequested: false)
        expect(!inputMissing.ok && inputMissing.detail.contains("输入监控")
               && inputMissing.detail.contains("「+」"),
               "input monitoring missing -> ⚠️ points to pane and the add (+) button fallback")
        let inputAsked = SetupPermissionPolicy.item(for: .inputMonitoring, state: .notGranted, alreadyRequested: true)
        expect(!inputAsked.ok && inputAsked.detail.contains("已发起系统授权提示")
               && inputAsked.detail.contains("「+」"),
               "input monitoring after request -> ⚠️ says prompt was issued and keeps + hint")

        // 6. 屏幕录制：保留真抓屏结果文案；未授权时给新命名指引；已请求也绝不承诺重复弹窗。
        let screenVerified = SetupPermissionPolicy.item(for: .screenRecording, state: .authorized,
                                                        alreadyRequested: false,
                                                        verifiedDetail: "实际抓屏成功（JPEG 42 KB）")
        expect(screenVerified.ok && screenVerified.detail == "实际抓屏成功（JPEG 42 KB）",
               "screen recording authorized keeps the real-capture verified detail")
        let screenAuthorized = SetupPermissionPolicy.item(for: .screenRecording, state: .authorized,
                                                          alreadyRequested: false)
        expect(screenAuthorized.ok && screenAuthorized.detail == "已授权（未实际抓屏）",
               "screen recording authorized without capture falls back to 已授权（未实际抓屏）")
        let screenMissing = SetupPermissionPolicy.item(for: .screenRecording, state: .notGranted,
                                                       alreadyRequested: false,
                                                       verifiedDetail: "should be ignored")
        expect(!screenMissing.ok && screenMissing.title == "屏幕录制"
               && screenMissing.detail.contains("录屏与系统录音")
               && screenMissing.detail.contains("重新打开应用"),
               "screen recording missing -> ⚠️ gives macOS 27 pane name and restart hint")
        let screenAsked = SetupPermissionPolicy.item(for: .screenRecording, state: .notGranted,
                                                     alreadyRequested: true)
        expect(!screenAsked.ok && screenAsked.detail.contains("已发起系统授权登记")
               && screenAsked.detail.contains("不会重复弹窗"),
               "screen recording after request -> ⚠️ says registration was issued, no repeat prompt")

        // 7. 全矩阵不变量：title 稳定；只有 authorized 才 ok；detail 永不为空。
        for kind in kinds {
            for state in [SetupPermissionState.authorized, .notDetermined, .denied, .restricted, .notGranted] {
                for asked in [false, true] {
                    let item = SetupPermissionPolicy.item(for: kind, state: state, alreadyRequested: asked)
                    expect(item.kind == kind && item.title == kind.title,
                           "item mapping keeps kind/title: \(kind.rawValue) \(state.rawValue) asked=\(asked)")
                    expect(item.ok == (state == .authorized),
                           "item mapping ok iff authorized: \(kind.rawValue) \(state.rawValue) asked=\(asked)")
                    expect(!item.detail.isEmpty,
                           "item mapping always has readable detail: \(kind.rawValue) \(state.rawValue) asked=\(asked)")
                }
            }
        }

        // 8. 缺失清单：按结果弹窗固定顺序；空字典视为全未授权；全授权 -> 空。
        let allAuthorized = Dictionary(uniqueKeysWithValues: kinds.map { ($0, SetupPermissionState.authorized) })
        expect(SetupPermissionPolicy.missingKinds(allAuthorized).isEmpty,
               "all authorized -> no missing permission kinds")
        var mixed = allAuthorized
        mixed[.microphone] = .denied
        mixed[.inputMonitoring] = .notGranted
        mixed[.screenRecording] = .notGranted
        expect(SetupPermissionPolicy.missingKinds(mixed) == [.screenRecording, .microphone, .inputMonitoring],
               "missing kinds keep checklist order and skip authorized accessibility")
        expect(SetupPermissionPolicy.missingKinds([:]) == kinds,
               "unknown states count as missing (conservative)")
        var allMissing = allAuthorized
        for kind in kinds { allMissing[kind] = .notGranted }
        expect(SetupPermissionPolicy.missingKinds(allMissing) == kinds,
               "all notGranted -> every checklist kind is missing")

        // 8b. 结果项 → 可打开的 pane 按钮：只列未就绪的权限，屏幕录制抓屏失败也算未就绪。
        let resultItems = [
            SetupPermissionPolicy.item(for: .screenRecording, state: .authorized, alreadyRequested: false),
            SetupPermissionPolicy.item(for: .microphone, state: .denied, alreadyRequested: false),
            SetupPermissionPolicy.item(for: .accessibility, state: .authorized, alreadyRequested: false),
            SetupPermissionPolicy.item(for: .inputMonitoring, state: .notGranted, alreadyRequested: true),
        ]
        expect(SetupPermissionPolicy.missingKinds(in: resultItems) == [.microphone, .inputMonitoring],
               "pane buttons are derived from unready permission results in result order")
        let authorizedScreen = SetupPermissionPolicy.item(for: .screenRecording, state: .authorized, alreadyRequested: false)
        let failedCaptureScreen = SetupPermissionItem(kind: .screenRecording, ok: false, title: "屏幕录制",
                                                     detail: "抓屏失败。请到 系统设置 → 隐私与安全性 → 屏幕录制 打开 MacTheater 后重试。")
        expect(SetupPermissionPolicy.missingKinds(in: [authorizedScreen, failedCaptureScreen]) == [.screenRecording],
               "screen recording authorized-but-capture-failed still gets its pane button")
        expect(SetupPermissionPolicy.missingKinds(in: []).isEmpty,
               "no permission results -> no pane buttons")
        let allReadyItems = kinds.map { SetupPermissionPolicy.item(for: $0, state: .authorized, alreadyRequested: false) }
        expect(SetupPermissionPolicy.missingKinds(in: allReadyItems).isEmpty,
               "all permissions ready -> no 打开系统设置 button needed")

        // 9. 一次性补全指引：列出所有剩余项、明确「打开系统设置…」/「+」/回来复核，不误列已就绪项。
        expect(SetupPermissionPolicy.completionGuidance(for: []).isEmpty,
               "no missing permissions -> empty completion guidance")
        let guidance = SetupPermissionPolicy.completionGuidance(for: [.screenRecording, .microphone, .accessibility, .inputMonitoring])
        expect(guidance.contains("剩余系统权限：屏幕录制、麦克风录音、辅助功能（操作电脑）、输入监控"),
               "completion guidance lists every remaining permission in order")
        expect(guidance.contains("打开系统设置…") && guidance.contains("「+」")
               && guidance.contains("回到本窗口") && guidance.contains("测试设置环境"),
               "completion guidance explains one-pass System Settings completion and re-check")
        expect(guidance.contains("重新打开应用"),
               "completion guidance notes the screen-recording restart requirement")
        let onlyMic = SetupPermissionPolicy.completionGuidance(for: [.microphone])
        expect(onlyMic.contains("剩余系统权限：麦克风录音。")
               && !onlyMic.contains("输入监控") && !onlyMic.contains("屏幕录制"),
               "completion guidance lists only the actually-missing permission")
        expect(SetupPermissionPolicy.completionGuidance(for: SetupPermissionPolicy.missingKinds(mixed))
               == SetupPermissionPolicy.completionGuidance(for: [.screenRecording, .microphone, .inputMonitoring]),
               "completion guidance is driven by the missing list")

        // 10. 系统设置深链：macOS 13+ PrivacySecurity extension 在前 + 旧版 security pane 兜底；
        //     锚点名已在本机 macOS 27 的 SecurityPrivacyExtension 资源里核对。
        let expectedAnchors: [SetupPermissionKind: String] = [
            .screenRecording: "Privacy_ScreenCapture",
            .microphone: "Privacy_Microphone",
            .accessibility: "Privacy_Accessibility",
            .inputMonitoring: "Privacy_ListenEvent",
        ]
        for kind in kinds {
            let strings = kind.settingsURLStrings
            expect(strings.count == 2, "\(kind.rawValue): one modern and one legacy deep link")
            expect(strings[0] == "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(expectedAnchors[kind]!)",
                   "\(kind.rawValue): modern deep link uses the verified PrivacySecurity extension anchor")
            expect(strings[1] == "x-apple.systempreferences:com.apple.preference.security?\(expectedAnchors[kind]!)",
                   "\(kind.rawValue): fallback deep link keeps the verified legacy anchor")
            let urls = kind.settingsURLs
            expect(urls.count == 2 && urls.allSatisfy { $0.scheme == "x-apple.systempreferences" },
                   "\(kind.rawValue): deep links parse as x-apple.systempreferences URLs")
            expect(kind.settingsButtonTitle.hasPrefix("打开") && kind.settingsButtonTitle.contains("设置"),
                   "\(kind.rawValue): settings chooser button title is an actionable 打开…设置 label")
        }
        expect(Set(kinds.flatMap(\.settingsURLStrings)).count == 8,
               "the four permissions use four distinct anchors (no wrong-pane deep links)")
        expect(SetupPermissionPolicy.settingsChooserButtonTitles(for: [.microphone, .inputMonitoring])
               == ["打开「麦克风」设置", "打开「输入监控」设置"],
               "settings chooser buttons map 1:1 to missing permission kinds in order")
        let allChooserTitles = SetupPermissionPolicy.settingsChooserButtonTitles(for: kinds)
        expect(allChooserTitles == ["打开「屏幕录制」设置", "打开「麦克风」设置",
                                    "打开「辅助功能」设置", "打开「输入监控」设置"],
               "settings chooser offers one pane button for each of the four missing permissions")
        expect(Set(allChooserTitles).count == 4,
               "the four permission pane buttons are distinct (every permission opens its own pane)")

        // 11. 进度文案：每个权限都有「正在请求…」与请求返回后的下一步，便于浮层显示不卡住。
        for kind in kinds {
            expect(kind.requestProgressText.contains("正在请求"),
                   "\(kind.rawValue): request progress says 正在请求…")
            expect(kind.requestReturnedProgressText.contains("已返回")
                   || kind.requestReturnedProgressText.contains("已发出"),
                   "\(kind.rawValue): post-request progress reports the request returned")
            expect(kind.requestProgressText != kind.requestReturnedProgressText,
                   "\(kind.rawValue): pre/post request progress texts differ")
        }

        print("SetupPermissions: \(passed) PASS, 0 FAIL")
    }
}
