// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreGraphics

/// Read only the Darwin mode currently in use by the movie's window. No mode selection,
/// configuration transactions or restoration; a user/OS change is an observation, not a conflict.
@MainActor enum CinemaRefreshController {
    static func currentHz(surface: CinemaVideoSurface) -> Double? {
        guard let id = surface.refreshPlaybackDisplayID(), let mode = CGDisplayCopyDisplayMode(id), mode.isUsableForDesktopGUI() else { return nil }
        return CinemaRefreshPolicy.fixedHz(mode.refreshRate)
    }
    static func motionOutputReady(surface: CinemaVideoSurface) -> Bool {
        CinemaRefreshPolicy.isMotionReady(currentHz(surface: surface))
    }
}
