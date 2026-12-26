// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: Capture.swift · 责任: 只读状态采集（单键失败不中断整批）

import ContractKit
import CoreAudio
import CoreFoundation
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import IOKit

/// 一次采集的结果。
public struct StateCaptureResult: Sendable {
    /// 键名到记录的映射。
    public let values: [String: MTStateRecord]
    /// 采集耗时与规模。
    public let metrics: MTStateMetrics
    /// 主机指纹。
    public let host: MTHostFingerprint

    public init(values: [String: MTStateRecord], metrics: MTStateMetrics, host: MTHostFingerprint) {
        self.values = values
        self.metrics = metrics
        self.host = host
    }
}

/// 只读采集器。不写系统设置，不读取 C 类内容。
///
/// 并发：值类型，可安全跨任务传递；每次 `capture` 自建探针，不共享可变状态。
public struct StateCapture: Sendable {
    public init() {}

    /// 采集注册表中的全部键。
    ///
    /// - Parameter keys: 要采集的键，默认注册表全集；动态键模板按在线显示器展开。
    /// - Returns: 值、耗时与主机指纹。
    /// - Note: 单键失败记 `skipped`，不抛错、不中断整批。
    public func capture(keys: [MTStateKey] = MTStateRegistry.all) -> StateCaptureResult {
        let started = DispatchTime.now().uptimeNanoseconds
        let probe = SystemProbe()
        var values: [String: MTStateRecord] = [:]

        for key in keys {
            if key.dynamicPrefix != nil {
                if key.name == "display.mode.<displayId>" {
                    let records = probe.displayModeRecords(template: key)
                    if records.isEmpty {
                        values[key.name] = MTStateRecord(
                            type: key.type, value: nil, stateClass: key.`class`, source: key.source,
                            status: .skipped, reason: "无在线显示器")
                    } else {
                        for (name, record) in records { values[name] = record }
                    }
                }
                continue
            }
            values[key.name] = record(for: key, probe: probe)
        }

        let elapsed = Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
        let skipped = values.values.filter { $0.status == .skipped }.count
        let unsupported = values.values.filter { $0.status == .unsupported }.count
        let metrics = MTStateMetrics(
            captureMs: elapsed, keys: values.count, skipped: skipped, unsupported: unsupported)
        return StateCaptureResult(values: values, metrics: metrics, host: probe.host)
    }

    private func record(for key: MTStateKey, probe: SystemProbe) -> MTStateRecord {
        if key.`class` == .c {
            return MTStateRecord(
                type: .unsupported, value: nil, stateClass: .c, source: key.source,
                status: .unsupported, reason: key.reason)
        }
        if key.name == "our.footprint" {
            return MTStateRecord(
                type: .object, value: probe.footprint(), stateClass: .d, source: key.source, status: .ok)
        }
        if probe.isUnavailable(for: key.name) {
            return MTStateRecord(
                type: key.type, value: nil, stateClass: key.`class`, source: key.source,
                status: .skipped, reason: "数据源不可读")
        }
        guard let value = probe.value(for: key.name) else {
            return MTStateRecord(
                type: key.type, value: nil, stateClass: key.`class`, source: key.source, status: .unset)
        }
        return MTStateRecord(
            type: key.type, value: value, stateClass: key.`class`, source: key.source, status: .ok)
    }
}

/// 一次性读取所有数据源，避免 34 次子进程调用。
private enum SleepDisablePreference {
    case unset
    case value(Bool)
    case unavailable
}

private struct SystemProbe {
    let host: MTHostFingerprint
    let sleepDisabledPreference: SleepDisablePreference
    let pmset: [String: String]
    let pmsetAvailable: Bool
    let dock: [String: Any]?
    let windowManager: [String: Any]?
    let loginWindow: [String: Any]?
    let screensaver: [String: Any]?
    let softwareUpdate: [String: Any]?
    let screenLock: (enabled: Bool, delaySeconds: Int)?
    let spotlight: Bool?
    let displayModes: [(id: CGDirectDisplayID, mode: Int64)]
    let mirrored: Bool?
    let audio: AudioProbe

