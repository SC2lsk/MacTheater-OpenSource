// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M02 · 文件: GeometryResolver.swift · 责任: 设计单位、等比缩放与物理像素映射
import Foundation

public struct MTDisplayProfile: Codable, Sendable, Equatable {
    public let displayId: UInt32
    public let pixelWidth, pixelHeight: Int
    public let refreshHz, scale: Double
    public let overscanPct: Int
    /// 以 1920×1080 设计坐标表示，不含输出像素黑边。
    public let safeRect: CGRect
    public let isHDRCapable, isExternal, frameRateSwitchable: Bool
}

public enum GeometryResolver {
    public static let designSize = CGSize(width: 1920, height: 1080)

    /// 非标准输出明确采用等比小数缩放；只在多余方向居中留黑边。
    public static func scale(width: Int, height: Int) -> Double {
        min(Double(width) / designSize.width, Double(height) / designSize.height)
    }

    public static func safeRect(overscanPct: Int) -> CGRect {
        let fraction = Double(min(8, max(0, overscanPct))) / 100
        return CGRect(origin: .zero, size: designSize).insetBy(dx: designSize.width * fraction,
                                                                dy: designSize.height * fraction)
    }

    public static func toPixels(_ rect: CGRect, profile: MTDisplayProfile) -> CGRect {
        let s = profile.scale
        let x = (Double(profile.pixelWidth) - s * designSize.width) / 2
        let y = (Double(profile.pixelHeight) - s * designSize.height) / 2
        return CGRect(x: x + rect.origin.x * s, y: y + rect.origin.y * s,
                      width: rect.width * s, height: rect.height * s)
    }
}
