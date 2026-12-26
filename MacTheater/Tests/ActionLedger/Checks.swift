import Foundation

@main @MainActor struct Checks {
    static func reject(_ operation: () async throws -> Void) async throws {
        do { try await operation(); fatalError("expected refusal") } catch is ActionLedger.Issue { }
    }
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("ledger")
        let device = UUID(), session = UUID(), target = UUID(), grant = UUID()
        func binding(_ id: UUID = UUID(), _ effect: ActionLedger.Effect = .launchGame) -> ActionLedger.Binding {
            .init(device: device, session: session, request: id, effect: effect, target: target, grant: grant)
        }
        let ledger = try ActionLedger(directory: root)
        do { _ = try ActionLedger(directory: root); fatalError("second writer") } catch ActionLedger.Issue.busy { }
        print("PASS single writer")
        let action = binding()
        let ticket = try await ledger.propose(action, approver: device)
        try await reject { try await ledger.consume(action) }
        try await reject { try await ledger.decide(ticket, by: UUID(), allow: true) }
        try await reject { try await ledger.decide(.init(id: ticket.id, nonce: UUID()), by: device, allow: true) }
        try await ledger.decide(ticket, by: device, allow: true)
        try await reject { try await ledger.decide(ticket, by: device, allow: true) }
        var changed = action; changed.target = UUID()
        try await reject { try await ledger.consume(changed) }
        changed = action; changed.grant = UUID()
        try await reject { try await ledger.consume(changed) }
        changed = action; changed.parameterDigest = Data([0, 1])
        try await reject { try await ledger.consume(changed) }
        changed = action; changed.version = 2
        try await reject { try await ledger.consume(changed) }
        try await ledger.consume(action)
        try await reject { try await ledger.consume(action) }
        try await ledger.complete(action, confirmed: true)
        try await reject { try await ledger.complete(action, confirmed: false) }
        print("PASS exact device, nonce, resource, authorization and single consumption")
        let recycling = binding(UUID(), .workspaceRecycle)
        try await reject { try await ledger.consume(recycling) }
        let permission = try await ledger.propose(recycling, approver: device)
        try await ledger.decide(permission, by: device, allow: true)
        try await ledger.consume(recycling)
        try await ledger.complete(recycling, confirmed: true)
        try await reject { try await ledger.consume(recycling) }
        print("PASS recycling requires explicit one-use approval")
        let denied = binding(), cancelled = binding()
        let no = try await ledger.propose(denied, approver: device)
        try await ledger.decide(no, by: device, allow: false)
        try await reject { try await ledger.consume(denied) }
        let stop = try await ledger.propose(cancelled, approver: device)
        try await ledger.cancel(stop)
        try await reject { try await ledger.decide(stop, by: device, allow: true) }
        let expired = binding()
        let old = try await ledger.propose(expired, approver: device, now: .now - .seconds(60))
        try await reject { try await ledger.decide(old, by: device, allow: true) }
        let revoked = binding()
        let revokedTicket = try await ledger.propose(revoked, approver: device)
        try await ledger.decide(revokedTicket, by: device, allow: true)
        try await ledger.revoke(device)
        try await reject { try await ledger.consume(revoked) }
        print("PASS denial, cancel, expiry, revocation after approval")
        let pending = binding(), writing = binding(UUID(), .pause)
        _ = try await ledger.propose(pending, approver: device)
        try await ledger.consume(writing)
        await ledger.close()
        try await reject { try await ledger.consume(binding(UUID(), .pause)) }
        let reopened = try ActionLedger(directory: root)
        try await reject { try await reopened.consume(writing) }
        try await reject { _ = try await reopened.propose(pending, approver: device) }
        let unknown = try await reopened.uncertain()
        precondition(unknown == [writing])
        print("PASS restart expires approvals, marks interrupted writes unknown and refuses replay")

        // P0: cancellation between consume() and the effect must not be reported as unknown.
        // `abandon` is the terminal pre-effect state; only a persisted intent that was never
        // closed becomes `unknown` after a restart.
        let cancelRoot = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("ledger-cancel")
        let ledger2 = try ActionLedger(directory: cancelRoot)
        let aborted = binding(UUID(), .pause)
        try await ledger2.consume(aborted)
        try await ledger2.abandon(aborted)
        let uncertainAfterAbort = try await ledger2.uncertain()
        precondition(uncertainAfterAbort.isEmpty)
        try await reject { try await ledger2.consume(aborted) }
        try await reject { try await ledger2.complete(aborted, confirmed: true) }
        try await reject { try await ledger2.abandon(aborted) }
        print("PASS abandon after consume is terminal cancelled, not unknown and not replayable")

