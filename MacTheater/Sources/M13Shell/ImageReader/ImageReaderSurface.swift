// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: ImageReaderSurface.swift · 责任: 用 CALayer 显示已解码 CGImage 的 AppKit 视图（缩放/平移只改图层 frame）
//
// 为什么不用 SwiftUI.Image：4K 下每帧重新布局一张大图代价高；CALayer.contents 由 GPU 合成，
// 平移/缩放只改 layer.frame，不触发重新解码或重绘。帧内容只在换图时替换。

import AppKit
import CoreGraphics
import QuartzCore

public final class ImageReaderSurface: NSView {
    private let imageLayer = CALayer()
    private var appliedRevision: UInt64 = .max
    private var appliedRect: CGRect = .zero

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .linear
        imageLayer.minificationFilter = .trilinear
        imageLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        layer?.addSublayer(imageLayer)
    }

    public override var isOpaque: Bool { true }

    public override func layout() {
        super.layout()
        layer?.frame = bounds
        // 视口变化后 layer 坐标需要按新高度重算。
        imageLayer.frame = flipped(appliedRect)
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        imageLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    /// 提交一帧与几何。相同 revision 直接跳过，避免 60Hz 平移时重复设置图层。
    ///
    /// - Parameters:
    ///   - frame: 当前解码帧；nil 表示清空（加载中）。
    ///   - imageRect: 左上原点的显示矩形（由 `ImageReaderModel.imageRect` 给出）。
    ///   - revision: 控制器递增的渲染版本号。
    public func apply(frame: ImageFrame?, imageRect: CGRect, revision: UInt64) {
        appliedRect = imageRect
        guard revision != appliedRevision else { return }
        appliedRevision = revision
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let frame {
            imageLayer.contents = frame.image
        } else {
            imageLayer.contents = nil
        }
        imageLayer.frame = flipped(imageRect)
        CATransaction.commit()
    }

    /// 把左上原点坐标系（模型）换算成 CALayer 的左下原点坐标系。
    private func flipped(_ rect: CGRect) -> CGRect {
        guard rect.width > 0, rect.height > 0 else { return .zero }
        return CGRect(x: rect.minX, y: bounds.height - rect.maxY, width: rect.width, height: rect.height)
    }

    /// 离屏快照（演示程序与证据生成用；正常运行时不需要）。
    public func snapshot() -> CGImage? {
        guard bounds.width > 0, bounds.height > 0, let layer else { return nil }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let width = Int((bounds.width * scale).rounded())
        let height = Int((bounds.height * scale).rounded())
        guard width > 0, height > 0,
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
              ) else { return nil }
        context.setFillColor(NSColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        layer.render(in: context)
        return context.makeImage()
    }
}

/// 与 `ImageReaderSurface` 同一套几何的纯 CoreGraphics 渲染器。
///
/// 用途：无窗口/无 GPU 环境下生成验收截图，或在没有 AppKit 窗口服务时验证缩放平移后的可见区域。
public enum ImageReaderSnapshotRenderer {
    /// 把当前帧按模型矩形画到纯色背景上。
    ///
    /// - Parameters:
    ///   - image: 已解码帧；nil 时只输出背景。
    ///   - imageRect: 左上原点的显示矩形。
    ///   - viewport: 视口尺寸（点）。
    ///   - scale: 输出像素倍率（证据 PNG 建议 1 或 2）。
    public static func render(frame: ImageFrame?, imageRect: CGRect, viewport: CGSize, scale: CGFloat = 1) -> CGImage? {
        let width = Int((max(1, viewport.width) * scale).rounded())
        let height = Int((max(1, viewport.height) * scale).rounded())
        guard width > 0, height > 0,
              let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
              ) else { return nil }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let image = frame?.image {
            context.saveGState()
            context.scaleBy(x: scale, y: scale)
            // 模型坐标原点在左上；CGContext 原点在左下，绘制矩形做一次翻转。
            let flipped = CGRect(
                x: imageRect.minX,
                y: viewport.height - imageRect.maxY,
                width: imageRect.width,
                height: imageRect.height
            )
            context.draw(image, in: flipped)
            context.restoreGState()
        }
        return context.makeImage()
    }
}
