// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import WebKit

public typealias BrowserTorrentImporter = @MainActor (URL) async throws -> Void

public enum BrowserDownloadLocation {
    public static var defaultDirectory: URL {
        (FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
         ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true))
            .appendingPathComponent(Bundle.main.infoDictionary?["MTDevelopmentRevision"] == nil ? "MacTheater" : "MacTheater-Development", isDirectory: true)
    }

    public static var seedDirectory: URL { seedDirectory(in: defaultDirectory) }

    /// Prepare only the fixed, app-owned seed location for the first-launch picker.
    /// Existing path components must be real directories, never symbolic links.
    public static func prepareSeedDirectory() throws {
        try prepareSeedDirectory(at: seedDirectory)
    }

    static func seedDirectory(in directory: URL) -> URL {
        directory.appendingPathComponent("Torrents", isDirectory: true)
    }

    static func prepareSeedDirectory(at directory: URL) throws {
        _ = try BrowserDownloadDirectory(directory, create: true)
    }
}

/// Descriptor-relative directory creation. Checking file attributes after recursive mkdir alone
/// can follow a symlink in Downloads or MacTheater and create a directory outside the picker root.
private final class BrowserDownloadDirectory: Sendable {
    let fd: Int32
    let url: URL

    init(_ url: URL, create: Bool) throws {
        let relative = url.pathComponents.dropFirst()
        guard url.isFileURL, url.path.hasPrefix("/"), !relative.isEmpty,
              !relative.contains(".."), !relative.contains(".") else { throw POSIXError(.EINVAL) }
        var parent = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw Self.error() }
        do {
            for component in relative {
                var next = openat(parent, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                if next < 0, errno == ENOENT, create {
                    if mkdirat(parent, component, 0o700) != 0, errno != EEXIST { throw Self.error() }
                    next = openat(parent, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                }
                guard next >= 0 else { throw Self.error() }
                close(parent)
                parent = next
            }
        } catch {
            close(parent)
            throw error
        }
        fd = parent
        self.url = url
    }

    static func error(_ code: Int32 = errno) -> POSIXError { POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }

    deinit { close(fd) }
}

private final class BrowserDownloadStage: Sendable {
    let parent: BrowserDownloadDirectory
    let fd: Int32
    let name: String
    var destination: URL { parent.url.appendingPathComponent(name, isDirectory: true).appendingPathComponent("data") }

    init(in parent: BrowserDownloadDirectory) throws {
        let name = ".download-\(UUID().uuidString)"
        guard mkdirat(parent.fd, name, 0o700) == 0 else { throw BrowserDownloadDirectory.error() }
        let fd = openat(parent.fd, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw BrowserDownloadDirectory.error() }
        self.parent = parent
        self.name = name
        self.fd = fd
    }

    func remove() {
        _ = unlinkat(fd, "data", 0)
        if isCurrent() { _ = unlinkat(parent.fd, name, AT_REMOVEDIR) }
    }

    func isCurrent() -> Bool {
        var opened = stat(), current = stat()
        return fstat(fd, &opened) == 0 && fstatat(parent.fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0
            && opened.st_ino == current.st_ino && opened.st_dev == current.st_dev
    }

    deinit { close(fd) }
}

/// Uses WebKit's actual transfer (cookies, redirects, POST and blob downloads), not a second URLSession request.
@MainActor
final class BrowserDownloads: NSObject, WKDownloadDelegate {
    nonisolated static let directoryLabel = "下载/MacTheater"
    nonisolated static let seedDirectoryLabel = directoryLabel + "/Torrents"
    struct Saved {
        let url: URL
        let isTorrent: Bool
        var displayPath: String {
            (isTorrent ? BrowserDownloads.seedDirectoryLabel : BrowserDownloads.directoryLabel) + "/" + url.lastPathComponent
        }
    }
    private struct Transfer {
        let download: WKDownload
        var staging: BrowserDownloadStage?
        var name = ""
        var isTorrent = false
    }
    private let directory: URL
    private let seedDirectory: URL
    private var transfers: [ObjectIdentifier: Transfer] = [:]
    var onSaved: ((Saved) -> Void)?
    var onStatus: ((String, String) -> Void)?

    init(directory: URL = BrowserDownloadLocation.defaultDirectory, seedDirectory: URL? = nil) {
        self.directory = directory
        self.seedDirectory = seedDirectory ?? BrowserDownloadLocation.seedDirectory(in: directory)
    }

    static func supports(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        return ["http", "https", "blob"].contains(scheme)
    }