    init() {
        host = Self.makeHostFingerprint()
        sleepDisabledPreference = Self.readSleepDisabledPreference()
        let power = Self.readPMSet()
        pmset = power.values
        pmsetAvailable = power.available
        dock = Self.readPlist(Self.homePreferences("com.apple.dock.plist"))
        windowManager = Self.readPlist(Self.homePreferences("com.apple.WindowManager.plist"))
        loginWindow = Self.readPlist(
            URL(fileURLWithPath: "/Library/Preferences/com.apple.loginwindow.plist"))
        screensaver = Self.readPlist(Self.homePreferences("com.apple.screensaver.plist"))
        softwareUpdate = Self.readPlist(
            URL(fileURLWithPath: "/Library/Preferences/com.apple.SoftwareUpdate.plist"))
        screenLock = Self.readScreenLock()
        spotlight = Self.readSpotlight()
        let displays = Self.readDisplays()
        displayModes = displays.modes
        mirrored = displays.mirrored
        audio = Self.readAudio()
    }

    func value(for name: String) -> MTStateValue? {
        switch name {
        case "power.disablesleep":
            switch sleepDisabledPreference {
            case .value(let value): return .bool(value)
            case .unset, .unavailable: return nil
            }
        case "power.sleep":
            return pmsetInt("sleep")
        case "power.displaysleep":
            return pmsetInt("displaysleep")
        case "power.disksleep":
            return pmsetInt("disksleep")
        case "power.autorestart":
            return pmsetBool("autorestart")
        case "power.powernap":
            return pmsetBool("powernap")
        case "power.lidwake":
            return pmsetBool("lidwake")
        case "login.autoLoginUser":
            guard let loginWindow else { return nil }
            return Self.stateValue(loginWindow["autoLoginUser"])
        case "login.kcpasswordPresent":
            return .bool(FileManager.default.fileExists(atPath: "/etc/kcpassword"))
        case "login.askForPassword":
            guard let screenLock else { return nil }
            return .bool(screenLock.enabled)
        case "login.askForPasswordDelay":
            guard let screenLock else { return nil }
            return .int(Int64(screenLock.delaySeconds))
        case "login.screensaverIdleTime":
            guard let screensaver else { return nil }
            return Self.stateValue(screensaver["idleTime"])
        case "dock.autohide":
            guard let dock else { return nil }
            return Self.stateValue(dock["autohide"])
        case "dock.tilesize":
            guard let dock else { return nil }
            return Self.stateValue(dock["tilesize"])
        case "dock.showRecents":
            guard let dock else { return nil }
            return Self.stateValue(dock["show-recents"])
        case "dock.hotCorners":
            guard let dock else { return nil }
            var corners: [String: MTStateValue] = [:]
            let mapping = [
                ("tl", "wvous-tl-corner"), ("tr", "wvous-tr-corner"),
                ("bl", "wvous-bl-corner"), ("br", "wvous-br-corner"),
            ]
            for (label, plistKey) in mapping {
                if let number = Self.intValue(dock[plistKey]) { corners[label] = .int(number) }
            }
            return corners.isEmpty ? nil : .object(corners)
        case "wm.stageManager":
            guard let windowManager else { return nil }
            for candidate in ["StageManager", "GloballyEnabled"] {
                if let value = windowManager[candidate] { return Self.stateValue(value) }
            }
            return nil
        case "spotlight.indexing":
            guard let spotlight else { return nil }
            return .bool(spotlight)
        case "swupdate":
            guard let softwareUpdate else { return nil }
            var object: [String: MTStateValue] = [:]
            let mapping = [
                ("autoCheck", "AutomaticCheckEnabled"),
                ("autoDownload", "AutomaticDownload"),
                ("criticalInstall", "CriticalUpdateInstall"),
                ("autoInstallMacOS", "AutomaticallyInstallMacOSUpdates"),
            ]
            for (label, plistKey) in mapping {
                if let value = softwareUpdate[plistKey], let flag = Self.boolValue(value) {
                    object[label] = .bool(flag)
                }
            }
            return object.isEmpty ? nil : .object(object)
        case "display.mirror":
            guard let mirrored else { return nil }
            return .bool(mirrored)
        case "audio.defaultDevice":
            guard let uid = audio.deviceUID else { return nil }
            return .string(uid)
        case "audio.volume":
            guard let volume = audio.volume else { return nil }
            return .int(Int64(volume))
        case "audio.mute":
            guard let mute = audio.mute else { return nil }
            return .bool(mute)
        case "notify.banners":
            guard let hash = Self.hashFile(Self.homePreferences("com.apple.ncprefs.plist")) else { return nil }
            return .string(hash)
        case "focus.dnd":
            for url in Self.focusCandidates() {
                if let hash = Self.hashFile(url) { return .string(hash) }
            }
            return nil
        default:
            return nil
        }
    }

