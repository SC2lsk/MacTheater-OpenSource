// SPDX-License-Identifier: GPL-3.0-or-later
#if M08_ISOLATED_TESTS && M08_HEADLESS_WEBKIT
import AppKit
import Darwin
import Foundation
import Network
import Testing
import WebKit
@testable import M08Browser

@Test @MainActor func browserDownloadNamesAndExclusivePublish() throws {
    let fm = FileManager.default
    let dir = try makeDownloadFixtureRoot()
    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: dir) }
    let downloads = BrowserDownloads(directory: dir)
    #expect(BrowserDownloads.safeName("../../x\\a.TORRENT", isTorrent: true) == "_.._x_a.torrent")
    #expect(BrowserDownloads.safeName("..", isTorrent: false) == "下载文件")
    #expect(BrowserDownloads.safeName(String(repeating: "🎬", count: 150) + ".zip", isTorrent: false).utf8.count <= 164)
    #expect(BrowserDownloads.isTorrent(name: "generic", mime: "application/x-bittorrent", source: nil))
    #expect(BrowserDownloads.isTorrent(name: "x.TORRENT", mime: nil, source: nil))
    #expect(!BrowserDownloads.supports(URL(string: "file:///tmp/x")))
    let existing = dir.appendingPathComponent("a.txt")
    try Data("original".utf8).write(to: existing)
    let staged = dir.appendingPathComponent("part")
    try Data("second".utf8).write(to: staged)
    let result = try downloads.publish(staged, name: "a.txt")
    #expect(try String(contentsOf: existing, encoding: .utf8) == "original")
    #expect(result.lastPathComponent == "a (2).txt")
    #expect(try String(contentsOf: result, encoding: .utf8) == "second")
}

@Test func seedPreparationMakesPrivateDirectoriesAndRefusesSymlinkComponents() throws {
    let fm = FileManager.default
    let root = try makeDownloadFixtureRoot()
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let outside = root.appendingPathComponent("outside", isDirectory: true)
    try fm.createDirectory(at: outside, withIntermediateDirectories: false)
    let app = root.appendingPathComponent("MacTheater", isDirectory: true)
    let seeds = BrowserDownloadLocation.seedDirectory(in: app)
    try fm.createSymbolicLink(at: app, withDestinationURL: outside)
    #expect(throws: POSIXError.self) { try BrowserDownloadLocation.prepareSeedDirectory(at: seeds) }
    #expect(try fm.contentsOfDirectory(atPath: outside.path).isEmpty)
    try fm.removeItem(at: app)
    try fm.createDirectory(at: app, withIntermediateDirectories: false)
    try fm.createSymbolicLink(at: seeds, withDestinationURL: outside)
    #expect(throws: POSIXError.self) { try BrowserDownloadLocation.prepareSeedDirectory(at: seeds) }
    #expect(try fm.contentsOfDirectory(atPath: outside.path).isEmpty)
    try fm.removeItem(at: seeds)
    try BrowserDownloadLocation.prepareSeedDirectory(at: seeds)
    try BrowserDownloadLocation.prepareSeedDirectory(at: seeds) // startup may run repeatedly
    #expect(try seeds.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
    #expect(((try fm.attributesOfItem(atPath: seeds.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) == 0o700)
}

