// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

@MainActor enum NASSetupMenu {
    static func add(to menu: NSMenu, target: AnyObject, action: Selector) {
        let item = menu.addItem(withTitle: "连接 NAS…", action: action, keyEquivalent: "k")
        item.keyEquivalentModifierMask = .command
        item.target = target
    }
}
