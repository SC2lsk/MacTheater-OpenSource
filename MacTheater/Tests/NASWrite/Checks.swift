// SPDX-License-Identifier: GPL-3.0-or-later
// Offline contract harness. No NetFS, Samba, real shares, grants or credentials.
import Foundation
import CryptoKit

typealias Service = M05AddOnlyService
typealias Access = M05AddGrant
typealias Request = M05AddRequest
typealias Issue = M05AddIssue

actor MockShare: M05AddOnlyBackend {
    enum Fault { case none, offline, wrongRoot, tamper, interrupted, lostAck, tamperAfter, linked, unsupported, replaceTemp, race, cancelled }
    var session = UUID()
    let root = M05AddRoot(server: UUID(), share: UUID(), directory: UUID())
    var fault = Fault.none
    var dirs: Set<[String]> = []
    var staged = [UUID: Data]()
    var published = [[String]: (UUID, Data)]()
    var foreign = Set<UUID>()
    var commits = 0
    func set(_ fault: Fault) { self.fault = fault }
    func reconnect() { session = UUID() }
    func grant() -> Access { Access(root: root, session: session) }
    func validate(_ access: Access) throws {
        guard fault != .unsupported else { throw Issue.unsupported }
        guard fault != .offline else { throw Issue.offline }
        guard access.root == root, fault != .wrongRoot, access.session == session else { throw Issue.stale }
        try access.check()
    }
    func createDirectory(_ path: [String], access: Access) throws {
        try validate(access)
        guard fault != .linked else { throw Issue.unsafe }
        guard dirs.insert(path).inserted else { throw Issue.conflict }
    }
    func begin(_ request: Request, access: Access) throws {
        try validate(access)
        guard fault != .linked else { throw Issue.unsafe }
        guard staged[request.id] == nil, published[request.path] == nil else { throw Issue.conflict }
        staged[request.id] = Data()
    }
    func append(_ data: Data, offset: Int64, request: Request, access: Access) throws {
        try validate(access)
        guard staged[request.id]?.count == Int(offset) else { throw Issue.unsafe }
        staged[request.id]?.append(data)
        switch fault {
        case .interrupted: throw Issue.offline
        case .replaceTemp: foreign.insert(request.id); throw Issue.verification
        case .cancelled: throw CancellationError()
        default: break
        }
    }
    func read(_ request: Request, final: Bool, offset: Int64, limit: Int, access: Access) throws -> Data {
        try validate(access)
        let data: Data
        if final {
            guard let pair = published[request.path], pair.0 == request.id else { throw Issue.uncertain }
            data = pair.1
        } else {
            guard let temp = staged[request.id], !foreign.contains(request.id) else { throw Issue.uncertain }
            data = temp
        }
        var block = Data(data.dropFirst(Int(offset)).prefix(limit))
        if (fault == .tamper && !final || fault == .tamperAfter && final), !block.isEmpty { block[0] ^= 1 }
        return block
    }
    func publishExclusive(_ request: Request, access: Access) throws {
        try validate(access)
        if fault == .race { published[request.path] = (UUID(), Data("unrelated".utf8)) }
        guard published[request.path] == nil else { throw Issue.conflict }
        guard !foreign.contains(request.id), let value = staged.removeValue(forKey: request.id) else { throw Issue.unsafe }
        commits += 1; published[request.path] = (request.id, value)
        if fault == .lostAck { throw Issue.offline }
    }
    func discardOwnedStage(_ request: Request, access: Access) throws {
        try validate(access)
        guard !foreign.contains(request.id) else { throw Issue.unsafe }
        staged.removeValue(forKey: request.id)
    }
    func hasTemp(_ id: UUID) -> Bool { staged[id] != nil }
    func contents(_ path: [String]) -> Data? { published[path]?.1 }
}

