// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@main @MainActor
struct Checks {
    typealias F = TaskFinalizer
    static func main() {
        let id = UUID(), ui = UUID(), r = UUID()
        let lease = F.Lease(owner: id, ui: ui, route: 8, game: 2)
        let errors: [F.Reason] = [.failure, .cancelled, .timeout, .denied]
        let table: [(F.Policy, [F.Action])] = [
            (.background, Array(repeating: .none, count: 5)),
            (.preserve, [.handoff, .dismissTemporary, .dismissTemporary, .dismissTemporary, .dismissTemporary]),
            (.home, Array(repeating: .showHome, count: 5))
        ]
        for (policy, actions) in table {
            for (reason, expected) in zip([F.Reason.success] + errors, actions) {
                let task = F(taskID: id, policy: policy, lease: lease, temporary: [r])
                let effect = task.finish(reason, current: lease)!
                precondition(effect.action == expected && effect.release == [r])
                precondition(task.outcome?.reason == reason && task.outcome?.cleanup == .pending)
                precondition(task.finish(.cancelled, current: lease) == nil)
                task.cleaned(.done)
                if expected == .showHome {
                    precondition(task.outcome?.home == .pending)
                    task.homeReported(.visible)
                } else { precondition(task.outcome?.home == .notRequested) }
                precondition(task.isFinished && task.finish(.timeout, current: lease) == nil)
                print("PASS \(policy) \(reason)")
            }
        }
        let invalid: [F.Lease?] = [nil, .init(owner: id, ui: ui, route: 9, game: 2),
            .init(owner: id, ui: UUID(), route: 8, game: 2), .init(owner: UUID(), ui: ui, route: 8, game: 2),
            .init(owner: id, ui: ui, route: 8, game: 3)]
        for current in invalid {
            let task = F(taskID: id, policy: .home, lease: lease, temporary: [r])
            let plan = task.finish(.failure, current: current)!
            precondition(plan.action == .none && plan.release == [r] && plan.target == nil)
        }
        let denied = F(taskID: id, policy: .home, lease: nil, temporary: [])
        precondition(denied.finish(.denied, current: nil)!.action == .none && denied.isFinished)
        let other = F(taskID: UUID(), policy: .home, lease: lease, temporary: [])
        precondition(other.finish(.success, current: lease)!.action == .none)
        print("PASS stale route/game/UI/owner and absent lease")

        let task = F(taskID: id, policy: .home, lease: lease, temporary: [r])
        task.cleaned(.done); task.homeReported(.visible)
        let plan = task.finish(.timeout, current: lease)!
        precondition(plan.applies(to: lease) && !plan.applies(to: invalid[1]))
        task.homeReported(.timedOut); task.homeReported(.visible)
        precondition(!task.isFinished)
        task.cleaned(.mediaStillActive); task.cleaned(.done)
        precondition(task.isFinished && task.outcome?.reason == .timeout)
        precondition(task.outcome?.home == .timedOut && task.outcome?.cleanup == .mediaStillActive)
        print("PASS early, late and out-of-order acknowledgements")

        let delayed = F(taskID: id, policy: .home, lease: lease, temporary: [r])
        let queued = delayed.finish(.success, current: lease)!
        precondition(!queued.applies(to: invalid[1]))
        delayed.homeReported(.superseded)
        delayed.homeReported(.visible)
        delayed.cleaned(.timedOut)
        precondition(delayed.isFinished && delayed.outcome?.home == .superseded)
        precondition(delayed.outcome?.cleanup == .timedOut && delayed.outcome?.reason == .success)
        print("PASS superseded home request and independent cleanup timeout")

        let gate = F.EmergencyGate(ui: ui, route: 8)
        precondition(gate.request(ui: UUID(), expectedRoute: 8) == nil)
        let ticket = gate.request(ui: ui, expectedRoute: 8)!
        precondition(ticket.route == 9 && gate.route == 9)
        precondition(gate.request(ui: ui, expectedRoute: 8) == nil)
        precondition(gate.request(ui: ui, expectedRoute: 9) == nil)
        let old = F(taskID: id, policy: .home, lease: lease, temporary: [r])
        let after = F.Lease(owner: id, ui: ui, route: gate.route, game: 2)
        precondition(old.finish(.cancelled, current: after)!.action == .none)
        precondition(!plan.applies(to: after) && gate.isCurrent(ticket))
        gate.userNavigated()
        precondition(!gate.isCurrent(ticket) && gate.route == 10)
        let second = gate.request(ui: ui, expectedRoute: 10)!
        gate.complete(ticket)
        precondition(gate.isCurrent(second))
        gate.complete(second)
        precondition(!gate.isCurrent(second))
        print("PASS force return, duplicate merge, user navigation and stale completion")
    }
}
