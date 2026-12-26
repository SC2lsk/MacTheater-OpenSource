// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import IOKit.pwr_mgt

/// Tracks independent playback consumers behind one `PreventUserIdleDisplaySleep` assertion.
/// Use explicit `release(_:)` at the consumer's lifecycle boundary (including cancellation).
public final class AssertionManager: @unchecked Sendable {
    public struct Lease: Hashable, Sendable {
        fileprivate let id = UUID()
    }

    public struct Backend: Sendable {
        fileprivate let create: @Sendable () throws -> UInt32
        fileprivate let release: @Sendable (UInt32) throws -> Void

        public init(create: @escaping @Sendable () throws -> UInt32,
                    release: @escaping @Sendable (UInt32) throws -> Void) {
            self.create = create
            self.release = release
        }

        /// Opt-in app-session adapter. Tests should inject an in-memory backend instead.
        public static let system = system(named: "MacTheater playback")

        static func system(named name: String) -> Self { Self(create: {
            var id: IOPMAssertionID = 0
            let status = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), name as CFString, &id)
            guard status == kIOReturnSuccess else { throw BackendError.createFailed(status) }
            return id
        }, release: { id in
            let status = IOPMAssertionRelease(id)
            guard status == kIOReturnSuccess else { throw BackendError.releaseFailed(status) }
        }) }
    }

    public enum BackendError: Error, Equatable {
        case createFailed(Int32)
        case releaseFailed(Int32)
    }

    private let backend: Backend
    private let lock = NSLock()
    private var leases: Set<Lease> = []
    private var assertion: UInt32?
    private var suspended = false

    public init(backend: Backend) { self.backend = backend }

    deinit {
        if let assertion { try? backend.release(assertion) }
    }

    public var leaseCount: Int { lock.withLock { leases.count } }
    public var hasAssertion: Bool { lock.withLock { assertion != nil } }

    public func acquire() throws -> Lease {
        try lock.withLock {
            if !suspended, assertion == nil { assertion = try backend.create() }
            let lease = Lease()
            leases.insert(lease)
            return lease
        }
    }

    /// Duplicates / foreign leases are no-ops. On failure the lease remains valid for retry.
    public func release(_ lease: Lease) throws {
        try lock.withLock {
            guard leases.contains(lease) else { return }
            if leases.count == 1, let assertion {
                try backend.release(assertion)
                self.assertion = nil
            }
            leases.remove(lease)
        }
    }

    /// Drop the system assertion for standby without forgetting active consumers.
    func setSuspended(_ on: Bool) throws {
        try lock.withLock {
            guard on != suspended else { return }
            if on, let assertion {
                try backend.release(assertion)
                self.assertion = nil
            } else if !on, !leases.isEmpty {
                assertion = try backend.create()
            }
            suspended = on
        }
    }
}
