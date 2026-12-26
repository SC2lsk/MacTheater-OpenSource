// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: HomeVisibility.swift · 责任: 汇总首页状态并通知注入的电源能力

/// Read-only, anonymous observations; no screen name, EDID, media, window title or input data.
public struct CinemaProjectionState: Equatable, Encodable {
    public let active, visible, key, unlocked, external: Bool
    public let externalOnline, externalActive: Int?
    /// Distinguish the Mac's readiness from a verified live sink. No window/screen identity is logged.
    public var waitingForSink = false
    public var eligible: Bool { active && key && unlocked && (waitingForSink || (visible && external && (externalActive ?? 0) > 0)) }
}

/// Seed only from a real foreground projection. Maintain readiness on HPD loss, not when a user
/// just drags the window onto the built-in panel. Never let an ambiguous inventory prove loss/return.
struct CinemaSinkEpisode {
    private var target: String?
    var verifiedTargetMissing = false
    mutating func sample(foreground: Bool, showing: Bool, windowSink: String?, live: Set<String>?) -> Bool {
        guard let live else { return false }
        verifiedTargetMissing = target.map { !live.contains($0) } ?? false
        if foreground, showing, let sink = windowSink, live.contains(sink) { target = sink; verifiedTargetMissing = false; return false }
        guard let target else { return false }
        if !live.contains(target) { return foreground } // No claim that HDMI is actually transmitting.
        // A known screen switch while the original sink is still live is not HPD loss.
        if showing, windowSink != target { self.target = nil }
        return false
    }
}

/// 只发布界面条件，不把 UI 前台状态当成已接电或已获得租约。
@MainActor final class HomeVisibility {
    private let publish: (Bool) -> Void
    private var last = false
    private var ended = false

    init(publish: @escaping (Bool) -> Void) { self.publish = publish }

    func update(active: Bool, visible: Bool) {
        let next = !ended && active && visible
        guard next != last else { return }
        last = next
        publish(next)
    }

    func end() {
        ended = true
        update(active: false, visible: false)
    }
}
