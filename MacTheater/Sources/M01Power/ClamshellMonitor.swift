// SPDX-License-Identifier: GPL-3.0-or-later

import ContractKit
import CoreFoundation
import Foundation
import IOKit

/// A read-only sample. Lid state is telemetry, never a standby request.
public struct ClamshellMonitor: Sendable {
    private let read: @Sendable () -> Bool?

    public init(read: @escaping @Sendable () -> Bool?) { self.read = read }
    public func lidClosed() -> Bool? { read() }

    public static let system = Self {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(
            service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue(), CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value as? Bool
    }
}

/// Unlike the frozen XPC `MTPowerState`, a local sample can represent unavailable readings.
public struct PowerSample: Codable, Sendable, Equatable {
    private enum CodingKeys: String, CodingKey { case onAC, batteryPct, lidClosed, sleepDisabled, thermalPressure }
    public let onAC: Bool?
    public let batteryPct: Int?
    public let lidClosed: Bool?
    public let sleepDisabled: Bool?
    public let thermalPressure: String?

    public init(onAC: Bool? = nil, batteryPct: Int? = nil, lidClosed: Bool? = nil,
                sleepDisabled: Bool? = nil, thermalPressure: String? = nil) {
        self.onAC = onAC
        self.batteryPct = batteryPct.flatMap { (0...100).contains($0) ? $0 : nil }
        self.lidClosed = lidClosed
        self.sleepDisabled = sleepDisabled
        self.thermalPressure = thermalPressure.flatMap { $0.isEmpty ? nil : $0 }
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(onAC: try fields.decodeIfPresent(Bool.self, forKey: .onAC),
                  batteryPct: try fields.decodeIfPresent(Int.self, forKey: .batteryPct),
                  lidClosed: try fields.decodeIfPresent(Bool.self, forKey: .lidClosed),
                  sleepDisabled: try fields.decodeIfPresent(Bool.self, forKey: .sleepDisabled),
                  thermalPressure: try fields.decodeIfPresent(String.self, forKey: .thermalPressure))
    }

    public func wireState() throws -> MTPowerState {
        guard let onAC, let batteryPct, let lidClosed, let sleepDisabled, let thermalPressure else {
            throw MTError(code: .dependencyUnavailable, message: "电源状态存在未知字段，不伪造 XPC 读数")
        }
        return MTPowerState(onAC: onAC, batteryPct: batteryPct, lidClosed: lidClosed,
                            sleepDisabled: sleepDisabled, thermalPressure: thermalPressure)
    }

    public static var systemThermalPressure: String? {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: nil
        }
    }
}
