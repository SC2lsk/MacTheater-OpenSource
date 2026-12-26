// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: ImageReaderModel.swift · 责任: 纯状态机——页码/缩放/平移/几何换算
//
// 所有几何都用与分辨率无关的归一化量：
// - `zoom`：相对“适屏”的倍数，1…maxZoom；
// - `center`：视口中心对准的图片归一化坐标（0.5, 0.5 = 图片中心；原点在左上）。
// 视口尺寸变化、画面比例变化都不会让已保存的缩放/位置跳变。
//
// 不依赖 AppKit / SwiftUI，便于在单元测试里直接断言。线程要求：值类型，任意线程安全。

import CoreGraphics
import Foundation

public struct ImageReaderModel: Equatable, Sendable {
    /// 条目总数。
    public private(set) var itemCount: Int
    /// 当前页码（0-based）。
    public private(set) var index: Int
    /// 相对适屏的缩放倍数。
    public private(set) var zoom: Double
    /// 视口中心对应的图片归一化坐标（左上原点）。
    public private(set) var center: CGPoint
    /// 当前视口尺寸（点）。
    public private(set) var viewport: CGSize
    /// 当前图片像素尺寸；未知时为零。
    public private(set) var imagePixelSize: CGSize
    /// 生效配置。
    public let config: ImageReaderConfig

    /// 无图片时使用的占位适屏尺寸；真实视口会在首帧布局后覆盖它。
    public static let fallbackViewport = CGSize(width: 1920, height: 1080)

    public init(itemCount: Int = 0, config: ImageReaderConfig = ImageReaderConfig()) {
        self.config = config
        self.itemCount = max(0, itemCount)
        self.index = 0
        self.zoom = config.minZoom
        self.center = CGPoint(x: 0.5, y: 0.5)
        self.viewport = Self.fallbackViewport
        self.imagePixelSize = .zero
    }

    // MARK: - 派生状态

    /// 当前页序号（1-based，展示用）；无条目为 0。
    public var pageNumber: Int { itemCount == 0 ? 0 : index + 1 }

    /// 缩放百分比（100 = 适屏）。界面展示用，避免在视图里做 round。
    public var zoomPercent: Int { Int((zoom * 100).rounded()) }

    public var canGoNext: Bool { config.wrapNavigation ? itemCount > 1 : index + 1 < itemCount }
    public var canGoPrevious: Bool { config.wrapNavigation ? itemCount > 1 : index > 0 }

    /// 适屏比例：图片完整放进视口时的缩放系数（等于 zoom=1 时的显示尺寸 / 像素尺寸）。
    public var fitScale: Double {
        let image = effectiveImageSize
        let view = effectiveViewport
        guard image.width > 0, image.height > 0, view.width > 0, view.height > 0 else { return 1 }
        return min(view.width / image.width, view.height / image.height)
    }

    /// zoom = 1 时的显示尺寸。
    public var fittedSize: CGSize {
        let image = effectiveImageSize
        let scale = fitScale
        return CGSize(width: image.width * scale, height: image.height * scale)
    }

    /// 当前显示尺寸（已含 zoom）。
    public var displayedSize: CGSize {
        let fitted = fittedSize
        return CGSize(width: fitted.width * zoom, height: fitted.height * zoom)
    }

    /// 当前图片在视口中的 frame（左上原点）。
    public var imageRect: CGRect {
        let displayed = displayedSize
        let view = effectiveViewport
        let x = view.width / 2 - center.x * displayed.width
        let y = view.height / 2 - center.y * displayed.height
        return CGRect(x: x, y: y, width: displayed.width, height: displayed.height)
    }

    /// 横向能否平移（图片显示宽度大于视口）。
    public var canPanHorizontally: Bool { displayedSize.width > effectiveViewport.width + 0.5 }

    /// 纵向能否平移（图片显示高度大于视口）。
    public var canPanVertically: Bool { displayedSize.height > effectiveViewport.height + 0.5 }

    /// 是否处于放大状态（任何方向超出视口）。
    public var isZoomedIn: Bool { canPanHorizontally || canPanVertically }

    // MARK: - 变更

