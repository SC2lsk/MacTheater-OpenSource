// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// One bounded UI mailbox. Revocation invalidates *already enqueued* edges on focus loss/overflow.
@MainActor final class CinemaInputMailbox {
    struct Packet: Sendable { let epoch: UInt64; let input: CinemaShellInput }
    private var epoch: UInt64 = 0
    private let channel = AsyncStream<Packet>.makeStream(bufferingPolicy: .bufferingNewest(64))
    let cancelHolds: () -> Void
    init(cancelHolds: @escaping () -> Void) { self.cancelHolds = cancelHolds }
    var stream: AsyncStream<Packet> { channel.stream }
    func valid(_ packet: Packet) -> Bool { packet.epoch == epoch }
    func revoke() { epoch &+= 1; cancelHolds() }
    func send(_ input: CinemaShellInput) {
        if case .cancelHolds = input { revoke(); return }
        if case .dropped = channel.continuation.yield(Packet(epoch: epoch, input: input)) { revoke() }
    }
    func finish() { revoke(); channel.continuation.finish() }
}
