// SPDX-License-Identifier: GPL-3.0-or-later
// 1.3.8 缺陷二：屏幕键盘打开时手机输入的纯映射（action / seek / text / MTInputEvent）与远程桥行为。
//
// 本文件只做可在默认 `swift test` 直接运行的纯逻辑与闭包注入测试；不依赖 AppKit 窗口或真实键盘。
import Foundation
import Testing

@testable import M13Shell

// MARK: - action 映射

/// 手机 action 名 → 键盘意图：方向/确认/提交/取消/候选翻页与水平滑动复用；其余在键盘上下文不消费。
///
/// - Note: `confirm`（A 键）是确认当前焦点键；`pressEnter`（手机回车）是提交当前键盘缓冲并关闭。
///   二者语义不同，不能合并。
@Test func remoteKeyboardActionMappingCoversKeyboardControls() {
    let expected: [(String, RemoteKeyboardIntent)] = [
        ("up", .move(.up)), ("down", .move(.down)),
        ("left", .move(.left)), ("right", .move(.right)),
        ("confirm", .confirm), ("pressEnter", .submit),
        ("back", .cancel),
        ("pagePrev", .pagePrev), ("browserBack", .pagePrev),
        ("pageNext", .pageNext), ("browserForward", .pageNext),
    ]
    for (name, intent) in expected {
        #expect(RemoteKeyboardInput.intent(forAction: name) == intent, "action \(name)")
    }
    // A 确认与手机回车不可混淆：confirm 只确认焦点，pressEnter 才提交并关闭键盘。
    #expect(RemoteKeyboardInput.intent(forAction: "confirm") == .confirm)
    #expect(RemoteKeyboardInput.intent(forAction: "pressEnter") == .submit)
    #expect(RemoteKeyboardInput.intent(forAction: "pressEnter") != .confirm)
    // 键盘上下文不消费的动作返回 nil：调用方（main.swift）在键盘打开时直接回 true 消费。
    let unmapped = [
        "menu", "playPause", "stop", "subtitle", "audioTrack",
        "openSettings", "settings", "nextImage", "previousImage",
        "", "UP", "Confirm", "confirm ", " pageNext", "pageNext2", "unknown",
    ]
    for name in unmapped {
        #expect(RemoteKeyboardInput.intent(forAction: name) == nil, "action \(name)")
    }
}

// MARK: - seek 映射

/// LB/RB/RT 的 seek 步长与物理 `KeyboardInputMapping` 对齐：±10000 翻页、+60000 退格；其余不消费。
@Test func remoteKeyboardSeekMappingAlignsWithPhysicalMapping() {
    #expect(RemoteKeyboardInput.pageSeekMilliseconds == 10_000)
    #expect(RemoteKeyboardInput.deleteSeekMilliseconds == 60_000)
    #expect(RemoteKeyboardInput.intent(forSeekMs: -10_000) == .pagePrev)
    #expect(RemoteKeyboardInput.intent(forSeekMs: 10_000) == .pageNext)
    #expect(RemoteKeyboardInput.intent(forSeekMs: 60_000) == .delete)

    // 边界与未映射值：LT（-60000）不消费，0、相邻步长、其他倍率与极值均返回 nil。
    let ignored: [Int64] = [
        -60_000, -60_001, -59_999, -10_001, -9_999, -1, 0, 1, 9_999, 10_001,
        20_000, 30_000, 59_999, 60_001, 120_000, 3_600_000, -3_600_000,
        Int64.min, Int64.max,
    ]
    for delta in ignored {
        #expect(RemoteKeyboardInput.intent(forSeekMs: delta) == nil, "seek \(delta)")
    }
}

// MARK: - 文本框映射

/// 手机文本框 + 退格次数 → `.edit`：负数归零、超过 128 截断；空文本且 0 退格返回 nil（无需发送）。
@Test func remoteKeyboardTextMappingNormalizesBackspacesAndEmptyInput() {
    #expect(RemoteKeyboardInput.maxBackspaces == 128)

    // 无实际动作 → nil。
    #expect(RemoteKeyboardInput.intent(text: "", backspaces: 0) == nil)
    #expect(RemoteKeyboardInput.intent(text: "", backspaces: -1) == nil)
    #expect(RemoteKeyboardInput.intent(text: "", backspaces: Int.min) == nil)

    // 只插入、只退格、先退格再插入。
    #expect(RemoteKeyboardInput.intent(text: "你好", backspaces: 0) == .edit(text: "你好", backspaces: 0))
    #expect(RemoteKeyboardInput.intent(text: "", backspaces: 1) == .edit(text: "", backspaces: 1))
    #expect(RemoteKeyboardInput.intent(text: "", backspaces: 128) == .edit(text: "", backspaces: 128))
    #expect(RemoteKeyboardInput.intent(text: "abc", backspaces: 2) == .edit(text: "abc", backspaces: 2))
    #expect(RemoteKeyboardInput.intent(text: "a😀b\n", backspaces: 3) == .edit(text: "a😀b\n", backspaces: 3))

    // 负数按 0 处理。
    #expect(RemoteKeyboardInput.intent(text: "abc", backspaces: -5) == .edit(text: "abc", backspaces: 0))
    #expect(RemoteKeyboardInput.intent(text: "abc", backspaces: Int.min) == .edit(text: "abc", backspaces: 0))

    // 退格上限 128（与手势路由/WorkspaceGamepad 执行上限一致）。
    #expect(RemoteKeyboardInput.intent(text: "x", backspaces: 128) == .edit(text: "x", backspaces: 128))
    #expect(RemoteKeyboardInput.intent(text: "x", backspaces: 129) == .edit(text: "x", backspaces: 128))
    #expect(RemoteKeyboardInput.intent(text: "", backspaces: 10_000) == .edit(text: "", backspaces: 128))
    #expect(RemoteKeyboardInput.intent(text: "x", backspaces: Int.max) == .edit(text: "x", backspaces: 128))
}