    /// 判断该键的数据源是否不可读。不可读记 `skipped`；数据源可读但键不存在记 `unset`。
    func isUnavailable(for name: String) -> Bool {
        switch name {
        case "power.disablesleep":
            if case .unavailable = sleepDisabledPreference { return true }
            return false
        case "power.sleep", "power.displaysleep", "power.disksleep",
            "power.autorestart", "power.powernap", "power.lidwake":
            return !pmsetAvailable
        case "login.autoLoginUser":
            return loginWindow == nil
        case "login.askForPassword", "login.askForPasswordDelay":
            return screenLock == nil
        case "login.screensaverIdleTime":
            return screensaver == nil
        case "dock.autohide", "dock.tilesize", "dock.showRecents", "dock.hotCorners":
            return dock == nil
        case "wm.stageManager":
            return windowManager == nil
        case "spotlight.indexing":
            return spotlight == nil
        case "swupdate":
            return softwareUpdate == nil
        case "display.mirror":
            return mirrored == nil
        case "audio.defaultDevice":
            return audio.deviceUID == nil
        case "audio.volume":
            return audio.deviceUID == nil || audio.volume == nil
        case "audio.mute":
            return audio.deviceUID == nil || audio.mute == nil
        case "notify.banners":
            return !Self.isReadable(Self.homePreferences("com.apple.ncprefs.plist"))
        case "focus.dnd":
            let candidates = Self.focusCandidates()
            return !candidates.contains { Self.isReadable($0) }
        default:
            return false
        }
    }

    func displayModeRecords(template: MTStateKey) -> [(String, MTStateRecord)] {
        displayModes.map { display in
            let name = "display.mode.\(display.id)"
            let record = MTStateRecord(
                type: .int, value: .int(display.mode), stateClass: template.`class`, source: template.source,
                status: .ok)
            return (name, record)
        }
    }

    func footprint() -> MTStateValue {
        let manager = FileManager.default
        let agents = Self.count(in: manager.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents"))
        let daemons = Self.count(in: URL(fileURLWithPath: "/Library/LaunchDaemons"))
        let statePaths = MTStatePaths()
        let stateDir = manager.fileExists(atPath: statePaths.root.path)
        // 不记录快照数量：它随每次采集变化，会让 S0/P1-A 无法复现同一 digest。
        return .object([
            "launchAgents": .int(Int64(agents)),
            "launchDaemons": .int(Int64(daemons)),
            "stateDir": .bool(stateDir),
        ])
    }

    private func pmsetInt(_ key: String) -> MTStateValue? {
        guard pmsetAvailable else { return nil }
        for section in ["AC Power", "Battery Power"] {
            if let raw = pmset["\(section).\(key)"], let number = Self.firstInt(raw) {
                return .int(number)
            }
        }
        return nil
    }

    private func pmsetBool(_ key: String) -> MTStateValue? {
        guard pmsetAvailable else { return nil }
        for section in ["AC Power", "Battery Power"] {
            if let raw = pmset["\(section).\(key)"], let number = Self.firstInt(raw) {
                return .bool(number != 0)
            }
        }
        return nil
    }

    private static func firstInt(_ text: String) -> Int64? {
        for token in text.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            if let number = Int64(token) { return number }
        }
        return nil
    }

    private static func homePreferences(_ name: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/" + name)
    }

    private static func readPlist(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        else { return nil }
        return object as? [String: Any]
    }

