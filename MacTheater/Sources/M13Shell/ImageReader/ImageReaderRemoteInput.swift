// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: ImageReaderRemoteInput.swift · 责任: 手机遥控语义事件 → 图片阅读器命令（1.3.7）
//
// 手机遥控不走 ImageReader 自己的 GameController / 键盘监听；阅读器打开时由 ShellApp 的
// remoteInputTask（以及 RemoteGestureRouter 的 seek 分支）在进入 M13 输入流之前直接调用这里映射并消费，
// 避免按键被 ShellPageSession 的 `reader.isOpen` 分支吞掉，也避免再进 inputs 造成双触发。

import Foundation

/// 手机遥控（`MTInputEvent`）到图片阅读器语义命令的纯映射与路由判定。
public enum ImageReaderRemoteInput {
    /// 方向键/左摇杆单步平移的视口比例，与键盘方向键一致（左/右/上/下）。
    public static let panStep: Double = 0.08

    /// 映射手机按键/事件到阅读器命令；`nil` 表示不消费（交给原路径：menu/openSettings、stop、音量、
    /// 文本、未知 seek 及键盘字母键等）。
    ///
    /// 约定（1.3.7 §2.2）：小白点/B/Esc/退格 → 关闭；A/Enter → 下一张（失败态 = 重试）；X → 上一张；
    /// Y → 适屏；View → HUD；方向/十字键 → 平移；LB/RB → 上一张/下一张；LT/RT → 缩小/放大；
    /// Menu / Xbox 圆键不映射。
    public static func command(for event: MTInputEvent) -> ImageReaderCommand? {
        switch event {
        case .back, .key(.escape), .key(.backspace):
            return .close
        case .confirm, .key(.enter):
            return .next
        case .subtitle:
            return .previous
        case .audioTrack:
            return .resetView
        case .playPause:
            return .showHUD
        case .move(.left), .key(.left):
            return .panByViewportFraction(dx: -panStep, dy: 0)
        case .move(.right), .key(.right):
            return .panByViewportFraction(dx: panStep, dy: 0)
        case .move(.up), .key(.up):
            return .panByViewportFraction(dx: 0, dy: -panStep)
        case .move(.down), .key(.down):
            return .panByViewportFraction(dx: 0, dy: panStep)
        case .seek(let deltaMs):
            // LT/RT（±60s，或任意 |delta| >= 30s）缩放；LB/RB（±10s，或其它非零小步长）翻页；0 不消费。
            if abs(deltaMs) >= 30_000 {
                if deltaMs < 0 { return .zoomOut }
                if deltaMs > 0 { return .zoomIn }
                return nil
            }
            if deltaMs < 0 { return .previous }
            if deltaMs > 0 { return .next }
            return nil
        case .menu, .openSettings, .stop, .volume, .volumeDelta, .textInput, .key:
            // Menu / Xbox 圆键不消费（交给原路径/快捷菜单）；stop、音量、文本与其余键盘键不映射。
            return nil
        }
    }

    /// 手机遥控路由判定：仅当图片阅读器打开、页面未被覆盖、且没有 overlay 级提示时，才由阅读器消费映射到的命令。
    ///
    /// - Parameters:
    ///   - event: 手机遥控语义事件。
    ///   - reader: 当前图片阅读器（`session.files?.slice.imageReader`）。
    ///   - coversPage: 快捷菜单/设置/退出等覆盖页面时为 true；`nil` 表示未安装 workspace（按未覆盖处理）。
    ///   - overlayPresented: 当前有 overlay 级提示（`alerts.current?.surface == .overlay`）时为 true。
    /// - Returns: 应消费的阅读器命令；条件不满足或事件未映射时为 `nil`（继续原路径）。
    @MainActor
    public static func command(for event: MTInputEvent, reader: ImageReaderController?,
                               coversPage: Bool?, overlayPresented: Bool) -> ImageReaderCommand? {
        guard let reader, reader.isOpen, coversPage != true, !overlayPresented else { return nil }
        return command(for: event)
    }
}
