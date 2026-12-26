// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: KeyboardDesign.swift · 责任: 屏幕键盘的设计单位令牌（镜像 M13 MTDesign，M09 不依赖 M13Shell）

import SwiftUI

/// 屏幕键盘用的设计单位与色板。
///
/// - Note: M09 不能 import M13Shell，因此在模块内镜像一组与 `MTDesign` 同值的令牌；
///   两处取值若调整需保持同步（3 米可读、暗色、焦点描边）。设计画布按 1920×1080 逻辑尺寸估算。
enum KeyboardDesign {
    // MARK: - 色板（与 M13 Design/Tokens.swift 同值）

    static let backgroundRGB: UInt32 = 0x0B0D10
    static let cardRGB: UInt32 = 0x16191F
    static let primaryTextRGB: UInt32 = 0xF2F4F8
    static let secondaryTextRGB: UInt32 = 0x98A2B3
    static let dangerRGB: UInt32 = 0xE5484D
    static let successRGB: UInt32 = 0x30A46C
    /// 焦点描边色（M13 未定义强调色，这里取与暗底对比度足够的冷蓝）。
    static let focusRGB: UInt32 = 0x5B9CFF

    static let background = color(backgroundRGB)
    static let card = color(cardRGB)
    static let primaryText = color(primaryTextRGB)
    static let secondaryText = color(secondaryTextRGB)
    static let danger = color(dangerRGB)
    static let success = color(successRGB)
    static let focus = color(focusRGB)

    // MARK: - 字号（3 米可读：主要文字均 ≥ 28pt）

    /// 大标题（提示/结果行）。
    static let largeTitle: CGFloat = 64
    /// 标题（prompt）。
    static let title: CGFloat = 48
    /// 正文（候选、按键主标签）。
    static let body: CGFloat = 32
    /// 次要文字（页码、提示）。
    static let secondary: CGFloat = 28
    /// 不允许再小的可读字号。
    static let minimum: CGFloat = 18

    /// 输入显示区字号（当前输入文本）。
    static let displayFont: CGFloat = 40
    /// 候选字号。
    static let candidateFont: CGFloat = 32
    /// 按键主标签字号。
    static let keyFont: CGFloat = 30
    /// 按键提示字号（九宫格数字键下方的字母，辅助信息）。
    static let keyHintFont: CGFloat = 28

    // MARK: - 间距与圆角（与 M13 同值）

    static let space8: CGFloat = 8
    static let space16: CGFloat = 16
    static let space24: CGFloat = 24
    static let space32: CGFloat = 32
    static let space48: CGFloat = 48
    static let space64: CGFloat = 64

    static let cardRadius: CGFloat = 20
    static let buttonRadius: CGFloat = 12
    static let focusStroke: CGFloat = 3
    static let focusGlowRadius: CGFloat = 10

    // MARK: - 屏幕键盘专用尺寸

    /// 底部面板最大高度（逻辑点）；实际取屏幕高度的比例上限。
    static let panelMaxHeight: CGFloat = 760
    /// 面板高度占屏幕比例上限。
    static let panelHeightRatio: CGFloat = 0.80
    /// 按键最小高度，保证 3 米可读。
    static let keyMinHeight: CGFloat = 56
    /// 按键最大高度。
    static let keyMaxHeight: CGFloat = 84
    /// 键网格行间距。
    static let keyRowSpacing: CGFloat = 8
    /// 键网格列间距。
    static let keyColumnSpacing: CGFloat = 8
    /// 面板内边距。
    static let panelPadding: CGFloat = 20

    // MARK: - 动画

    static let focusDuration = 0.120
    static let pageDuration = 0.220
    /// 候选翻页动画时长。
    static let candidateDuration = 0.150

    /// 由 RGB 值构造 sRGB 颜色。
    ///
    /// - Parameter rgb: 形如 `0x0B0D10` 的 24 位 sRGB 值。
    /// - Returns: 对应颜色。
    /// - Note: 纯函数；不访问屏幕色彩配置。
    private static func color(_ rgb: UInt32) -> Color {
        Color(.sRGB,
              red: Double((rgb >> 16) & 0xFF) / 255,
              green: Double((rgb >> 8) & 0xFF) / 255,
              blue: Double(rgb & 0xFF) / 255)
    }
}
