// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@main struct RecoveryChecks {
    static func main() throws {
        let args = CommandLine.arguments
        let directory = URL(fileURLWithPath: args[1], isDirectory: true)
        let store = GameRecovery(directory: directory)
        if args.count == 3 {
            let id = UUID(uuidString: args[2])!
            let won = try store.claim(id)
            exit(won ? 0 : 10)
        }
        let a = UUID(), b = UUID()
        try store.arm(a)
        try store.detach(a)
        let closed = try store.claim(a)
        precondition(!closed)
        print("PASS intentional close never relaunches")
        try store.arm(a); try store.arm(b); try store.detach(a)
        let stale = try store.claim(a)
        precondition(!stale)
        let children: [Process] = try (0..<6).map { _ in
            let p = Process(); p.executableURL = URL(fileURLWithPath: args[0]); p.arguments = [directory.path, b.uuidString]
            try p.run(); return p
        }
        children.forEach { $0.waitUntilExit() }
        let codes = children.map(\.terminationStatus)
        precondition(codes.filter { $0 == 0 }.count == 1 && codes.filter { $0 == 10 }.count == 5)
        print("PASS stale generation rejected and six simultaneous processes elect one recovery owner")
        let first = try store.consume(b), again = try store.consume(b)
        precondition(first && !again)
        print("PASS recovery launch ticket can be consumed once")
        try store.arm(a)
        let armed = try store.isArmed(a)
        try store.invalidatePrevious()
        let afterManual = try store.isArmed(a)
        precondition(armed && !afterManual)
        print("PASS manual UI startup invalidates the previous game watch")
        var check = RecoveryDecision()
        precondition(check.evaluate(game: .alive, parentGone: true, eligible: true) == .wait)
        precondition(check.evaluate(game: .unknown, parentGone: true, eligible: true) == .wait)
        precondition(check.evaluate(game: .ended, parentGone: false, eligible: true) == .wait)
        precondition(check.evaluate(game: .ended, parentGone: true, eligible: false) == .wait)
        precondition(check.evaluate(game: .ended, parentGone: true, eligible: true) == .launch)
        precondition(check.evaluate(game: .ended, parentGone: true, eligible: true) == .stop)
        print("PASS no launch while game active, parent alive, identity unknown or desktop unavailable")
    }
}
