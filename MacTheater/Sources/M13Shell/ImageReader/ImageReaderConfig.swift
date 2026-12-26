// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: ImageReaderConfig.swift · 责任: 全部可调参数（缩放/平移/预加载/HUD/输入）
//
// 参数集中在这里，安装方不需要改其它文件就能调整手感；默认值按 10-foot UI + Xbox 手柄调过。

import CoreGraphics
import Foundation

public struct ImageReaderConfig: Sendable, Equatable {
    /// 最小缩放（1.0 = 适屏，整张图完整可见）。
    public var minZoom: Double = 1.0
    /// 最大缩放。投影下 8 倍足够读到漫画小字，再大只会看到像素。
    public var maxZoom: Double = 8.0
    /// 键盘 / 单击缩放的倍率。
    public var keyboardZoomRatio: Double = 1.25
    /// 按住 Y+RT/Y+LT 时，每放大一倍（octave）所需秒数。0.9s ≈ 从 1× 到 8× 约 2.7s。
    public var zoomSecondsPerOctave: Double = 0.9
    /// 右摇杆推满时的平移速度（视口宽/秒）。0.45 ≈ 2.2 秒横穿一屏。
    public var panSpeedViewportPerSecond: Double = 0.45
    /// 右摇杆死区（归一化幅度）。Xbox 手柄常见漂移 0.08–0.15。
    public var panDeadzone: Double = 0.15
    /// 切到下一张时是否保留当前缩放/位置。默认关闭：换页回到适屏，行为可预期。
    public var preserveViewAcrossImages: Bool = false
    /// 最后一张再按下一张是否循环到第一张。默认关闭，并提示“已经是最后一张”。
    public var wrapNavigation: Bool = false
    /// HUD 自动隐藏秒数；任意操作会重新显示。
    public var hudAutoHideSeconds: Double = 2.5
    /// 解码位图最长边像素。4K 输出下 4096 已覆盖 1:1 细节；再大只会挤占内存。
    public var maxDecodedPixelSize: Int = 4096
    /// 原始文件字节上限的默认值（宿主读 NAS 前也应据此预检文件大小）。
    public static let defaultMaxSourceBytes: Int = 256 * 1024 * 1024
    /// 原始文件字节上限。漫画单页通常 1–20MB；超过该值直接拒绝，避免拉大文件卡死。
    public var maxSourceBytes: Int = ImageReaderConfig.defaultMaxSourceBytes
    /// 解码缓存条目数（当前图 + 前后预加载）。每条上限由 maxDecodedPixelSize 决定。
    public var cacheCountLimit: Int = 4
    /// 当前图前后各预加载几张。1 足够让“下一张”即时出图。
    public var preloadNeighborCount: Int = 1
    /// 是否接管手柄（Y+RT/Y+LT、右摇杆、A/X/B）。关闭后只能由宿主转发命令。
    public var enableGamepad: Bool = true
    /// 是否安装键盘本地监听（回车/空格下一张，Esc 退出，+/- 缩放，方向键平移）。
    public var enableKeyboard: Bool = true

    public init() {}
}
