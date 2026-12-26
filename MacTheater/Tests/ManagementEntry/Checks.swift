// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: MTApp · 文件: ManagementEntryPolicy.swift
// 责任: 「启动先管理窗口」纯策略的独立检查（Foundation-only，不启动 AppKit / 真实窗口）。
// 覆盖：首次→管理 / 已进入→主 / 显式入口不走管理 / 无管理窗口→主 / 关闭未进入的管理窗口退出 /
//       确认文案、按钮、偏好键、两标记与临时偏好域往返。
import Foundation

@main
struct ManagementEntryChecks {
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
        func decide(_ options: [String], entered: Bool, management: Bool) -> ManagementEntryDecision {
            ManagementEntryPolicy.decide(ManagementEntryContext(options: options, hasEnteredMain: entered,
                                                                 managementAvailable: management))
        }

        // 1. 首次正常启动（无参数、从未确认进入、有管理窗口）→ 只显示管理窗口。
        expect(decide([], entered: false, management: true) == .managementOnly,
               "first plain launch with management waits in management window")
        expect(decide([], entered: false, management: true).startsInManagement,
               "managementOnly decision is the only startsInManagement case")

        // 2. 已成功确认进入过 → 沿用原正常启动（显示主界面）。
        expect(decide([], entered: true, management: true) == .main, "already entered keeps normal main launch")
        expect(decide([], entered: true, management: false) == .main, "already entered without management keeps main")

        // 3. 没有管理窗口 → 主界面（不能等一个不存在的管理窗口）。
        expect(decide([], entered: false, management: false) == .main, "no management window falls back to main")

        // 4. 显式入口一律不走管理窗口（四种 entered/management 组合）。
        let explicit: [(String, [String])] = [
            ("--home", ["--home"]),
            ("--recover-game", ["--recover-game", UUID().uuidString]),
            ("--auto-home", ["--auto-home", "42"]),
            ("--wizard", ["--wizard"]),
            ("--connect-nas", ["--connect-nas"]),
            ("--mock", ["--mock"]),
            ("--files", ["--files"]),
            ("--play-file", ["--play-file", "/tmp/movie.mkv"]),
            ("unknown option", ["--not-a-real-option"]),
            ("options with extra tokens", ["--home", "--wizard"]),
            ("empty option token", [""])
        ]
        for (name, options) in explicit {
            let allMain = [false, true].allSatisfy { entered in
                [false, true].allSatisfy { management in
                    decide(options, entered: entered, management: management) == .main
                }
            }
            expect(allMain, "explicit entry \(name) never starts in management")
        }

        // 5. 未进入主界面时关闭管理窗口：仅「未进入 + 没有其它可见窗口」才退出进程。
        func terminate(entered: Bool, otherVisible: Bool) -> Bool {
            ManagementEntryPolicy.shouldTerminateAfterManagementClose(hasEnteredMain: entered,
                                                                     hasOtherVisibleWindow: otherVisible)
        }
        expect(terminate(entered: false, otherVisible: false),
               "close before entering with no other visible window terminates")
        expect(!terminate(entered: false, otherVisible: true),
               "close before entering while another window is visible does not terminate")
        expect(!terminate(entered: true, otherVisible: true),
               "close after entering with main window visible does not terminate")
        expect(!terminate(entered: true, otherVisible: false),
               "close after entering never force-terminates")

        // 6. 确认弹窗文案 / 按钮 / 偏好键：按用户原话与既有管理偏好域。
        let phrase = "建议您在完成全部需要键盘鼠标设置的项目后进入主界面"
        expect(ManagementEntryPolicy.enterMainConfirmationMessage.contains(phrase),
               "confirmation message contains the user's exact sentence")
        expect(ManagementEntryPolicy.enterMainButtonTitle == "进入主界面"
               && ManagementEntryPolicy.enterMainCancelTitle == "取消",
               "confirmation buttons are 进入主界面 / 取消")
        expect(ManagementEntryPolicy.enterMainConfirmationTitle == "进入主界面？",
               "confirmation title is 进入主界面？")
        expect(ManagementEntryPolicy.mainEnteredDefaultsKey == "main.entered.V1.0",
               "main-entered preference key is main.entered.V1.0")
        expect(ManagementEntryPolicy.managementFrontedDefaultsKey == "management.fronted.V1.0",
               "legacy first-management marker key is management.fronted.V1.0")
        expect(ManagementEntryPolicy.mainEnteredDefaultsKey != ManagementEntryPolicy.managementFrontedDefaultsKey,
               "new and legacy preference keys are distinct")

