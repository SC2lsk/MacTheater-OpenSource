// SPDX-License-Identifier: GPL-3.0-or-later

import ContractKit
import CoreKit
import Dispatch
import Foundation

/// Runtime façade. All system effects are explicitly injected; constructing it does not start
/// polling, call `pmset`, load a job, or change a setting. A host must wire telemetry samples,
/// event publication and playback/standby consumers explicitly; the T05 gate does not authorize
/// binding the real privileged repair, shutdown or restart operations.
public actor PowerService {
    public enum StandbySource: Sendable { case displayLink, user }

    /// Consumes only confirmed drift keys reported by M14; this type is not a command whitelist.
    /// T06 must supply the real `mt-state verify`/`repair` adapter (not present in T05).
    /// The adapter owns timeouts and readiness; unreadable/unknown state should throw, not look clean.
    public struct ProfileOperations: Sendable {
        let verify: @Sendable () async throws -> [String]
        let repair: @Sendable ([String]) async throws -> Void

        public init(verify: @escaping @Sendable () async throws -> [String],
                    repair: @escaping @Sendable ([String]) async throws -> Void) {
            self.verify = verify
            self.repair = repair
        }
    }

    public struct LowPowerEffects: Sendable {
        let pauseDownloads: @Sendable () throws -> Void
        let flushLogs: @Sendable () throws -> Void
        let scheduleShutdown: @Sendable (Duration) throws -> Void
        let cancelShutdown: @Sendable () throws -> Void

        /// Each hook must be bounded, idempotent and atomic on error. The scheduling hook is
        /// not an immediate shutdown, and cancellation must only cancel this service's request.
        /// No production binding ships here.
        public init(pauseDownloads: @escaping @Sendable () throws -> Void,
                    flushLogs: @escaping @Sendable () throws -> Void,
                    scheduleShutdown: @escaping @Sendable (Duration) throws -> Void,
                    cancelShutdown: @escaping @Sendable () throws -> Void) {
            self.pauseDownloads = pauseDownloads
            self.flushLogs = flushLogs
            self.scheduleShutdown = scheduleShutdown
            self.cancelShutdown = cancelShutdown
        }
    }

    private struct LowPowerIncident {
        var paused = false
        var flushed = false
        var alerted = false
        var scheduled = false
        var degraded = false
    }

    private let config: (any ConfigClient)?
    private let read: @Sendable () async throws -> PowerSample
    private let assertions: AssertionManager
    private let emit: @Sendable (MTEvent) -> Void
    private let profile: ProfileOperations?
    private let lowPower: LowPowerEffects?
    private let reboot: (@Sendable (RebootScheduler.Request) async throws -> Void)?
    private static let lowBatteryThreshold = 15
    private var standby: StandbyController
    private var legacyPlayback: [AssertionManager.Lease] = []
    private var lastKnownAC: Bool?
    private var incident: LowPowerIncident?
    private var verification: Task<[MTCheck], Never>?
    private var monitor: DispatchSourceTimer?
    private var monitorGeneration = UUID()

    public init(config: (any ConfigClient)? = nil,
                read: @escaping @Sendable () async throws -> PowerSample,
                assertions: AssertionManager.Backend,
                standby: StandbyController.Effects,
                emit: @escaping @Sendable (MTEvent) -> Void,
                profile: ProfileOperations? = nil,
                lowPower: LowPowerEffects? = nil,
                reboot: (@Sendable (RebootScheduler.Request) async throws -> Void)? = nil) {
        self.config = config
        self.read = read
        self.assertions = AssertionManager(backend: assertions)
        self.standby = StandbyController(effects: standby)
        self.emit = emit
        self.profile = profile
        self.lowPower = lowPower
        self.reboot = reboot
    }

    deinit { monitor?.cancel() }

    public func samplePowerState() async throws -> PowerSample { try await read() }
    public func currentState() async throws -> MTPowerState { try await samplePowerState().wireState() }

    public func acquirePlayback() throws -> AssertionManager.Lease { try assertions.acquire() }
    public func releasePlayback(_ lease: AssertionManager.Lease) throws { try assertions.release(lease) }

    /// Legacy balanced start/stop adapter. New callers should hold their own explicit lease so a
    /// duplicate stop cannot consume another caller's reference.
    public func setPlaybackActive(_ active: Bool) throws {
        if active { legacyPlayback.append(try acquirePlayback()) }
        else if let lease = legacyPlayback.last {
            try releasePlayback(lease)
            legacyPlayback.removeLast()
        }
    }

    public var isInStandby: Bool { standby.isInStandby }

    /// Only display-link or user requests transition standby; clamshell reads do not.
    public func setStandby(_ on: Bool, source: StandbySource) throws {
        if try standby.setStandby(on, assertions: assertions) {
            emit(MTEvent(topic: "power.standby", payload: .object([
                "on": .bool(on), "source": .string(source == .user ? "user" : "displayLink"),
            ])))
        }
    }

    /// Integrator calls this with ordered AC/battery samples (e.g. from the power source observer).
    /// Unknown readings never initiate/cancel a low-power incident. Confirmed AC recovery asks M14
    /// to verify/repair the appliance target instead of force-applying ad hoc power settings.
    public func observePower(_ sample: PowerSample) async {
        guard let onAC = sample.onAC else { return }
        let wasOnAC = lastKnownAC
        lastKnownAC = onAC
        if onAC {
            if incident?.scheduled == true, let lowPower {
                do {
                    try lowPower.cancelShutdown()
                    incident = nil
                } catch {
                    if wasOnAC != true {
                        emit(Self.alert(.critical, code: "POWER_SHUTDOWN_CANCEL_FAILED", title: "未能取消低电量关机",
                                        detail: "已恢复接电，但关机取消未确认。"))
                    }
                }
            } else {
                incident = nil
            }
            if wasOnAC == false { _ = await verifyApplianceProfile() }
        } else if let batteryPct = sample.batteryPct, batteryPct < Self.lowBatteryThreshold {
            processLowBattery(batteryPct)
        }
    }

    /// Produces checks for the host's frozen `MTHealth` heartbeat. Missing telemetry degrades the
    /// check, not the underlying reading (false and 0 are valid values, never sentinels).
    public static func healthChecks(_ sample: PowerSample) -> [MTCheck] {
        let readings: [(String, String?)] = [
            ("sleepDisabled", sample.sleepDisabled.map { String($0) }),
            ("batteryPct", sample.batteryPct.map { String($0) }),
            ("thermalPressure", sample.thermalPressure),
        ]
        return readings.map { .init(name: "power.\($0.0)", ok: $0.1 != nil, detail: $0.1 ?? "unknown") }
    }

    /// Coalesces explicit, boot, hourly and AC restoration verifications. The injected verifier is
    /// the single authority both before and after repair; command success alone does not clear drift.
    /// The host should route `power.profileRepaired` to its info log and forward `system.alert`.
    public func verifyApplianceProfile() async -> [MTCheck] {
        if let verification { return await verification.value }
        let profile = self.profile
        let emit = self.emit
        let task = Task { await Self.checkProfile(profile, emit: emit) }
        verification = task
        let checks = await task.value
        verification = nil
        return checks
    }

    static func profileMonitoringInterval(config: (any ConfigClient)?) throws -> DispatchTimeInterval {
        let key = "m14.state.driftCheckMinutes"
        guard let config else { return .seconds(3600) }
        let minutes: Int
        do { minutes = try config.value(key, as: Int.self) }
        catch let error as MTError where error.knownCode == .configKeyMissing { return .seconds(3600) }
        guard (1...1440).contains(minutes) else {
            throw MTError(code: .badRequest, message: "m14.state.driftCheckMinutes 必须为 1 至 1440 分钟")
        }
        return .seconds(minutes * 60)
    }

    /// Resolve the M14-owned cadence at startup, without writing its configuration.
    public func startProfileMonitoring() throws {
        try startProfileMonitoring(every: Self.profileMonitoringInterval(config: config))
    }

    /// Verify immediately on startup, then periodically. Missed ticks are coalesced.
    /// Stop does not interrupt an in-flight M14 operation; its transport owns that boundary.
    public func startProfileMonitoring(every interval: DispatchTimeInterval) throws {
        let value: Int
        switch interval {
        case .seconds(let n), .milliseconds(let n), .microseconds(let n), .nanoseconds(let n): value = n
        case .never: value = 0
        @unknown default: value = 0
        }
        guard value > 0 else { throw MTError(code: .badRequest, message: "校验周期必须为有限正数") }
        guard monitor == nil else { return }
        let generation = UUID()
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        let (ticks, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        timer.setCancelHandler { continuation.finish() }
        timer.setEventHandler { continuation.yield(()) }
        timer.schedule(deadline: .now(), repeating: interval)
        monitorGeneration = generation
        monitor = timer
        Task { [weak self] in
            for await _ in ticks {
                guard let self else { return }
                await self.onProfileTick(generation)
            }
        }
        timer.resume()
    }

    public func stopProfileMonitoring() {
        monitor?.cancel()
        monitor = nil
        monitorGeneration = UUID()
    }

    private func onProfileTick(_ generation: UUID) async {
        guard monitorGeneration == generation else { return }
        _ = await verifyApplianceProfile()
    }

    public func weeklyRebootPlan() throws -> RebootScheduler.WeeklyPlan? {
        guard let config else { return nil }
        let value: String
        do { value = try config.value("m01.power.weeklyReboot", as: String.self) }
        catch let error as MTError where error.knownCode == .configKeyMissing { return nil }
        return try RebootScheduler.weeklyPlan(value)
    }

    public func scheduleReboot(at date: Date?, now: Date = Date()) async throws {
        let request = try RebootScheduler.request(at: date, now: now)
        guard let reboot else { throw MTError(code: .dependencyUnavailable, message: "重启计划后端尚未接入") }
        try await reboot(request)
    }

    private func processLowBattery(_ pct: Int) {
        var state = incident ?? LowPowerIncident()
        defer { incident = state }
        guard !state.scheduled else { return }
        do {
            guard let lowPower else {
                throw MTError(code: .dependencyUnavailable, message: "低电量关机后端尚未接入")
            }
            if !state.paused { try lowPower.pauseDownloads(); state.paused = true }
            if !state.flushed { try lowPower.flushLogs(); state.flushed = true }
            if !state.alerted {
                emit(Self.alert(.critical, code: "POWER_LOW_BATTERY", title: "电池电量过低",
                                detail: "未接电，电量 \(pct)%，正在请求 1 分钟后关机。"))
                state.alerted = true
            }
            try lowPower.scheduleShutdown(.seconds(60))
            state.scheduled = true
        } catch {
            guard !state.degraded else { return }
            emit(Self.alert(.critical, code: "POWER_LOW_BATTERY_DEGRADED", title: "低电量保护未完成",
                            detail: "未接电，电量 \(pct)%，关机计划未确认；请检查供电。"))
            state.degraded = true
        }
    }

    private static func checkProfile(_ profile: ProfileOperations?, emit: @Sendable (MTEvent) -> Void)
        async -> [MTCheck] {
        let name = "power.applianceProfile"
        guard let profile else {
            return [.init(name: name, ok: false, detail: "M14 verify/repair 尚未接入")]
        }
        let drift: [String]
        do { drift = powerKeys(try await profile.verify()) }
        catch {
            emit(alert(.warn, code: "POWER_VERIFY_UNAVAILABLE", title: "无法校验电源交付态", detail: "M14 verify 失败"))
            return [.init(name: name, ok: false, detail: "M14 verify 失败")]
        }
        guard !drift.isEmpty else { return [.init(name: name, ok: true)] }
        emit(alert(.warn, code: "POWER_PROFILE_DRIFT", title: "检测到电源交付态漂移",
                   detail: drift.joined(separator: ", ")))
        do {
            try await profile.repair(drift)
            let remaining = powerKeys(try await profile.verify())
            if remaining.isEmpty {
                // Use the event sink for both alerts and logging so tests never touch an actual log.
                emit(MTEvent(topic: "power.profileRepaired", payload: .object(["keys": .array(drift.map(MTJSON.string))])))
                return [.init(name: name, ok: true)]
            }
            emit(alert(.critical, code: "POWER_REPAIR_FAILED", title: "电源交付态修复后仍有漂移",
                       detail: remaining.joined(separator: ", ")))
            return [.init(name: name, ok: false, detail: remaining.joined(separator: ", "))]
        } catch {
            emit(alert(.critical, code: "POWER_REPAIR_FAILED", title: "无法确认电源交付态已恢复",
                       detail: "M14 repair 或修复后复查失败"))
            return [.init(name: name, ok: false, detail: "M14 repair 或修复后复查失败")]
        }
    }

    private static func powerKeys(_ keys: [String]) -> [String] {
        Set(keys.filter { $0.hasPrefix("power.") && $0.count > "power.".count }).sorted()
    }

    private static func alert(_ severity: MTAlertSeverity, code: String, title: String, detail: String) -> MTEvent {
        let now = Date()
        return MTEvent(topic: MTEventTopic.systemAlert, ts: now, payload: .object([
            "id": .string(UUID().uuidString), "severity": .string(severity.rawValue), "code": .string(code),
            "title": .string(title), "detail": .string(detail), "surface": .string("toast"),
            "actions": .array([]), "dedupeKey": .string(code), "ttlSec": .number(15),
            "createdAt": .string(MTISO8601.string(from: now)),
        ]))
    }
}
