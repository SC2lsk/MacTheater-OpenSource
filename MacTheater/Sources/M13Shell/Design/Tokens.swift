// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: Tokens.swift · 责任: 统一客厅界面的设计单位与 sRGB 色板
import SwiftUI

/// 1920×1080 逻辑画布上的设计单位。屏幕的 backing scale 只由渲染层应用。
public enum MTDesign {
    public static let backgroundRGB: UInt32 = 0x0B0D10, cardRGB: UInt32 = 0x16191F
    public static let primaryTextRGB: UInt32 = 0xF2F4F8, secondaryTextRGB: UInt32 = 0x98A2B3
    public static let dangerRGB: UInt32 = 0xE5484D, successRGB: UInt32 = 0x30A46C
    public static let background = color(backgroundRGB), card = color(cardRGB)
    public static let primaryText = color(primaryTextRGB), secondaryText = color(secondaryTextRGB)
    public static let danger = color(dangerRGB), success = color(successRGB)
    public static let largeTitle: CGFloat = 64, title: CGFloat = 48, body: CGFloat = 32
    public static let secondary: CGFloat = 24, minimum: CGFloat = 18
    public static let space8: CGFloat = 8, space16: CGFloat = 16, space24: CGFloat = 24
    public static let space32: CGFloat = 32, space48: CGFloat = 48, space64: CGFloat = 64
    public static let cardRadius: CGFloat = 20, buttonRadius: CGFloat = 12
    public static let focusStroke: CGFloat = 2, focusScale: CGFloat = 1.04, focusShadowRadius: CGFloat = 8
    public static let pageDuration = 0.220, focusDuration = 0.120, dialogDuration = 0.180

    private static func color(_ rgb: UInt32) -> Color {
        Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}
