// SPDX-License-Identifier: GPL-3.0-or-later
// 1.5.0.20 NAS + 已授权本地目录媒体地图：存储/搜索/7 天策略/调度/本地扫描/本地优先播放链。
import AppKit
import ContractKit
import CoreKit
import Foundation

@MainActor enum MediaMapChecks {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    private static func require(_ ok: Bool, _ text: String) throws { if !ok { throw Failure(description: text) } }
    private static func until(_ text: String, timeout: Duration = .seconds(4), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { throw Failure(description: "timeout: " + text) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private static func expectError(_ op: () async throws -> Void, _ text: String,
                                    _ matches: (MediaPlaybackError) -> Bool) async throws {
        do {
            try await op()
            throw Failure(description: "expected MediaPlaybackError: " + text)
        } catch let error as MediaPlaybackError {
            guard matches(error) else { throw Failure(description: "wrong error for \(text): \(error)") }
        }
    }

    // MARK: - fixtures

    private static func tempDir(_ tag: String) throws -> URL {
        let url = URL(fileURLWithPath: "/tmp/mt-mediacheck-\(tag)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private static func tempStore(_ tag: String) -> MediaMapStore {
        MediaMapStore(fileURL: URL(fileURLWithPath: "/tmp/mt-mediacheck-map-\(tag)-\(UUID().uuidString)/ai/nas-media-map.json"))
    }
    private static func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().path }
    private static func file(_ url: URL, _ text: String = "x") throws { try Data(text.utf8).write(to: url) }
    private static func folder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private static let nasRoot = "smb://nas/films"
    private static let nasSub = "smb://nas/films/%E5%89%A7%E9%9B%86"

    private static func nasEntry(_ name: String, parent: String, chain: [MediaMap.Folder], kind: MediaMap.Kind = .video) -> MediaMap.Entry {
        let path = parent + "/" + name
        return MediaMap.Entry(id: MediaMap.entryID(source: .nas, path: path), source: .nas, share: "films",
                              grantLabel: "films", rootURI: nasRoot, path: path, name: name,
                              chain: chain, kind: kind, sizeBytes: 1_000)
    }
    private static let nasFolders = [MediaMap.Folder(id: nasRoot, title: "文件列表"),
                                     MediaMap.Folder(id: nasSub, title: "剧集")]

    private static func nasTree() -> [String: [MTBrowseEntry]] {
        func e(_ name: String, _ path: String, dir: Bool = false) -> MTBrowseEntry {
            .init(name: name, path: path, localPath: "", sizeBytes: dir ? 0 : 10,
                  mtime: Date(timeIntervalSince1970: 1_700_000_000), isDir: dir, readable: true, writable: false)
        }
        return [
            nasRoot: [e("剧集", nasSub, dir: true), e("movie.mkv", nasRoot + "/movie.mkv")],
            nasSub: [e("E01.mkv", nasSub + "/E01.mkv"), e("E02.mkv", nasSub + "/E02.mkv")],
        ]
    }
    private static func makeNASPage() -> MTFilePage {
        let tree = nasTree()
        return MTFilePage(rootURI: nasRoot, shareName: "films", videoView: NSView(), player: NullPlayback(),
                          browse: { tree[$0] ?? [] },
                          resolve: { uri, size, _ in
                              .init(id: uri, title: uri, kind: .movie, durationMs: 60_000, sizeBytes: size,
                                    provider: .nas, uri: uri,
                                    fingerprint: .init(size: size, headSha256: "a", tailSha256: "b"))
                          },
                          save: { _ in }, pauseAndCapture: { nil }, stopAndCapture: { nil },
                          subscribe: { AsyncThrowingStream { _ in } }, confirm: { ["films"] }, forward: { _ in })
    }
    private static func makeNASSession(opened: @escaping @MainActor () -> Void,
                                       grantLabel: @escaping @MainActor @Sendable (String) -> String? = { $0 == "films" ? "films" : nil },
                                       page: @escaping @MainActor () -> MTFilePage = makeNASPage) -> ShellPageSession {
        let root = MTServerRootPage(title: "t", shares: ["films"], existingGrantLabel: grantLabel) { _ in
            opened(); return page()
        }
        return ShellPageSession(makeRoot: { $0 == 0 ? root : nil }, webLinks: CinemaWebLinks(fileURL: nil),
                                makeFiles: { _ in nil })
    }

    /// 从扫描结果派生 browsable 目录表（目录 id 用 chain 的 id，和真实 browse 返回的 path 一致）。
    private static func rowsByDirectory(_ scan: MediaMapScanResult) -> [String: [MTBrowseEntry]] {
        var rows: [String: [MTBrowseEntry]] = [:]
        var addedDirs = Set<String>()
        for entry in scan.entries {
            for i in 0..<max(0, entry.chain.count - 1) {
                let parent = entry.chain[i].id, child = entry.chain[i + 1]
                let key = parent + "\u{0}" + child.id
                if addedDirs.insert(key).inserted {
                    rows[parent, default: []].append(MTBrowseEntry(
                        name: child.title, path: child.id, localPath: "", sizeBytes: 0,
                        mtime: Date(timeIntervalSince1970: 1_700_000_000), isDir: true, readable: true, writable: false))
                }
            }
            if let parent = entry.chain.last?.id {
                rows[parent, default: []].append(MTBrowseEntry(
                    name: entry.name, path: entry.path, localPath: "", sizeBytes: entry.sizeBytes,
                    mtime: Date(timeIntervalSince1970: 1_700_000_000), isDir: false, readable: true, writable: false))
            }
        }
        return rows
    }
    private static func makeLocalPage(scan: MediaMapScanResult, rootURI: String,
                                      localPermit: @escaping @MainActor (String) -> Bool) -> MTFilePage {
        let rows = rowsByDirectory(scan)
        return MTFilePage(rootURI: rootURI, shareName: "", videoView: NSView(), player: NullPlayback(),
                          browse: { rows[$0] ?? [] },
                          resolve: { uri, size, _ in
                              .init(id: uri, title: uri, kind: .movie, durationMs: 60_000, sizeBytes: size,
                                    provider: .local, uri: uri,
                                    fingerprint: .init(size: size, headSha256: "a", tailSha256: "b"))
                          },
                          save: { _ in }, pauseAndCapture: { nil }, stopAndCapture: { nil },
                          subscribe: { AsyncThrowingStream { _ in } }, confirm: { [] }, forward: { _ in },
                          local: true, title: "本地文件", localPermit: localPermit)
    }

    // MARK: - 1. map/store

    private static func mapStoreRoundTripAndNoSecrets() throws {
        let store = tempStore("store")
        let defaultPath = MediaMapStore.defaultFileURL.path
        try require(defaultPath.hasSuffix("/ai/nas-media-map.json"), "default map path: \(defaultPath)")
        try require(MediaMapStore.defaultFileURL == MTConfigPath.fileURL.deletingLastPathComponent()
            .appendingPathComponent("ai/nas-media-map.json"), "map path must sit next to config.json under ai/")
        try require(store.summaryURL.path.hasSuffix("/ai/nas-media-map.md"), "summary md path")
        try require(store.load() == nil, "missing map loads nil")

        let chain = [MediaMap.Folder(id: nasRoot, title: "文件列表"), MediaMap.Folder(id: nasSub, title: "剧集")]
        let nasVideo = nasEntry("E01.mkv", parent: nasSub, chain: chain)
        let local = MediaMap.Entry(id: MediaMap.entryID(source: .local, path: "file:///tmp/mt-media/Movies/流浪地球.mkv"),
                                   source: .local, share: "", grantLabel: "/tmp/mt-media",
                                   rootURI: "file:///tmp/mt-media/", path: "file:///tmp/mt-media/Movies/流浪地球.mkv",
                                   name: "流浪地球.mkv",
                                   chain: [MediaMap.Folder(id: "file:///tmp/mt-media/", title: "本地文件"),
                                           MediaMap.Folder(id: "file:///tmp/mt-media/Movies/", title: "Movies")],
                                   kind: .video, sizeBytes: 42)
        let sub = MediaMap.Entry(id: MediaMap.entryID(source: .nas, path: nasSub + "/E01.srt"), source: .nas,
                                 share: "films", grantLabel: "films", rootURI: nasRoot,
                                 path: nasSub + "/E01.srt", name: "E01.srt", chain: chain,
                                 kind: .subtitle, sizeBytes: 10)
        let map = MediaMap(host: "nas.local", generatedAt: Date(timeIntervalSince1970: 1_800_000_000),
                           truncated: true, entries: [nasVideo, local, sub])
        try store.save(map)
        guard let loaded = store.load() else { throw Failure(description: "saved map did not load") }
        try require(loaded == map, "map round-trip equality")
        try require(loaded.videoEntries.count == 2, "video count")
        try require(loaded.count(.nas) == 2 && loaded.count(.local) == 1, "source counts")
        for url in [store.fileURL, store.summaryURL] {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            try require(mode == 0o600, "\(url.lastPathComponent) must be 0600, got \(String(mode, radix: 8))")
        }
        let dirMode = (try FileManager.default.attributesOfItem(atPath: store.directoryURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        try require(dirMode == 0o700, "ai dir must be 0700, got \(String(dirMode, radix: 8))")

        let json = try String(contentsOf: store.fileURL, encoding: .utf8)
        for forbidden in ["password", "secret", "token", "userName", "account"] {
            try require(!json.lowercased().contains(forbidden.lowercased()), "map json must not store \(forbidden)")
        }
        try require(json.contains("\"schema\":\(MediaMap.schemaVersion)") && json.contains("nas.local") && json.contains("E01.mkv"), "json content")
        // 旧 schema=1（1.5.0.20 首发 `/` 全盘乱序扫出的坏地图）必须被拒绝 → 触发重扫，而不是继续沿用 7 天。
        let oldSchema = tempStore("oldschema")
        let oldMap = MediaMap(schema: 1, host: "nas.local", generatedAt: Date(), truncated: true, entries: [nasVideo])
        try oldSchema.save(oldMap)
        try require(oldSchema.load() == nil, "schema=1 old map must be rejected to force root-grant rescan")
        let oldBudget = tempStore("schema2")
        try oldBudget.save(MediaMap(schema: 2, host: "nas.local", generatedAt: Date(), truncated: true, entries: [nasVideo]))
        try require(oldBudget.load() == nil, "schema=2 map must be rejected so the 2GB budget rescan runs")
        try require(MediaMapStore.storageBudgetBytes == 2 * 1024 * 1024 * 1024, "storage budget is 2 GiB")
        try require(MediaMapScanLimits.default.maxFiles > 4_000, "default file cap must exceed the old 4000 limit")
        try require(MediaMapScanLimits.default.maxStorageBytes == MediaMapStore.storageBudgetBytes, "scan budget matches store")
        let md = try String(contentsOf: store.summaryURL, encoding: .utf8)
        for expected in ["# MacTheater 媒体地图", "每周自动更新", "截断：是", "E01.mkv", "流浪地球.mkv", "E01.srt", "视频（2）", "本地目录"] {
            try require(md.contains(expected), "summary md missing \(expected)")
        }
        for forbidden in ["password", "secret", "token"] {
            try require(!md.lowercased().contains(forbidden), "summary must not contain \(forbidden)")
        }
        // Corrupt map → nil (no crash), never rewritten by load.
        let bad = tempStore("corrupt")
        try folder(bad.directoryURL)
        try Data("not json".utf8).write(to: bad.fileURL)
        try require(bad.load() == nil, "corrupt map loads nil")

        // merge: replace one share, keep other share + local; local replace keeps NAS.
        let otherShare = MediaMap.Entry(id: MediaMap.entryID(source: .nas, path: "smb://nas/music/a.flac"), source: .nas,
                                        share: "music", grantLabel: "music", rootURI: "smb://nas/music",
                                        path: "smb://nas/music/a.flac", name: "a.flac", chain: [],
                                        kind: .audio, sizeBytes: 1)
        let merged = map.replacingNAS(share: "films", entries: [sub], truncated: false, host: "nas.local", at: Date())
        try require(merged.count(.nas) == 1 && merged.entries.contains { $0.id == sub.id }, "films replaced")
        try require(merged.entries.contains { $0.id == local.id }, "local preserved by NAS merge")
        let twoShare = map.replacingNAS(share: "music", entries: [otherShare], truncated: false,
                                        host: "nas.local", at: Date())
        let afterFilms = twoShare.replacingNAS(share: "films", entries: [sub], truncated: false,
                                               host: "nas.local", at: Date())
        try require(afterFilms.entries.contains { $0.share == "music" } && afterFilms.entries.contains { $0.id == sub.id },
                    "other share preserved")
        let hostChanged = map.replacingNAS(share: "films", entries: [sub], truncated: false,
                                           host: "other.local", at: Date())
        try require(!hostChanged.entries.contains { $0.share == "music" || $0.id == local.id } || hostChanged.entries.contains { $0.id == sub.id },
                    "host change keeps new entries")
        try require(hostChanged.entries.filter { $0.source == .local }.count == 1, "local preserved when host changes")
        let localReplaced = map.replacingLocal(entries: [local], truncated: false, at: Date(), host: "")
        try require(localReplaced.count(.nas) == 2 && localReplaced.count(.local) == 1 && localReplaced.host == "nas.local",
                    "local replace keeps NAS entries and host")
        print("PASS media map store: 0600/0700 atomic save, round-trip, md summary, no secrets, merge preserves other shares + local")
    }

    // MARK: - 2. search

    private static func searchNormalizationAndConfidence() throws {
        func e(_ name: String, dirs: [String] = [], kind: MediaMap.Kind = .video) -> MediaMap.Entry {
            let chain = [MediaMap.Folder(id: "root", title: "文件列表")]
                + dirs.enumerated().map { MediaMap.Folder(id: "dir\($0.offset)", title: $0.element) }
            let path = "smb://nas/films/" + (dirs + [name]).joined(separator: "/")
            return MediaMap.Entry(id: MediaMap.entryID(source: .nas, path: path), source: .nas, share: "films",
                                  grantLabel: "films", rootURI: "smb://nas/films", path: path, name: name,
                                  chain: chain, kind: kind, sizeBytes: 1)
        }
        let entries = [
            e("败犬女主太多了 - 01.mp4", dirs: ["动画", "败犬女主太多了"]),
            e("败犬女主太多了 - 02.mp4", dirs: ["动画", "败犬女主太多了"]),
            e("流浪地球.mkv"), e("流浪地球2.mkv"), e("看不见的客人.mkv"), e("Re:Zero 第一季.mkv"),
            e("指环王.mkv"), e("指环王.srt", kind: .subtitle),
            e("异世界食堂 01.mkv", dirs: ["动画"]), e("周杰伦 - 稻香.flac", dirs: ["音乐"], kind: .audio),
        ] + (1...10).map { e("测试影片 \($0).mp4") }
        let map = MediaMap(host: "nas.local", generatedAt: Date(), truncated: false, entries: entries)

        // 规范化：命令前缀（多字任意、单字需分隔符）、扩展名、标点、全半角/大小写。
        let cases: [(String, String)] = [
            ("播放 败犬女主太多了！", "败犬女主太多了"),
            ("请帮我播放败犬女主太多了吧", "败犬女主太多了"),
            ("看 看不见的客人", "看不见的客人"),
            ("看不见的客人", "看不见的客人"),
            ("放 流浪地球.mkv", "流浪地球"),
            ("  《流浪地球》  ", "流浪地球"),
            ("Re:Zero 第一季", "rezero第一季"),
            ("我想看 流浪地球", "流浪地球"),
            ("搜索 流浪地球", "流浪地球"),
            ("流浪地球.MKV", "流浪地球"),
        ]
        for (input, expected) in cases {
            let got = MediaMapSearch.normalizeQuery(input)
            try require(got == expected, "normalize \(input) => \(got), expected \(expected)")
        }
        // 无空格单字动词（语音常见）：搜索会用 bare 变体，不会误伤「看不见的客人」。
        try require(MediaMapSearch.normalizeQuery("放流浪地球.mkv") == "放流浪地球", "conservative primary key keeps bare verb")
        try require(top("放流浪地球")?.entry.name == "流浪地球.mkv" && top("放流浪地球")?.confidence == .high,
                    "bare single-verb query still finds the movie")
        try require(top("看不见的客人")?.entry.name == "看不见的客人.mkv" && top("看不见的客人")?.confidence == .high,
                    "bare-verb variant must not break a title starting with 看")
        try require(top("看流浪地球")?.entry.name == "流浪地球.mkv", "看 + title without separator")

        func top(_ q: String) -> MediaMapSearch.Hit? { MediaMapSearch.search(q, in: entries).first }
        // 高置信度：完全一致 / 包含 / 前缀。
        let exact = top("播放 流浪地球")
        try require(exact?.entry.name == "流浪地球.mkv" && exact?.confidence == .high && exact?.score == 1.0,
                    "exact stem match should rank first at 1.0: \(String(describing: exact))")
        let contains = MediaMapSearch.search("败犬女主太多了", in: entries)
        try require(contains.count == 2 && contains.allSatisfy { $0.confidence == .high },
                    "contains -> high for both eps: \(contains.map { ($0.entry.name, $0.confidence) })")
        // 同名精确时视频排在字幕前。
        let ring = MediaMapSearch.search("指环王", in: entries)
        try require(ring.first?.entry.name == "指环王.mkv" && ring.first?.confidence == .high,
                    "video should rank before subtitle: \(ring.map(\.entry.name))")
        let srtHits = MediaMapSearch.search("指环王.srt", in: entries)
        try require(srtHits.count == 2 && srtHits.allSatisfy { $0.confidence == .high }, "extension stripped in query: \(srtHits.map(\.entry.name))")
        // 目录名匹配 → 中；模糊近似 → 中/低；永不 high。
        let dirHit = MediaMapSearch.search("动画", in: entries)
        try require(!dirHit.isEmpty && dirHit.allSatisfy { $0.confidence != .high }, "directory match must not be high")
        try require(dirHit.contains { $0.confidence == .medium }, "directory match medium")
        let typo = MediaMapSearch.search("败犬女主台下多", in: entries)
        try require(typo.allSatisfy { $0.confidence != .high }, "fuzzy typo must never be high: \(typo.map { ($0.entry.name, $0.confidence.rawValue) })")
        let typo2 = MediaMapSearch.search("拜犬女主太多了", in: entries)
        try require(!typo2.isEmpty && typo2.allSatisfy { $0.confidence != .high }, "typo must be medium/low, not high")
        // top ≤ 5。
        try require(MediaMapSearch.search("测试影片", in: entries).count == 5, "top limit 5")
        // 无匹配 & 无高置信度 → 明确提示走 browser_search。
        let none = MediaMapSearch.search("完完全全不存在", in: entries)
        try require(none.isEmpty, "unrelated query no hit")
        let noneReport = MediaMapSearch.report(query: "完完全全不存在", map: map, hits: none)
        try require(noneReport.contains("本地没有高置信度") && noneReport.contains("browser_search"), "no-hit report: \(noneReport)")
        let typoReport = MediaMapSearch.report(query: "败犬女主台下多", map: map, hits: typo)
        try require(typoReport.contains("本地没有高置信度") && typoReport.contains("browser_search")
                    && !typoReport.contains("可直接 play_media"), "low-confidence report: \(typoReport)")
        let highReport = MediaMapSearch.report(query: "流浪地球", map: map, hits: MediaMapSearch.search("流浪地球", in: entries))
        try require(highReport.contains("高置信度候选") && highReport.contains("play_media") && highReport.contains("get_playback_state"),
                    "high report: \(highReport)")
        try require(highReport.contains("id: " + exact!.entry.id) && highReport.contains("[高置信度]"), "report includes id/confidence")
        let missingMapReport = MediaMapSearch.report(query: "流浪地球", map: nil, hits: [])
        try require(missingMapReport.contains("尚未生成") && missingMapReport.contains("本地没有高置信度")
                    && missingMapReport.contains("browser_search"), "missing map report: \(missingMapReport)")
        try require(MediaMapSearch.report(query: "流浪地球", map: map, hits: MediaMapSearch.search("流浪地球", in: entries)).utf8.count <= 6_000,
                    "report capped")
        print("PASS media search: normalize prefixes/ext/punctuation, exact/contains/prefix high, dir+fuzzy never high, top 5, no-high-confidence -> browser_search")
    }

    // MARK: - 2b. NAS multi-query fuzzy search

    private static func nasMultiQuerySearch() throws {
        func nas(_ name: String, dirs: [String] = [], kind: MediaMap.Kind = .video) -> MediaMap.Entry {
            let chain = [MediaMap.Folder(id: "root", title: "文件列表")]
                + dirs.enumerated().map { MediaMap.Folder(id: "dir\($0.offset)", title: $0.element) }
            let path = "smb://nas/films/" + (dirs + [name]).joined(separator: "/")
            return MediaMap.Entry(id: MediaMap.entryID(source: .nas, path: path), source: .nas, share: "films",
                                  grantLabel: "films", rootURI: "smb://nas/films", path: path, name: name,
                                  chain: chain, kind: kind, sizeBytes: 1)
        }
        func local(_ name: String) -> MediaMap.Entry {
            let path = "file:///Users/demo/" + name
            return MediaMap.Entry(id: MediaMap.entryID(source: .local, path: path), source: .local, share: "",
                                  grantLabel: "/Users/demo", rootURI: "file:///Users/demo", path: path, name: name,
                                  chain: [MediaMap.Folder(id: "file:///Users/demo", title: "demo")],
                                  kind: .video, sizeBytes: 1)
        }
        let movie = nas("流浪地球.mkv")
        let sequel = nas("流浪地球2.mkv")
        let doc = nas("安装说明.pdf", kind: .other)
        let song = nas("周杰伦 - 稻香.flac", dirs: ["音乐"], kind: .audio)
        let localCopy = local("流浪地球.mkv")
        let entries = [movie, sequel, doc, song, localCopy]
        let map = MediaMap(host: "nas.local", generatedAt: Date(), truncated: false, entries: entries)

        let merged = MediaMapSearch.searchNAS(queries: ["流浪地球", "稻香", "安装说明"], in: entries)
        try require(merged.contains { $0.entry.id == movie.id } && merged.contains { $0.entry.id == song.id }
                    && merged.contains { $0.entry.id == doc.id },
                    "multi-query merge: \(merged.map(\.entry.name))")
        try require(merged.allSatisfy { $0.entry.source == .nas }, "NAS search must ignore local entries")
        try require(!merged.contains { $0.entry.id == localCopy.id }, "local copy must not appear")
        try require(Set(merged.map(\.entry.id)).count == merged.count, "dedupe by id")

        let typo = MediaMapSearch.searchNAS(queries: ["流浪地球球"], in: entries)
        try require(typo.contains { $0.entry.name.contains("流浪地球") }, "typo fuzzy hit: \(typo.map(\.entry.name))")

        let videos = MediaMapSearch.searchNAS(queries: ["流浪地球", "稻香", "安装说明"], in: entries, kind: .video)
        try require(!videos.isEmpty && videos.allSatisfy { $0.entry.kind == .video }, "kind filter video")
        let others = MediaMapSearch.searchNAS(queries: ["安装说明"], in: entries, kind: .other)
        try require(others.contains { $0.entry.id == doc.id } && others.allSatisfy { $0.entry.kind == .other },
                    "kind filter other")

        let report = MediaMapSearch.nasReport(queries: ["流浪地球", "安装说明"], kind: "any", map: map, hits: merged)
        try require(report.contains(movie.id) && report.contains("play_media") && report.contains("只汇报"),
                    "nas report play vs location: \(report)")
        try require(report.utf8.count <= 8_192, "nas report under 8KiB: \(report.utf8.count)")
        try require(!report.contains("browser_search"), "NAS file search must not push Bilibili")

        let emptyNAS = MediaMap(host: "nas.local", generatedAt: Date(), truncated: true,
                                entries: [localCopy])
        let emptyReport = MediaMapSearch.nasReport(queries: ["流浪地球"], kind: "any", map: emptyNAS, hits: [])
        try require(emptyReport.contains("NAS 条目为 0") && emptyReport.contains("不要把这说成盘上没有")
                    && emptyReport.contains("截断：是"),
                    "empty/truncated NAS report: \(emptyReport)")
        let missing = MediaMapSearch.nasReport(queries: ["流浪地球"], kind: "any", map: nil, hits: [])
        try require(missing.contains("尚未生成") && missing.contains("不要把这说成 NAS 上没有"),
                    "missing map nas report: \(missing)")

        var bulky: [MediaMap.Entry] = []
        for i in 1...20 {
            bulky.append(nas(String(repeating: "很长的NAS文件名", count: 8) + "-\(i).mkv"))
        }
        let bulkyHits = MediaMapSearch.searchNAS(queries: ["很长的NAS文件名"], in: bulky, limit: 20)
        let bulkyMap = MediaMap(host: "nas.local", generatedAt: Date(), truncated: true, entries: bulky)
        let bulkyReport = MediaMapSearch.nasReport(queries: ["很长的NAS文件名"], kind: "any", map: bulkyMap, hits: bulkyHits)
        try require(bulkyReport.utf8.count <= 8_192, "bulky nas report under 8KiB: \(bulkyReport.utf8.count)")
        print("PASS NAS multi-query search: merge/dedupe, NAS-only, typo fuzzy, kind filter, empty/truncated wording, 8KiB cap")
    }

    // MARK: - 3. 7-day policy + scheduler

    private static func refreshPolicyAndScheduler() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let day: TimeInterval = 86_400
        try require(MediaMapRefreshPolicy.needsRefresh(generatedAt: nil, now: now), "missing map needs refresh")
        try require(!MediaMapRefreshPolicy.needsRefresh(generatedAt: now.addingTimeInterval(-6 * day), now: now), "6 days fresh")
        try require(!MediaMapRefreshPolicy.needsRefresh(generatedAt: now.addingTimeInterval(-7 * day + 1), now: now), "1s before 7d fresh")
        try require(MediaMapRefreshPolicy.needsRefresh(generatedAt: now.addingTimeInterval(-7 * day), now: now), "exactly 7d expired")
        try require(MediaMapRefreshPolicy.needsRefresh(generatedAt: now.addingTimeInterval(-8 * day), now: now), "8 days expired")
        try require(MediaMapRefreshPolicy.needsRefresh(generatedAt: now, now: now, maxAge: 0), "maxAge 0 always refreshes")
        try require(MediaMapRefreshPolicy.nextRefreshDate(generatedAt: now) == now.addingTimeInterval(7 * day), "next due = +7d")
        try require(MediaMapRefreshPolicy.secondsUntilRefresh(generatedAt: now.addingTimeInterval(-day), now: now) == 6 * day, "6 days left")
        try require(MediaMapRefreshPolicy.secondsUntilRefresh(generatedAt: nil, now: now) == 0, "missing -> due now")

        var scheduler = MediaMapRefreshScheduler()
        try require(scheduler.request("all") == .start, "first request starts")
        try require(scheduler.request("all") == .coalesced, "duplicate while running coalesces")
        try require(scheduler.request("all") == .coalesced, "third request still coalesced")
        try require(scheduler.request("local") == .start, "independent key starts")
        try require(scheduler.finish("all") == true, "queued request triggers one trailing rerun")
        try require(scheduler.inFlight.contains("all") && !scheduler.pending.contains("all"), "rerun claimed")
        try require(scheduler.finish("all") == false, "no duplicate rerun")
        try require(scheduler.finish("local") == false, "independent key finishes")
        try require(scheduler.inFlight.isEmpty && scheduler.pending.isEmpty, "scheduler drains")
        print("PASS media refresh policy: 7d boundary (fresh <7d, expired >=7d, missing), next due, one trailing rerun per key")
    }

    // MARK: - 4. local scanner

    private static func localScannerIsBoundedAndSafe() throws {
        let base = try tempDir("scan")
        let movies = base.appendingPathComponent("Movies"), sci = movies.appendingPathComponent("Sci-Fi")
        let music = base.appendingPathComponent("Music"), hiddenDir = base.appendingPathComponent(".hidden")
        let outside = try tempDir("outside")
        try folder(sci); try folder(music); try folder(hiddenDir)
        try file(movies.appendingPathComponent("流浪地球.mkv"))
        try file(sci.appendingPathComponent("Interstellar.mkv"))
        try file(movies.appendingPathComponent(".hidden.mkv"))
        try file(movies.appendingPathComponent("Thumbs.db"))
        try file(movies.appendingPathComponent("note.txt"))
        try file(music.appendingPathComponent("song.flac"))
        try file(hiddenDir.appendingPathComponent("hidden.mkv"))
        let leak = outside.appendingPathComponent("leak.mkv"); try file(leak)
        try FileManager.default.createSymbolicLink(at: movies.appendingPathComponent("escape.mkv"), withDestinationURL: leak)
        try FileManager.default.createSymbolicLink(at: movies.appendingPathComponent("inside-link.mkv"),
                                                   withDestinationURL: movies.appendingPathComponent("流浪地球.mkv"))

        let basePath = resolved(base)
        let allowed: @Sendable (String) -> Bool = { path in
            let r = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            return r == basePath || r.hasPrefix(basePath + "/")
        }
        let scan = MediaMapLocalScanner.scan(grants: [basePath], canRead: allowed)
        try require(scan.roots == 1 && !scan.truncated, "basic scan roots/no truncation")
        let names = scan.entries.map(\.name)
        try require(names.contains("Interstellar.mkv") && names.contains("note.txt")
                    && names.contains("song.flac"), "expected files: \(names)")
        try require(!names.contains("hidden.mkv") && !names.contains("Thumbs.db") && !names.contains(".hidden.mkv"), "hidden/ignored skipped")
        try require(!names.contains("escape.mkv") && !names.contains("leak.mkv"), "symlink escape must be skipped")
        // 指向授权目录内同一文件的符号链接与本体按解析后的 path 去重（与 FilePage 浏览一致，只留先遇到的一个名字）。
        let movieEntries = scan.entries.filter { ($0.path.removingPercentEncoding ?? $0.path).hasSuffix("流浪地球.mkv") }
        try require(movieEntries.count == 1 && (movieEntries.first?.name == "流浪地球.mkv" || movieEntries.first?.name == "inside-link.mkv"),
                    "resolved duplicate symlink deduped: \(movieEntries.map(\.name))")
        let kinds = Dictionary(uniqueKeysWithValues: scan.entries.map { ($0.name, $0.kind) })
        try require(movieEntries.first?.kind == .video && kinds["song.flac"] == .audio && kinds["note.txt"] == .other, "kind classification")
        let inter = scan.entries.first { $0.name == "Interstellar.mkv" }!
        try require(inter.source == .local && inter.share.isEmpty && inter.grantLabel == basePath, "local entry metadata")
        try require(inter.rootURI == URL(fileURLWithPath: basePath).absoluteString, "local rootURI matches factory rootURI")
        try require(inter.chain.count == 3 && inter.chain.first?.title == "本地文件"
                    && inter.chain[1].title == "Movies" && inter.chain[2].title == "Sci-Fi", "local chain: \(inter.chain)")
        try require(inter.location.contains("本地目录 · ") && inter.location.contains("Interstellar.mkv"), "local location: \(inter.location)")
        try require(inter.id.hasPrefix("local-") && inter.id.count == 22, "local id: \(inter.id)")

        // 深度上限 → truncated 且深层文件未收录。
        let shallow = MediaMapLocalScanner.scan(grants: [basePath], limits: .init(maxFiles: 100, maxDepth: 1, maxDuration: 20),
                                                canRead: allowed)
        try require(shallow.truncated
                    && shallow.entries.contains { ($0.path.removingPercentEncoding ?? $0.path).hasSuffix("流浪地球.mkv") }
                    && !shallow.entries.contains { $0.name == "Interstellar.mkv" }, "maxDepth bound")
        // 文件数上限 → truncated。
        let capped = MediaMapLocalScanner.scan(grants: [basePath], limits: .init(maxFiles: 1, maxDepth: 8, maxDuration: 20),
                                               canRead: allowed)
        try require(capped.truncated && capped.entries.count == 1, "maxFiles bound: \(capped.entries.count)")
        // 时间上限 → 立刻 truncated。
        let timed = MediaMapLocalScanner.scan(grants: [basePath], limits: .init(maxFiles: 100, maxDepth: 8, maxDuration: -1),
                                              canRead: allowed)
        try require(timed.truncated && timed.entries.isEmpty, "maxDuration bound")
        // 未授权：canRead 永远 false → 不收录任何文件。
        let denied = MediaMapLocalScanner.scan(grants: [basePath], canRead: { _ in false })
        try require(denied.entries.isEmpty, "canRead gates everything")
        try? FileManager.default.removeItem(at: base)
        try? FileManager.default.removeItem(at: outside)
        print("PASS local scanner: hidden/Thumbs skipped, symlink escape refused + inside dedupe, chain/rootURI/kind, depth/files/time bounds; canRead gates all")
    }

    // MARK: - 4b. root grant "/" expands to home + /Volumes, media first

    private static func localScannerExpandsRootGrantAndPrioritizesMedia() async throws {
        let base = try tempDir("expand")
        let home = base.appendingPathComponent("home")
        let volumes = base.appendingPathComponent("volumes")
        try folder(home.appendingPathComponent("Library/Caches"))
        try folder(home.appendingPathComponent("Applications/QQ.app/Contents/Resources"))
        try folder(home.appendingPathComponent("A-images"))
        try folder(home.appendingPathComponent("Movies"))
        try folder(home.appendingPathComponent("Downloads/子目录"))
        try folder(home.appendingPathComponent("Pictures"))
        try folder(home.appendingPathComponent("Zzz-notes"))
        try folder(volumes.appendingPathComponent("MyDisk/影片"))
        try folder(volumes.appendingPathComponent("Recovery"))
        for i in 0..<12 {
            try file(home.appendingPathComponent("Applications/QQ.app/Contents/Resources/q\(i).png"))
            try file(home.appendingPathComponent("Library/Caches/c\(i).jpg"))
            try file(home.appendingPathComponent("A-images/a\(i).jpg"))
            try file(home.appendingPathComponent("Pictures/p\(i).jpg"))
        }
        try file(home.appendingPathComponent("Movies/user-film.mkv"))
        try file(home.appendingPathComponent("Downloads/子目录/second.mp4"))
        try file(home.appendingPathComponent("Downloads/子目录/song.flac"))
        try file(home.appendingPathComponent("Zzz-notes/readme.txt"))
        try file(home.appendingPathComponent("Zzz-notes/extra.mov"))
        try file(volumes.appendingPathComponent("MyDisk/影片/disk-film.mkv"))
        try file(volumes.appendingPathComponent("Recovery/r1.jpg"))
        try FileManager.default.createSymbolicLink(at: volumes.appendingPathComponent("Macintosh HD"),
                                                   withDestinationURL: URL(fileURLWithPath: "/"))
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("Movies/escape.mkv"),
                                                   withDestinationURL: volumes.appendingPathComponent("MyDisk/影片/disk-film.mkv"))

        let homeResolved = resolved(home), volumesResolved = resolved(volumes)
        let permissive: @Sendable (String) -> Bool = { _ in true }
        // 目录优先级：中文/英文媒体目录在前，图片/其他目录靠后。
        try require(MediaMapLocalScanner.directoryPriority("Movies") == 2
                    && MediaMapLocalScanner.directoryPriority("下载") == 2
                    && MediaMapLocalScanner.directoryPriority("Zzz-notes") == 0
                    && MediaMapLocalScanner.directoryPriority("A-images") == 0,
                    "directory priority: media dirs first")
        try require(MediaMapLocalScanner.directoryPriority("Movies") > MediaMapLocalScanner.directoryPriority("A-images"),
                    "Movies must be visited before A-images")

        let scan = MediaMapLocalScanner.scan(grants: ["/"], canRead: permissive,
                                             homePath: home.path, volumesPath: volumes.path)
        let names = Set(scan.entries.map(\.name))
        try require(scan.roots == 2, "root grant expands to home + /Volumes: \(scan.roots)")
        try require(!scan.truncated, "small fixture should not truncate")
        try require(names.contains("user-film.mkv") && names.contains("second.mp4") && names.contains("song.flac")
                    && names.contains("disk-film.mkv") && names.contains("extra.mov"), "user media must be in map: \(names)")
        try require(!names.contains("q0.png") && !names.contains("c0.jpg") && !names.contains("r1.jpg"),
                    "Applications/Library/Recovery content must be skipped for root grant")
        try require(!names.contains("escape.mkv"), "symlink escaping expanded root is skipped")

        // rootURI == 授权根 URI，且与 playLocalMedia 的 rootPath round-trip 一致；chain[0]/chain[1] 对得上。
        let homeRootURI = URL(fileURLWithPath: homeResolved).absoluteString
        let volRootURI = URL(fileURLWithPath: volumesResolved).absoluteString
        let film = scan.entries.first { $0.name == "user-film.mkv" }!
        try require(film.rootURI == homeRootURI && film.chain.first?.id == homeRootURI && film.grantLabel == "/",
                    "home entry rootURI/chain: \(film.rootURI) / \(String(describing: film.chain.first?.id))")
        try require(film.chain.count == 2 && film.chain[1].title == "Movies"
                    && film.chain[1].id == URL(fileURLWithPath: homeResolved + "/Movies").absoluteString,
                    "home chain: \(film.chain.map(\.title))")
        let filmRootPath = URL(string: film.rootURI)!.path
        try require(URL(fileURLWithPath: filmRootPath).absoluteString == film.rootURI,
                    "rootURI must equal factory startURI for playLocalMedia: \(film.rootURI)")
        try require(!film.location.contains("//") && film.location.contains("/Movies/user-film.mkv"),
                    "expanded root location: \(film.location)")
        let disk = scan.entries.first { $0.name == "disk-film.mkv" }!
        try require(disk.rootURI == volRootURI && disk.chain.first?.id == volRootURI
                    && disk.chain[1].title == "MyDisk" && disk.chain[2].title == "影片",
                    "volume entry rootURI/chain: \(disk.chain.map(\.title))")
        try require(disk.location.contains("本地目录 · ") && disk.location.contains("/MyDisk/影片/disk-film.mkv"),
                    "volume entry location: \(disk.location)")

        // 媒体预算：maxFiles=3 时 48 张图片不得挤掉视频；video/audio 先收集，图片被截断。
        let capped = MediaMapLocalScanner.scan(grants: ["/"],
                                               limits: .init(maxFiles: 3, maxDepth: 8, maxDuration: 20),
                                               canRead: permissive, homePath: home.path, volumesPath: volumes.path)
        let capNames = capped.entries.map(\.name)
        try require(capped.truncated, "capped scan must mark truncated")
        try require(capNames.contains("second.mp4") && capNames.contains("song.flac") && capNames.contains("user-film.mkv"),
                    "media (video/audio) collected before images: \(capNames)")
        try require(!capNames.contains("a0.jpg") && !capNames.contains("p0.jpg"), "images must not displace media: \(capNames)")
        try require(capped.entries.filter { $0.kind == .video || $0.kind == .audio }.count == 3, "3 media kept")

        // 普通具体 grant 照旧：不展开、不套用系统目录排除（Library 内具体授权也能扫到）。
        try file(home.appendingPathComponent("Library/Caches/inside.jpg"))
        let grantPath = home.appendingPathComponent("Library/Caches").path
        let specific = MediaMapLocalScanner.scan(grants: [grantPath], canRead: permissive)
        try require(specific.roots == 1 && specific.entries.contains { $0.name == "inside.jpg" },
                    "specific grant scans as before (no expanded exclusions)")
        try require(specific.entries.allSatisfy { $0.grantLabel == grantPath }, "specific grant label")

        // 展开根条目走真实 playLocalMedia 链（fake local page 的 rows 由扫描结果派生的 chain 还原）。
        let makeLocal: MTLocalFilePageFactory = { rootPath in
            guard rootPath == URL(string: film.rootURI)?.path else { throw MTLocalFilePageError.rootNotAuthorized }
            return makeLocalPage(scan: scan, rootURI: film.rootURI, localPermit: { _ in true })
        }
        let session = ShellPageSession(webLinks: CinemaWebLinks(fileURL: nil), makeLocalFiles: makeLocal,
                                        makeFiles: { _ in nil })
        let played = try await session.playLocalMedia(film)
        try require(played.contains("已开始本地播放") && played.contains("user-film.mkv"),
                    "expanded-root playLocalMedia receipt: \(played)")
        let expandedSlice = session.files?.slice
        try require(expandedSlice?.presented?.id == film.path && expandedSlice?.playback.phase == .playing,
                    "expanded-root presented/playing")
        try require(expandedSlice?.browser.directoryID == film.chain.last?.id, "expanded-root folder restored")
        await session.finish()

        try? FileManager.default.removeItem(at: base)
        print("PASS local scanner root grant: / -> home + /Volumes, skips Applications/Library/packages/Recovery/symlink escapes; media-first budget keeps video/audio; rootURI/chain round-trip; expanded-root playLocalMedia; specific grants unchanged")
    }

    // MARK: - 5. center: merge, debounce, freshness

    private static func centerMergesAndDebounces() async throws {
        let base = try tempDir("center")
        try file(base.appendingPathComponent("A.mkv"))
        let grant = resolved(base)
        let allowed: @Sendable (String) -> Bool = { path in
            let r = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            return r == grant || r.hasPrefix(grant + "/")
        }
        let store = tempStore("center")
        let center = MediaMapCenter(store: store)
        var nasCalls = 0, localCalls = 0
        center.nasHost = { "nas.local" }
        center.nasRoots = { _ in nasCalls += 1; return [] }
        center.localGrants = { localCalls += 1; return [grant] }
        center.localCanRead = allowed
        center.log = { _, _ in }

        await center.refreshNow(key: "all")
        try require(localCalls == 1 && nasCalls == 1, "all refresh scans both sources once: local=\(localCalls) nas=\(nasCalls)")
        guard let first = store.load() else { throw Failure(description: "center did not save map") }
        try require(first.host == "nas.local" && first.count(.local) == 1 && first.entries.first?.name == "A.mkv",
                    "all refresh map content: \(first.entries.map(\.name))")
        let generated = first.generatedAt

        // 已连接且 NAS 条目为 0 的新鲜地图仍要补扫，避免登录后授权未恢复时一直缺 NAS。
        center.ensureFreshOnEntry()
        try await until("NAS 0 map rescanned on entry") { nasCalls == 2 }
        try require(localCalls == 2 && nasCalls == 2, "NAS 0 fresh map rescanned: local=\(localCalls) nas=\(nasCalls)")

        // 放入一条 NAS 后，新鲜地图不再因 NAS 缺失而补扫。
        var withNAS = store.load()!
        let kept = MediaMap.Entry(id: MediaMap.entryID(source: .nas, path: "smb://nas/films/keep.mkv"), source: .nas,
                                  share: "films", grantLabel: "films", rootURI: "smb://nas/films",
                                  path: "smb://nas/films/keep.mkv", name: "keep.mkv", chain: [], kind: .video, sizeBytes: 1)
        withNAS.entries.append(kept)
        try store.save(withNAS)
        let localAfterSeed = localCalls, nasAfterSeed = nasCalls
        center.ensureFreshOnEntry()
        try await Task.sleep(for: .milliseconds(350))
        try require(localCalls == localAfterSeed && nasCalls == nasAfterSeed, "fresh map with NAS entries not rescanned")

        // 全量刷新时 grants 为空：保留已有 NAS，不要写成成功空图。
        await center.refreshNow(key: "all")
        try require(store.load()?.entries.contains { $0.id == kept.id } == true, "empty grants keep existing NAS entries")
        try require(store.load()?.count(.nas) == 1, "empty grants must not wipe NAS")

        // Seed an unrelated NAS share, then refresh one share (two rapid triggers → one scan).
        var seeded = first
        let other = MediaMap.Entry(id: MediaMap.entryID(source: .nas, path: "smb://nas/music/a.flac"), source: .nas,
                                   share: "music", grantLabel: "music", rootURI: "smb://nas/music",
                                   path: "smb://nas/music/a.flac", name: "a.flac", chain: [], kind: .audio, sizeBytes: 1)
        let films = MediaMap.Entry(id: MediaMap.entryID(source: .nas, path: "smb://nas/films/b.mkv"), source: .nas,
                                   share: "films", grantLabel: "films", rootURI: "smb://nas/films",
                                   path: "smb://nas/films/b.mkv", name: "b.mkv", chain: [], kind: .video, sizeBytes: 1)
        seeded.entries.append(contentsOf: [other, films])
        try store.save(seeded)
        let nasBeforeShare = nasCalls
        let beforeShareAt = store.load()?.generatedAt ?? first.generatedAt
        center.nasGrantsDidChange(share: "films")
        center.nasGrantsDidChange(share: "films")
        center.nasGrantsDidChange(share: "films")
        try await until("nas share refresh after debounce") { nasCalls == nasBeforeShare + 1 }
        try await until("nas share refresh saved") { (store.load()?.generatedAt ?? .distantPast) > beforeShareAt }
        try await Task.sleep(for: .milliseconds(350))
        try require(nasCalls == nasBeforeShare + 1, "three rapid same-share triggers must coalesce to one scan: \(nasCalls)")
        guard let afterShare = store.load() else { throw Failure(description: "map missing after share refresh") }
        try require(afterShare.entries.contains { $0.share == "music" }, "other share preserved")
        try require(!afterShare.entries.contains { $0.share == "films" }, "refresh replaced that share")
        try require(afterShare.count(.local) == 1, "local preserved by share refresh")

        // Local grant change: only local rescan; NAS preserved.
        let localBeforeGrant = localCalls
        center.localGrantsDidChange()
        try await until("local refresh after debounce") { localCalls == localBeforeGrant + 1 }
        try await until("local refresh saved") { (store.load()?.generatedAt ?? .distantPast) > afterShare.generatedAt }
        guard let afterLocal = store.load() else { throw Failure(description: "map missing after local refresh") }
        try require(afterLocal.entries.contains { $0.share == "music" } && afterLocal.count(.local) == 1, "local refresh keeps NAS")

        // Old map (>7d) → ensureFreshOnEntry triggers a refresh and updates generatedAt.
        var stale = afterLocal; stale.generatedAt = Date(timeIntervalSinceNow: -8 * 86_400)
        try store.save(stale)
        let localBefore = localCalls
        center.ensureFreshOnEntry()
        try await until("stale map refreshed on entry") { (store.load()?.generatedAt ?? stale.generatedAt) > stale.generatedAt }
        try require(localCalls == localBefore + 1, "stale entry refresh scanned once")
        try require((store.load()?.generatedAt ?? .distantPast) > generated, "generatedAt advanced")

        // 文件页打开期间不得再向 nasRoots 要扫描根（那会切换共享挂载）。
        let root = MediaMapScanRoot(share: "fixture-share", grantLabel: "fixture-share",
                                    rootURI: "smb://nas.example.invalid/fixture-share",
                                    endpoint: MTServiceEndpoint("nas", 47802),
                                    browseShare: "ui-0123456789abcdef0123456789abcdef")
        try require(root.browseShare == "ui-0123456789abcdef0123456789abcdef", "scan root keeps M05 config name")
        try require(MediaMapNASScanner.browseRoute(share: root.browseShare, uri: root.rootURI, page: 1)
                        .contains("share=ui-0123456789abcdef0123456789abcdef"),
                    "browse route must use M05 config name, not remote share")
        try require(!MediaMapNASScanner.browseRoute(share: root.browseShare, uri: root.rootURI, page: 1)
                        .contains("share=fixture-share"),
                    "browse route must not send remote share name")
        center.setNASFilePageOpen(true)
        let nasBeforeHold = nasCalls
        center.nasGrantsDidChange(share: "films")
        try await Task.sleep(for: .milliseconds(800))
        try require(nasCalls == nasBeforeHold, "NAS file page must defer share scan: \(nasCalls)")
        center.setNASFilePageOpen(false)
        try await until("deferred NAS scan after file page closes") { nasCalls == nasBeforeHold + 1 }

        // 扫描已经开始后打开文件页：半截结果不得覆盖旧 NAS。
        var mid = store.load()!
        if !mid.entries.contains(where: { $0.id == kept.id }) { mid.entries.append(kept); try store.save(mid) }
        center.nasRoots = { _ in
            nasCalls += 1
            return [MediaMapScanRoot(share: "films", grantLabel: "films",
                                     rootURI: "smb://nas.local/films",
                                     endpoint: MTServiceEndpoint("nas", 47802),
                                     browseShare: "ui-0123456789abcdef0123456789abcdef")]
        }
        center.nasPrepareRoot = { _ in
            center.setNASFilePageOpen(true)
            return false
        }
        let nasBeforeMid = nasCalls
        await center.refreshNow(key: "nas:films")
        try require(nasCalls == nasBeforeMid + 1, "mid-scan still asked for roots")
        try require(store.load()?.entries.contains { $0.id == kept.id } == true, "mid-scan file page must keep NAS")
        center.nasPrepareRoot = nil
        center.nasRoots = { _ in nasCalls += 1; return [] }
        center.setNASFilePageOpen(false)
        try await until("deferred NAS scan after mid-scan interrupt") { nasCalls >= nasBeforeMid + 2 }

        // Weekly maintenance: fresh map → no immediate scan; stale map → immediate catch-up scan.
        let freshCalls = localCalls
        center.startWeeklyMaintenance()
        try await Task.sleep(for: .milliseconds(400))
        try require(localCalls == freshCalls, "weekly loop must not rescan a fresh map")
        var expired = store.load()!; expired.generatedAt = Date(timeIntervalSinceNow: -8 * 86_400)
        try store.save(expired)
        center.startWeeklyMaintenance()
        try await until("weekly maintenance refreshes expired map") { (store.load()?.generatedAt ?? expired.generatedAt) > expired.generatedAt }
        center.stopWeeklyMaintenance()
        try require(localCalls == freshCalls + 1, "weekly refresh catches up expired map once")
        try? FileManager.default.removeItem(at: base)
        print("PASS media map center: all/share/local refresh merge, rapid debounce coalesces, NAS 0 rescanned, empty grants keep NAS, fresh map skipped, expired map caught up on entry + weekly loop")
    }

    // MARK: - 6. NAS playback chain

    private static func nasPlaybackChain() async throws {
        let store = tempStore("nasplay")
        let entries = [nasEntry("E01.mkv", parent: nasSub, chain: nasFolders),
                       nasEntry("E02.mkv", parent: nasSub, chain: nasFolders)]
        try store.save(MediaMap(host: "nas.local", generatedAt: Date(), truncated: false, entries: entries))
        let target = entries[1]

        var opened = 0
        let session = makeNASSession(opened: { opened += 1 })
        let bridge = CinemaAutomation()
        bridge.attach(session)
        bridge.setMediaMapStore(store)
        // 只读工具文本（get_media_map / search_media）
        let mapText = bridge.mediaMapSummary()
        try require(mapText.contains("媒体地图：已生成") && mapText.contains("视频：2")
                    && mapText.contains("每周自动更新") && mapText.contains("E02.mkv"), "get_media_map text: \(mapText)")
        let searchText = bridge.searchMedia("E02")
        try require(searchText.contains(target.id) && searchText.contains("高置信度") && searchText.contains("play_media"),
                    "search_media text: \(searchText)")

        let result = try await bridge.playMedia(id: target.id)
        try require(result.contains("已开始 NAS 播放") && result.contains("E02.mkv") && result.contains("playing"),
                    "play receipt: \(result)")
        try require(opened == 1 && session.files != nil, "file page opened once")
        let slice = session.files!.slice
        try require(slice.browser.directoryID == nasSub, "restored into the file's folder: \(slice.browser.directoryID)")
        try require(slice.presented?.id == target.path && slice.playback.phase == .playing,
                    "presented/playing readback: presented=\(String(describing: slice.presented?.id)) phase=\(slice.playback.phase)")
        try require(bridge.playback != nil, "get_playback_state sees the player")
        let pb = await bridge.playbackSummary() ?? ""
        try require(pb.contains("播放器：playing"), "playback summary: \(pb)")
        // 再读地图/搜索都不应改变播放器。
        _ = bridge.mediaMapSummary(); _ = bridge.searchMedia("E01")
        try require(session.files?.slice === slice && slice.presented?.id == target.path, "read-only tools do not disturb playback")
        await session.finish()

        // 授权已撤销/未授权：直接拒绝，绝不再 grant，也不调用 openShare。
        var revokedOpened = 0
        let revoked = makeNASSession(opened: { revokedOpened += 1 }, grantLabel: { _ in nil })
        let revokedBridge = CinemaAutomation()
        revokedBridge.attach(revoked); revokedBridge.setMediaMapStore(store)
        try await expectError({ _ = try await revokedBridge.playMedia(id: target.id) }, "unauthorized NAS entry") {
            if case .unauthorized = $0 { return true }; return false
        }
        try require(revokedOpened == 0 && revoked.files == nil, "no auto-grant / no page on unauthorized entry")
        await revoked.finish()

        // 地图 rootURI 与当前目录不一致（stale）→ 报错并关闭半开 page。
        let staleEntry = MediaMap.Entry(id: MediaMap.entryID(source: .nas, path: nasSub + "/E02.mkv"),
                                        source: .nas, share: "films", grantLabel: "films",
                                        rootURI: "smb://nas/other-share", path: nasSub + "/E02.mkv",
                                        name: "E02.mkv", chain: nasFolders, kind: .video, sizeBytes: 1)
        let staleStore = tempStore("nasstale")
        try staleStore.save(MediaMap(host: "nas.local", generatedAt: Date(), truncated: false, entries: [staleEntry]))
        var staleOpened = 0
        let staleSession = makeNASSession(opened: { staleOpened += 1 })
        let staleBridge = CinemaAutomation()
        staleBridge.attach(staleSession); staleBridge.setMediaMapStore(staleStore)
        try await expectError({ _ = try await staleBridge.playMedia(id: staleEntry.id) }, "rootURI mismatch") {
            if case .stale = $0 { return true }; return false
        }
        try require(staleOpened == 1 && staleSession.files == nil, "stale root closes half-open page")

        // 目录里找不到文件（地图过期）→ stale，并关闭半开 page。
        let missingEntry = nasEntry("E99.mkv", parent: nasSub, chain: nasFolders)
        let missingStore = tempStore("nasmissing")
        try missingStore.save(MediaMap(host: "nas.local", generatedAt: Date(), truncated: false, entries: [missingEntry]))
        let missingSession = makeNASSession(opened: {})
        let missingBridge = CinemaAutomation()
        missingBridge.attach(missingSession); missingBridge.setMediaMapStore(missingStore)
        try await expectError({ _ = try await missingBridge.playMedia(id: missingEntry.id) }, "file vanished") {
            if case .stale = $0 { return true }; return false
        }
        try require(missingSession.files == nil, "missing file closes half-open page")
        await staleSession.finish(); await missingSession.finish()

        // 非视频/音频（字幕）→ unplayable，不打开页面。
        let subStore = tempStore("nassub")
        let subEntry = nasEntry("E01.srt", parent: nasSub, chain: nasFolders, kind: .subtitle)
        try subStore.save(MediaMap(host: "nas.local", generatedAt: Date(), truncated: false, entries: [subEntry]))
        let subBridge = CinemaAutomation()
        subBridge.setMediaMapStore(subStore)
        try await expectError({ _ = try await subBridge.playMedia(id: subEntry.id) }, "subtitle not playable") {
            if case .unplayable = $0 { return true }; return false
        }
        print("PASS NAS playback chain: map search -> play_media -> restore chain -> choose -> presented/playing readback; revoked/stale/missing close page, no auto-grant")
    }

    // MARK: - 7. local playback chain

    private static func localPlaybackChain() async throws {
        let base = try tempDir("localplay")
        let sci = base.appendingPathComponent("Movies").appendingPathComponent("Sci-Fi")
        try folder(sci)
        let movie = sci.appendingPathComponent("Interstellar.mkv")
        try file(movie)
        let basePath = resolved(base)
        let allowed: @Sendable (String) -> Bool = { path in
            let r = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            return r == basePath || r.hasPrefix(basePath + "/")
        }
        let scan = MediaMapLocalScanner.scan(grants: [basePath], canRead: allowed)
        guard let entry = scan.entries.first(where: { $0.name == "Interstellar.mkv" }) else {
            throw Failure(description: "local scan fixture missing movie")
        }
        let store = tempStore("localplay")
        try store.save(MediaMap(host: "", generatedAt: Date(), truncated: false, entries: scan.entries))

        var passedRoots: [String] = []
        var allowRoot = true
        var allowChoose = true
        var currentScan = scan
        let makeLocal: MTLocalFilePageFactory = { rootPath in
            passedRoots.append(rootPath ?? "")
            guard allowRoot, rootPath == URL(string: entry.rootURI)?.path else { throw MTLocalFilePageError.rootNotAuthorized }
            return makeLocalPage(scan: currentScan, rootURI: entry.rootURI, localPermit: { _ in allowChoose })
        }
        let session = ShellPageSession(webLinks: CinemaWebLinks(fileURL: nil),
                                       makeLocalFiles: makeLocal, makeFiles: { _ in nil })
        let bridge = CinemaAutomation()
        bridge.attach(session); bridge.setMediaMapStore(store)
        let result = try await bridge.playMedia(id: entry.id)
        try require(result.contains("已开始本地播放") && result.contains("Interstellar.mkv") && result.contains("playing"),
                    "local play receipt: \(result)")
        try require(passedRoots == [URL(string: entry.rootURI)?.path ?? ""], "factory got the map grant root: \(passedRoots)")
        let slice = session.files!.slice
        try require(slice.browser.directoryID == entry.chain.last?.id,
                    "restored local folder: \(slice.browser.directoryID) vs \(entry.chain.last?.id ?? "nil")")
        try require(slice.presented?.id == entry.path && slice.playback.phase == .playing, "local presented/playing")
        await session.finish()

        // 本地授权被撤销：工厂拒绝（rootNotAuthorized）→ 可读错误，不开 page。
        allowRoot = false
        let revokedSession = ShellPageSession(webLinks: CinemaWebLinks(fileURL: nil), makeLocalFiles: makeLocal,
                                               makeFiles: { _ in nil })
        let revokedBridge = CinemaAutomation()
        revokedBridge.attach(revokedSession); revokedBridge.setMediaMapStore(store)
        try await expectError({ _ = try await revokedBridge.playMedia(id: entry.id) }, "revoked local grant") {
            if case .unauthorized = $0 { return true }; return false
        }
        try require(revokedSession.files == nil, "revoked local grant leaves no half-open page")
        await revokedSession.finish()

        // 页面能打开但 localPermit 复核失败（授权在打开瞬间被撤销）→ unauthorized 并关页。
        allowRoot = true; allowChoose = false
        let permitSession = ShellPageSession(webLinks: CinemaWebLinks(fileURL: nil), makeLocalFiles: makeLocal,
                                              makeFiles: { _ in nil })
        let permitBridge = CinemaAutomation()
        permitBridge.attach(permitSession); permitBridge.setMediaMapStore(store)
        try await expectError({ _ = try await permitBridge.playMedia(id: entry.id) }, "localPermit false") {
            if case .unauthorized = $0 { return true }; return false
        }
        try require(permitSession.files == nil, "localPermit refusal closes half-open page")
        await permitSession.finish()

        // 文件已删除（地图过期）→ stale，并关页。
        allowChoose = true
        try FileManager.default.removeItem(at: movie)
        currentScan = MediaMapLocalScanner.scan(grants: [basePath], canRead: allowed)
        let goneSession = ShellPageSession(webLinks: CinemaWebLinks(fileURL: nil), makeLocalFiles: makeLocal,
                                            makeFiles: { _ in nil })
        let goneBridge = CinemaAutomation()
        goneBridge.attach(goneSession); goneBridge.setMediaMapStore(store)
        try await expectError({ _ = try await goneBridge.playMedia(id: entry.id) }, "local file deleted") {
            if case .stale = $0 { return true }; return false
        }
        try require(goneSession.files == nil, "deleted local file closes half-open page")
        await goneSession.finish()
        try? FileManager.default.removeItem(at: base)
        print("PASS local playback chain: play_media(local) -> grant-root local page -> restore chain -> presented/playing; revoked/permit/deleted refused + page closed")
    }

    // MARK: - 8. automation tool states without map

    private static func automationToolsUseMap() async throws {
        let store = tempStore("empty")
        let bridge = CinemaAutomation()
        bridge.setMediaMapStore(store)
        let summary = bridge.mediaMapSummary()
        try require(summary.contains("尚未生成") && summary.contains("首次授权"), "empty map summary: \(summary)")
        let search = bridge.searchMedia("流浪地球")
        try require(search.contains("本地没有高置信度") && search.contains("browser_search"), "empty map search: \(search)")
        let nasSearch = bridge.searchNASFiles(queries: ["流浪地球"], kind: "any", limit: 12)
        try require(nasSearch.contains("尚未生成") && nasSearch.contains("不要把这说成 NAS 上没有"),
                    "empty map nas search: \(nasSearch)")
        try await expectError({ _ = try await bridge.playMedia(id: "nas-0123456789abcdef") }, "empty map play") {
            if case .mapMissing = $0 { return true }; return false
        }
        let only = nasEntry("E01.mkv", parent: nasSub, chain: nasFolders)
        let localOnly = MediaMap.Entry(id: MediaMap.entryID(source: .local, path: "file:///tmp/A.mkv"), source: .local,
                                       share: "", grantLabel: "/tmp", rootURI: "file:///tmp", path: "file:///tmp/A.mkv",
                                       name: "A.mkv", chain: [], kind: .video, sizeBytes: 1)
        try store.save(MediaMap(host: "nas.local", generatedAt: Date(), truncated: true, entries: [localOnly]))
        let zeroSummary = bridge.mediaMapSummary()
        try require(zeroSummary.contains("NAS 0 条") && zeroSummary.contains("不要把这说成盘上没有"),
                    "NAS 0 summary: \(zeroSummary)")
        try store.save(MediaMap(host: "nas.local", generatedAt: Date(), truncated: false, entries: [only]))
        let found = bridge.searchNASFiles(queries: ["E01", "第一集"], kind: "video", limit: 12)
        try require(found.contains(only.id) && found.contains("play_media") && found.utf8.count <= 8_192,
                    "automation nas search: \(found)")
        try await expectError({ _ = try await bridge.playMedia(id: "nas-0000000000000000") }, "unknown id") {
            if case .entryNotFound = $0 { return true }; return false
        }
        try await expectError({ _ = try await bridge.playMedia(id: only.id) }, "no session") {
            if case .notConnected = $0 { return true }; return false
        }
        print("PASS media tools: get_media_map/search_media report empty map + browser_search guidance; play_media mapMissing/entryNotFound/notConnected")
    }

    static func run() async throws {
        try mapStoreRoundTripAndNoSecrets()
        try searchNormalizationAndConfidence()
        try nasMultiQuerySearch()
        try refreshPolicyAndScheduler()
        try localScannerIsBoundedAndSafe()
        try await localScannerExpandsRootGrantAndPrioritizesMedia()
        try await centerMergesAndDebounces()
        try await nasPlaybackChain()
        try await localPlaybackChain()
        try await automationToolsUseMap()
        try await expandedBudgetAndManualCollect()
    }

    // MARK: - 9. 2GB budget, >32MiB load, manual collect progress

    private static func expandedBudgetAndManualCollect() async throws {
        let bulkyStore = tempStore("over32")
        var bulky: [MediaMap.Entry] = []
        bulky.reserveCapacity(120_000)
        for i in 0..<120_000 {
            bulky.append(nasEntry(String(format: "clip-%06d.mkv", i), parent: nasSub, chain: nasFolders))
        }
        try bulkyStore.save(MediaMap(host: "nas.local", generatedAt: Date(), truncated: false, entries: bulky))
        let bytes = bulkyStore.fileByteCount()
        try require(bytes > 32 * 1024 * 1024, "fixture exceeds old 32MiB cap: \(bytes)")
        try require(bytes <= MediaMapStore.storageBudgetBytes, "fixture stays inside 2GiB budget")
        try require(bulkyStore.load()?.entries.count == 120_000, "maps larger than 32MiB still load")

        let sample = MediaMap(host: "nas.local", generatedAt: Date(), truncated: false,
                              entries: Array(bulky.prefix(24)))
        let fitted = sample.fitted(toBudget: 1_800)
        let encoded = try JSONEncoder().encode(fitted)
        try require(fitted.truncated && fitted.entries.count < sample.entries.count, "tiny budget drops entries")
        try require(encoded.count <= 1_800, "fitted json stays inside tiny budget: \(encoded.count)")

        let base = try tempDir("collect")
        try file(base.appendingPathComponent("Collect.mkv"))
        let grant = resolved(base)
        let allowed: @Sendable (String) -> Bool = { path in
            let r = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            return r == grant || r.hasPrefix(grant + "/")
        }
        let store = tempStore("collect")
        let center = MediaMapCenter(store: store)
        center.nasHost = { nil }
        center.nasRoots = { _ in nil }
        center.localGrants = { [grant] }
        center.localCanRead = allowed
        center.log = { _, _ in }
        await center.collectManually()
        try require(center.collectProgress.finished && center.collectProgress.fraction == 1,
                    "manual collect finishes the progress bar: \(center.collectProgress)")
        try require(center.collectProgress.message.contains("加载完毕"),
                    "manual collect reports 加载完毕: \(center.collectProgress.message)")
        try require(store.load()?.entries.contains { $0.name == "Collect.mkv" } == true, "manual collect saved local file")
        try require(!center.collectProgress.running, "progress is idle after collect")

        let ui = try String(contentsOfFile: "Sources/MTApp/CinemaManagementWindow.swift", encoding: .utf8)
        try require(ui.contains("收集地图") && ui.contains("ProgressView") && ui.contains("collectMediaMap"),
                    "management overview exposes manual collect + progress bar")
        try? FileManager.default.removeItem(at: base)
        print("PASS media map budget: 2GiB load/save, schema 3, >32MiB maps load, fitted trim, management collect finishes with 加载完毕")
    }
}
