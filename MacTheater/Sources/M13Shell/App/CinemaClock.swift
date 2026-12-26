// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

private struct CinemaClockVisibilityKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var cinemaClockVisible: Bool {
        get { self[CinemaClockVisibilityKey.self] }
        set { self[CinemaClockVisibilityKey.self] = newValue }
    }
}

/// Local wall time. The minute timeline runs only while this clock is visible.
struct CinemaClock: View {
    @Environment(\.cinemaClockVisible) private var visible
    @ScaledMetric private var fontSize: CGFloat = 25
    static func label(_ date: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        let value = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", value.hour ?? 0, value.minute ?? 0)
    }
    var body: some View {
        Group {
            if visible {
                TimelineView(.everyMinute) { context in
                    Text(verbatim: Self.label(context.date)).monospacedDigit()
                        .font(.system(size:fontSize, weight:.medium)).foregroundStyle(.white.opacity(0.87))
                        .accessibilityLabel(Text("当前时间：\(Self.label(context.date))"))
                }
            } else {
                // Retain the title's layout while the volume card temporarily owns this corner.
                Text(verbatim:"00:00").monospacedDigit().font(.system(size:fontSize, weight:.medium)).hidden().accessibilityHidden(true)
            }
        }.fixedSize().allowsHitTesting(false)
    }
}
