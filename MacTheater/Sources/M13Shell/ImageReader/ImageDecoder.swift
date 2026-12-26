// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: ImageDecoder.swift · 责任: ImageIO 解码、EXIF 方向纠正、降采样、内存成本估算
//
// 只在上屏前做一次降采样：把最长边限制在 `maxPixelSize`，兼顾 4K 投影细节与 400MB RSS 预算。
// 动画 GIF/WebP 只取第一帧（见 README“已知边界”）；RAW/TIFF 多页同样只取第一页。

import CoreGraphics
import Foundation
import ImageIO

public enum ImageDecoder {
    /// 解码 Data 为可上屏的 `ImageFrame`。
    ///
    /// - Parameters:
    ///   - data: 原始文件字节。
    ///   - maxPixelSize: 解码后最长边上限（像素）；小于 64 按 64 处理。
    /// - Returns: 已旋正、已降采样的帧。
    /// - Throws: `ImageReaderError`。
    public static func decode(data: Data, maxPixelSize: Int) throws -> ImageFrame {
        guard !data.isEmpty else { throw ImageReaderError.emptyData }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else {
            throw ImageReaderError.unsupportedFormat
        }

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let originalWidth = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let originalHeight = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let originalSize = CGSize(width: max(0, originalWidth), height: max(0, originalHeight))
        let limit = max(64, maxPixelSize)

        // kCGImageSourceCreateThumbnailWithTransform 同时完成 EXIF 方向纠正与缩放；
        // CreateThumbnailFromImageAlways 保证即使文件带内嵌缩略图也用主图生成。
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        let decoded: CGImage
        if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            decoded = thumbnail
        } else {
            // 极少数格式不支持缩略图路径时才会走到这里。此时没有降采样，**必须先检查**原始像素数，
            // 否则 CGImageSourceCreateImageAtIndex 已经把 >1GB 位图解码出来了（再检查就晚了）。
            let pixels = originalSize.width * originalSize.height
            guard pixels.isFinite, pixels > 0, pixels <= 100_000_000 else {
                throw ImageReaderError.dimensionsTooLarge
            }
            guard let direct = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw ImageReaderError.decodeFailed
            }
            decoded = direct
        }

        let pixelSize = CGSize(width: decoded.width, height: decoded.height)
        let (cost, overflow) = decoded.bytesPerRow.multipliedReportingOverflow(by: decoded.height)
        let frame = ImageFrame(
            image: decoded,
            pixelSize: pixelSize,
            originalPixelSize: originalSize == .zero ? pixelSize : originalSize,
            cost: overflow ? Int.max : cost
        )
        return frame
    }
}