    static func isAttachment(_ response: URLResponse) -> Bool {
        ((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? "")
            .split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased() == "attachment"
    }

    static func isTorrent(name: String, mime: String?, source: URL?) -> Bool {
        ["application/x-bittorrent", "application/bittorrent"].contains(mime?.lowercased() ?? "")
            || source?.pathExtension.lowercased() == "torrent"
            || (name as NSString).pathExtension.lowercased() == "torrent"
    }

    static func safeName(_ suggested: String, isTorrent: Bool) -> String {
        // A server controls this string. Never let it choose a path, an invisible filename or a bidi overlay.
        let banned = CharacterSet.controlCharacters.union(.init(charactersIn: "/\\:\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}"))
        let mapped = suggested.unicodeScalars.map { banned.contains($0) ? "_" : String($0) }.joined()
        var name = mapped.trimmingCharacters(in: .whitespacesAndNewlines.union(.init(charactersIn: ".")))
        if name.isEmpty { name = "下载文件" }
        var ext = (name as NSString).pathExtension
        if ext.utf8.count > 30 { ext = "" }
        var stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        if isTorrent { ext = "torrent" }
        while stem.utf8.count > 160 { stem.removeLast() }
        if stem.isEmpty { stem = "下载文件" }
        return ext.isEmpty ? stem : "\(stem).\(ext)"
    }

    func begin(_ download: WKDownload) {
        guard transfers.count < 6 else {
            download.cancel { _ in }
            onStatus?("未开始下载", "同时最多下载 6 个文件，请稍后重试。")
            return
        }
        transfers[ObjectIdentifier(download)] = Transfer(download: download)
        download.delegate = self
    }

    func cancelAll() {
        let old = transfers.values
        transfers.removeAll()
        for transfer in old {
            transfer.download.delegate = nil
            transfer.download.cancel { _ in
                transfer.staging?.remove()
            }
        }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor (URL?) -> Void) {
        let id = ObjectIdentifier(download)
        guard var transfer = transfers[id], transfer.staging == nil else { completionHandler(nil); return }
        guard Self.supports(response.url ?? download.originalRequest?.url),
              (response as? HTTPURLResponse).map({ 200..<300 ~= $0.statusCode }) ?? true else {
            transfers.removeValue(forKey: id)
            completionHandler(nil)
            onStatus?("下载失败", "服务器未返回可下载的文件。")
            return
        }
        let torrent = Self.isTorrent(name: suggestedFilename, mime: response.mimeType, source: response.url)
            || download.originalRequest?.url?.pathExtension.lowercased() == "torrent"
        do {
            let target = try BrowserDownloadDirectory(torrent ? seedDirectory : directory, create: true)
            let stage = try BrowserDownloadStage(in: target)
            transfer.staging = stage
            transfer.name = Self.safeName(suggestedFilename, isTorrent: torrent)
            transfer.isTorrent = torrent
            transfers[id] = transfer
            completionHandler(stage.destination)
            onStatus?("正在下载", transfer.name)
        } catch {
            transfers.removeValue(forKey: id)
            completionHandler(nil)
            let label = torrent ? Self.seedDirectoryLabel : Self.directoryLabel
            onStatus?("无法保存下载", "无法安全写入「\(label)」，请确认目录不是符号链接且 MacTheater 有写入权限。")
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let transfer = transfers.removeValue(forKey: ObjectIdentifier(download)),
              let stage = transfer.staging else { return }
        defer { stage.remove() }
        do {
            let current = try BrowserDownloadDirectory(stage.parent.url, create: false)
            var previousInfo = stat(), currentInfo = stat(), sourceInfo = stat()
            guard fstat(stage.parent.fd, &previousInfo) == 0, fstat(current.fd, &currentInfo) == 0,
                  previousInfo.st_dev == currentInfo.st_dev, previousInfo.st_ino == currentInfo.st_ino,
                  stage.isCurrent(), fstatat(stage.fd, "data", &sourceInfo, AT_SYMLINK_NOFOLLOW) == 0,
                  (sourceInfo.st_mode & S_IFMT) == S_IFREG, sourceInfo.st_nlink == 1 else { throw POSIXError(.EIO) }
            let url = try publish(from: stage.fd, source: "data", into: current, name: transfer.name)
            onSaved?(Saved(url: url, isTorrent: transfer.isTorrent))
        } catch {
            onStatus?("无法保存下载", "请检查下载文件夹权限与剩余磁盘空间。")
        }
    }

    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, decisionHandler: @escaping @MainActor (WKDownload.RedirectPolicy) -> Void) {
        let scheme = request.url?.scheme?.lowercased()
        decisionHandler(scheme == "http" || scheme == "https" ? .allow : .cancel)
    }

    private func publish(from sourceDirectory: Int32, source: String, into directory: BrowserDownloadDirectory,
                         name: String) throws -> URL {
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for i in 1...1000 {
            let candidate = i == 1 ? name : "\(stem) (\(i))" + (ext.isEmpty ? "" : ".\(ext)")
            // Both descriptors are on the same volume. Publish without following a replaced
            // path component, or overwriting names created by another transfer/app.
            if renameatx_np(sourceDirectory, source, directory.fd, candidate, UInt32(RENAME_EXCL)) == 0 {
                return directory.url.appendingPathComponent(candidate, isDirectory: false)
            }
            let code = errno
            if code != EEXIST { throw BrowserDownloadDirectory.error(code) }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    #if DEBUG
    func publish(_ source: URL, name: String) throws -> URL {
        let input = try BrowserDownloadDirectory(source.deletingLastPathComponent(), create: false)
        let output = try BrowserDownloadDirectory(directory, create: false)
        return try publish(from: input.fd, source: source.lastPathComponent, into: output, name: name)
    }
    #endif

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        guard let transfer = transfers.removeValue(forKey: ObjectIdentifier(download)) else { return }
        transfer.staging?.remove()
        onStatus?("下载失败", "\(transfer.name.isEmpty ? "文件" : transfer.name)未下载完成，可从网页重试。")
    }
}
