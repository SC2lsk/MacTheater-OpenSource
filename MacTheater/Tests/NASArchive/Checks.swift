// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import M05Nas
import CryptoKit

@main @MainActor struct Checks {
    static func rejected<T>(_ action: () async throws -> T) async throws {
        do { _ = try await action(); fatalError("unsafe request accepted") }
        catch is LocalArchive.Issue { }
        catch is M05AddIssue { }
    }
    static func main() async throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let fm = FileManager.default
        let rootURL = dir.appendingPathComponent("root", isDirectory: true)
        let sub = rootURL.appendingPathComponent("Season", isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        let path = ["Season", "远航.mkv"], target = ["影视", "S02"]
        let file = sub.appendingPathComponent(path[1])
        let bytes = Data(repeating: 72, count: 1_200_005)
        try bytes.write(to: file)
        let root = try LocalArchive.Root(rootURL)
        let plan = try await NASArchiveBridge.preview(root: root, path: path, directory: target)
        let hash = Data(SHA256.hash(data: bytes))
        precondition(plan.previewOnly && plan.generation == root.generation && plan.name == path[1])
        precondition(plan.sha256 == hash.map { String(format: "%02x", $0) }.joined())
        precondition(plan.bytes == bytes.count && plan.target == target + [path[1]])
        let request = NASArchiveBridge.request(plan)
        precondition(request.id == plan.id && request.sourceID == plan.sourceID && request.bytes == bytes.count && request.path == plan.target && request.sha256 == hash)
        print("PASS local-only preview, exact target components, opaque source ID and SHA-256")
        let reader = try NASArchiveBridge.reader(plan, root: root, authorized: { $0 == root.generation })
        var copy = Data()
        while true {
            let data = try await reader(Int64(copy.count), 512 * 1024)
            if data.isEmpty { break }; copy.append(data)
        }
        precondition(copy == bytes)
        try await rejected { try await reader(-1, 1) }
        try await rejected { try await reader(Int64(bytes.count+1), 1) }
        try await rejected { try await reader(0, 512 * 1024 + 1) }
        print("PASS bounded M05 reader, multi-block and EOF")
        for bad in [[""], [".."], [".hidden"], ["/root"], ["bad:name"], ["evil\\path"], ["trail."], ["bad "], ["bad\0x"], Array(repeating:"x", count:32)] {
            try await rejected { try await NASArchiveBridge.preview(root: root, path: path, directory: bad) }
        }
        try await rejected { try await NASArchiveBridge.preview(root: root, path: ["..", "out"], directory: []) }
        try fm.createSymbolicLink(at: rootURL.appendingPathComponent("link"), withDestinationURL: sub)
        try await rejected { try await NASArchiveBridge.preview(root: root, path: ["link", path[1]], directory: []) }
        print("PASS traversal, invalid directory, over-depth and linked ancestor rejected")
        let renewed = try LocalArchive.Root(rootURL)
        try await rejected { try NASArchiveBridge.reader(plan, root: renewed, authorized: { _ in true }) }
        try await rejected { try await NASArchiveBridge.preview(root: root, path: path, directory: [], authorized: { _ in false }) }
        let live = Gate()
        let gated = try NASArchiveBridge.reader(plan, root: root, authorized: { _ in live.active })
        _ = try await gated(0, 5); live.disable()
        try await rejected { try await gated(5, 5) }
        print("PASS revoked and regranted same-root handles invalidated")
        let cancelled = Task { try await NASArchiveBridge.preview(root: root, path: path, directory: []) }
        cancelled.cancel()
        do { _ = try await cancelled.value; fatalError("cancel ignored") } catch is CancellationError { }
        try Data(repeating: 33, count: bytes.count).write(to: file, options: .atomic)
        try await rejected { try await reader(0, 10) }
        try await rejected { try await reader(Int64(bytes.count), 1) }
        print("PASS cancellation and same-size replacement before read or EOF rejected")
    }
}

private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var value = true
    var active: Bool { lock.withLock { value } }
    func disable() { lock.withLock { value = false } }
}