    private static func stateValue(_ any: Any?) -> MTStateValue? {
        guard let any else { return nil }
        if let number = any as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .bool(number.boolValue) }
            if CFNumberIsFloatType(number) {
                let value = number.doubleValue
                if value.rounded() == value { return .int(number.int64Value) }
                return .string(String(value))
            }
            return .int(number.int64Value)
        }
        if let string = any as? String { return .string(string) }
        if let array = any as? [Any] {
            return .array(array.compactMap { stateValue($0) })
        }
        if let dictionary = any as? [String: Any] {
            var object: [String: MTStateValue] = [:]
            for (key, value) in dictionary {
                if let converted = stateValue(value) { object[key] = converted }
            }
            return .object(object)
        }
        return nil
    }

    private static func intValue(_ any: Any?) -> Int64? {
        guard let any else { return nil }
        if let number = any as? NSNumber { return number.int64Value }
        if let string = any as? String { return Int64(string) }
        return nil
    }

    private static func boolValue(_ any: Any?) -> Bool? {
        guard let any else { return nil }
        if let number = any as? NSNumber { return number.boolValue }
        if let string = any as? String {
            if string == "1" || string == "true" { return true }
            if string == "0" || string == "false" { return false }
        }
        return nil
    }

    private static func count(in directory: URL) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix("com.mactheater.") }.count
    }

    private static func focusCandidates() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent("Library/DoNotDisturb/DB/ModeConfigurations.json"),
            home.appendingPathComponent("Library/DoNotDisturb/DB/Assertions.json"),
        ]
    }

    private static func isReadable(_ url: URL) -> Bool {
        FileManager.default.isReadableFile(atPath: url.path)
    }

    private static func hashFile(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let hash = SHA256.hash(data: data)
        return "sha256:" + hash.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 主机指纹

    private static func makeHostFingerprint() -> MTHostFingerprint {
        let modelId = sysctlString("hw.model") ?? "unknown"
        let cpu = sysctlString("machdep.cpu.brand_string") ?? "unknown"
        let systemVersion = readSystemVersion()
        let serial = platformSerialNumber() ?? ProcessInfo.processInfo.hostName
        let hash = SHA256.hash(data: Data(serial.utf8))
        let serialHash = "sha256:" + hash.map { String(format: "%02x", $0) }.joined()
        return MTHostFingerprint(
            model: modelId, modelId: modelId, macOS: systemVersion, serialHash: serialHash, cpu: cpu)
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func readSystemVersion() -> String {
        let url = URL(fileURLWithPath: "/System/Library/CoreServices/SystemVersion.plist")
        guard let values = readPlist(url) else { return "unknown" }
        let version = values["ProductVersion"] as? String ?? "unknown"
        let build = values["ProductBuildVersion"] as? String
        if let build { return "\(version) (\(build))" }
        return version
    }

    private static func platformSerialNumber() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard
            let property = IORegistryEntryCreateCFProperty(
                service, kIOPlatformSerialNumberKey as CFString, kCFAllocatorDefault, 0)
        else { return nil }
        return property.takeRetainedValue() as? String
    }

    // MARK: - pmset / mdutil / sysadminctl

    private static func readSleepDisabledPreference() -> SleepDisablePreference {
        let url = URL(fileURLWithPath: "/Library/Preferences/com.apple.PowerManagement.plist")
        guard FileManager.default.isReadableFile(atPath: url.path), let plist = readPlist(url) else {
            return .unavailable
        }
        guard let settings = plist["SystemPowerSettings"] else { return .unset }
        guard let dictionary = settings as? [String: Any] else { return .unavailable }
        guard let raw = dictionary["SleepDisabled"] else { return .unset }
        guard let number = raw as? NSNumber else { return .unavailable }
        return .value(number.boolValue)
    }

    private static func readPMSet() -> (values: [String: String], available: Bool) {
        var values: [String: String] = [:]
        guard let custom = Command.run("/usr/bin/pmset", ["-g", "custom"]) else {
            return (values, false)
        }
        var section = ""
        for line in custom.output.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasSuffix(":") {
                section = String(trimmed.dropLast())
                continue
            }
            let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2 else { continue }
            values["\(section).\(parts[0])"] = parts.dropFirst().joined(separator: " ")
        }
        if let general = Command.run("/usr/bin/pmset", ["-g"]) {
            for line in general.output.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if parts.count >= 2, parts[0] == "SleepDisabled" {
                    values["SleepDisabled"] = String(parts[1])
                }
            }
        }
        return (values, true)
    }

    private static func readSpotlight() -> Bool? {
        guard let result = Command.run("/usr/bin/mdutil", ["-s", "/"]) else { return nil }
        let output = result.output.lowercased()
        if output.contains("indexing and searching disabled") { return false }
        if output.contains("indexing disabled") { return false }
        if output.contains("indexing enabled") { return true }
        return nil
    }

    private static func readScreenLock() -> (enabled: Bool, delaySeconds: Int)? {
        guard let result = Command.run("/usr/sbin/sysadminctl", ["-screenLock", "status"]) else {
            return nil
        }
        guard let range = result.output.range(of: "screenLock delay is ") else { return nil }
        let value = result.output[range.upperBound...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if value.hasPrefix("immediate") { return (true, 0) }
        if value.hasPrefix("off") { return (false, 0) }
        let parts = value.split(whereSeparator: { $0 == " " })
        guard let number = Int(parts.first ?? "") else { return nil }
        if value.contains("second") { return (true, number) }
        return (true, number * 60)
    }

    // MARK: - 显示

    private static func readDisplays() -> (modes: [(id: CGDirectDisplayID, mode: Int64)], mirrored: Bool?) {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        guard count > 0 else { return ([], nil) }
        var identifiers = [CGDirectDisplayID](repeating: 0, count: Int(count))
        identifiers.withUnsafeMutableBufferPointer { buffer in
            _ = CGGetOnlineDisplayList(count, buffer.baseAddress, &count)
        }
        var modes: [(id: CGDirectDisplayID, mode: Int64)] = []
        var mirrored = false
        for identifier in identifiers.prefix(Int(count)) {
            if CGDisplayIsInMirrorSet(identifier) != 0 { mirrored = true }
            if let mode = CGDisplayCopyDisplayMode(identifier) {
                modes.append((identifier, Int64(mode.ioDisplayModeID)))
            }
        }
        return (modes, mirrored)
    }

    // MARK: - 音频

    struct AudioProbe {
        let deviceUID: String?
        let volume: Int?
        let mute: Bool?
    }

    private static func readAudio() -> AudioProbe {
        guard let device = defaultOutputDevice() else { return AudioProbe(deviceUID: nil, volume: nil, mute: nil) }
        return AudioProbe(
            deviceUID: deviceUID(device),
            volume: deviceVolume(device).map { Int((($0 * 100).rounded()).clamped(to: 0...100)) },
            mute: deviceMute(device))
    }

    private static func defaultOutputDevice() -> AudioDeviceID? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr, device != 0 else { return nil }
        return device
    }

    private static func deviceUID(_ device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var uid = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, pointer)
        }
        guard status == noErr else { return nil }
        return uid as String
    }

    private static func deviceVolume(_ device: AudioDeviceID) -> Float32? {
        var values: [Float32] = []
        for element in [kAudioObjectPropertyElementMain, 1, 2] as [AudioObjectPropertyElement] {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element)
            guard AudioObjectHasProperty(device, &address) else { continue }
            var volume: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &volume) == noErr {
                values.append(volume)
            }
        }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Float32(values.count)
    }

    private static func deviceMute(_ device: AudioDeviceID) -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var mute: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &mute)
        guard status == noErr else { return nil }
        return mute != 0
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

/// 受控子进程封装：固定可执行路径、参数数组，不经过 shell。
private enum Command {
    struct Result {
        let status: Int32
        let output: String
    }

    static func run(_ path: String, _ arguments: [String]) -> Result? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            return nil
        }
        process.waitUntilExit()
        let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errorData = stderr.fileHandleForReading.readDataToEndOfFile()
        let text = String(decoding: outputData + errorData, as: UTF8.self)
        return Result(status: process.terminationStatus, output: text)
    }
}
