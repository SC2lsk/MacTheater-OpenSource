// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import ContractKit
import Darwin

@main struct DownloadOwnershipChecks {
    static func main() async throws {
        let args = CommandLine.arguments
        let root = URL(fileURLWithPath: args[1], isDirectory: true)
        let state = root.appendingPathComponent("nested/state.json")
        let folder = root.appendingPathComponent("payload")
        func make(_ url: URL?) throws -> BTDownloadEngine {
            try BTDownloadEngine(configuration: .init(saveDirectory: folder, listenHost: "127.0.0.1"), stateFileURL: url)
        }
        if args.count == 3 {
            let contender = try make(state)
            do { try await contender.start() }
            catch M10EngineError.persistenceFailure { exit(42) }
            if args[2] == "crash" { _exit(7) }
            await contender.stop(); exit(0)
        }
        func child(_ mode: String) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: args[0]); process.arguments = [root.path, mode]
            try process.run(); process.waitUntilExit(); return process.terminationStatus
        }
        let first = try make(state), second = try make(state)
        try await first.start(); try await first.start()
        let before = try Data(contentsOf: state)
        do { try await second.start(); fatalError("duplicate engine started") }
        catch M10EngineError.persistenceFailure { }
        let port = await second.listeningPort()
        precondition(port == 0)
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: state.deletingLastPathComponent())
        let throughAlias = try make(alias.appendingPathComponent("state.json"))
        do { try await throughAlias.start(); fatalError("parent alias bypassed state lock") }
        catch M10EngineError.persistenceFailure { }
        let status = try child("contend")
        precondition(status == 42)
        do { try M10StateStore.save(.init(saveDirectory: "wrong", tasks: []), to: state); fatalError("unleased store write") }
        catch M10EngineError.persistenceFailure { }
        let after = try Data(contentsOf: state)
        precondition(after == before)
        print("PASS same-process and subprocess contenders denied before listening; public store save cannot bypass ownership")
        let nextFolder = root.appendingPathComponent("other")
        try await first.setSaveDirectory(nextFolder)
        let blocked = try child("contend")
        precondition(blocked == 42)
        await first.stop(); await first.stop()
        try await second.start()
        do { try await first.setSaveDirectory(folder); fatalError("stale writer mutated state") }
        catch M10EngineError.notStarted { }
        await second.stop()
        print("PASS atomic state replacement retains lock; stopped instance cannot write after handoff")
        let crashed = try child("crash")
        precondition(crashed == 7)
        try await first.start(); await first.stop()
        print("PASS process death releases ownership without deleting the sidecar")
        let lock = state.deletingLastPathComponent().appendingPathComponent(".state.json.writer.lock")
        let existing = try Data(contentsOf: state)
        let displaced = root.appendingPathComponent("previous.lock")
        try FileManager.default.moveItem(at: lock, to: displaced)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: state)
        do { try await second.start(); fatalError("symlink lease accepted") }
        catch M10EngineError.persistenceFailure { }
        let protectedBytes = try Data(contentsOf: state)
        precondition(existing == protectedBytes)
        print("PASS symlink lock rejected with state untouched")
        let bad = root.appendingPathComponent("bad.json")
        try Data("{".utf8).write(to: bad)
        let failed = try make(bad)
        do { try await failed.start(); fatalError("bad JSON loaded") }
        catch M10EngineError.persistenceFailure { }
        try M10StateStore.save(.init(saveDirectory: folder.path, tasks: []), to: bad)
        try await failed.start(); await failed.stop()
        print("PASS failed restore releases lock; version 1 state can be reopened")
        let oldState = root.appendingPathComponent("handoff.json")
        let id = String(repeating: "a", count: 40)
        let record = M10PersistedTask(id: id, infoHashHex: id, name: "paused metadata", state: .paused,
            addedAt: Date(), completedAt: nil, totalLength: 0, pieceLength: 0, completedPieces: Data(),
            saveRootPath: folder.path, localName: "paused", torrentData: nil, infoData: nil,
            magnetURI: "magnet:?xt=urn:btih:" + id, trackers: [], seededSeconds: 0, isPrivate: false)
        try M10StateStore.save(.init(saveDirectory: folder.path, tasks: [record]), to: oldState)
        let oldOwner = try make(oldState), newOwner = try make(oldState)
        try await oldOwner.start(); await oldOwner.stop()
        try await newOwner.start(); await newOwner.remove(id: id, deleteFiles: false); await newOwner.stop()
        try await oldOwner.start()
        let restored = await oldOwner.snapshot()
        precondition(restored.isEmpty)
        await oldOwner.stop()
        print("PASS restarted owner reloads current state instead of resurrecting removed jobs")
        let memory = try make(nil)
        try await memory.start(); await memory.stop()
        print("PASS memory-only engine remains usable")
    }
}
