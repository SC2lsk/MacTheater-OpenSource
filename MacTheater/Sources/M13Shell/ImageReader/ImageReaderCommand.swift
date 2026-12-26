// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: ImageReaderCommand.swift · 责任: 与输入设备解耦的语义命令
//
// 手柄/键盘/宿主转发全部收敛到这一组命令；控制器只实现一次行为，便于测试与将来加手机遥控。

import Foundation

public enum ImageReaderCommand: Equatable, Sendable {
    /// 下一张。
    case next
    /// 上一张。
    case previous
    /// 关闭阅读器，回到文件列表（浏览位置保持不变）。
    case close
    /// 放大一档（键盘单击/测试用）。
    case zoomIn
    /// 缩小一档。
    case zoomOut
    /// 回到适屏。
    case resetView
    /// 重新加载当前图。
    case retry
    /// 以视口比例平移（正 dx 向右看、正 dy 向下看）。
    case panByViewportFraction(dx: Double, dy: Double)
    /// 显示 HUD（任意按键触发）。
    case showHUD
}