        let neverUsed = binding(UUID(), .pause)
        try await reject { try await ledger2.abandon(neverUsed) }
        let pendingAbandon = binding(UUID(), .launchGame)
        _ = try await ledger2.propose(pendingAbandon, approver: device)
        try await ledger2.abandon(pendingAbandon)
        try await reject { try await ledger2.consume(pendingAbandon) }
        let approvedAbandon = binding(UUID(), .launchGame)
        let abandonedTicket = try await ledger2.propose(approvedAbandon, approver: device)
        try await ledger2.decide(abandonedTicket, by: device, allow: true)
        try await ledger2.abandon(approvedAbandon)
        try await reject { try await ledger2.consume(approvedAbandon) }
        print("PASS abandon cancels pending and approved tickets before consume")

        // A cancelled consumer must not leave its approved ticket live for a later consumer.
        let cancelConsume = binding(UUID(), .launchGame)
        let cancelTicket = try await ledger2.propose(cancelConsume, approver: device)
        try await ledger2.decide(cancelTicket, by: device, allow: true)
        let cancelConsumeObserved = await Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do { try await ledger2.consume(cancelConsume); return false }
            catch is CancellationError { return true }
            catch { return false }
        }.value
        precondition(cancelConsumeObserved)
        try await reject { try await ledger2.consume(cancelConsume) }
        print("PASS cancelled consume invalidates its approved ticket")

        // Reopen: cancelled stays cancelled; only an unclosed intent becomes unknown.
        let intentOnly = binding(UUID(), .pause)
        try await ledger2.consume(intentOnly)
        await ledger2.close()
        let reopened2 = try ActionLedger(directory: cancelRoot)
        let uncertainAfterReopen = try await reopened2.uncertain()
        precondition(uncertainAfterReopen == [intentOnly])
        try await reject { try await reopened2.consume(intentOnly) }
        try await reject { try await reopened2.complete(aborted, confirmed: true) }
        print("PASS reopen keeps cancelled terminal and only promotes unclosed intents to unknown")

        // 1.5.0 AI tools: `seek` must not share pause/resume's `playback` slot (same turn may do
        // both); download pause/resume share their own `download` slot, distinct from playback.
        let effects = try ActionLedger(directory: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("ledger-effects"))
        let seekTurn = UUID()
        let seek = binding(seekTurn, .seek)
        try await effects.consume(seek)
        try await effects.consume(binding(seekTurn, .pause))
        try await reject { try await effects.consume(binding(seekTurn, .seek)) }
        var changedDigest = binding(seekTurn, .seek)
        changedDigest.parameterDigest = Data([9, 9, 9])
        try await reject { try await effects.consume(changedDigest) }
        let downloadTurn = UUID()
        try await effects.consume(binding(downloadTurn, .downloadPause))
        try await reject { try await effects.consume(binding(downloadTurn, .downloadResume)) }
        try await effects.consume(binding(downloadTurn, .seek))
        print("PASS seek/download effects use distinct slots; same-slot replay and changed params conflict")

        // Pre-effect cancel is terminal `cancelled`; a dispatched-but-unconfirmed write stays `unknown`.
        let cancelledSeek = binding(UUID(), .seek)
        try await effects.consume(cancelledSeek)
        try await effects.abandon(cancelledSeek)
        try await reject { try await effects.complete(cancelledSeek, confirmed: true) }
        try await reject { try await effects.consume(cancelledSeek) }
        let unconfirmed = binding(UUID(), .downloadResume)
        try await effects.consume(unconfirmed)
        try await effects.complete(unconfirmed, confirmed: false)
        let unknownNew = try await effects.uncertain()
        precondition(unknownNew == [unconfirmed])
        try await reject { try await effects.complete(unconfirmed, confirmed: true) }
        try await reject { try await effects.consume(unconfirmed) }
        print("PASS new effects: pre-dispatch abandon is cancelled; unconfirmed readback stays unknown and is not replayed")
    }
}
