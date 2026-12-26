// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: HomeFixture.swift · 责任: 提供逻辑尺寸、安全区与初始焦点夹具
import Foundation

/// 模拟显示配置；不读屏幕、不改变显示模式。
/// - Returns: 不可变的首页几何与焦点输入。
/// - Throws: 无。
/// - Note: 可跨线程传递，存储 O(1)。
public struct HomeFixture: Sendable {
    /// 输出像素宽高，仅用于计算逻辑尺寸。
    /// - Returns: 初始化时的正有限像素尺寸。
    /// - Throws: 无。
    /// - Note: 线程安全，O(1)。
    public let pixelSize: CGSize
    /// 像素到逻辑点的比例。
    /// - Returns: 每个逻辑点对应的像素数。
    /// - Throws: 无。
    /// - Note: 线程安全，O(1)。
    public let backingScale: CGFloat
    /// 每一边相对于该轴尺寸的内缩比例。
    /// - Returns: 0 至 0.08 的闭区间值。
    /// - Throws: 无。
    /// - Note: 线程安全，O(1)。
    public let safeAreaFraction: CGFloat
    /// 行优先排列的模拟焦点编号。
    /// - Returns: 六入口中选定项的零基索引。
    /// - Throws: 无。
    /// - Note: 线程安全，O(1)。
    public let focusedIndex: Int

    /// 从已知输出构造测试夹具，不依赖 M02。
    /// - Parameters:
    ///   - pixelSize: 输出像素宽高，均需为有限正数。
    ///   - backingScale: 有限正比例，4K 夹具传 2。
    ///   - safeAreaFraction: 每边内缩比例，0 至 0.08。
    ///   - focusedIndex: 0 至 5 的模拟焦点。
    /// - Returns: 保存对应配置的首页夹具。
    /// - Throws: 无；非法参数违反测试夹具前置条件。
    /// - Note: 线程安全，O(1)。
    public init(pixelSize: CGSize, backingScale: CGFloat, safeAreaFraction: CGFloat,
                focusedIndex: Int = 0) {
        precondition(pixelSize.width.isFinite && pixelSize.height.isFinite &&
                     pixelSize.width > 0 && pixelSize.height > 0)
        precondition(backingScale.isFinite && backingScale > 0)
        precondition((0...0.08).contains(safeAreaFraction))
        precondition(Strings.entries.indices.contains(focusedIndex))
        self.pixelSize = pixelSize
        self.backingScale = backingScale
        self.safeAreaFraction = safeAreaFraction
        self.focusedIndex = focusedIndex
    }

    /// 输出的逻辑尺寸，用于布局，避免 4K/2× 重复放大。
    /// - Returns: 像素宽高分别除以比例的点数。
    /// - Throws: 无。
    /// - Note: 线程安全，O(1)。
    public var logicalSize: CGSize {
        CGSize(width: pixelSize.width / backingScale, height: pixelSize.height / backingScale)
    }

    /// 安全区在逻辑画布中的边界。
    /// - Returns: 四边按对应轴比例内缩后的点坐标矩形。
    /// - Throws: 无。
    /// - Note: 线程安全，O(1)。
    public var safeRect: CGRect {
        CGRect(origin: .zero, size: logicalSize)
            .insetBy(dx: logicalSize.width * safeAreaFraction, dy: logicalSize.height * safeAreaFraction)
    }

    /// 默认 1080p/1× 夹具。
    /// - Returns: 1920×1080 点、5% 安全区、首项聚焦。
    /// - Throws: 无。
    /// - Note: 线程安全，O(1)。
    public static let hd1080 = Self(pixelSize: CGSize(width: 1920, height: 1080), backingScale: 1, safeAreaFraction: 0.05)

    /// 默认 4K/2× 夹具。
    /// - Returns: 3840×2160 像素、1920×1080 点、5% 安全区、首项聚焦。
    /// - Throws: 无。
    /// - Note: 线程安全，O(1)。
    public static let uhd4K = Self(pixelSize: CGSize(width: 3840, height: 2160), backingScale: 2, safeAreaFraction: 0.05)
}
