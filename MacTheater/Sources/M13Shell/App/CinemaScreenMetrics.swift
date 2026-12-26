// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import Foundation

/// Screen description and full-window fitting policy shared by the host and tests.
/// SwiftUI still derives its actual layout from the hosting view bounds; this type only
/// records the output that changed and decides when the borderless cinema window must resize.
public struct CinemaScreenMetrics: Equatable, Sendable {
    public let name: String
    public let logicalWidth: Int
    public let logicalHeight: Int
    public let backingScale: Double
    public init(name: String, logicalWidth: Int, logicalHeight: Int, backingScale: Double) {
        self.name = name
        self.logicalWidth = max(1, logicalWidth)
        self.logicalHeight = max(1, logicalHeight)
        self.backingScale = backingScale.isFinite && backingScale > 0 ? backingScale : 1
    }
    public var renderWidth: Int { Int((Double(logicalWidth) * backingScale).rounded()) }
    public var renderHeight: Int { Int((Double(logicalHeight) * backingScale).rounded()) }
    public var description: String {
        "\(name) · \(renderWidth) × \(renderHeight) 渲染像素"
    }
}

public enum CinemaScreenFit {
    /// A borderless cinema window covers the whole output. Values are compared with a
    /// sub-point tolerance because WindowServer can report fractional screen frames.
    public static func needsResize(windowFrame: CGRect, screenFrame: CGRect) -> Bool {
        guard !screenFrame.isNull, !screenFrame.isEmpty, screenFrame.width > 0, screenFrame.height > 0 else { return false }
        return abs(windowFrame.minX - screenFrame.minX) > 0.5
            || abs(windowFrame.minY - screenFrame.minY) > 0.5
            || abs(windowFrame.width - screenFrame.width) > 0.5
            || abs(windowFrame.height - screenFrame.height) > 0.5
    }
    public static func fittedFrame(_ screenFrame: CGRect) -> CGRect { screenFrame }
}
