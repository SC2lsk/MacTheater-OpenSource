// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Testing
@testable import M14Ops

// 1.5.0.16: phone-side continuous listening can ask Mac to temporarily mute while the microphone
// is capturing (external speaker audio cannot be cancelled by browser echoCancellation alone).
@MainActor @Test func voiceListeningTemporarilyMutesAndRestoresMacAudio() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("remote-listen-mute-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = try CinemaRemoteService(store: CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json")))
    var calls: [Bool] = []
    service.macMuteHandler = { muted async -> Bool in calls.append(muted); return true }

    let phoneA = UUID(), phoneB = UUID()

    // Listening mutes only on the first active listener; a duplicate start does not re-toggle.
    #expect(await service.setVoiceListening(true, device: phoneA))
    #expect(service.macMuted && calls == [true])
    #expect(await service.setVoiceListening(true, device: phoneA))
    #expect(calls == [true])
    // A second listening phone shares the same temporary mute.
    #expect(await service.setVoiceListening(true, device: phoneB))
    #expect(calls == [true])
    #expect(await service.setVoiceListening(false, device: phoneA))
    #expect(service.macMuted)
    #expect(await service.setVoiceListening(false, device: phoneB))
    #expect(!service.macMuted && calls == [true, false])

    // If the user had already muted Mac, listening must neither claim nor undo that choice.
    calls.removeAll()
    #expect(await service.setMacMuted(true))
    #expect(await service.setVoiceListening(true, device: phoneA))
    #expect(calls == [true])
    #expect(await service.setVoiceListening(false, device: phoneA))
    #expect(service.macMuted && calls == [true])
    #expect(await service.setMacMuted(false))
    #expect(!service.macMuted)

    // A user mute from another entry point (management card / AI audio tool) during listening
    // takes ownership: ending the lease must not silently unmute it.
    calls.removeAll()
    #expect(await service.setVoiceListening(true, device: phoneA))
    #expect(service.macMuted && calls == [true])
    #expect(await service.setMacMuted(true))
    calls.removeAll()
    #expect(await service.setVoiceListening(false, device: phoneA))
    #expect(service.macMuted && calls.isEmpty)
    #expect(await service.setMacMuted(false))
    #expect(!service.macMuted)

    // A closed/crashed phone cannot leave the Mac muted: the capture loop expires the lease.
    calls.removeAll()
    #expect(await service.setVoiceListening(true, device: phoneA))
    #expect(service.macMuted)
    // The 45 s lease must survive the longest possible continuous-capture wall time:
    // 20 s silent wait followed by a late first word and up to 12 s of speech.
    await service.expireVoiceListeningIfNeeded(now: Date().addingTimeInterval(32))
    #expect(service.macMuted)
    await service.expireVoiceListeningIfNeeded(now: Date().addingTimeInterval(60))
    #expect(!service.macMuted && calls == [true, false])

    // Game mode must not let a stray listening request keep or start a temporary mute.
    calls.removeAll()
    service.setGameMode(true)
    #expect(!(await service.setVoiceListening(true, device: phoneA)))
    #expect(!service.macMuted && calls.isEmpty)
    service.setGameMode(false)
}

@MainActor @Test func stoppingRemoteServiceReleasesTemporaryVoiceMute() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("remote-listen-stop-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json"))
    var started: CinemaRemoteService?
    var lastError: (any Error)?
    for _ in 0..<6 {
        let candidate = try CinemaRemoteService(store: store, port: UInt16.random(in: 48_500...60_000))
        do { try await candidate.start(); started = candidate; break }
        catch { lastError = error }
    }
    guard let service = started else { throw lastError ?? CocoaError(.fileReadCorruptFile) }
    var calls: [Bool] = []
    service.macMuteHandler = { muted async -> Bool in calls.append(muted); return true }
    #expect(await service.setVoiceListening(true, device: UUID()))
    #expect(service.macMuted && calls == [true])

    // Stopping the service cancels the capture loop (the lease expiry driver). It must restore
    // the temporary mute immediately instead of leaving the Mac silent forever.
    service.stop(persistEnabled: false)
    for _ in 0..<50 where service.macMuted { try? await Task.sleep(for: .milliseconds(20)) }
    #expect(!service.macMuted && calls == [true, false])
}

private actor MuteGate {
    private var arrived = false
    private var waiter: CheckedContinuation<Void, Never>?
    func arriveAndWait() async {
        arrived = true
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in waiter = cont }
    }
    func waitUntilArrived() async {
        while !arrived { await Task.yield() }
    }
    func release() {
        let cont = waiter
        waiter = nil
        cont?.resume()
    }
}

@MainActor @Test func gameModeDuringInFlightVoiceMuteStillRestoresAudio() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("remote-listen-race-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let service = try CinemaRemoteService(store: CinemaRemoteStore(fileURL: directory.appendingPathComponent("store.json")))
    let gate = MuteGate()
    var calls: [Bool] = []
    service.macMuteHandler = { muted async -> Bool in
        calls.append(muted)
        if muted { await gate.arriveAndWait() }
        return true
    }
    let listening = Task { await service.setVoiceListening(true, device: UUID()) }
    await gate.waitUntilArrived()
    // Game mode arrives while the hardware mute is in flight. There is no remaining lease and
    // the capture loop may no longer run, so the in-flight path itself must undo the mute.
    service.setGameMode(true)
    await gate.release()
    _ = await listening.value
    #expect(!service.macMuted)
    #expect(calls == [true, false])
    service.setGameMode(false)
}
