// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// Local palette: file navigation must not recolor the video surface, HUD or other modules.
enum FileSelectionPalette {
    static let midnight = Color(red: 0.025, green: 0.042, blue: 0.071)
    static let deepBlue = Color(red: 0.055, green: 0.101, blue: 0.163)
    static let header = Color(red: 0.075, green: 0.126, blue: 0.195)
    static let row = Color(red: 0.058, green: 0.098, blue: 0.152)
    static let selectedRow = Color(red: 0.071, green: 0.242, blue: 0.246)
    static let mint = Color(red: 0.45, green: 0.93, blue: 0.81)
    static let text = Color(red: 0.91, green: 0.95, blue: 1)
    static let secondary = Color(red: 0.66, green: 0.75, blue: 0.83)
    static let divider = Color(red: 0.45, green: 0.62, blue: 0.78).opacity(0.18)
}
