// SPDX-License-Identifier: GPL-3.0-or-later
// 1.3.7 图片阅读器：手机遥控按键映射、路由条件与控制器最小行为（关闭/翻页/边界提示）。
import Foundation
import M13Shell
import Testing

/// 1×1 PNG（红/绿各一张），只用于构造最小阅读器数据源；不依赖外部文件。
private let redPixelPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC")!
private let greenPixelPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNg+M8AAAICAQB7CYF4AAAAAElFTkSuQmCC")!

@MainActor
private func makeTestReader() -> ImageReaderController {
    // 测试不挂 GameController / 窗口级键盘监听（阅读器自己的物理输入路径不在本组测试范围）。
    var config = ImageReaderConfig()
    config.enableGamepad = false
    config.enableKeyboard = false
    return ImageReaderController(config: config)
}

@MainActor
private func makeTwoImageSource() -> ImageReaderSource {
    ImageReaderSource(items: [
        ImageReaderItem(id: "red", title: "红色 1×1"),
        ImageReaderItem(id: "green", title: "绿色 1×1")
    ]) { item in
        item.id == "red" ? redPixelPNG : greenPixelPNG
    }
}

@MainActor
private func waitUntil(_ predicate: @MainActor () -> Bool, timeout: Duration = .seconds(5)) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if predicate() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return predicate()
}

// MARK: - 映射表（§2.2）

/// 1.3.7：手机遥控按键/事件 → 图片阅读器命令全映射；menu/openSettings 与其它事件不消费。
@Test func imageReaderRemoteInputMapsPhoneButtons() {
    typealias M = ImageReaderRemoteInput

    // 小白点点按 / B / Esc / 退格 → 关闭阅读器（回文件列表）。
    #expect(M.command(for: .back) == .close)
    #expect(M.command(for: .key(.escape)) == .close)
    #expect(M.command(for: .key(.backspace)) == .close)

    // A / Enter → 下一张（失败态由 reader 自己重试）；X → 上一张；Y → 适屏；View → HUD。
    #expect(M.command(for: .confirm) == .next)
    #expect(M.command(for: .key(.enter)) == .next)
    #expect(M.command(for: .subtitle) == .previous)
    #expect(M.command(for: .audioTrack) == .resetView)
    #expect(M.command(for: .playPause) == .showHUD)

    // 左摇杆/十字键四向 → 平移 0.08 视口（与键盘方向键一致：左/右看左右，上/下看上下）。
    #expect(M.command(for: .move(.left)) == .panByViewportFraction(dx: -0.08, dy: 0))
    #expect(M.command(for: .move(.right)) == .panByViewportFraction(dx: 0.08, dy: 0))
    #expect(M.command(for: .move(.up)) == .panByViewportFraction(dx: 0, dy: -0.08))
    #expect(M.command(for: .move(.down)) == .panByViewportFraction(dx: 0, dy: 0.08))
    #expect(M.command(for: .key(.left)) == .panByViewportFraction(dx: -0.08, dy: 0))
    #expect(M.command(for: .key(.right)) == .panByViewportFraction(dx: 0.08, dy: 0))
    #expect(M.command(for: .key(.up)) == .panByViewportFraction(dx: 0, dy: -0.08))
    #expect(M.command(for: .key(.down)) == .panByViewportFraction(dx: 0, dy: 0.08))

    // LB/RB（±10s）→ 上一张/下一张；LT/RT（±60s）→ 缩小/放大；
    // 其它非零 seek 按符号翻页（<30s）；0 不消费。
    #expect(M.command(for: .seek(deltaMs: -10_000)) == .previous)
    #expect(M.command(for: .seek(deltaMs: 10_000)) == .next)
    #expect(M.command(for: .seek(deltaMs: -60_000)) == .zoomOut)
    #expect(M.command(for: .seek(deltaMs: 60_000)) == .zoomIn)
    #expect(M.command(for: .seek(deltaMs: -30_000)) == .zoomOut)
    #expect(M.command(for: .seek(deltaMs: 30_000)) == .zoomIn)
    #expect(M.command(for: .seek(deltaMs: -20_000)) == .previous)
    #expect(M.command(for: .seek(deltaMs: 20_000)) == .next)
    #expect(M.command(for: .seek(deltaMs: 0)) == nil)

    // Menu / Xbox 圆键不映射（交给原路径/快捷菜单）；stop、音量、文本、其余键盘键不消费。
    #expect(M.command(for: .menu) == nil)
    #expect(M.command(for: .openSettings) == nil)
    #expect(M.command(for: .stop) == nil)
    #expect(M.command(for: .volume(0.5)) == nil)
    #expect(M.command(for: .volumeDelta(0.05)) == nil)
    #expect(M.command(for: .textInput("文字")) == nil)
    #expect(M.command(for: .key(.space)) == nil)
    #expect(M.command(for: .key(.letters)) == nil)
}

// MARK: - 路由条件（阅读器打开 + 无覆盖层）

