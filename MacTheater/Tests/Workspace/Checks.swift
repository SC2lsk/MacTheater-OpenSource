// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Darwin

@main struct WorkspaceChecks {
    static func reject(_ operation: () throws -> Void) {
        do { try operation(); fatalError("expected refusal") } catch { }
    }
    static func main() throws {
        let fm = FileManager.default
        let scratch = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let root = scratch.appendingPathComponent("授权")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let store = try WorkspaceStore(root: root)
        let next = try WorkspaceStore(root: root)
        precondition(store.generation != next.generation)
        try store.createDirectory("项目/草稿")
        try store.createDirectory("项目/草稿")
        let path = "项目/草稿/中文.md"
        try store.write("# 第一版", to: path, authorized: { true })
        let original = try store.read(path)
        precondition(original == "# 第一版")
        try store.write("# 第二版", to: path, authorized: { true })
        let current = try store.read(path), visible = try store.list()
        precondition(current == "# 第二版" && visible == [path])
        let parent = root.appendingPathComponent("项目/草稿")
        let versions = try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix(".mt-version-") }
        let backup = try String(contentsOf: versions.first!, encoding: .utf8)
        precondition(versions.count == 1 && backup == original)
        reject { _ = try store.read("项目/草稿/" + versions[0].lastPathComponent) }
        print("PASS unique generation, recursive directory, UTF-8, atomic version and hidden backup")
        for name in ["", "/x.txt", ".hidden.txt", "./x.txt", "../x.txt", "a//x.txt", "a/../x.txt", "a\\b.txt", "dir:/z.txt", "x\0.txt", "a.txt/", "x.sh", "x.command", "x.swift", "x.scpt", "x.js", "bundle.app/x.txt", "a\u{202e}b.txt", String(repeating: "a/", count: 17) + "b.md"] {
            reject { _ = try store.read(name) }
            reject { try store.write("x", to: name, authorized: { true }) }
        }
        reject { try store.write("#!/bin/sh\nexit 0", to: "not-script.txt", authorized: { true }) }
        reject { try store.write("bad\u{0}data", to: "bad.txt", authorized: { true }) }
        print("PASS absolute, traversal, hidden, separator, spoofed, script and binary inputs denied")
        let outside = scratch.appendingPathComponent("outside.txt")
        try Data("untouched".utf8).write(to: outside)
        let alias = scratch.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        reject { _ = try WorkspaceStore(root: alias) }
        try fm.createSymbolicLink(at: root.appendingPathComponent("escape"), withDestinationURL: scratch)
        try fm.createSymbolicLink(at: root.appendingPathComponent("alias.txt"), withDestinationURL: outside)
        try fm.linkItem(at: outside, to: root.appendingPathComponent("hard.txt"))
        let executable = root.appendingPathComponent("exec.txt")
        try Data("no".utf8).write(to: executable)
        precondition(chmod(executable.path, 0o700) == 0)
        for name in ["alias.txt", "hard.txt", "escape/outside.txt", "exec.txt"] {
            reject { _ = try store.read(name) }
            reject { try store.write("bad", to: name, authorized: { true }) }
        }
        reject { try store.createDirectory("escape/not-allowed") }
        let outsideBytes = try Data(contentsOf: outside), filtered = try store.list()
        precondition(outsideBytes == Data("untouched".utf8) && filtered == [path])
        print("PASS root and intermediate symlinks, leaf alias, hard link, executable and listing isolation")
        var calls = 0
        reject { try store.write("revoked", to: path, authorized: { calls += 1; return calls < 2 }) }
        let unchanged = try store.read(path)
        let remaining = try fm.contentsOfDirectory(atPath: parent.path)
        precondition(calls >= 2 && unchanged == current && remaining.count == 2)
        reject { try store.createDirectory("revoked", authorized: { false }) }
        precondition(!fm.fileExists(atPath: root.appendingPathComponent("revoked").path))
        print("PASS revoked authorization at commit preserves prior file and rolls back temp")
        var checks = 0
        let racing = root.appendingPathComponent("race.txt")
        reject { try store.write("loser", to: "race.txt", authorized: {
            checks += 1
            if checks == 2 { try! Data("winner".utf8).write(to: racing, options: .withoutOverwriting) }
            return true
        }) }
        let winner = try store.read("race.txt"); precondition(winner == "winner")
        var edits = 0
        reject { try store.write("stale", to: "race.txt", authorized: {
            edits += 1
            if edits == 3 { try! Data("changed".utf8).write(to: racing, options: .atomic) }
            return true
        }) }
        let raced = try store.read("race.txt"); precondition(raced == "changed")
        print("PASS late concurrent edit does not get replaced by stale write")
        let bound = try store.identify(path)
        precondition(bound.path == path && bound.generation == store.generation && bound.digest.count == 32)
        try store.copy(bound, to: "copy.txt", authorized: { true })
        let copied = try store.read("copy.txt"); precondition(copied == current)
        reject { try store.copy(bound, to: "copy.txt", authorized: { true }) }
        reject { try store.copy(bound, to: "escape/wrong.txt", authorized: { true }) }
        reject { try next.copy(bound, to: "new.txt", authorized: { true }) }
        reject { try store.rename(bound, to: "copy.txt", authorized: { true }) }
        try store.rename(bound, to: "项目/renamed.md", authorized: { true })
        let renamed = try store.identify("项目/renamed.md")
        precondition(renamed.digest != bound.digest)
        reject { _ = try store.read(path) }
        print("PASS same-root copy and rename preserve data; no overwrite, cross-grant or link traversal")
        try store.write(current, to: renamed.path, authorized: { true })
        reject { try store.recycle(renamed, authorized: { true }) }
        let fresh = try store.identify(renamed.path)
        var approvals = 0
        reject { try store.recycle(fresh, authorized: { approvals += 1; return approvals < 2 }) }
        let verified = try store.identify(fresh.path); precondition(verified == fresh)
        let removed = try store.recycle(fresh, authorized: { true })
        reject { try store.recycle(fresh, authorized: { true }) }
        reject { _ = try store.read(fresh.path) }
        let contents = try store.trash()
        precondition(contents == [removed] && removed.path == fresh.path && removed.bytes == fresh.bytes)
        let display = try store.list(); precondition(!display.contains(fresh.path))
        print("PASS exact identity required after approval, revocation honored, recycled item hidden")
        let reopened = try WorkspaceStore(root: root)
        reject { try reopened.restore(removed, authorized: { true }) }
        let again = try reopened.trash(); precondition(again.first?.id == removed.id)
        try reopened.write("new", to: fresh.path, authorized: { true })
        reject { try reopened.restore(again[0], authorized: { true }) }
        let newItem = try reopened.identify(fresh.path)
        try reopened.rename(newItem, to: "replacement.md", authorized: { true })
        reject { try reopened.restore(again[0], authorized: { false }) }
        try reopened.restore(again[0], authorized: { true })
        let restored = try reopened.read(fresh.path), empty = try reopened.trash()
        precondition(restored == current && empty.isEmpty)
        reject { try reopened.restore(again[0], authorized: { true }) }
        print("PASS reopen recovers trash; stale grants, collisions, revocation and repeat restore refused")
        let raceIdentity = try store.identify("race.txt")
        var attempts = 0
        reject { try store.recycle(raceIdentity, authorized: {
            attempts += 1
            if attempts == 2 { try! Data("changed".utf8).write(to: racing, options: .atomic) }
            return true
        }) }
        let swapped = try store.identify("race.txt")
        precondition(attempts == 2 && swapped.digest != raceIdentity.digest)
        let trashRace = try store.recycle(swapped, authorized: { true })
        let hidden = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix(".mt-trash-") }!
        try Data("replacement".utf8).write(to: hidden, options: .atomic)
        reject { try store.restore(trashRace, authorized: { true }) }
        precondition(!fm.fileExists(atPath: racing.path))
        print("PASS swapping source after approval or replacing recycled bytes invalidates the pending operation")
        reject { try store.write(String(repeating: "a", count: 1_048_577), to: "big.txt", authorized: { true }) }
        let sparse = root.appendingPathComponent("fixture.bin")
        _ = fm.createFile(atPath: sparse.path, contents: nil)
        let handle = try FileHandle(forWritingTo: sparse)
        try handle.truncate(atOffset: 64 * 1024 * 1024); try handle.close()
        reject { try store.write("a", to: "overflow.md", authorized: { true }) }
        precondition(!fm.fileExists(atPath: root.appendingPathComponent("overflow.md").path))
        print("PASS concurrent creator wins; single-file and total quota enforce no partial write")
        let replaced = scratch.appendingPathComponent("replace")
        try fm.createDirectory(at: replaced, withIntermediateDirectories: false)
        let old = try WorkspaceStore(root: replaced)
        let moved = scratch.appendingPathComponent("previous")
        precondition(replaced.deletingLastPathComponent().path == scratch.path && moved.deletingLastPathComponent().path == scratch.path)
        try fm.moveItem(at: replaced, to: moved)
        try fm.createDirectory(at: replaced, withIntermediateDirectories: false)
        reject { _ = try old.list() }
        reject { try old.write("stale", to: "new.txt", authorized: { true }) }
        print("PASS replaced root invalidates an existing grant")

        // --- safe deletion ---------------------------------------------------------
        let delRoot = scratch.appendingPathComponent("删除")
        try fm.createDirectory(at: delRoot, withIntermediateDirectories: false)
        let deleter = try WorkspaceStore(root: delRoot)
        precondition(deleter.quotaBytes == 64 << 20)
        try deleter.createDirectory("项目/空")
        try deleter.createDirectory("项目/草稿/深层")
        try deleter.write("# 一", to: "项目/草稿/a.md", authorized: { true })
        try deleter.write("second", to: "项目/草稿/a.md", authorized: { true })
        try deleter.write("deep", to: "项目/草稿/深层/b.txt", authorized: { true })
        try deleter.write("top", to: "top.md", authorized: { true })
        let beforeDelete = try deleter.list()
        precondition(beforeDelete == ["top.md", "项目/草稿/a.md", "项目/草稿/深层/b.txt"])
        let outsideFile = scratch.appendingPathComponent("outside-delete.txt")
        try Data("untouched".utf8).write(to: outsideFile)
        try fm.createSymbolicLink(at: delRoot.appendingPathComponent("escape"), withDestinationURL: scratch)
        try fm.createSymbolicLink(at: delRoot.appendingPathComponent("alias.md"), withDestinationURL: outsideFile)
        try fm.linkItem(at: outsideFile, to: delRoot.appendingPathComponent("hard.md"))
        let executableDelete = delRoot.appendingPathComponent("exec.md")
        try Data("no".utf8).write(to: executableDelete)
        precondition(chmod(executableDelete.path, 0o700) == 0)
        for name in ["", ".", "..", "/top.md", "../outside-delete.txt", "项目/../top.md", "escape", "escape/outside-delete.txt", "alias.md", "hard.md", "exec.md", "missing.md", "top.md/"] {
            reject { _ = try deleter.delete(name, authorized: { true }) }
        }
        reject { _ = try deleter.delete("top.md", authorized: { false }) }
        var deleteCalls = 0
        reject { _ = try deleter.delete("项目/草稿/a.md", authorized: { deleteCalls += 1; return deleteCalls < 2 }) }
        precondition(deleteCalls >= 2)
        let afterRefusedDeletes = try deleter.list()
        let outsideAfterRefusals = try Data(contentsOf: outsideFile)
        precondition(afterRefusedDeletes == beforeDelete, "refused deletes must not change the tree")
        precondition(outsideAfterRefusals == Data("untouched".utf8))
        print("PASS deletion refuses root, traversal, symlink, hard link, executable and unauthorized targets")

        try fm.removeItem(at: delRoot.appendingPathComponent("escape"))
        try fm.removeItem(at: delRoot.appendingPathComponent("alias.md"))
        try fm.removeItem(at: delRoot.appendingPathComponent("hard.md"))
        try fm.removeItem(at: delRoot.appendingPathComponent("exec.md"))
        try fm.createSymbolicLink(at: delRoot.appendingPathComponent("项目/草稿/leak"), withDestinationURL: scratch)
        reject { _ = try deleter.delete("项目/草稿", authorized: { true }) }
        let draftAfterLinkedTreeRefusal = try deleter.read("项目/草稿/a.md")
        let outsideAfterLinkedTreeRefusal = try Data(contentsOf: outsideFile)
        precondition(draftAfterLinkedTreeRefusal == "second")
        precondition(outsideAfterLinkedTreeRefusal == Data("untouched".utf8))
        try fm.removeItem(at: delRoot.appendingPathComponent("项目/草稿/leak"))
        print("PASS recursive deletion refuses a linked entry up front and leaves the directory intact")

        let removedFile = try deleter.delete("项目/草稿/a.md", authorized: { true })
        precondition(removedFile.path == "项目/草稿/a.md" && removedFile.files == 2 && removedFile.versions == 1 && removedFile.directories == 0)
        precondition(removedFile.bytes == Int64("# 一".utf8.count + "second".utf8.count))
        precondition(removedFile.summary.contains("a.md"))
        let afterFileDelete = try deleter.list()
        precondition(afterFileDelete == ["top.md", "项目/草稿/深层/b.txt"])
        let draftEntries = try fm.contentsOfDirectory(atPath: delRoot.appendingPathComponent("项目/草稿").path)
        precondition(draftEntries == ["深层"], "hidden version backup of the deleted file is removed too")
        reject { _ = try deleter.read("项目/草稿/a.md") }
        let emptied = try deleter.delete("项目/空", authorized: { true })
        precondition(emptied.files == 0 && emptied.directories == 1 && emptied.bytes == 0)
        let removedTree = try deleter.delete("项目/草稿", authorized: { true })
        precondition(removedTree.files == 1 && removedTree.directories == 2 && removedTree.versions == 0 && removedTree.bytes == 4)
        precondition(removedTree.summary.contains("项目/草稿"))
        let afterTreeDelete = try deleter.list()
        precondition(afterTreeDelete == ["top.md"])
        precondition(!fm.fileExists(atPath: delRoot.appendingPathComponent("项目/草稿").path))
        let removedTop = try deleter.delete("top.md", authorized: { true })
        precondition(removedTop.files == 1 && removedTop.directories == 0 && removedTop.versions == 0 && removedTop.bytes == 3)
        let afterTopDelete = try deleter.list()
        precondition(afterTopDelete.isEmpty)
        reject { _ = try deleter.delete("top.md", authorized: { true }) }
        print("PASS delete removes a file (with its hidden versions), an empty directory and a non-empty tree")

        try deleter.createDirectory("回收")
        try deleter.write("旧内容", to: "回收/x.md", authorized: { true })
        _ = try deleter.recycle(try deleter.identify("回收/x.md"), authorized: { true })
        let afterRecycle = try deleter.list()
        precondition(afterRecycle.isEmpty)
        let removedTrash = try deleter.delete("回收", authorized: { true })
        precondition(removedTrash.files == 1 && removedTrash.directories == 1 && removedTrash.versions == 0)
        let trashAfterDirectoryDelete = try deleter.trash()
        let listAfterDirectoryDelete = try deleter.list()
        precondition(trashAfterDirectoryDelete.isEmpty && listAfterDirectoryDelete.isEmpty)
        print("PASS recursive deletion also removes hidden trash entries in the directory")

        // --- configurable per-store quota -----------------------------------------
        let quotaRoot = scratch.appendingPathComponent("配额")
        try fm.createDirectory(at: quotaRoot, withIntermediateDirectories: false)
        let badQuotas: [Int64] = [0, -1, (1 << 20) - 1, (4 << 30) + 1]
        for bad in badQuotas { reject { _ = try WorkspaceStore(root: quotaRoot, quotaBytes: bad) } }
        let limited = try WorkspaceStore(root: quotaRoot, quotaBytes: 1 << 20)
        precondition(limited.quotaBytes == 1 << 20)
        let halfText = String(repeating: "a", count: 600_000)
        try limited.write(halfText, to: "half.md", authorized: { true })
        reject { try limited.write(String(repeating: "b", count: 500_000), to: "over.md", authorized: { true }) }
        precondition(!fm.fileExists(atPath: quotaRoot.appendingPathComponent("over.md").path))
        try limited.write("small", to: "small.md", authorized: { true })
        let afterSmallWrite = try limited.list()
        precondition(afterSmallWrite == ["half.md", "small.md"])
        let halfID = try limited.identify("half.md")
        reject { try limited.copy(halfID, to: "copy.md", authorized: { true }) }
        precondition(!fm.fileExists(atPath: quotaRoot.appendingPathComponent("copy.md").path))
        let halfReadBack = try limited.read("half.md")
        precondition(halfReadBack == halfText)
        print("PASS custom 1 MiB quota allows writes within it and rejects write/copy over it without partial files")

        let raised = try WorkspaceStore(root: quotaRoot, quotaBytes: 2 << 20)
        precondition(raised.quotaBytes == 2 << 20)
        let halfRaised = try raised.identify("half.md")
        try raised.copy(halfRaised, to: "copy.md", authorized: { true })
        let copiedHalfReadBack = try raised.read("copy.md")
        precondition(copiedHalfReadBack == halfText)
        try raised.write(String(repeating: "c", count: 500_000), to: "more.md", authorized: { true })
        reject { try raised.write(String(repeating: "d", count: 500_000), to: "too-much.md", authorized: { true }) }
        precondition(!fm.fileExists(atPath: quotaRoot.appendingPathComponent("too-much.md").path))
        print("PASS raising quota to 2 MiB on the same root takes effect for copy and write; over-quota write is refused")

        let shrunk = try WorkspaceStore(root: quotaRoot, quotaBytes: 1 << 20)
        reject { _ = try shrunk.list() }
        reject { try shrunk.write("x", to: "blocked.md", authorized: { true }) }
        precondition(!fm.fileExists(atPath: quotaRoot.appendingPathComponent("blocked.md").path))
        let restoredQuota = try WorkspaceStore(root: quotaRoot, quotaBytes: 2 << 20)
        try restoredQuota.write("fits", to: "fits.md", authorized: { true })
        let restoredQuotaReadBack = try restoredQuota.read("fits.md")
        precondition(restoredQuotaReadBack == "fits")
        print("PASS quota scan uses the instance quota; lowering below usage rejects scan/write and raising restores writes")

        let scanRoot = scratch.appendingPathComponent("扫描配额")
        try fm.createDirectory(at: scanRoot, withIntermediateDirectories: false)
        let scanStore = try WorkspaceStore(root: scanRoot, quotaBytes: 1 << 20)
        try Data(String(repeating: "x", count: 600_000).utf8).write(to: scanRoot.appendingPathComponent("a.md"))
        try Data(String(repeating: "y", count: 600_000).utf8).write(to: scanRoot.appendingPathComponent("b.md"))
        reject { _ = try scanStore.list() }
        reject { try scanStore.write("z", to: "c.md", authorized: { true }) }
        precondition(!fm.fileExists(atPath: scanRoot.appendingPathComponent("c.md").path))
        let removedOver = try scanStore.delete("a.md", authorized: { true })
        precondition(removedOver.files == 1 && removedOver.bytes == 600_000)
        let scanAfterOverDelete = try scanStore.list()
        precondition(scanAfterOverDelete == ["b.md"])
        try scanStore.write("z", to: "c.md", authorized: { true })
        let scanReadBack = try scanStore.read("c.md")
        precondition(scanReadBack == "z")
        print("PASS 1 MiB scan refuses over-quota listing/writes; deleting an over-quota tree file is still possible")
    }
}
