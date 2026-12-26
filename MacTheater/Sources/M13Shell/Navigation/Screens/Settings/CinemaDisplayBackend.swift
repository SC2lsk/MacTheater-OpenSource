// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Opaque mode ID is scoped to the particular display snapshot. width/height are logical points.
public struct CinemaDisplayMode: Hashable, Sendable {
    public let id: Int32, width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, hz: Double, encoding: String, flags: UInt32
    public init(id: Int32, width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, hz: Double, encoding: String = "", flags: UInt32 = 0) {
        self.id=id; self.width=width; self.height=height; self.pixelWidth=pixelWidth; self.pixelHeight=pixelHeight; self.hz=hz; self.encoding=encoding; self.flags=flags
    }
}
public struct CinemaDisplaySnapshot: Equatable, Sendable {
    public let displayID: UInt32, identity: String, current: CinemaDisplayMode, modes: [CinemaDisplayMode]
    public init(displayID: UInt32, identity: String, current: CinemaDisplayMode, modes: [CinemaDisplayMode]) {
        self.displayID=displayID; self.identity=identity; self.current=current; self.modes=modes
    }
}
public struct CinemaDisplayTrial: Sendable {
    public let token: UUID, snapshot: CinemaDisplaySnapshot, deadline: ContinuousClock.Instant
    public init(token: UUID, snapshot: CinemaDisplaySnapshot, deadline: ContinuousClock.Instant) { self.token=token; self.snapshot=snapshot; self.deadline=deadline }
}
/// The backend verifies the actual external window/display, schedules rollback independently of this UI,
/// compares original identity and mode on every mutation, and returns actual state after the operation.
@MainActor public struct CinemaDisplayBackend {
    public let read: @MainActor () async throws -> CinemaDisplaySnapshot
    public let preview: @MainActor (CinemaDisplaySnapshot, Int32) async throws -> CinemaDisplayTrial
    public let finish: @MainActor (CinemaDisplayTrial, Bool) async throws -> CinemaDisplaySnapshot
    public init(read: @escaping @MainActor () async throws -> CinemaDisplaySnapshot,
                preview: @escaping @MainActor (CinemaDisplaySnapshot, Int32) async throws -> CinemaDisplayTrial,
                finish: @escaping @MainActor (CinemaDisplayTrial, Bool) async throws -> CinemaDisplaySnapshot) {
        self.read=read; self.preview=preview; self.finish=finish
    }
}