@Test(.timeLimit(.minutes(1))) @MainActor func realBrowserDownloadsAttachmentAndConfirmsTorrentBeforeImport() async throws {
    _ = NSApplication.shared
    let fm = FileManager.default
    let dir = try makeDownloadFixtureRoot()
    defer { try? fm.removeItem(at: dir) }
    let network = NWParameters.tcp
    network.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: network)
    let fixtureQueue = DispatchQueue(label: "MacTheater.M08.DownloadFixture")
    listener.newConnectionHandler = { connection in
        connection.start(queue: fixtureQueue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            let request = String(decoding: data ?? Data(), as: UTF8.self)
            let torrent = request.hasPrefix("GET /seed.torrent ") || request.hasPrefix("GET /seed ")
            let errorPage = request.hasPrefix("GET /error ")
            let body = torrent ? "d4:infodee" : "download fixture"
            let disposition = torrent ? "attachment; filename=seed.torrent" : "attachment; filename=note.txt"
            let status = errorPage ? "403 Forbidden" : "200 OK"
            let type = torrent ? "application/x-bittorrent" : "text/plain"
            let headers = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Disposition: \(disposition)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data((headers + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
    listener.start(queue: fixtureQueue)
    defer { listener.cancel() }
    try #require(await downloadEventually { (listener.port?.rawValue ?? 0) != 0 })
    let port = try #require(listener.port?.rawValue)
    let seedDir = BrowserDownloadLocation.seedDirectory(in: dir)
    let engine = WKWebEngine(websiteDataStore: .nonPersistent(), downloadDirectory: dir, seedDirectory: seedDir)
    let controller = BrowserController(engine: engine, config: nil, recentsURL: nil, settings: .init())
    defer { controller.shutdown() }
    var imported: [URL] = []
    controller.setTorrentImporter { imported.append($0) }
    let base = try #require(URL(string: "http://127.0.0.1:\(port)/"))
    await controller.open(base.appendingPathComponent("file"))
    let normalFile = dir.appendingPathComponent("note.txt")
    try #require(await downloadEventually { fm.fileExists(atPath: normalFile.path) },
                 "\(String(describing: controller.currentState().lastError)) \(String(describing: controller.presentation().notice))")
    #expect(try String(contentsOf: normalFile, encoding: .utf8) == "download fixture")
    #expect(!controller.hasTorrentDecision)
    await controller.open(base.appendingPathComponent("error"))
    try #require(await downloadEventually { controller.currentState().url?.path == "/error" && !controller.currentState().isLoading })
    #expect(!fm.fileExists(atPath: dir.appendingPathComponent("note (2).txt").path))
    await controller.open(base.appendingPathComponent("seed.torrent"))
    try #require(await downloadEventually { controller.hasTorrentDecision }, "\(String(describing: controller.currentState().lastError)) \(String(describing: controller.presentation().notice)) \((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])")
    #expect(imported.isEmpty)
    #expect(controller.presentation().decision?.message.contains("下载/MacTheater/Torrents") == true)
    #expect(await controller.handle(.back) == .noticeDismissed)
    #expect(!controller.hasTorrentDecision)
    #expect(imported.isEmpty)
    #expect(controller.presentation().notice?.detail.contains("下载/MacTheater/Torrents/seed.torrent") == true)
    #expect(fm.fileExists(atPath: seedDir.appendingPathComponent("seed.torrent").path))
    #expect(!fm.fileExists(atPath: dir.appendingPathComponent("seed.torrent").path))
    // A server can supply only a torrent MIME type (no .torrent in the URL).
    await controller.open(base.appendingPathComponent("seed"))
    try #require(await downloadEventually { controller.hasTorrentDecision }, "\(String(describing: controller.currentState().lastError)) \(String(describing: controller.presentation().notice)) \((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])")
    #expect(await controller.handle(.confirm) == .clicked)
    try #require(await downloadEventually { imported.count == 1 })
    #expect(imported.first?.path == seedDir.appendingPathComponent("seed (2).torrent").path)
    #expect(!controller.hasTorrentDecision)
    #expect(Set(try fm.contentsOfDirectory(atPath: seedDir.path)) == ["seed.torrent", "seed (2).torrent"])
    #expect(Set(try fm.contentsOfDirectory(atPath: dir.path)) == ["note.txt", "Torrents"])
}

private func makeDownloadFixtureRoot() throws -> URL {
    // Foundation standardizes /private/var back to /var, an OS symlink. Use a
    // POSIX canonical path in this fixture; production never resolves user symlinks.
    guard let canonical = realpath(NSTemporaryDirectory(), nil) else { throw POSIXError(.ENOENT) }
    defer { free(canonical) }
    return URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
}

@MainActor private func downloadEventually(_ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(25)) }
    return condition()
}
#endif
