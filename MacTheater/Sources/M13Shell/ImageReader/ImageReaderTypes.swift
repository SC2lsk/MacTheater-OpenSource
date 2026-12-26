// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: ImageReaderTypes.swift · 责任: 对宿主暴露的数据模型与错误类型（不依赖 M13/M09）
//
// 设计边界：
// - 本模块只认“图片条目 + 取字节闭包”，不读 NAS、不挂载、不访问网络，因此可以整体复制进 M13Shell；
// - 宿主负责把 FileBrowser 里的行映射成 ImageReaderItem，并把 NAS / 本地文件解析成 Data。

import CoreGraphics
import Foundation

/// 一张可阅读的图片条目。
///
/// - Note: `id` 用宿主目录里的稳定行标识（例如远端 smb URI 字符串）；同一次阅读会话内不可重复。
public struct ImageReaderItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    /// 第二行补充信息（大小、时间等），可为空。
    public let subtitle: String?

    public init(id: String, title: String, subtitle: String? = nil) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
    }
}

/// 取原始图片字节。实现方可以在内部做 NAS 定位/挂载路径换算，但不得把路径写日志。
///
/// - Note: 返回值是文件原始字节；解码、方向纠正与降采样由本模块负责。
public typealias ImageReaderDataLoader = @Sendable (ImageReaderItem) async throws -> Data

/// 一次阅读会话的数据源：有序条目 + 取字节闭包。
public struct ImageReaderSource: Sendable {
    public let items: [ImageReaderItem]
    public let load: ImageReaderDataLoader

    public init(items: [ImageReaderItem], load: @escaping ImageReaderDataLoader) {
        self.items = items
        self.load = load
    }
}

/// 图片扩展名判定。宿主用它把目录行分成“图片”和“交给播放器”。
///
/// - Note: 这里只做扩展名筛选；真正的可解码性以 `ImageDecoder` 的结果为准，
///   解不了的文件在阅读器里给出明确失败提示，而不是把它误送给视频播放器。
public enum ImageReaderFormats {
    /// 默认支持的扩展名（小写，不含点）。
    public static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff",
        "heic", "heif", "webp", "avif",
    ]

    /// 根据文件名（含扩展名）判断是否为图片。
    public static func isImageFile(named name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return !ext.isEmpty && supportedExtensions.contains(ext)
    }

    /// 根据 URL 判断是否为图片。
    public static func isImageFile(_ url: URL) -> Bool {
        isImageFile(named: url.lastPathComponent)
    }
}

/// 解码后的一帧图片。`image` 已按 EXIF 方向旋正，可直接上屏。
public final class ImageFrame: @unchecked Sendable {
    /// 已旋正、可能已降采样的位图。
    public let image: CGImage
    /// 当前位图像素尺寸（已含方向纠正）。
    public let pixelSize: CGSize
    /// 原文件声明的像素尺寸（未纠向前，仅用于展示/诊断）。
    public let originalPixelSize: CGSize
    /// 估算的位图内存占用（字节）。
    public let cost: Int

    public init(image: CGImage, pixelSize: CGSize, originalPixelSize: CGSize, cost: Int) {
        self.image = image
        self.pixelSize = pixelSize
        self.originalPixelSize = originalPixelSize
        self.cost = max(0, cost)
    }
}

/// 模块内统一错误。文案由 `ImageReaderStrings.failure(_:)` 生成，便于中英切换。
public enum ImageReaderError: Error, Equatable, Sendable {
    /// 用户切页导致上一张加载被取消；不应展示为错误。
    case cancelled
    /// 数据为空。
    case emptyData
    /// ImageIO 无法识别或解码。
    case unsupportedFormat
    /// 解码失败。
    case decodeFailed
    /// 原始字节超过上限。
    case tooLarge(bytes: Int)
    /// 像素尺寸过大：无缩略图路径可降采样时拒绝整图解码，避免 OOM。
    case dimensionsTooLarge
    /// 数据源不可用（NAS 断线、文件消失、无读取权限等）。
    case sourceUnavailable
}
