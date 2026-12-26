// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@main struct ManagedSeedCheck {
    static func main() throws {
        let fm = FileManager.default
        let temp = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MT_SEED_TEST_DIR"] ?? fm.temporaryDirectory.path,
                       isDirectory: true).resolvingSymlinksInPath()
        let base = temp.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let seeds = base.appendingPathComponent("Torrents", isDirectory: true)
        try fm.createDirectory(at: seeds, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let store = CinemaManagedSeeds(directory: seeds)
        let seed = seeds.appendingPathComponent("example.torrent")
        let content = Data("fixture".utf8)
        try content.write(to: seed)
        let (read, original) = try store.read(seed)
        precondition(read == content)
        let encoded = try JSONEncoder().encode(original)
        let restored = try JSONDecoder().decode(CinemaManagedSeeds.Seed.self, from: encoded)
        precondition(original == restored)
        let payload = base.appendingPathComponent("video.mp4")
        try content.write(to: payload)
        precondition(store.removeOriginal(restored))
        precondition(!fm.fileExists(atPath: seed.path) && fm.fileExists(atPath: payload.path))

        try content.write(to: seed)
        let (_, captured) = try store.read(seed)
        try Data("replaced file".utf8).write(to: seed, options: .atomic)
        precondition(store.removeOriginal(captured))
        precondition(fm.fileExists(atPath: seed.path))
        try fm.removeItem(at: seed)
        try fm.createSymbolicLink(at: seed, withDestinationURL: payload)
        precondition((try? store.read(seed)) == nil)
        precondition(store.removeOriginal(captured) && fm.fileExists(atPath: payload.path))
        try fm.removeItem(at: seed)
        try fm.linkItem(at: payload, to: seed)
        precondition((try? store.read(seed)) == nil)
        precondition(store.removeOriginal(captured) && fm.fileExists(atPath: seed.path))
        let external = base.appendingPathComponent("outside.torrent")
        try content.write(to: external)
        precondition((try? store.read(external)) == nil)
        print("PASS managed seed import, persisted identity, scoped cleanup, replacement/symlink/hardlink safety")
    }
}
