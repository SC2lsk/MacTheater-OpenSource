// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit

public struct RemoteAIRequest: Sendable {
    public enum Operation: String, Codable, Sendable { case send, resume, cancel, decide }
    public let device: UUID
    public let request: UUID
    public let op: Operation
    public let text: String
    public let site: String?
    public let pause: Bool
    public let approval: UUID?
    public let allow: Bool
}

public struct RemoteAIEvent: Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case accepted, delta, result, approval, done, failed }
    public let request: UUID
    public let seq: Int
    public let kind: Kind
    public let text: String
    public let approval: UUID?
}

/// Hub-only outcomes that are not plain malformed/unauthorised requests. They are kept local to
/// this file so the shared `CinemaRemoteError` surface does not grow; the phone bridge maps them
/// to explicit text instead of the generic "请求频繁或会话已满" message.
public enum RemoteAIHubError: Error, Equatable, Sendable {
    /// No terminal record can be compacted (all active) or the compacted-tombstone budget is full.
    case sessionFull
    /// A compacted request was resumed from a sequence we can no longer reconstruct.
    case resultExpired
}

/// The device is obtained exclusively from a paired TLS peer. Never take it from JSON.
///
/// Long sessions are bounded without giving up the request-level replay contract: at most
/// `recordLimit` full event logs (and at most `perDeviceRecordLimit` per device) are retained.
/// When a new send needs room, the oldest terminal log is compacted into a `Tombstone` that
/// keeps the keyed request digest. Replaying a compacted request never reaches the handler
/// again: the same bytes get a synthetic terminal event, different bytes are rejected, and a
/// missing/unknown request is the only thing that may start a new turn. If the compacted
/// tombstones themselves fill up, new sends fail with `sessionFull` instead of silently
/// dropping idempotency or re-executing a write; the host can recover by re-authorizing the
/// device (which revokes the hub state) or by restarting the service.
@MainActor public final class RemoteAIHub {
    public typealias Emit = @MainActor (RemoteAIEvent.Kind, String) -> Void
    public var handler: ((RemoteAIRequest, @escaping Emit) -> Void)?
    var deliver: ((UUID, RemoteAIEvent) -> Void)?
    /// Test seam for the sliding 60-second rate window. Never mutated after receives in production.
    var rateClock: () -> ContinuousClock.Instant = { ContinuousClock.now }
    private struct Wire: Decodable {
        let op: RemoteAIRequest.Operation
        let request: UUID
        let text, site: String?
        let consent, pause, allow: Bool?
        let approval: UUID?
        let after: Int?
    }
    private struct Key: Hashable { let device, request: UUID }
    private struct Record {
        let digest: Data
        let generation = UUID()
        var events: [RemoteAIEvent] = []
        var bytes = 0
        var terminal = false
        var approval: UUID?
        var ended: UInt64 = 0
    }
    /// Compacted terminal record. Only the keyed request digest and the final sequence survive,
    /// so a replay can be recognised forever (within the tombstone budget) without re-running it.
    private struct Tombstone {
        let digest: Data
        let lastSeq: Int
    }
    private var records: [Key: Record] = [:]
    private var tombstones: [Key: Tombstone] = [:]
    private var endCounter: UInt64 = 0
    private var limits: [UUID: [RemoteAIRequest.Operation: [ContinuousClock.Instant]]] = [:]
    private let key = SymmetricKey(size: .bits256)
    private let recordLimit: Int
    private let perDeviceRecordLimit: Int
    private let tombstoneLimit: Int

    init(recordLimit: Int = 256, perDeviceRecordLimit: Int = 64, tombstoneLimit: Int = 4096) {
        let records = max(1, recordLimit)
        self.recordLimit = records
        self.perDeviceRecordLimit = min(max(1, perDeviceRecordLimit), records)
        self.tombstoneLimit = max(1, tombstoneLimit)
    }

    /// Full event logs currently retained. Bounded by `recordLimit`.
    var recordCount: Int { records.count }
    /// Compact terminal tombstones currently retained. Bounded by `tombstoneLimit`.
    var tombstoneCount: Int { tombstones.count }

