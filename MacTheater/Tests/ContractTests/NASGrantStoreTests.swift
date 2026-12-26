// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import M05Nas

struct NASGrantStoreTests {
    @Test func applyingKeepsUnrelatedGrantsAndWidensScope() {
        let movies = M05GrantStore.Row(parts: ["影片"], mode: "readOnly")
        let anime = M05GrantStore.Row(parts: ["动画"], mode: "readOnly")
        let added = M05GrantStore.applying(parts: ["动画", "新番"], mode: .readWrite, to: [movies, anime])
        #expect(added.map(\.parts) == [["影片"], ["动画"]])

        let sibling = M05GrantStore.applying(parts: ["纪录片"], mode: .readOnly, to: [movies])
        #expect(sibling.map(\.parts) == [["影片"], ["纪录片"]])

        let root = M05GrantStore.applying(parts: [], mode: .readWrite, to: [movies, anime])
        #expect(root == [M05GrantStore.Row(parts: [], mode: "readWrite")])

        let upgraded = M05GrantStore.applying(parts: ["影片"], mode: .readWrite, to: [movies])
        #expect(upgraded == [M05GrantStore.Row(parts: ["影片"], mode: "readWrite")])
    }

    @Test func persistAndReloadShareGrants() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = M05GrantStore(directory: directory)
        store.save(host: "nas.example.com", user: "demo", share: "MediaShare",
                   rows: [.init(parts: [], mode: "readWrite")])
        store.save(host: "nas.example.com", user: "demo", share: "OtherShare",
                   rows: [.init(parts: ["影片"], mode: "readOnly")])
        #expect(store.load(host: "nas.example.com", user: "demo", share: "MediaShare") == [.init(parts: [], mode: "readWrite")])
        #expect(store.load(host: "nas.example.com", user: "demo", share: "OtherShare") == [.init(parts: ["影片"], mode: "readOnly")])
        store.clear(host: "nas.example.com", user: "demo")
        #expect(store.load(host: "nas.example.com", user: "demo", share: "MediaShare").isEmpty)
    }
}
