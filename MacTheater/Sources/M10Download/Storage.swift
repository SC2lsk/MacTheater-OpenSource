// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M10 · 文件: Storage.swift · 责任: 下载目录布局、路径安全、预分配、按 piece 读写与校验、删除
//
// 安全模型：
// - saveRoot 先 canonicalize（解析符号链接），之后所有目标路径都必须被其前缀约束；
// - 种子内的路径组件在 Metainfo 已拒绝 `..`/绝对路径/空组件/分隔符，这里再做 canonical 二次校验；
// - 同名文件存在且不是完整可复用的数据时，不覆盖，改用 "name (2)" 之类的等价名。

import Foundation

public struct ResolvedStorageFile: Sendable, Equatable {
    public let url: URL
    public let globalOffset: Int64
    public let length: Int64

    public init(url: URL, globalOffset: Int64, length: Int64) {
        self.url = url
        self.globalOffset = globalOffset
        self.length = length
    }
}

public struct StorageLayout: Sendable, Equatable {
    public let saveRoot: URL
    /// 单文件：目标文件；多文件：根目录。
    public let rootURL: URL
    public let isMultiFile: Bool
    public let localName: String
    public let files: [ResolvedStorageFile]
    public let totalLength: Int64

    public var primaryPath: String { rootURL.path }
}

public enum StorageResolver {
    /// 目录 canonicalize 并确保存在；返回可写目录。
    public static func prepareDirectory(_ url: URL) throws -> URL {
        let standardized = url.standardizedFileURL
        guard !standardized.path.isEmpty, standardized.path != "/" else {
            throw M10EngineError.invalidConfiguration("下载目录非法")
        }
        do {
            try FileManager.default.createDirectory(at: standardized, withIntermediateDirectories: true)
        } catch {
            throw M10EngineError.storageFailure("无法创建下载目录 \(standardized.path)：\(error.localizedDescription)")
        }
        let canonical = standardized.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonical.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw M10EngineError.invalidConfiguration("下载目录不是目录：\(canonical.path)")
        }
        try checkWritable(canonical)
        return canonical
    }

    public static func checkWritable(_ directory: URL) throws {
        let probe = directory.appendingPathComponent(".m10-write-probe-\(UUID().uuidString)")
        do {
            try Data([0x4D, 0x31, 0x30]).write(to: probe, options: .atomic)
            try FileManager.default.removeItem(at: probe)
        } catch {
            throw M10EngineError.invalidConfiguration("下载目录不可写：\(directory.path)")
        }
    }

    /// 从种子名得到安全的单层文件名/目录名。
    public static func sanitizeLocalName(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        text = text.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "_")
        if text.isEmpty || text == "." || text == ".." { text = "download" }
        // 控制字符替换为下划线。
        text = String(text.map { $0.unicodeScalars.first.map { $0.value < 0x20 || $0.value == 0x7F } == true ? "_" : $0 })
        // 限制字节长度，避免超出文件系统单层名字上限。
        while text.utf8.count > 200, !text.isEmpty { text.removeLast() }
        if text.isEmpty { text = "download" }
        return text
    }

    /// 计算布局。会创建目录并预分配文件（若不存在），但绝不覆盖已存在的无关文件：
    /// 调用方必须先决定 localName（必要时 uniqueLocalName）。
    public static func resolve(metainfo: TorrentMetainfo, saveRoot: URL, localName: String,
                               createFiles: Bool) throws -> StorageLayout {
        let canonicalRoot = try prepareDirectory(saveRoot)
        let safeName = sanitizeLocalName(localName)
        let rootURL = canonicalRoot.appendingPathComponent(safeName, isDirectory: metainfo.isMultiFile)
        try requireInside(rootURL.deletingLastPathComponent(), root: canonicalRoot)
        let files: [ResolvedStorageFile]
        if metainfo.isMultiFile {
            var resolved: [ResolvedStorageFile] = []
            resolved.reserveCapacity(metainfo.files.count)
            var offset: Int64 = 0
            for entry in metainfo.files {
                var fileURL = rootURL
                for component in entry.path {
                    let safeComponent = sanitizeLocalName(component)
                    guard safeComponent == component else {
                        throw M10EngineError.unsafePath("路径组件需要转义：\(component)")
                    }
                    fileURL.appendPathComponent(safeComponent, isDirectory: false)
                }
                let parent = fileURL.deletingLastPathComponent()
                try requireInside(parent, root: canonicalRoot)
                resolved.append(ResolvedStorageFile(url: fileURL, globalOffset: offset, length: entry.length))
                offset += entry.length
            }
            files = resolved
        } else {
            files = [ResolvedStorageFile(url: rootURL, globalOffset: 0, length: metainfo.totalLength)]
        }
        let layout = StorageLayout(saveRoot: canonicalRoot, rootURL: rootURL,
                                   isMultiFile: metainfo.isMultiFile, localName: safeName,
                                   files: files, totalLength: metainfo.totalLength)
        if createFiles {
            try TorrentStorage(layout: layout).preallocate()
        }
        return layout
    }

    /// 已存在的完整/部分数据是否可复用（文件集合与长度匹配）。
    public static func existingFileSizesMatch(_ layout: StorageLayout) -> Bool {
        for file in layout.files {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: file.url.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else { return false }
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.url.path),
                  let size = (attributes[.size] as? NSNumber)?.int64Value, size == file.length else {
                return false
            }
        }
        return true
    }

    public static func targetExists(_ layout: StorageLayout) -> Bool {
        FileManager.default.fileExists(atPath: layout.rootURL.path)
    }

    /// 选择一个不与已有文件/目录冲突的名字。
    public static func uniqueLocalName(base: String, saveRoot: URL, isMultiFile: Bool) -> String {
        let canonicalRoot = saveRoot.resolvingSymlinksInPath()
        let safeBase = sanitizeLocalName(base)
        func exists(_ name: String) -> Bool {
            let url = canonicalRoot.appendingPathComponent(name, isDirectory: isMultiFile)
            return FileManager.default.fileExists(atPath: url.path)
        }
        if !exists(safeBase) { return safeBase }
        for index in 2...M10Protocol.maxSuffixAttempts {
            let candidate = "\(safeBase) (\(index))"
            if !exists(candidate) { return candidate }
        }
        return "\(safeBase)-\(UUID().uuidString.prefix(8))"
    }

    /// canonical 前缀校验：candidate 必须在 root 之内（root 本身允许）。
    public static func requireInside(_ candidate: URL, root: URL) throws {
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolved == rootPath || resolved.hasPrefix(rootPath + "/") else {
            throw M10EngineError.unsafePath("路径逃逸下载目录：\(candidate.path)")
        }
    }

    /// 删除任务文件前再次确认 root 位于 saveRoot 内。
    public static func requireRemovable(_ layout: StorageLayout) throws {
        try requireInside(layout.rootURL.deletingLastPathComponent(), root: layout.saveRoot)
        try requireInside(layout.rootURL, root: layout.saveRoot)
    }
}