    /// 更新视口尺寸（视图布局变化时调用）。只重新夹紧中心，不改变缩放。
    public mutating func setViewport(_ size: CGSize) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        viewport = size
        clampCenter()
    }

    /// 更新图片像素尺寸（新图解码完成时调用）。只重新夹紧中心，不改变缩放；
    /// 是否重置缩放由控制器按 `preserveViewAcrossImages` 决定。
    public mutating func setImagePixelSize(_ size: CGSize) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            imagePixelSize = .zero
            return
        }
        imagePixelSize = size
        clampCenter()
    }

    /// 选择页码；越界夹紧。`resetView` 为 true 时回到适屏并居中。
    @discardableResult
    public mutating func select(_ newIndex: Int, resetView: Bool = true) -> Bool {
        let clamped = itemCount == 0 ? 0 : min(max(0, newIndex), itemCount - 1)
        let changed = clamped != index
        index = clamped
        if resetView { self.resetView() }
        return changed
    }

    /// 下一张。到边界且未开启循环时返回 false。
    @discardableResult
    public mutating func next() -> Bool {
        guard itemCount > 0 else { return false }
        if index + 1 < itemCount {
            index += 1
            if !config.preserveViewAcrossImages { resetView() }
            return true
        }
        guard config.wrapNavigation, itemCount > 1 else { return false }
        index = 0
        if !config.preserveViewAcrossImages { resetView() }
        return true
    }

    /// 上一张。到边界且未开启循环时返回 false。
    @discardableResult
    public mutating func previous() -> Bool {
        guard itemCount > 0 else { return false }
        if index > 0 {
            index -= 1
            if !config.preserveViewAcrossImages { resetView() }
            return true
        }
        guard config.wrapNavigation, itemCount > 1 else { return false }
        index = itemCount - 1
        if !config.preserveViewAcrossImages { resetView() }
        return true
    }

    /// 按倍率缩放（>1 放大，<1 缩小）。超界夹紧；返回状态是否变化。
    @discardableResult
    public mutating func zoom(byFactor factor: Double) -> Bool {
        guard factor.isFinite, factor > 0 else { return false }
        return setZoom(zoom * factor)
    }

    /// 直接设置缩放倍数。超界夹紧；返回状态是否变化。
    @discardableResult
    public mutating func setZoom(_ value: Double) -> Bool {
        guard value.isFinite else { return false }
        let clamped = min(max(value, config.minZoom), max(config.minZoom, config.maxZoom))
        guard abs(clamped - zoom) > 0.000_001 else { return false }
        zoom = clamped
        clampCenter()
        return true
    }

    /// 平移。`dx`/`dy` 是“视口宽/高的比例”，正方向代表视口向右/向下移动
    /// （即中心点坐标 +dx/+dy）。按当前显示尺寸换算成图片归一化位移。
    @discardableResult
    public mutating func pan(byViewportFractionX dx: Double, y dy: Double) -> Bool {
        guard dx.isFinite, dy.isFinite, isZoomedIn else { return false }
        let displayed = displayedSize
        let view = effectiveViewport
        guard displayed.width > 0, displayed.height > 0 else { return false }
        var next = center
        if dx != 0, canPanHorizontally { next.x += dx * view.width / displayed.width }
        if dy != 0, canPanVertically { next.y += dy * view.height / displayed.height }
        let clamped = ImageReaderModel.clampedCenter(next, displayed: displayed, viewport: view)
        guard abs(clamped.x - center.x) > 0.000_001 || abs(clamped.y - center.y) > 0.000_001 else { return false }
        center = clamped
        return true
    }

    /// 回到适屏并居中。
    public mutating func resetView() {
        zoom = config.minZoom
        center = CGPoint(x: 0.5, y: 0.5)
    }

    // MARK: - 内部

    private var effectiveViewport: CGSize {
        viewport.width > 0 && viewport.height > 0 ? viewport : Self.fallbackViewport
    }

    private var effectiveImageSize: CGSize {
        imagePixelSize.width > 0 && imagePixelSize.height > 0 ? imagePixelSize : effectiveViewport
    }

    private mutating func clampCenter() {
        center = Self.clampedCenter(center, displayed: displayedSize, viewport: effectiveViewport)
    }

    /// 把中心点夹到合法范围：图片比视口小的轴强制居中，比视口大的轴保证视口不露出图外。
    static func clampedCenter(_ point: CGPoint, displayed: CGSize, viewport: CGSize) -> CGPoint {
        var result = point
        if displayed.width <= viewport.width + 0.5 {
            result.x = 0.5
        } else {
            let half = viewport.width / (2 * displayed.width)
            result.x = min(max(result.x, half), 1 - half)
        }
        if displayed.height <= viewport.height + 0.5 {
            result.y = 0.5
        } else {
            let half = viewport.height / (2 * displayed.height)
            result.y = min(max(result.y, half), 1 - half)
        }
        return result
    }
}
