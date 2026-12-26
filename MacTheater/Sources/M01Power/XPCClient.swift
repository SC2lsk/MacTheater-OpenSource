// SPDX-License-Identifier: GPL-3.0-or-later

import ContractKit
import Dispatch
import Foundation
import os
import XPC

/// Signed client for the system bootstrap-domain service. A failed or interrupted
/// apply has an unknown outcome; never replay it automatically.
public struct M01XPCClient: Sendable {
    public init() {}

    public func samplePowerState() async throws -> PowerSample {
        try await call(.samplePowerState, [String]())
    }

    public func powerState() async throws -> MTPowerState {
        try await samplePowerState().wireState()
    }

    public func approvedReadings() async throws -> [M01ScopedReading] {
        try await call(.approvedReadings, [String]())
    }

    public func readState(_ keys: [String]) async throws -> [String: M01StateValue] {
        guard keys.count <= M01XPCWire.maxBatch else { throw M01XPCError.invalidMessage }
        return try await call(.readState, keys)
    }

    public func applyStateChanges(_ changes: [M01StateChange]) async throws -> [M01StateApplyResult] {
        guard changes.count <= M01XPCWire.maxBatch else { throw M01XPCError.invalidMessage }
        throw M01StateError.denied // old unjournaled requests cannot be upgraded/replayed
    }

    public func applyReviewed(_ request: M01ReviewedPowerChange) async throws -> [M01StateApplyResult] {
        try await call(.applyReviewed, request)
    }

    private func call<Request: Encodable, Response: Decodable>(
        _ operation: M01XPCWire.Operation, _ request: Request
    ) async throws -> Response {
        try Task.checkCancellation()
        let peer = try M01XPCIdentity(localID: M01XPCWire.clientID, peerID: M01XPCWire.service)
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(message, "version", M01XPCWire.version)
        xpc_dictionary_set_string(message, "operation", operation.rawValue)
        try M01XPCWire.setPayload(JSONEncoder().encode(request), in: message)
        let connection = xpc_connection_create_mach_service(
            M01XPCWire.service, nil, UInt64(XPC_CONNECTION_MACH_SERVICE_PRIVILEGED)
        )
        guard xpc_connection_set_peer_code_signing_requirement(connection, peer.text) == 0 else {
            throw M01XPCError.untrustedPeer
        }
        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_activate(connection)
        defer { xpc_connection_cancel(connection) }
        let reply = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Bool, Data), Error>) in
            let completion = M01ReplyOnce(continuation)
            // The deadline remains independent of the XPC callback (including
            // its signature validation). On timeout the caller cancels the
            // connection but receives no assertion that the daemon did not act.
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(3)) {
                completion.finish(.failure(M01XPCError.timeout))
            }
            xpc_connection_send_message_with_reply(connection, message, nil) { reply in
                do {
                    guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else { throw M01XPCError.unavailable }
                    guard peer.accepts(reply) else { throw M01XPCError.untrustedPeer }
                    guard xpc_dictionary_get_uint64(reply, "version") == M01XPCWire.version,
                          let success = xpc_dictionary_get_value(reply, "ok"),
                          xpc_get_type(success) == XPC_TYPE_BOOL else { throw M01XPCError.invalidMessage }
                    completion.finish(.success((xpc_bool_get_value(success), try M01XPCWire.payload(in: reply))))
                } catch {
                    completion.finish(.failure(error))
                }
            }
        }
        if !reply.0 { throw try JSONDecoder().decode(M01StateError.self, from: reply.1) }
        return try JSONDecoder().decode(Response.self, from: reply.1)
    }
}

/// The timeout and XPC callback may run concurrently. Remove the continuation
/// before resuming it; the loser may only observe nil.
private final class M01ReplyOnce: Sendable {
    private typealias Reply = (Bool, Data)
    private let continuation: OSAllocatedUnfairLock<CheckedContinuation<Reply, Error>?>

    init(_ continuation: CheckedContinuation<(Bool, Data), Error>) {
        self.continuation = OSAllocatedUnfairLock(initialState: continuation)
    }

    func finish(_ result: Result<(Bool, Data), Error>) {
        let pending = continuation.withLock { saved in
            let pending = saved
            saved = nil
            return pending
        }
        pending?.resume(with: result)
    }
}