// MARK: - 读写

final class TorrentStorage {
    let layout: StorageLayout
    private var handles: [Int: FileHandle] = [:]
    private(set) var closed = false

    init(layout: StorageLayout) {
        self.layout = layout
    }

    var files: [ResolvedStorageFile] { layout.files }
    var totalLength: Int64 { layout.totalLength }

    /// 建目录、建文件、裁剪/扩展到精确长度。已存在的本任务文件被扩展或保留。
    func preallocate() throws {
        let manager = FileManager.default
        do {
            if layout.isMultiFile {
                try manager.createDirectory(at: layout.rootURL, withIntermediateDirectories: true)
                for file in layout.files {
                    try manager.createDirectory(at: file.url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
                    try StorageResolver.requireInside(file.url.deletingLastPathComponent(), root: layout.saveRoot)
                    let handle = try openHandle(index: fileIndex(of: file))
                    try handle.truncate(atOffset: UInt64(file.length))
                }
            } else {
                try manager.createDirectory(at: layout.rootURL.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
                try StorageResolver.requireInside(layout.rootURL.deletingLastPathComponent(), root: layout.saveRoot)
                let handle = try openHandle(index: 0)
                if let file = layout.files.first { try handle.truncate(atOffset: UInt64(file.length)) }
            }
        } catch let error as M10EngineError {
            throw error
        } catch {
            throw M10EngineError.storageFailure("预分配下载文件失败：\(error.localizedDescription)")
        }
    }

    private func fileIndex(of file: ResolvedStorageFile) -> Int {
        layout.files.firstIndex(of: file) ?? 0
    }

    private func openHandle(index: Int) throws -> FileHandle {
        if let handle = handles[index] { return handle }
        let file = layout.files[index]
        if !FileManager.default.fileExists(atPath: file.url.path) {
            let created = FileManager.default.createFile(atPath: file.url.path, contents: nil)
            guard created else {
                throw M10EngineError.storageFailure("无法创建文件 \(file.url.path)")
            }
        }
        do {
            let handle = try FileHandle(forUpdating: file.url)
            handles[index] = handle
            return handle
        } catch {
            throw M10EngineError.storageFailure("无法打开文件 \(file.url.path)：\(error.localizedDescription)")
        }
    }

    /// 引擎可能跨重启重建 storage；关闭句柄以释放文件。
    func close() {
        guard !closed else { return }
        closed = true
        for (_, handle) in handles { try? handle.close() }
        handles.removeAll()
    }

    func reopenIfNeeded() throws {
        if closed {
            closed = false
            handles.removeAll()
            try preallocate()
        }
    }

    // MARK: 写入 / 读取

    func writePiece(index: Int, pieceLength: Int, data: Data, totalLength: Int64) throws {
        guard index >= 0, data.count <= pieceLength else {
            throw M10EngineError.storageFailure("piece 数据长度非法")
        }
        let globalStart = Int64(index) * Int64(pieceLength)
        guard globalStart >= 0, globalStart + Int64(data.count) <= totalLength else {
            throw M10EngineError.storageFailure("piece 偏移越界")
        }
        try write(globalOffset: globalStart, data: data)
    }

    func write(globalOffset: Int64, data: Data) throws {
        var offset = globalOffset
        var remaining = data.count
        var dataOffset = 0
        let startIndex = layout.files.firstIndex { offset >= $0.globalOffset && offset < $0.globalOffset + $0.length }
            ?? (layout.files.isEmpty ? nil : layout.files.count - 1)
        guard let startIndex, !layout.files.isEmpty else {
            throw M10EngineError.storageFailure("没有目标文件")
        }
        var index = startIndex
        while remaining > 0, index < layout.files.count {
            let file = layout.files[index]
            if offset < file.globalOffset { break }
            let within = offset - file.globalOffset
            if within >= file.length { index += 1; continue }
            let writable = min(Int64(remaining), file.length - within)
            let chunk = data.subdata(in: dataOffset..<(dataOffset + Int(writable)))
            let handle = try openHandle(index: index)
            do {
                try handle.seek(toOffset: UInt64(within))
                try handle.write(contentsOf: chunk)
            } catch {
                throw M10EngineError.storageFailure("写文件 \(file.url.path) 失败：\(error.localizedDescription)")
            }
            dataOffset += Int(writable)
            remaining -= Int(writable)
            offset += writable
            index += 1
        }
        guard remaining == 0 else {
            throw M10EngineError.storageFailure("写入未覆盖全部 piece 数据")
        }
    }

    func read(globalOffset: Int64, length: Int) throws -> Data {
        guard length >= 0, globalOffset >= 0, globalOffset + Int64(length) <= totalLength else {
            throw M10EngineError.storageFailure("读取范围越界")
        }
        var result = Data()
        result.reserveCapacity(length)
        var offset = globalOffset
        var remaining = length
        var index = layout.files.firstIndex { offset >= $0.globalOffset && offset < $0.globalOffset + $0.length } ?? 0
        while remaining > 0, index < layout.files.count {
            let file = layout.files[index]
            if offset < file.globalOffset { break }
            let within = offset - file.globalOffset
            if within >= file.length { index += 1; continue }
            let readable = min(Int64(remaining), file.length - within)
            let handle = try openHandle(index: index)
            do {
                try handle.seek(toOffset: UInt64(within))
                let chunk = handle.readData(ofLength: Int(readable))
                guard chunk.count == Int(readable) else {
                    throw M10EngineError.storageFailure("文件被截断：\(file.url.path)")
                }
                result.append(chunk)
            } catch let error as M10EngineError {
                throw error
            } catch {
                throw M10EngineError.storageFailure("读文件 \(file.url.path) 失败：\(error.localizedDescription)")
            }
            remaining -= Int(readable)
            offset += readable
            index += 1
        }
        guard remaining == 0 else {
            throw M10EngineError.storageFailure("读取未覆盖全部请求")
        }
        return result
    }

    /// pieceLength 是种子声明的名义大小；最后一片按 totalLength 截断。
    func readPiece(index: Int, pieceLength: Int, totalLength: Int64) throws -> Data {
        let offset = Int64(index) * Int64(pieceLength)
        guard offset >= 0, offset < totalLength else {
            throw M10EngineError.storageFailure("piece 偏移越界")
        }
        let length = min(pieceLength, Int(totalLength - offset))
        return try read(globalOffset: offset, length: length)
    }

    func verifyPiece(index: Int, pieceLength: Int, totalLength: Int64, expectedHash: Data) throws -> Bool {
        let data = try readPiece(index: index, pieceLength: pieceLength, totalLength: totalLength)
        return M10Hash.sha1(data) == expectedHash
    }

    func removeFiles() throws {
        close()
        try StorageResolver.requireRemovable(layout)
        do {
            try FileManager.default.removeItem(at: layout.rootURL)
        } catch CocoaError.fileNoSuchFile {
            return
        } catch {
            throw M10EngineError.storageFailure("删除下载文件失败：\(error.localizedDescription)")
        }
    }
}
