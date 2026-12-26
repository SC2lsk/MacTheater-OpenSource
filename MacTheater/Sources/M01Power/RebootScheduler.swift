// SPDX-License-Identifier: GPL-3.0-or-later

import ContractKit
import Foundation

/// Pure launchd planning; never executes a restart or modifies a plist. The future installer must
/// own the calendar job, signing, rollback, and authorization. launchd uses the host's local clock.
public enum RebootScheduler {
    public enum Weekday: String, CaseIterable, Sendable {
        case sun = "SUN", mon = "MON", tue = "TUE", wed = "WED", thu = "THU", fri = "FRI", sat = "SAT"
    }

    public struct WeeklyPlan: Sendable, Equatable {
        public let weekday: Weekday
        public let hour: Int
        public let minute: Int

        /// Value for `StartCalendarInterval`. With launchd, Sunday is 0 (unlike Foundation Calendar).
        public var startCalendarInterval: [String: Int] {
            let day: Int = switch weekday {
            case .sun: 0
            case .mon: 1
            case .tue: 2
            case .wed: 3
            case .thu: 4
            case .fri: 5
            case .sat: 6
            }
            return ["Weekday": day, "Hour": hour, "Minute": minute]
        }

        fileprivate init(weekday: Weekday, hour: Int, minute: Int) {
            self.weekday = weekday
            self.hour = hour
            self.minute = minute
        }
    }

    public enum Request: Sendable, Equatable {
        case cancel
        case once(Date)
    }

    /// Empty means disabled. Reject invalid nonempty configuration rather than silently disabling.
    public static func weeklyPlan(_ configuration: String) throws -> WeeklyPlan? {
        let fields = configuration.split(whereSeparator: \.isWhitespace)
        guard !fields.isEmpty else { return nil }
        if fields.count == 2, let weekday = Weekday(rawValue: String(fields[0])) {
            let time = fields[1].utf8.map { $0 }
            if time.count == 5, time[2] == 58,
               [time[0], time[1], time[3], time[4]].allSatisfy({ (48...57).contains($0) }) {
                let hour = Int(time[0] - 48) * 10 + Int(time[1] - 48)
                let minute = Int(time[3] - 48) * 10 + Int(time[4] - 48)
                if hour < 24, minute < 60 { return .init(weekday: weekday, hour: hour, minute: minute) }
            }
        }
        throw MTError(code: .badRequest, message: "重启计划格式不合法，应为 SUN 04:00")
    }

    /// Do not turn a past timestamp into either an immediate reboot or a repeating calendar job.
    public static func request(at date: Date?, now: Date) throws -> Request {
        guard let date else { return .cancel }
        guard date.timeIntervalSinceReferenceDate.isFinite, date > now else {
            throw MTError(code: .badRequest, message: "重启时间必须在将来")
        }
        return .once(date)
    }
}
