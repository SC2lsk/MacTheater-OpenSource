// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: ManagementEntryChecks.swift
// 责任: 离屏检验「启动先管理窗口」时首页可见类通知 / HDMI 抢前台的放行闸门
//       （HomeLaunchPresentationGate；不创建真实窗口，不依赖 MTApp）。
import Foundation

@MainActor enum ManagementEntryChecks {
    private enum Failure: Error { case unexpected(String) }

    static func run() throws {
        // 默认（非先管理）启动：立刻显示影院窗口；launchDidShowCinema 之后才放行（原 backgroundAllowed 时点）。
        let normal = HomeLaunchPresentationGate(startInManagement: false)
        guard normal.ordersCinemaOnLaunch, !normal.allowsHomeNotifications, !normal.allowsHardwareForeground else {
            throw Failure.unexpected("normal launch should order cinema and hold notifications until shown")
        }
        normal.launchDidShowCinema()
        guard normal.allowsHomeNotifications, normal.allowsHardwareForeground, !normal.homeReadyObserved() else {
            throw Failure.unexpected("normal launch should allow after cinema is shown; homeReady is not a management transition")
        }
        print("PASS default launch orders cinema immediately and allows home notifications after it is shown")

        // 先管理启动：影院窗口只创建、不 orderFront；通知 / HDMI 抢前台在确认进入前保持关闭。
        let managed = HomeLaunchPresentationGate(startInManagement: true)
        guard !managed.ordersCinemaOnLaunch, !managed.allowsHomeNotifications, !managed.allowsHardwareForeground else {
            throw Failure.unexpected("management launch must not order cinema or allow home notifications")
        }
        managed.launchDidShowCinema()
        guard !managed.allowsHomeNotifications, !managed.allowsHardwareForeground else {
            throw Failure.unexpected("launchDidShowCinema must not open the gate in management mode")
        }
        print("PASS management-only launch keeps cinema hidden, home notifications and HDMI foreground blocked")

        // 管理窗口确认进入并拿到 homeReady 回执：只放行一次。
        guard managed.homeReadyObserved(), managed.allowsHomeNotifications, managed.allowsHardwareForeground else {
            throw Failure.unexpected("first homeReady should open the gate")
        }
        guard !managed.homeReadyObserved() else { throw Failure.unexpected("gate should open only once") }
        print("PASS homeReady opens the gate once; later homeReady callbacks do not re-notify")

        // 默认 false 兼容现有调用（Tests/M13Shell/T08Runner 的 --window、main.swift --home 等）。
        let defaults = HomeLaunchPresentationGate(startInManagement: false)
        guard defaults.ordersCinemaOnLaunch else { throw Failure.unexpected("default must preserve old startup") }
        print("PASS startInManagement default false preserves existing startup behavior")
    }
}
