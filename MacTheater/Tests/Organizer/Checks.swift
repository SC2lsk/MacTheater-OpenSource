// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@main struct Checks {
    static func rejects(_ expected: LocalArchive.Issue, _ body: () throws -> Void) throws {
        do { try body(); fatalError("expected \(expected)") }
        catch let issue as LocalArchive.Issue { precondition(issue == expected, "unexpected \(issue)") }
    }
    static func main() throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).resolvingSymlinksInPath()
        let fm = FileManager.default
        let inbox = dir.appendingPathComponent("Inbox"), dest = dir.appendingPathComponent("Archive")
        for folder in [inbox, dest, dest.appendingPathComponent("远航")] { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        let input = inbox.appendingPathComponent("远航.mkv"), output = dest.appendingPathComponent("远航/远航.mkv")
        let payload = Data("abc".utf8); try payload.write(to: input)
        let src = try LocalArchive.Root(inbox), dst = try LocalArchive.Root(dest)
        let item = try src.inspect(["远航.mkv"])
        let archive = try LocalArchive(source: src, destination: dst, quota: 1024)
        let target = ["远航", "远航.mkv"]
        let result = try archive.copy(item, to: target, authorized: { true })
        precondition(result.digest == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" && !result.existing)
        let bytes = try Data(contentsOf: output), original = try Data(contentsOf: input)
        precondition(bytes == payload && original == payload)
        let duplicate = try archive.copy(item, to: target, authorized: { true })
        precondition(duplicate.existing && duplicate.digest == result.digest)
        print("PASS exclusive copy, SHA-256 readback, source retained and identical duplicate")
        try Data("xyz".utf8).write(to: output)
        try rejects(.conflict) { _ = try archive.copy(item, to: target, authorized: { true }) }
        let different = try Data(contentsOf: output); precondition(different == Data("xyz".utf8))
        print("PASS existing different bytes never overwritten")
        for invalid in [["..", "a"], ["/tmp/x"], ["a/b"], [".hidden"], [""], ["a\0b"], ["a\\b"]] {
            try rejects(.unsafe) { _ = try src.inspect(invalid) }
        }
        try fm.createSymbolicLink(at: inbox.appendingPathComponent("link"), withDestinationURL: dest)
        try rejects(.unsafe) { _ = try src.inspect(["link", "远航", "远航.mkv"]) }
        try fm.createSymbolicLink(at: dest.appendingPathComponent("link"), withDestinationURL: inbox)
        try rejects(.unsafe) { _ = try archive.copy(item, to: ["link", "x.mkv"], authorized: { true }) }
        try rejects(.overlap) { _ = try LocalArchive(source: src, destination: src, quota: 100) }
        try rejects(.overlap) { _ = try LocalArchive(source: LocalArchive.Root(dir), destination: dst, quota: 100) }
        print("PASS traversal, symlinks, hidden and overlapping roots rejected")
        let small = try LocalArchive(source: src, destination: dst, quota: 2)
        try rejects(.quota) { _ = try small.copy(item, to: ["new.mkv"], authorized: { true }) }
        var checks = 0
        try rejects(.revoked) { _ = try archive.copy(item, to: ["new.mkv"], authorized: { checks += 1; return checks < 2 }) }
        let names = try fm.contentsOfDirectory(atPath: dest.path)
        precondition(Set(names) == ["远航", "link"])
        print("PASS quota and revocation leave no new file or temporary object")
        var polls = 0
        try rejects(.uncertain) {
            _ = try archive.copy(item, to: ["uncertain.mkv"], authorized: {
                polls += 1
                return !fm.fileExists(atPath: dest.appendingPathComponent("uncertain.mkv").path)
            })
        }
        let recovered = try archive.copy(item, to: ["uncertain.mkv"], authorized: { true })
        precondition(polls > 1 && recovered.existing && recovered.digest == result.digest)
        print("PASS interruption after publish preserves both files and restart recognizes existing content")
        let race = dest.appendingPathComponent("race.mkv")
        try rejects(.conflict) {
            _ = try archive.copy(item, to: ["race.mkv"], authorized: {
                if !fm.fileExists(atPath: race.path),
                   (try? fm.contentsOfDirectory(atPath: dest.path).contains { $0.hasPrefix(".mt-archive-") }) == true {
                    try! Data("competitor".utf8).write(to: race, options: .withoutOverwriting)
                }
                return true
            })
        }
        let winner = try Data(contentsOf: race)
        precondition(winner == Data("competitor".utf8))
        print("PASS concurrent destination creation wins without overwrite")
        try Data("new data".utf8).write(to: input, options: .atomic)
        try rejects(.changed) { _ = try archive.copy(item, to: ["new.mkv"], authorized: { true }) }
        try fm.linkItem(at: input, to: inbox.appendingPathComponent("hard"))
        try rejects(.unsafe) { _ = try src.inspect(["hard"]) }
        print("PASS source identity changes and hard links rejected")
        var tracker = ArchiveStability()
        let start = ContinuousClock.now
        precondition(!tracker.observe(task: "A", item: item, now: start))
        precondition(!tracker.observe(task: "A", item: item, now: start + .seconds(29)))
        precondition(tracker.observe(task: "A", item: item, now: start + .seconds(30)))
        precondition(!tracker.observe(task: "B", item: item, now: start + .seconds(30)))
        print("PASS stability uses independent task and file identity over 30 seconds")
        let movie = ["星海 (2022)"]
        let season = ["远航", "Season 02"]
        let plans = ArchiveMatcher.plans(names: ["星海.2022.1080p.mkv", "远航.S02E03.1080p.mkv", "远航.S02E03.zh.srt", "远航.S02E04.zh.srt", "未知.mp4"], folders: [movie, season])
        precondition(plans.map(\.folder) == [movie, season, season, nil, nil])
        let dup = ArchiveMatcher.plans(names: ["远航.S02E03.mkv", "远航.S02E03.mp4", "远航.S02E03.zh.srt"], folders: [season])
        precondition(dup.allSatisfy { $0.folder == nil })
        let ambiguous = ArchiveMatcher.plans(names: ["远航.S02E03.mkv"], folders: [season,["远航","S02"]])
        precondition(ambiguous[0].folder == nil)
        print("PASS movie year, season, subtitles, ambiguous versions and unknown titles")
        let film = "星海.2022.1080p.mkv"
        try payload.write(to: inbox.appendingPathComponent(film))
        try fm.createDirectory(at: dest.appendingPathComponent(movie[0]), withIntermediateDirectories: false)
        var planner = ArchivePlanner()
        let record = ArchivePlanner.Source(task: "one", path: [film], bytes: 3)
        let journal = ArchiveJournal(directory: dir.appendingPathComponent("receipt"))
        let preview = try planner.scan(archive, files: [record, record], journal: journal, now: start)
        precondition(preview.count == 1 && !preview[0].ready)
        let candidates = try planner.scan(archive, files: [record], journal: journal, now: start + .seconds(31))
        precondition(candidates.count == 1 && candidates[0].ready && candidates[0].folder == movie)
        let plan = candidates[0]
        precondition(!fm.fileExists(atPath: dest.appendingPathComponent(movie[0]+"/"+film).path))
        print("PASS preview deduplicates without writing, existing folder index ignores links")
        try journal.mark(plan, state: .intent)
        let interrupted = try planner.scan(archive, files: [record], journal: journal, now: start + .seconds(32))
        precondition(interrupted[0].state == .intent && !interrupted[0].automatic)
        try journal.commit(interrupted[0], archive: archive, authorized: { true })
        let done = try planner.scan(archive, files: [record], journal: journal, now: start + .seconds(33))
        precondition(done[0].state == .verified && !done[0].ready)
        print("PASS durable plan receipts prevent repeated copies; interrupted intent requires review")
    }
}