    func revoke(_ id: UUID) {
        records = records.filter { $0.key.device != id }
        tombstones = tombstones.filter { $0.key.device != id }
        limits[id] = nil
    }
    private func limit(_ device: UUID, _ op: RemoteAIRequest.Operation) throws {
        let now = rateClock()
        var times = limits[device]?[op]?.filter { $0.duration(to: now) < .seconds(60) } ?? []
        guard times.count < (op == .send ? 12 : 30) else { throw CinemaRemoteError.rateLimited }
        times.append(now); limits[device, default: [:]][op] = times
    }
    /// Frees one record slot for `device`, preferring that device's own oldest terminal log and
    /// otherwise the globally oldest terminal log. Active turns are never evicted.
    private func makeRoom(for device: UUID) throws {
        let own = records.filter { $0.key.device == device }
        if own.count >= perDeviceRecordLimit {
            guard let victim = own.filter({ $0.value.terminal }).min(by: { $0.value.ended < $1.value.ended }) else {
                throw RemoteAIHubError.sessionFull
            }
            try compact(victim.key)
        } else if records.count >= recordLimit {
            guard let victim = records.filter({ $0.value.terminal }).min(by: { $0.value.ended < $1.value.ended }) else {
                throw RemoteAIHubError.sessionFull
            }
            try compact(victim.key)
        }
    }
    private func compact(_ id: Key) throws {
        guard let row = records[id], row.terminal else { throw RemoteAIHubError.sessionFull }
        guard tombstones.count < tombstoneLimit else { throw RemoteAIHubError.sessionFull }
        records[id] = nil
        tombstones[id] = Tombstone(digest: row.digest, lastSeq: row.events.count)
    }
    /// Terminal event for a compacted request. It never executes anything and never claims a
    /// result that is no longer retained; it just closes the client-side turn.
    private func archivedEvent(_ id: Key, _ old: Tombstone) -> RemoteAIEvent {
        RemoteAIEvent(request: id.request, seq: old.lastSeq + 1, kind: .done,
                      text: "该请求此前已完成，结果已超出保留窗口，未重新执行。", approval: nil)
    }
    func receive(_ data: Data, from device: CinemaRemoteDevice) throws {
        guard device.enabled, let handler else { throw CinemaRemoteError.unauthorized }
        // HTTPS pairings still require the stored AI grant. Plaintext LAN pairings are admitted
        // by CinemaRemoteService before this call; a missing secureAuthority is then allowed.
        if device.secureAuthority != nil {
            guard device.allowsAI else { throw CinemaRemoteError.unauthorized }
        } else if device.aiAllowed == false {
            throw CinemaRemoteError.unauthorized
        }
        guard data.count <= 12288, let wire = try? JSONDecoder().decode(Wire.self, from: data),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CinemaRemoteError.invalidRequest }
        let fields: Set<String> = switch wire.op {
        case .send: ["op","request","text","site","consent","pause"]
        case .decide: ["op","request","allow","approval"]
        case .cancel: ["op","request"]
        case .resume: ["op","request","after"]
        }
        guard Set(object.keys).isSubset(of: fields) else { throw CinemaRemoteError.invalidRequest }
        try limit(device.id, wire.op)
        let id = Key(device: device.id, request: wire.request)
        switch wire.op {
        case .send:
            guard wire.consent == true, let text = wire.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.utf8.count <= 8192, (wire.site?.utf8.count ?? 0) <= 2048,
                  wire.site == nil || device.allowsApproval else { throw CinemaRemoteError.invalidRequest }
            let digest = Data(HMAC<SHA256>.authenticationCode(for: data, using: key))
            if let previous = records[id] {
                guard digest == previous.digest else { throw CinemaRemoteError.invalidRequest }
                for event in previous.events { deliver?(device.id, event) }
                return
            }
            if let old = tombstones[id] {
                guard digest == old.digest else { throw CinemaRemoteError.invalidRequest }
                deliver?(device.id, archivedEvent(id, old))
                return
            }
            try makeRoom(for: device.id)
            records[id] = Record(digest: digest)
        case .resume:
            if let previous = records[id] {
                guard let after = wire.after, (0...previous.events.count).contains(after) else { throw CinemaRemoteError.invalidRequest }
                for event in previous.events.dropFirst(after) { deliver?(device.id, event) }
                return
            }
            guard let old = tombstones[id], let after = wire.after else { throw CinemaRemoteError.invalidRequest }
            if after == old.lastSeq {
                deliver?(device.id, archivedEvent(id, old))
                return
            }
            if after >= 0 && after < old.lastSeq { throw RemoteAIHubError.resultExpired }
            throw CinemaRemoteError.invalidRequest
        case .decide:
            guard device.allowsApproval, let approval = wire.approval, records[id]?.approval == approval,
                  wire.allow != nil, records[id]?.terminal == false else { throw CinemaRemoteError.unauthorized }
            records[id]?.approval = nil
        case .cancel:
            guard records[id]?.terminal == false else { throw CinemaRemoteError.invalidRequest }
            records[id]?.approval = nil
        }
        guard let generation = records[id]?.generation else { throw CinemaRemoteError.invalidRequest }
        let emit: Emit = { [weak self] kind, text in self?.publish(id, generation, kind, text) }
        if wire.op == .send { emit(.accepted, "已接收") }
        handler(RemoteAIRequest(device: device.id, request: wire.request, op: wire.op, text: wire.text ?? "",
                                site: wire.site, pause: wire.pause == true, approval: wire.approval, allow: wire.allow == true), emit)
    }
    private func publish(_ id: Key, _ generation: UUID, _ kind: RemoteAIEvent.Kind, _ text: String) {
        guard let row = records[id], row.generation == generation, !row.terminal else { return }
        // Drop excess speculative deltas only. Terminal messages and approvals always have reserved space.
        if kind == .delta && (row.bytes + text.utf8.count > 65_536 || row.events.count >= 1024) { return }
        let approval = kind == .approval ? UUID() : nil
        let event = RemoteAIEvent(request: id.request, seq: row.events.count + 1, kind: kind, text: text, approval: approval)
        records[id]?.events.append(event); records[id]?.bytes += text.utf8.count
        if let approval { records[id]?.approval = approval }
        if kind == .done || kind == .failed {
            endCounter += 1
            records[id]?.terminal = true
            records[id]?.approval = nil
            records[id]?.ended = endCounter
        }
        deliver?(id.device, event)
    }
}
