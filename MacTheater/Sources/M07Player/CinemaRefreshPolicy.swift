// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// A *player-local* numerical policy. No list of modes, display lease, write or restore exists here.
/// The percentage is a ceiling passed to mpv, not a second requested playback speed.
enum CinemaRefreshPolicy {
    static func fixedHz(_ hz: Double?) -> Double? {
        guard let hz, hz.isFinite, (10...360).contains(hz) else { return nil }; return hz
    }
    static func isMotionReady(_ hz: Double?) -> Bool {
        guard let hz = fixedHz(hz) else { return false }
        let n = (hz / 60).rounded(); return n >= 1 && abs(hz / (n * 60) - 1) <= 0.0015
    }
    static func videoLimitPercent(hz: Double?, sourceFPS: Double?) -> Double {
        guard let hz = fixedHz(hz), let fps = sourceFPS, fps.isFinite, (5...240).contains(fps) else { return 0 }
        // mpv's max-factor=2 permits whole refresh periods and the normal 2:3 cadence only.
        // Refuse correction for pathological/large differences. A fixed 60 Hz / 24 fps ratio
        // is already a perfect 5:2 cadence: request NO speed correction, not 60/24 playback.
        for denominator in 1...2 {
            let periods = hz / fps * Double(denominator), nearest = periods.rounded()
            guard nearest >= 1 else { continue }
            let ratio = periods / nearest
            if abs(ratio - 1) < 0.000002 { return 0 }
            if ratio > 1 && ratio <= 1.0015 { return 0.15 } // percent, not a multiplier
        }
        return 0
    }
}
