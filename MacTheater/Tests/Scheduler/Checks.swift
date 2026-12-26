// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@main @MainActor struct SchedulerChecks {
    enum TestIssue: Error { case offline, timeout }
    @MainActor final class Fixture {
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        var count = 0
        var running = 0
        var peak = 0
        var gated = false
        var continuation: CheckedContinuation<Void, Never>?
        func scan() async {
            count += 1; running += 1; peak = max(peak, running)
            defer { running -= 1 }
            if gated { await withCheckedContinuation { continuation = $0 } }
        }
        func release() {
            gated = false; continuation?.resume(); continuation = nil
        }
    }
    static func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw TestIssue.timeout }
            await Task.yield()
        }
    }
    static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let file = directory.appendingPathComponent("state/scan.json")
        let fx = Fixture()
        func scheduler() -> ArchiveScanScheduler { ArchiveScanScheduler(file: file, now: { fx.date }) }
        let first = scheduler()
        try first.start(enabled: true) { await fx.scan() }
        try await until { fx.count == 1 && first.nextRun == fx.date.addingTimeInterval(900) }
        let duplicate = scheduler()
        do { try duplicate.start(enabled: true) { fatalError("second owner") }; fatalError("lock not held") }
        catch ArchiveScanScheduler.Issue.busy { }
        first.stop()
        let next = scheduler()
        try next.start(enabled: true) { await fx.scan() }
        precondition(next.nextRun == fx.date.addingTimeInterval(900))
        next.wake(); await Task.yield(); precondition(fx.count == 1)
        fx.date.addTimeInterval(24 * 3600)
        for _ in 0..<20 { next.wake() }
        try await until { fx.count == 2 && next.nextRun == fx.date.addingTimeInterval(900) }
        print("PASS persistent next run, exclusive ownership, no early wake and one catch-up per long sleep")
        next.stop(); fx.date.addTimeInterval(48 * 3600)
        let login = scheduler()
        try login.start(enabled: true) { await fx.scan() }
        try await until { fx.count == 3 && login.nextRun == fx.date.addingTimeInterval(900) }
        fx.gated = true; login.request()
        try await until { fx.continuation != nil }
        for _ in 0..<20 { login.request(); login.wake() }
        fx.release(); try await until { fx.count == 5 && !login.isRunning }
        precondition(fx.peak == 1)
        print("PASS overdue login and a burst while busy collapse to a single follow-up")
        fx.gated = true; login.request(); try await until { fx.continuation != nil }
        login.request(); login.cancel(); fx.release(); try await until { !login.isRunning }
        precondition(fx.count == 6 && login.nextRun == fx.date.addingTimeInterval(900))
        try login.setEnabled(false)
        fx.date.addTimeInterval(86400); login.request(); login.wake(); await Task.yield()
        precondition(fx.count == 6 && login.nextRun == nil)
        login.stop()
        print("PASS cancel drops queued work and disable rejects later wake/requests")
        let retry = scheduler()
        try retry.start(enabled: true) { fx.count += 1; throw TestIssue.offline }
        try await until { fx.count == 7 && !retry.isRunning }
        precondition(retry.nextRun == fx.date.addingTimeInterval(60) && retry.lastError != nil)
        retry.stop()
        let resumed = scheduler()
        try resumed.start(enabled: true) { fx.count += 1; if fx.count < 10 { throw TestIssue.offline } }
        for (n, delay) in [60, 300, 1800].enumerated() {
            precondition(resumed.nextRun == fx.date.addingTimeInterval(TimeInterval(delay)))
            fx.date.addTimeInterval(TimeInterval(delay)); resumed.wake()
            try await until { fx.count == 8 + n && !resumed.isRunning }
        }
        precondition(resumed.lastError == nil && resumed.nextRun == fx.date.addingTimeInterval(900))
        resumed.stop()
        print("PASS restart preserves 1/5/30 minute backoff and success resets cadence")
        let bad = directory.appendingPathComponent("future.json")
        let data = Data(#"{"version":99,"attempt":0}"#.utf8); try data.write(to: bad)
        let invalid = ArchiveScanScheduler(file: bad)
        do { try invalid.start(enabled: true) { fatalError("invalid record ran") }; fatalError("invalid record accepted") }
        catch ArchiveScanScheduler.Issue.invalid { }
        let unchanged = try Data(contentsOf: bad); precondition(unchanged == data)
        print("PASS unsupported schedule version fails closed without overwriting state")
        let interruptedFile = directory.appendingPathComponent("interrupted.json")
        let blocked = ArchiveScanScheduler(file: interruptedFile, now: { fx.date })
        fx.gated = true
        try blocked.start(enabled: true) { await fx.scan() }
        try await until { fx.continuation != nil }
        blocked.stop()
        let replacement = ArchiveScanScheduler(file: interruptedFile, now: { fx.date })
        do { try replacement.start(enabled: true) { fatalError("overlap during cancellation") }; fatalError("writer released too early") }
        catch ArchiveScanScheduler.Issue.busy { }
        fx.release(); try await until { !blocked.isRunning }
        try replacement.start(enabled: true) { await fx.scan() }
        try await until { !replacement.isRunning && fx.count == 12 }
        replacement.stop()
        print("PASS draining scan retains lease, interrupted scan is replayed once on restart")
        let periodic = ArchiveScanScheduler(file: directory.appendingPathComponent("timer.json"), interval: 1)
        try periodic.start(enabled: true) { await fx.scan() }
        try await until { fx.count >= 13 && !periodic.isRunning }
        try await Task.sleep(for: .milliseconds(1150))
        try await until { fx.count == 14 && !periodic.isRunning }
        periodic.stop()
        print("PASS real one-second local timer fires without a wake notification")
    }
}