@main @MainActor struct Checks {
    static func reject(_ expected: Issue, _ body: () async throws -> Void) async throws {
        do { try await body(); fatalError("expected \(expected)") } catch let error as Issue { precondition(error == expected, "got \(error), expected \(expected)") }
    }
    static func main() async throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let share = MockShare()
        let service = try Service(backend: share, journal: folder, maxBytes: 2_000_000)
        let payload = Data(repeating: 0x42, count: 1_200_000)
        let hash = Data(SHA256.hash(data: payload))
        let read: Service.Reader = { offset, count in Data(payload.dropFirst(Int(offset)).prefix(count)) }
        func make(_ path: [String] = [UUID().uuidString]) -> Request {
            Request(sourceID: UUID(), path: path, bytes: Int64(payload.count), sha256: hash)
        }
        var grant = await share.grant()
        for path in [[], [""], ["."], [".."], ["/a"], ["a/b"], ["a\\b"], ["a:b"], ["a\0b"], [".hidden"], ["trail."], ["bad "]] {
            try await reject(.unsafe) { try await service.mkdir(path, grant: grant) }
        }
        try await service.mkdir(["远航"], grant: grant)
        try await reject(.conflict) { try await service.mkdir(["远航"], grant: grant) }
        await share.set(.linked)
        try await reject(.unsafe) { try await service.mkdir(["link", "外部"], grant: grant) }
        await share.set(.unsupported)
        try await reject(.unsupported) { try await service.mkdir(["new"], grant: grant) }
        await share.set(.none)
        print("PASS exact relative components, existing directory conflict, linked subtree and unverified backend denied")
        let item = make(["远航", "S02E03.mkv"])
        try await service.upload(item, grant: grant, read: read)
        let actual = await share.contents(item.path)
        precondition(actual == payload)
        try await reject(.duplicate) { try await service.upload(item, grant: grant, read: read) }
        try await reject(.conflict) { try await service.upload(make(item.path), grant: grant, read: read) }
        print("PASS multi-block copy, remote SHA-256, replay refusal and final conflict")
        try await reject(.limit) { try await service.upload(Request(sourceID: UUID(), path: ["huge"], bytes: 2_000_001, sha256: hash), grant: grant, read: read) }
        await share.set(.offline)
        try await reject(.offline) { try await service.upload(make(), grant: grant, read: read) }
        await share.set(.wrongRoot)
        try await reject(.stale) { try await service.mkdir(["no"], grant: grant) }
        await share.set(.none); await share.reconnect()
        try await reject(.stale) { try await service.mkdir(["no"], grant: grant) }
        grant = await share.grant()
        let revoke = grant
        try await reject(.stale) { try await service.upload(make(), grant: revoke) { offset, n in revoke.revoke(); return try await read(offset,n) } }
        try await reject(.stale) { try await service.mkdir(["no"], grant: revoke) }
        grant = await share.grant()
        print("PASS size limit, offline, wrong root, reconnect and mid-flight revocation")
        let tamper = make(); await share.set(.tamper)
        try await reject(.verification) { try await service.upload(tamper, grant: grant, read: read) }
        let remnant = await share.hasTemp(tamper.id); precondition(!remnant)
        let swapped = make(); await share.set(.replaceTemp)
        try await reject(.verification) { try await service.upload(swapped, grant: grant, read: read) }
        let foreign = await share.hasTemp(swapped.id); precondition(foreign)
        let cancelled = make(); await share.set(.cancelled)
        do { try await service.upload(cancelled, grant: grant, read: read); fatalError() } catch is CancellationError { }
        let residue = await share.hasTemp(cancelled.id); precondition(!residue)
        print("PASS precommit tamper and cancellation clean owned stages only")
        let race = make(); await share.set(.race)
        try await reject(.conflict) { try await service.upload(race, grant: grant, read: read) }
        let winner = await share.contents(race.path); precondition(winner == Data("unrelated".utf8))
        print("PASS racing writer wins; existing destination never replaced")
        let partial = make(); await share.set(.interrupted)
        try await reject(.offline) { try await service.upload(partial, grant: grant, read: read) }
        let lost = make(); await share.set(.lostAck)
        try await reject(.uncertain) { try await service.upload(lost, grant: grant, read: read) }
        let corrupt = make(); await share.set(.tamperAfter)
        try await reject(.uncertain) { try await service.upload(corrupt, grant: grant, read: read) }
        let before = await share.commits
        await share.set(.none); await share.reconnect()
        let restarted = try Service(backend: share, journal: folder, maxBytes: 2_000_000)
        try await reject(.stale) { _ = try await restarted.reconcile(lost, grant: grant) }
        let fresh = await share.grant()
        let redirected = Request(id: lost.id, sourceID: lost.sourceID, path: ["elsewhere"], bytes: lost.bytes, sha256: lost.sha256)
        try await reject(.stale) { _ = try await restarted.reconcile(redirected, grant: fresh) }
        let wrongID = Request(id: lost.id, sourceID: UUID(), path: lost.path, bytes: lost.bytes, sha256: lost.sha256)
        try await reject(.stale) { _ = try await restarted.reconcile(wrongID, grant: fresh) }
        let pending = try await restarted.reconcile(partial, grant: fresh)
        precondition(pending == .interrupted)
        let confirmed = try await restarted.reconcile(lost, grant: fresh)
        precondition(confirmed == .verified)
        try await reject(.duplicate) { try await restarted.upload(lost, grant: fresh, read: read) }
        let after = await share.commits
        precondition(before == after)
        print("PASS ambiguous commit never replayed, partial upload not auto-published; fresh grant required after reconnect")
        let badDigest = Request(sourceID: UUID(), path: ["bad-hash"], bytes: Int64(payload.count), sha256: Data(repeating: 0, count: 32))
        try await reject(.verification) { try await restarted.upload(badDigest, grant: fresh, read: read) }
        try await reject(.verification) { try await restarted.upload(make(), grant: fresh) { _,_ in Data() } }
        let afterFailures = await share.commits
        precondition(afterFailures == after)
        print("PASS wrong digest, early EOF, redirected path and mismatched source ID refused")
    }
}