        // 7. 1.5.0.33：每个版本号第一次正常启动先到管理页（标记按 build token 隔离）。
        let build32 = "1.5.0#1.5.0#dev32"
        let build33 = "1.5.0#1.5.0#dev33"
        expect(ManagementEntryPolicy.mainEnteredDefaultsKey(forBuild: build32)
               == "main.entered.1.5.0#1.5.0#dev32", "build-scoped key derives from the build token")
        expect(ManagementEntryPolicy.mainEnteredDefaultsKey(forBuild: build32)
               != ManagementEntryPolicy.mainEnteredDefaultsKey(forBuild: build33),
               "adjacent dev snapshots use different entered-marks")
        expect(ManagementEntryPolicy.buildToken(info: [
            "CFBundleShortVersionString": "1.5.0", "CFBundleVersion": "1.5.0",
            "MTDevelopmentRevision": 33]) == build33, "build token includes dev revision")
        expect(ManagementEntryPolicy.buildToken(info: [
            "CFBundleShortVersionString": "1.5.0", "CFBundleVersion": "1.5.0"]) == "1.5.0#1.5.0",
               "formal build token has no dev revision")
        expect(ManagementEntryPolicy.buildToken(info: [:]) == nil, "empty info has no token")

        // 8. 偏好域往返（临时 suite，写完清理）：本 build 确认后才放行；旧 V1.0 标记不放行新版本。
        let suite = "MacTheater.ManagementEntryCheck.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            FileHandle.standardError.write(Data("FAIL: cannot create temporary UserDefaults suite\n".utf8))
            exit(1)
        }
        defaults.removePersistentDomain(forName: suite)
        expect(!ManagementEntryPolicy.hasEnteredMain(defaults, build: build33),
               "fresh management domain has not entered main for this build")
        // 旧版遗留的 V1.0 标记不能让新版本跳过管理窗口。
        defaults.set(true, forKey: ManagementEntryPolicy.mainEnteredDefaultsKey)
        expect(!ManagementEntryPolicy.hasEnteredMain(defaults, build: build33),
               "legacy main.entered.V1.0 must not bypass a new build's first-launch management")
        expect(decide([], entered: ManagementEntryPolicy.hasEnteredMain(defaults, build: build33),
                      management: true) == .managementOnly,
               "state machine: new build without its own mark starts in management")
        ManagementEntryPolicy.markMainEntered(defaults, build: build33)
        expect(ManagementEntryPolicy.hasEnteredMain(defaults, build: build33),
               "confirming entry marks this build as entered")
        expect(!ManagementEntryPolicy.hasEnteredMain(defaults, build: build32),
               "confirming 33 does not grant entry to another version")
        expect(decide([], entered: ManagementEntryPolicy.hasEnteredMain(defaults, build: build33),
                      management: true) == .main,
               "state machine: same build after confirmation goes straight to main")
        expect(defaults.bool(forKey: ManagementEntryPolicy.managementFrontedDefaultsKey),
               "confirmed entry also marks management.fronted.V1.0 legibly")
        // 9. 1.5.0.33「重启并回到管理菜单」：清掉所有版本标记与页偏好；重新拉起脚本等待本 PID 退出后 open -n。
        defaults.set(true, forKey: ManagementEntryPolicy.mainEnteredDefaultsKey)
        defaults.set(true, forKey: ManagementEntryPolicy.mainEnteredDefaultsKey(forBuild: build32))
        defaults.set(true, forKey: ManagementEntryPolicy.managementFrontedDefaultsKey)
        defaults.set("remote", forKey: "page")
        ManagementEntryPolicy.resetForManagementRestart(defaults)
        expect(!ManagementEntryPolicy.hasEnteredMain(defaults, build: build33)
               && !ManagementEntryPolicy.hasEnteredMain(defaults, build: build32)
               && !defaults.bool(forKey: ManagementEntryPolicy.mainEnteredDefaultsKey)
               && !defaults.bool(forKey: ManagementEntryPolicy.managementFrontedDefaultsKey)
               && defaults.string(forKey: "page") == nil,
               "restart to management clears entered marks and saved management page")
        expect(decide([], entered: ManagementEntryPolicy.hasEnteredMain(defaults, build: build33), management: true) == .managementOnly,
               "after restart-to-management reset, next plain launch starts in management only")
        let script = ManagementEntryPolicy.relaunchAfterExitScript(bundlePath: "/Applications/MacTheater 1.5.0.5（开发版）.app", pid: 12345)
        expect(script.contains("kill -0 12345") && script.contains("/usr/bin/open -n '")
               && script.contains("MacTheater 1.5.0.5（开发版）.app'"),
               "relaunch script waits for the old pid then opens the same bundle")
        let quoted = ManagementEntryPolicy.relaunchAfterExitScript(bundlePath: "/tmp/O'Brien's App.app", pid: 1)
        expect(quoted.contains("'/tmp/O'\\''Brien'\\''s App.app'"),
               "relaunch script shell-quotes a bundle path containing a single quote")
        defaults.removePersistentDomain(forName: suite)
        expect(ManagementEntryPolicy.hasEnteredMain(defaults, build: build33) == false,
               "temporary preference suite cleaned up")

        print("ManagementEntry: \(passed) PASS, 0 FAIL")
    }
}
