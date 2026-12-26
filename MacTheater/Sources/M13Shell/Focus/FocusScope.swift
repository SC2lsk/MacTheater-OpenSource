// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: FocusScope.swift · 责任: 设计坐标、可视窗口和方向边界
import CoreGraphics
import Foundation

enum FocusAxis: Hashable { case horizontal, vertical }
enum FocusDirection: Hashable, CaseIterable {
    case up, down, left, right

    var axis: FocusAxis { self == .left || self == .right ? .horizontal : .vertical }
    var sign: CGFloat { self == .up || self == .left ? -1 : 1 }
}

struct FocusItem: Equatable {
    let id: String
    let scopeID: String
    let frame: CGRect
    var isVisible = true
    var isFocusable = true
    var isEnabled = true

    var available: Bool { isVisible && isFocusable && isEnabled && frame.usableForFocus }
}

extension CGRect {
    fileprivate var usableForFocus: Bool {
        !isNull && !isInfinite && width > 0 && height > 0 &&
        minX.isFinite && maxX.isFinite && minY.isFinite && maxY.isFinite
    }
}

/// 所有几何均使用同一设计坐标系，右/下为正。viewport 移动时不修改卡片本身的内容坐标。
struct FocusScope: Equatable {
    let id: String
    private(set) var viewport: CGRect
    let contentBounds: CGRect
    let scrollAxis: FocusAxis?
    /// 源容器显式开放的方向/目标；缺省不越界。几何门槛还须另外满足。
    let exits: [FocusDirection: Set<String>]
    private(set) var rememberedID: String?
    private let initialOrigin: CGPoint

    init(id: String, viewport: CGRect, contentBounds: CGRect, scrollAxis: FocusAxis? = nil,
         exits: [FocusDirection: Set<String>] = [:]) {
        self.id = id
        self.viewport = viewport
        self.contentBounds = contentBounds
        self.scrollAxis = scrollAxis
        self.exits = exits
        initialOrigin = viewport.origin
    }

    func sees(_ item: FocusItem) -> Bool {
        item.scopeID == id && item.available && viewport.usableForFocus &&
        viewport.intersection(item.frame).usableForFocus
    }

    func projectedCenter(of item: FocusItem) -> CGPoint {
        CGPoint(x: item.frame.midX - viewport.minX + initialOrigin.x,
                y: item.frame.midY - viewport.minY + initialOrigin.y)
    }

    private mutating func setOffset(_ offset: CGFloat, axis: FocusAxis) {
        guard viewport.usableForFocus && contentBounds.usableForFocus else { return }
        switch axis {
        case .horizontal:
            viewport.origin.x = max(contentBounds.minX, min(offset, contentBounds.maxX - viewport.width))
        case .vertical:
            viewport.origin.y = max(contentBounds.minY, min(offset, contentBounds.maxY - viewport.height))
        }
    }

    mutating func page(_ direction: FocusDirection) -> Bool {
        guard scrollAxis == direction.axis else { return false }
        let original = viewport
        let horizontal = direction.axis == .horizontal
        let position = horizontal ? viewport.minX : viewport.minY
        let size = horizontal ? viewport.width : viewport.height
        setOffset(position + direction.sign * size, axis: direction.axis)
        return viewport != original
    }

    /// 普通卡片保证滚动轴上完整可见；大于一屏的卡片展示其起始部分。
    mutating func reveal(_ item: FocusItem) {
        guard let axis = scrollAxis, item.available && item.scopeID == id else { return }
        let horizontal = axis == .horizontal
        let lower = horizontal ? item.frame.minX : item.frame.minY
        let upper = horizontal ? item.frame.maxX : item.frame.maxY
        let start = horizontal ? viewport.minX : viewport.minY
        let size = horizontal ? viewport.width : viewport.height
        if upper - lower > size || lower < start { setOffset(lower, axis: axis) }
        else if upper > start + size { setOffset(upper - size, axis: axis) }
    }

    mutating func remember(_ item: FocusItem) { rememberedID = item.id }
}
