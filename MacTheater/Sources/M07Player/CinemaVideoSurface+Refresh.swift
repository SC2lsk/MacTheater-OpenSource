// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreGraphics

extension CinemaVideoSurface {
    /// Deliberately do not fall back to NSScreen.main or “the first external”. The actual
    /// movie must be visible and almost entirely on the screen whose mode would change.
    @MainActor func refreshPlaybackDisplayID() -> UInt32? {
        guard let window, window.isVisible, !window.isMiniaturized, !isHiddenOrHasHiddenAncestor,
              let screen=window.screen, let n=screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        let rect=window.convertToScreen(convert(bounds, to:nil)), visible=rect.intersection(screen.frame)
        // On a boundary a physically spanned movie must never requisition either display.
        // Up to one point accounts for floating point WindowServer coordinate conversion.
        guard rect.width > 0, rect.height > 0, !visible.isNull,
              rect.width-visible.width < 1, rect.height-visible.height < 1 else { return nil }
        let id=n.uint32Value
        guard CGDisplayIsOnline(id) != 0, CGDisplayIsActive(id) != 0, CGDisplayIsInMirrorSet(id)==0,
              CGDisplayMirrorsDisplay(id)==kCGNullDirectDisplay else {return nil}
        return id
    }
}
