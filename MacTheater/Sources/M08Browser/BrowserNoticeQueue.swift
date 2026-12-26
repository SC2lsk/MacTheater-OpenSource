// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Keeps only the latest state at each priority. Entries never cross document generations.
struct BrowserNoticeQueue {
    private var epoch = UUID()
    private var slots: [Int: MTBrowserNotice] = [:]
    private static func priority(_ kind: MTBrowserNotice.Kind) -> Int {
        switch kind {
        case .processFailed, .navigationFailed: 3
        case .stalledRecovering, .processRecovering: 2
        case .loadingSlow: 1
        default: 0
        }
    }
    func current(in generation: UUID) -> MTBrowserNotice? {
        guard epoch == generation, let highest = slots.keys.max() else { return nil }
        return slots[highest]
    }
    mutating func set(_ notice: MTBrowserNotice?, in generation: UUID) {
        if generation != epoch || notice == nil { epoch = generation; slots.removeAll() }
        if let notice { slots[Self.priority(notice.kind)] = notice }
    }
}
