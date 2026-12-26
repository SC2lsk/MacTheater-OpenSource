// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

struct LaptopApplianceState: Codable, Equatable {
    // Optional for migration: 1002.6 only stored an untimed count, which cannot qualify.
    private var closes: [Date]?
    private(set) var lidClosed: Bool?
    private var lidEpoch: UUID?
    var generation: UUID? { lidEpoch }
    var closeCount: Int { closes?.count ?? 0 }
    var paused: Bool { closeCount >= 3 }

    mutating func userClosedUI(at now: Date = Date()) {
        guard !paused else { return } // A qualifying triple stays paused until the next lid edge.
        let recent = (closes ?? []).filter { (0...180).contains(now.timeIntervalSince($0)) }
        closes = recent + [now]
    }

    mutating func observeStableLid(_ closed: Bool) {
        if lidClosed == false && closed {
            closes = nil
            lidEpoch = UUID()
        }
        lidClosed = closed
    }
}

struct LaptopLidDebounce {
    private var previous: Bool?
    private var samples = 0

    mutating func sample(_ closed: Bool?) -> Bool? {
        guard let closed else { previous = nil; samples = 0; return nil }
        samples = previous == closed ? min(2, samples + 1) : 1
        previous = closed
        return samples == 2 ? closed : nil
    }
}

/// Shared only by this user's UI and login watcher. Serialize close and lid updates across processes.
struct LaptopApplianceStore {
    let directory: URL
    static var standard: Self {
        .init(directory: DevelopmentChannel.support)
    }

    func update(_ change: (inout LaptopApplianceState) -> Void = { _ in }) throws -> LaptopApplianceState {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stateURL = directory.appendingPathComponent("laptop-appliance.json")
        let lock = open(directory.appendingPathComponent(".laptop-appliance.lock").path,
                        O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(lock) }
        while flock(lock, LOCK_EX) != 0 {
            guard errno == EINTR else { throw CocoaError(.fileWriteUnknown) }
        }
        var state: LaptopApplianceState
        do { state = try JSONDecoder().decode(LaptopApplianceState.self, from: Data(contentsOf: stateURL)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { state = .init() }
        let prior = state
        change(&state)
        if state != prior { try JSONEncoder().encode(state).write(to: stateURL, options: .atomic) }
        return state
    }
}
