// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// One value per physical controller, before remapping and focus filtering.
/// Only Menu and RT are deferred. A pulse represents both edges of an ordinary tap.
struct ReturnChord {
    enum Effect: Equatable { case menu, trigger, home }
    private var consumed = false
    private var heldSince: TimeInterval?
    private var menuDown = false
    private var triggerDown = false
    private var triggerDue: TimeInterval?
    private var high = false
    var deadline: TimeInterval? { heldSince.map { $0 + 5 } ?? (menuDown ? nil : triggerDue) }

    mutating func cancel() {
        consumed = true; heldSince = nil; triggerDue = nil
    }

    mutating func sample(menu: Bool, rt: Float, pressed: Bool? = nil, at now: TimeInterval) -> [Effect] {
        guard rt.isFinite, (0...1).contains(rt), now.isFinite else { cancel(); return [] }
        high = high ? rt > 0.55 : rt >= 0.75
        let down = (pressed ?? (rt > 0.1)) || high
        defer { menuDown = menu; triggerDown = down }
        if consumed {
            if !menu && !down { consumed = false }
            return []
        }
        if let start = heldSince {
            guard menu && high else {
                cancel(); consumed = menu || down
                return []
            }
            if now >= start + 5 { cancel(); return [.home] }
            return []
        }
        if menu && high {
            heldSince = now; triggerDue = nil
            return []
        }
        if down && !triggerDown { triggerDue = now + 0.15 }
        var output: [Effect] = []
        if !menu && menuDown { output.append(.menu) }
        if let due = triggerDue, !down || (!menu && now >= due) {
            output.append(.trigger); triggerDue = nil
        }
        return output
    }
}
