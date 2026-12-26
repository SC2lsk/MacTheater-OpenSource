// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: ImageReaderStrings.swift · 责任: 中英文文案集中处（视图/控制器不硬编码中文）
//
// 项目规范禁止在视图里硬编码中文字符串；本文件是图片阅读模块自己的 Strings。
// 安装方若已有统一语言开关，可把 `.language` 设为宿主当前语言。

import Foundation

public struct ImageReaderStrings: Sendable, Equatable {
    public enum Language: String, Sendable, Equatable {
        case chinese
        case english

        public static func current() -> Language {
            let preferred = Locale.preferredLanguages.first ?? "en"
            return preferred.hasPrefix("zh") ? .chinese : .english
        }
    }

    public var language: Language

    public init(language: Language = .current()) {
        self.language = language
    }

    // MARK: - 标题与状态

    public var readerFallbackTitle: String {
        language == .chinese ? "图片阅读" : "Image reader"
    }

    public var loading: String {
        language == .chinese ? "正在加载图片…" : "Loading image…"
    }

    public var loadingNext: String {
        language == .chinese ? "正在加载下一张…" : "Loading next image…"
    }

    public var emptyList: String {
        language == .chinese ? "这个目录里没有可阅读的图片" : "No readable images in this folder"
    }

    public var openFailed: String {
        language == .chinese ? "无法打开图片阅读器" : "Could not open the image reader"
    }

    public var lastImage: String {
        language == .chinese ? "已经是最后一张" : "This is the last image"
    }

    public var firstImage: String {
        language == .chinese ? "已经是第一张" : "This is the first image"
    }

    public var zoomHint: String {
        language == .chinese ? "Y 按住 + RT 放大 · LT 缩小" : "Hold Y + RT to zoom in · LT to zoom out"
    }

    public var panHint: String {
        language == .chinese ? "右摇杆移动画面" : "Right stick pans the image"
    }

    public var retryHint: String {
        language == .chinese ? "按 A 重试" : "Press A to retry"
    }

    public var failedHint: String {
        language == .chinese ? "按 A 重试 · X 上一张 · B 返回" : "A retry · X previous · B back"
    }

    // MARK: - 数字格式

    public func pageIndicator(_ page: Int, total: Int) -> String {
        "\(page) / \(total)"
    }

    public func zoomLabel(_ percent: Int) -> String {
        "\(percent)%"
    }

    // MARK: - 错误

    public func failure(_ error: ImageReaderError) -> String {
        switch error {
        case .cancelled:
            return ""
        case .emptyData:
            return language == .chinese ? "图片文件是空的" : "The image file is empty"
        case .unsupportedFormat:
            return language == .chinese ? "不支持的图片格式" : "Unsupported image format"
        case .decodeFailed:
            return language == .chinese ? "图片解码失败，文件可能已损坏" : "Could not decode this image"
        case .tooLarge(let bytes):
            let mb = max(1, bytes / (1024 * 1024))
            return language == .chinese ? "图片超过读取上限（\(mb)MB）" : "Image exceeds the size limit (\(mb)MB)"
        case .dimensionsTooLarge:
            return language == .chinese ? "图片像素尺寸过大，已拒绝解码" : "Image dimensions are too large to decode safely"
        case .sourceUnavailable:
            return language == .chinese ? "读取失败：NAS 或文件暂时不可用" : "Read failed: NAS or file is unavailable"
        }
    }

    // MARK: - 底部按键提示

    /// 宿主底部按键提示条可直接使用的 (按键, 动作) 列表。
    public var guideItems: [(String, String)] {
        switch language {
        case .chinese:
            return [
                ("A", "下一张"),
                ("X", "上一张"),
                ("Y+RT", "放大"),
                ("Y+LT", "缩小"),
                ("右摇杆", "移动"),
                ("B", "返回"),
            ]
        case .english:
            return [
                ("A", "Next"),
                ("X", "Previous"),
                ("Y+RT", "Zoom in"),
                ("Y+LT", "Zoom out"),
                ("R stick", "Pan"),
                ("B", "Back"),
            ]
        }
    }
}