// MARK: - MTInputEvent 映射

/// 已入队的 `MTInputEvent` → 键盘意图：仅 move/confirm/back/seek 有键盘语义，其余返回 nil。
@Test func remoteKeyboardEventMappingOnlyCoversKeyboardSemantics() {
    #expect(RemoteKeyboardInput.intent(for: .move(.up)) == .move(.up))
    #expect(RemoteKeyboardInput.intent(for: .move(.down)) == .move(.down))
    #expect(RemoteKeyboardInput.intent(for: .move(.left)) == .move(.left))
    #expect(RemoteKeyboardInput.intent(for: .move(.right)) == .move(.right))
    #expect(RemoteKeyboardInput.intent(for: .confirm) == .confirm)
    // `.confirm` 事件（A 键）仍确认焦点，不升级成提交；手机回车走动作 pressEnter 或 .submit 手势。
    #expect(RemoteKeyboardInput.intent(for: .confirm) != .submit)
    #expect(RemoteKeyboardInput.intent(for: .back) == .cancel)
    #expect(RemoteKeyboardInput.intent(for: .seek(deltaMs: -10_000)) == .pagePrev)
    #expect(RemoteKeyboardInput.intent(for: .seek(deltaMs: 10_000)) == .pageNext)
    #expect(RemoteKeyboardInput.intent(for: .seek(deltaMs: 60_000)) == .delete)

    // seek 未映射值与所有非键盘事件 → nil（由调用方消费，不落到被遮挡页面）。
    let unmapped: [MTInputEvent] = [
        .seek(deltaMs: -60_000), .seek(deltaMs: 0), .seek(deltaMs: 20_000),
        .menu, .playPause, .stop, .volume(0.5), .volumeDelta(0.1),
        .subtitle, .audioTrack, .openSettings, .textInput("abc"), .key(.enter), .key(.escape),
    ]
    for event in unmapped {
        #expect(RemoteKeyboardInput.intent(for: event) == nil)
    }
}

// MARK: - RemoteKeyboardBridge

/// 桥只在屏幕键盘呈现时转发；`send` 返回 `perform` 结果，键盘关闭后立即停止转发。
@Test @MainActor func remoteKeyboardBridgeForwardsOnlyWhilePresenting() {
    let bridge = RemoteKeyboardBridge()
    var sent: [RemoteKeyboardIntent] = []

    // 未绑定 / 未打开：不转发，返回 false。
    #expect(!bridge.isActive)
    #expect(!bridge.send(.confirm))
    #expect(sent.isEmpty)

    bridge.perform = { intent in
        sent.append(intent)
        return true
    }
    // 仅绑定 perform、isPresenting 未绑定 → 视为未打开。
    #expect(!bridge.isActive)
    #expect(!bridge.send(.confirm))
    #expect(sent.isEmpty)

    bridge.isPresenting = { true }
    #expect(bridge.isActive)
    #expect(bridge.send(.move(.left)))
    #expect(sent == [.move(.left)])
    #expect(bridge.send(.edit(text: "hi", backspaces: 2)))
    #expect(sent == [.move(.left), .edit(text: "hi", backspaces: 2)])
    #expect(bridge.send(.pageNext))
    #expect(sent.last == .pageNext)

    // perform 返回 false 时如实回 false（例如键盘刚结束会话）。
    bridge.perform = { intent in
        sent.append(intent)
        return false
    }
    #expect(!bridge.send(.cancel))
    #expect(sent.last == .cancel)

    // 键盘关闭：isActive 立即为 false，不再调用 perform。
    bridge.isPresenting = { false }
    #expect(!bridge.isActive)
    let countBefore = sent.count
    #expect(!bridge.send(.confirm))
    #expect(sent.count == countBefore)
}

/// 无 `perform` 闭包时，即使 isActive 为 true，`send` 也返回 false 且不崩溃。
@Test @MainActor func remoteKeyboardBridgeWithoutPerformReturnsFalse() {
    let bridge = RemoteKeyboardBridge()
    bridge.isPresenting = { true }
    #expect(bridge.isActive)
    #expect(!bridge.send(.confirm))
    #expect(!bridge.send(.edit(text: "x", backspaces: 1)))
}

/// 一次点击只应产生一个意图：验证 `send` 每次只调用一次 `perform`（无重复投递）。
@Test @MainActor func remoteKeyboardBridgeSendsExactlyOncePerCall() {
    let bridge = RemoteKeyboardBridge()
    bridge.isPresenting = { true }
    var calls = 0
    bridge.perform = { _ in calls += 1; return true }
    #expect(bridge.send(.delete))
    #expect(calls == 1)
    #expect(bridge.send(.pagePrev))
    #expect(calls == 2)

    bridge.isPresenting = { false }
    #expect(!bridge.send(.delete))
    #expect(calls == 2)
}
