// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: HomeVisibilityChecks.swift · 责任: 离屏检验首页的生命周期通知

@MainActor enum HomeVisibilityChecks {
    private enum Failure: Error { case unexpectedEvents([Bool], [Bool]) }

    static func run() throws {
        var events: [Bool] = []
        let home = HomeVisibility { events.append($0) }
        func expect(_ values: [Bool]) throws {
            guard events == values else { throw Failure.unexpectedEvents(events, values) }
        }
        home.update(active: false, visible: true)
        home.update(active: true, visible: false)
        try expect([])
        home.update(active: true, visible: true)
        home.update(active: true, visible: true)
        try expect([true])
        home.update(active: false, visible: true) // 切出
        home.update(active: false, visible: false)
        home.update(active: true, visible: true) // 切回
        home.update(active: true, visible: false) // 隐藏／遮挡
        home.update(active: true, visible: true)
        home.end() // 关窗先于终止；迟到通知不能重新请求
        home.update(active: true, visible: true)
        home.end()
        try expect([true, false, true, false, true, false])
        print("PASS: inactive, hidden, visible, duplicate, resign, return, close, late notification, terminate; no system assertion")
    }
}