/// 1.3.7：仅阅读器打开、页面未被覆盖且无 overlay 时消费；关闭后/覆盖中/未映射事件继续原路径。
@MainActor @Test func imageReaderRemoteRoutingRequiresOpenReaderAndNoOverlay() async throws {
    let reader = makeTestReader()
    defer { reader.close() }

    // 未打开：任何按键都不消费（走原路径）。
    #expect(ImageReaderRemoteInput.command(for: .back, reader: reader, coversPage: false, overlayPresented: false) == nil)
    #expect(ImageReaderRemoteInput.command(for: .back, reader: nil, coversPage: false, overlayPresented: false) == nil)

    #expect(reader.open(source: makeTwoImageSource(), startIndex: 0))
    #expect(ImageReaderRemoteInput.command(for: .back, reader: reader, coversPage: false, overlayPresented: false) == .close)
    #expect(ImageReaderRemoteInput.command(for: .confirm, reader: reader, coversPage: nil, overlayPresented: false) == .next)
    #expect(ImageReaderRemoteInput.command(for: .seek(deltaMs: -60_000),
                                           reader: reader, coversPage: false, overlayPresented: false) == .zoomOut)

    // 覆盖页面（快捷菜单/设置/退出）或 overlay 提示时不能遥控背后的阅读器。
    #expect(ImageReaderRemoteInput.command(for: .back, reader: reader, coversPage: true, overlayPresented: false) == nil)
    #expect(ImageReaderRemoteInput.command(for: .confirm, reader: reader, coversPage: true, overlayPresented: false) == nil)
    #expect(ImageReaderRemoteInput.command(for: .back, reader: reader, coversPage: false, overlayPresented: true) == nil)

    // 未映射事件在任何条件下都不消费（menu/openSettings 走原路径）。
    #expect(ImageReaderRemoteInput.command(for: .menu, reader: reader, coversPage: false, overlayPresented: false) == nil)
    #expect(ImageReaderRemoteInput.command(for: .openSettings, reader: reader, coversPage: false, overlayPresented: false) == nil)

    // 关闭后不再消费（关闭回声由 ShellPageSession 的 0.35s 窗口吞）。
    reader.close()
    #expect(!reader.isOpen)
    #expect(ImageReaderRemoteInput.command(for: .back, reader: reader, coversPage: false, overlayPresented: false) == nil)
    #expect(ImageReaderRemoteInput.command(for: .confirm, reader: reader, coversPage: false, overlayPresented: false) == nil)
}

// MARK: - 控制器最小行为（1×1 PNG 数据源）

/// 1.3.7：`ImageReaderController` 在最小 1×1 PNG 两图数据源上响应手机映射命令：
/// A→next、X→previous、LB/RB→翻页、边界提示、小白点/B→close 并记录关闭回声窗口。
@MainActor @Test(.timeLimit(.minutes(1))) func imageReaderControllerHandlesPhoneCommandsOnMinimalSource() async throws {
    let reader = makeTestReader()
    defer { reader.close() }

    #expect(reader.open(source: makeTwoImageSource(), startIndex: 0))
    #expect(reader.isOpen)
    #expect(reader.itemCount == 2)
    #expect(reader.index == 0)
    #expect(await waitUntil { reader.phase == .ready })
    #expect(reader.frame != nil)
    #expect(reader.title == "红色 1×1")

    // A / confirm → 下一张（索引立即切换，解码异步完成）。
    #expect(reader.handle(try #require(ImageReaderRemoteInput.command(for: .confirm))))
    #expect(reader.index == 1)
    #expect(await waitUntil { reader.phase == .ready && reader.title == "绿色 1×1" })

    // X / subtitle → 上一张。
    #expect(reader.handle(try #require(ImageReaderRemoteInput.command(for: .subtitle))))
    #expect(reader.index == 0)
    #expect(await waitUntil { reader.phase == .ready && reader.title == "红色 1×1" })

    // 第一张再按 LB（-10s）→ 停在第 0 张并提示；不关闭、不越界。
    #expect(reader.handle(try #require(ImageReaderRemoteInput.command(for: .seek(deltaMs: -10_000)))))
    #expect(reader.index == 0)
    #expect(reader.isOpen)
    #expect(reader.notice != nil)

    // 跳到末尾：RB（+10s）→ 第 1 张；再 A → 仍停在第 1 张并提示。
    #expect(reader.handle(try #require(ImageReaderRemoteInput.command(for: .seek(deltaMs: 10_000)))))
    #expect(reader.index == 1)
    #expect(await waitUntil { reader.phase == .ready && reader.title == "绿色 1×1" })
    #expect(reader.handle(try #require(ImageReaderRemoteInput.command(for: .confirm))))
    #expect(reader.index == 1)
    #expect(reader.notice != nil)

    // 小白点 / B（.back）→ close：会话关闭并记录关闭时间（0.35s 返回回声窗口由宿主 session 吞）。
    #expect(reader.handle(try #require(ImageReaderRemoteInput.command(for: .back))))
    #expect(!reader.isOpen)
    #expect(reader.index == 0)
    #expect(reader.shouldSwallowCloseEcho())
}
