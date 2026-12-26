// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: LocalFolderImageSource.swift · 责任: 本地文件夹图片源（演示/自测/本地目录用）
//
// 正式 NAS 阅读时由宿主用自己的数据源（例如 M06DefaultContentLocator 定位 + 读 Data），
// 本文件不参与 NAS 路径处理。

import Foundation

public enum ImageReaderLocalSourceError: Error, Equatable, Sendable {
    case folderUnreadable
    case noImages
}

public enum LocalFolderImageSource {
    /// 扫描本地文件夹里的图片，按文件名自然排序生成数据源。
    ///
    /// - Parameters:
    ///   - folder: 文件夹 URL。
    ///   - recursive: 是否递归子目录。
    /// - Returns: 可直接传给 `ImageReaderController.open(source:startIndex:)` 的数据源。
    /// - Throws: 文件夹不可读或没有图片时抛出。
    public static func make(folder: URL, recursive: Bool = false) throws -> ImageReaderSource {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ImageReaderLocalSourceError.folderUnreadable
        }

        var urls: [URL] = []
        if recursive {
            guard let enumerator = fileManager.enumerator(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: nil
            ) else { throw ImageReaderLocalSourceError.folderUnreadable }
            for case let url as URL in enumerator where ImageReaderFormats.isImageFile(url) {
                urls.append(url)
            }
        } else {
            let contents: [URL]
            do {
                contents = try fileManager.contentsOfDirectory(
                    at: folder,
                    includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                    options: [.skipsHiddenFiles]
                )
            } catch {
                throw ImageReaderLocalSourceError.folderUnreadable
            }
            urls = contents.filter { ImageReaderFormats.isImageFile($0) }
        }

        let sorted = urls.sorted { lhs, rhs in
            let left = relativeName(lhs, base: folder, recursive: recursive)
            let right = relativeName(rhs, base: folder, recursive: recursive)
            return left.localizedStandardCompare(right) == .orderedAscending
        }
        guard !sorted.isEmpty else { throw ImageReaderLocalSourceError.noImages }

        let basePath = folder.standardizedFileURL.path
        let items: [ImageReaderItem] = sorted.enumerated().map { offset, url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            let bytes = values?.fileSize ?? -1
            let subtitle: String? = bytes >= 0
                ? ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
                : nil
            return ImageReaderItem(
                id: url.standardizedFileURL.path,
                title: recursive ? relativeName(url, base: folder, recursive: true) : url.lastPathComponent,
                subtitle: subtitle
            )
        }

        let load: ImageReaderDataLoader = { item in
            guard item.id.hasPrefix(basePath) else { throw ImageReaderError.sourceUnavailable }
            let url = URL(fileURLWithPath: item.id)
            do {
                return try Data(contentsOf: url, options: .mappedIfSafe)
            } catch {
                throw ImageReaderError.sourceUnavailable
            }
        }
        return ImageReaderSource(items: items, load: load)
    }

    private static func relativeName(_ url: URL, base: URL, recursive: Bool) -> String {
        guard recursive else { return url.lastPathComponent }
        let basePath = base.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(basePath) else { return url.lastPathComponent }
        var relative = String(path.dropFirst(basePath.count))
        while relative.hasPrefix("/") { relative.removeFirst() }
        return relative.isEmpty ? url.lastPathComponent : relative
    }
}
