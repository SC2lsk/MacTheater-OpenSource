// SPDX-License-Identifier: GPL-3.0-or-later
import AudioToolbox
import CoreAudio
import CoreKit
import Foundation
import M03Audio
import M07Player
import M14Ops

/// Mac 主屏静音。硬件按 UID 重解析设备并保存实际声道原值；软件只作用于当前 mpv 会话。
/// 磁盘快照只用于崩溃/退出恢复，不代表当前会话静音；播放状态变化绝不会解除当前静音。
///
/// 恢复语义：任何未完成的硬件/软件快照在恢复成功前都保留（内存与磁盘），可被
/// `restoreInterruptedSnapshot`（窗口创建/播放开始/设备变化/显式解除）、`reconcile`、
/// `setMuted(false)` 或退出清理重试；恢复成功才清快照。旧设备不可恢复时其原值快照移入
/// `pendingHardware` 保留（不丢弃），仍按既有产品语义静音新默认设备。
@MainActor final class CinemaRemoteMute {
    private struct SavedChannel: Codable, Sendable {
        // Legacy snapshots stored an unstable AudioDeviceID. New snapshots leave it nil and
        // resolve SavedHardware.uid on every write.
        let device: AudioDeviceID?
        let control: UInt32, element: AudioObjectPropertyElement, value: Float32
    }
    private struct SavedHardware: Codable, Sendable { let uid: String, channels: [SavedChannel] }
    private struct SavedSoftware: Codable, Sendable { let uid: String, level: Double }
    private struct Snapshot: Codable, Sendable {
        var hardware: SavedHardware?
        var software: SavedSoftware?
        // Original levels for outputs muted earlier that could not be restored yet (e.g. the
        // output disappeared while muted). Optional so legacy snapshots still decode.
        var pendingHardware: [SavedHardware]?
    }

    /// 设备定位注入点；生产默认走真实 CoreAudio。隔离探针可注入以模拟设备暂不可用/重新出现
    /// 或强制软件回退，而无需改动机器音频路由；默认值即生产行为。
    typealias DeviceUIDResolver = @MainActor () throws -> String
    typealias DeviceIDResolver = @MainActor (String) throws -> AudioDeviceID

    private let source = CoreAudioOutputSource()
    private let fileURL: URL
    private let resolveDeviceUID: DeviceUIDResolver
    private let resolveDeviceID: DeviceIDResolver
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var saved: SavedHardware?
    private var pendingHardware: [SavedHardware] = []
    private var software: SavedSoftware?
    private var recovering = false
    private(set) var muted = false

    /// 仍有崩溃/退出遗留、旧设备或软件快照未恢复完成（只读）。
    var recoveryPending: Bool { recovering || !pendingHardware.isEmpty || (!muted && (saved != nil || software != nil)) }
    /// `recoveryPending` 的别名（只读）。
    var isRecovering: Bool { recoveryPending }

    init(fileURL: URL? = nil,
         deviceUIDResolver: DeviceUIDResolver? = nil,
         deviceIDResolver: DeviceIDResolver? = nil) {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MacTheater/remote", isDirectory: true)
        self.fileURL = fileURL ?? root.appendingPathComponent("mute-state.json")
        self.resolveDeviceUID = deviceUIDResolver ?? { try Self.currentDefaultOutputUID() }
        self.resolveDeviceID = deviceIDResolver ?? { try Self.translateUIDToDevice($0) }
        do {
            let data = try Data(contentsOf: self.fileURL)
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
            saved = snapshot.hardware; software = snapshot.software
            pendingHardware = snapshot.pendingHardware ?? []
            recovering = saved != nil || software != nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // Normal first launch.
        } catch {
            quarantineDamagedSnapshot(error)
        }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let outputListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                if self.muted { try? await self.reconcile() }
                else if self.recoveryPending { _ = await self.restoreInterruptedSnapshot() }
            }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, outputListener) == noErr {
            self.outputListener = outputListener
        }
        // 设备列表变化（蓝牙/USB/HDMI 出现或消失）时重试未完成的恢复；无待恢复快照时直接返回。
        address.mSelector = kAudioHardwarePropertyDevices
        let deviceListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.recoveryPending else { return }
                _ = await self.restoreInterruptedSnapshot()
            }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, deviceListener) == noErr {
            self.deviceListener = deviceListener
        }
    }

    func close() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        if let outputListener {
            _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, outputListener)
            self.outputListener = nil
        }
        address.mSelector = kAudioHardwarePropertyDevices
        if let deviceListener {
            _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, deviceListener)
            self.deviceListener = nil
        }
    }

    /// 启动/窗口创建/播放开始/设备变化/显式解除时调用，重试所有未恢复快照。
    /// 硬件恢复失败时保留快照与可重试状态并返回 false；软件旧会话快照沿用既有语义丢弃。
    @discardableResult func restoreInterruptedSnapshot() async -> Bool {
        let needsHardware = !muted && saved != nil
        let needsSoftware = !muted && software != nil
        guard recovering || needsHardware || needsSoftware || !pendingHardware.isEmpty else { return true }
        var complete = true
        if needsHardware, let hardware = saved {
            do {
                try restore(hardware)
                saved = nil
                muted = false
            } catch {
                MTLog.warn("remote.mute.recover_failed", ["reason": error.localizedDescription])
                complete = false
                // Keep the snapshot and recovery state for device appearance / playback / unmute retry.
            }
        }
        if !muted, software != nil, saved == nil {
            do {
                try await restoreSoftware()
                muted = false
            } catch {
                // The old player no longer exists after restart. Its remembered volume was never
                // changed, so discard the stale software snapshot instead of blocking new input.
                MTLog.warn("remote.mute.software_recover_discarded", ["reason": error.localizedDescription])
                software = nil
            }
        }
        if !pendingHardware.isEmpty, !retryPendingHardware() { complete = false }
        if !muted, saved == nil, software == nil { recovering = false }
        syncSnapshot()
        return complete
    }

    /// 所有成功路径都返回 true。同态请求也会重新确认真实输出；恢复未完成时如实报错，不把失败当成成功。
    @discardableResult func setMuted(_ value: Bool) async throws -> Bool {
        if value {
            if muted { try await reconcile(); return true }
            _ = await restoreInterruptedSnapshot()
            if try muteHardware() {
                muted = true
                recovering = false
                return true
            }
            do {
                try await muteSoftware()
                try persist()
            } catch {
                // Software write happens before persistence; roll it back if the snapshot cannot save.
                await rollbackSoftwareAfterPersistFailure()
                throw error
            }
            muted = true
            recovering = false
            return true
        }
        if muted {
            let complete = try await unmute()
            if !complete { throw CinemaVolumeError.stale }
            return true
        }
        if recoveryPending {
            let complete = await restoreInterruptedSnapshot()
            if !complete { throw CinemaVolumeError.stale }
        }
        return true
    }

    /// 正常退出：硬件恢复原值；软件原值属于已结束播放器会话，直接丢弃快照，不改用户记住的音量。
    /// 硬件恢复失败（当前设备或旧设备 pending）时保留硬件快照，供下次启动/设备出现时重试；成功才清。
    func restoreHardwareIfNeeded() {
        software = nil
        muted = false
        var hardwareComplete = true
        if let hardware = saved {
            do {
                try restore(hardware)
                saved = nil
            } catch {
                MTLog.warn("remote.mute.exit_recover_failed", ["reason": error.localizedDescription])
                hardwareComplete = false
            }
        }
        if !pendingHardware.isEmpty, !retryPendingHardware() {
            hardwareComplete = false
            MTLog.warn("remote.mute.exit_recover_failed", ["reason": "pending:\(pendingHardware.count)"])
        }
        recovering = !hardwareComplete || saved != nil
        syncSnapshot()
    }

    /// 输出变化时先恢复旧设备，再静音新设备。旧设备暂不可用时保留原值快照（移入 pending），
    /// 仍按既有产品语义静音新默认设备；旧设备重新出现、下次播放或解除时再恢复。
    func reconcile() async throws {
        guard muted else { return }
        let currentUID = try? source.snapshot().defaultDeviceId
        if !pendingHardware.isEmpty {
            let before = pendingHardware.count
            _ = retryPendingHardware()
            if pendingHardware.count != before { syncSnapshot() }
        }
        if let hardware = saved {
            if hardware.uid == currentUID {
                for channel in hardware.channels { try write(channel, uid: hardware.uid, value: 0) }
                return
            }
            do {
                try restore(hardware)
                saved = nil
            } catch {
                MTLog.warn("remote.mute.old_device_unavailable", ["uid": hardware.uid, "reason": error.localizedDescription])
                pendingHardware.append(hardware)
                saved = nil
            }
        } else if let software {
            if software.uid == currentUID {
                try await enforceSoftwareMute(software)
                return
            }
            self.software = nil
        }
        if try muteHardware() { return }
        do {
            try await muteSoftware()
            try persist()
        } catch {
            await rollbackSoftwareAfterPersistFailure()
            throw error
        }
    }

    private func muteHardware() throws -> Bool {
        guard let (uid, channels) = try? hardwareChannels(), !channels.isEmpty else { return false }
        let previousSaved = saved, previousPending = pendingHardware, previousSoftware = software
        // An unresolved earlier hardware snapshot (interrupted recovery or unavailable old device)
        // must not be overwritten: keep its original levels as pending.
        if let previousSaved { pendingHardware.append(previousSaved) }
        saved = .init(uid: uid, channels: channels)
        software = nil
        do {
            try persist()
        } catch {
            saved = previousSaved; pendingHardware = previousPending; software = previousSoftware
            syncSnapshot()
            throw error
        }
        do {
            for channel in channels { try write(channel, uid: uid, value: 0) }
            return true
        } catch {
            for channel in channels { try? write(channel, uid: uid, value: channel.value) }
            saved = previousSaved; pendingHardware = previousPending; software = previousSoftware
            syncSnapshot()
            throw error
        }
    }

    private func muteSoftware() async throws {
        guard let uid = try? source.snapshot().defaultDeviceId,
              let player = CinemaAppAudio.currentPlayer else { throw CinemaVolumeError.unsupported }
        let raw = await player.audioReadback(forDevice: uid)
        guard let text = raw["volume"], let percent = Double(text),
              percent.isFinite, (0...100).contains(percent) else { throw CinemaVolumeError.unconfirmed }
        let level = percent / 100
        try await player.applyCinemaSettings(deviceID: uid, volume: 0, delayMs: nil)
        let confirmed = await player.audioReadback(forDevice: uid)["volume"].flatMap(Double.init)
        guard let confirmed, abs(confirmed) < 0.001 else { throw CinemaVolumeError.unconfirmed }
        // Falling back to software must not drop an unresolved hardware snapshot.
        if let previous = saved { pendingHardware.append(previous); saved = nil }
        software = .init(uid: uid, level: level)
    }

    private func enforceSoftwareMute(_ snapshot: SavedSoftware) async throws {
        guard snapshot.uid == (try? source.snapshot().defaultDeviceId),
              let player = CinemaAppAudio.currentPlayer else { throw CinemaVolumeError.stale }
        try await player.applyCinemaSettings(deviceID: snapshot.uid, volume: 0, delayMs: nil)
        let confirmed = await player.audioReadback(forDevice: snapshot.uid)["volume"].flatMap(Double.init)
        guard let confirmed, abs(confirmed) < 0.001 else { throw CinemaVolumeError.unconfirmed }
    }

    /// 解除当前会话静音并重试全部待恢复快照；只有全部恢复完成才返回 true。
    /// 当前输出恢复成功但旧设备原值仍不可恢复时：`muted=false`、旧快照保留、返回 false。
    private func unmute() async throws -> Bool {
        var complete = true
        if let hardware = saved {
            do {
                try restore(hardware)
                saved = nil
            } catch {
                // If the muted output disappeared, keep its original levels as pending so they are
                // written back when it reappears. A present device with a transient write failure
                // keeps the active mute state and surfaces the error.
                if (try? deviceID(forUID: hardware.uid)) == nil {
                    pendingHardware.append(hardware)
                    saved = nil
                    complete = false
                } else {
                    throw error
                }
            }
        }
        if software != nil { try await restoreSoftware() }
        if !pendingHardware.isEmpty, !retryPendingHardware() { complete = false }
        muted = false
        recovering = false
        syncSnapshot()
        return complete
    }

    private func restoreSoftware() async throws {
        guard let software, let uid = try? source.snapshot().defaultDeviceId,
              uid == software.uid, let player = CinemaAppAudio.currentPlayer else { throw CinemaVolumeError.stale }
        try await player.applyCinemaSettings(deviceID: uid, volume: software.level, delayMs: nil)
        let confirmed = await player.audioReadback(forDevice: uid)["volume"].flatMap(Double.init)
        guard let confirmed, abs(confirmed / 100 - software.level) < 0.001 else { throw CinemaVolumeError.unconfirmed }
        self.software = nil
    }

    /// 软件静音在持久化失败后的回滚：优先把 mpv 恢复到原值；若回滚本身失败，保留软件快照以便重试。
    private func rollbackSoftwareAfterPersistFailure() async {
        if software != nil {
            do { try await restoreSoftware() }
            catch {
                recovering = true
                MTLog.warn("remote.mute.software_rollback_failed", ["reason": error.localizedDescription])
            }
        }
        syncSnapshot()
    }

    /// 重试旧设备/遗留硬件快照的恢复；成功的移出 pending，失败的保留并返回 false。
    @discardableResult
    private func retryPendingHardware() -> Bool {
        guard !pendingHardware.isEmpty else { return true }
        var remaining: [SavedHardware] = []
        var allRestored = true
        for snapshot in pendingHardware {
            do { try restore(snapshot) }
            catch {
                MTLog.warn("remote.mute.pending_recover_failed", ["uid": snapshot.uid, "reason": error.localizedDescription])
                remaining.append(snapshot)
                allRestored = false
            }
        }
        pendingHardware = remaining
        return allRestored
    }

    private func restore(_ snapshot: SavedHardware) throws {
        guard let device = try? deviceID(forUID: snapshot.uid), device != kAudioObjectUnknown else {
            throw CinemaVolumeError.stale
        }
        for channel in snapshot.channels { try write(channel, uid: snapshot.uid, value: channel.value) }
    }

    private func hardwareChannels() throws -> (String, [SavedChannel]) {
        let uid = try deviceUID()
        guard let device = try? deviceID(forUID: uid), device != kAudioObjectUnknown else { throw CinemaVolumeError.stale }
        var channels: [SavedChannel] = []
        for control in [kAudioDevicePropertyVolumeScalar, kAudioHardwareServiceDeviceProperty_VirtualMainVolume] {
            let elements: [AudioObjectPropertyElement] = control == kAudioDevicePropertyVolumeScalar
                ? (1...32).map { AudioObjectPropertyElement($0) } : [kAudioObjectPropertyElementMain]
            for element in elements {
                var address = AudioObjectPropertyAddress(mSelector: control, mScope: kAudioDevicePropertyScopeOutput, mElement: element)
                var settable = DarwinBoolean(false)
                guard AudioObjectHasProperty(device, &address),
                      AudioObjectIsPropertySettable(device, &address, &settable) == noErr, settable.boolValue else { continue }
                var level: Float32 = 0, size = UInt32(MemoryLayout<Float32>.size)
                guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &level) == noErr else { continue }
                channels.append(.init(device: nil, control: control, element: element, value: level))
            }
        }
        return (uid, channels)
    }

    private func deviceUID() throws -> String { try resolveDeviceUID() }

    private func deviceID(forUID uid: String) throws -> AudioDeviceID { try resolveDeviceID(uid) }

    private func write(_ channel: SavedChannel, uid: String, value: Float32) throws {
        guard let device = try? deviceID(forUID: uid), device != kAudioObjectUnknown else { throw CinemaVolumeError.stale }
        var address = AudioObjectPropertyAddress(mSelector: channel.control,
            mScope: kAudioDevicePropertyScopeOutput, mElement: channel.element)
        var level = value
        guard AudioObjectSetPropertyData(device, &address, 0, nil,
            UInt32(MemoryLayout<Float32>.size), &level) == noErr else { throw CinemaVolumeError.unconfirmed }
        var readback: Float32 = -1, size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &readback) == noErr,
              abs(readback - value) < 0.002 else { throw CinemaVolumeError.unconfirmed }
    }

    /// 当前默认输出设备的 UID。
    private static func currentDefaultOutputUID() throws -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device: AudioDeviceID = 0, size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { throw CinemaVolumeError.unconfirmed }
        address.mSelector = kAudioDevicePropertyDeviceUID
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr, let name else { throw CinemaVolumeError.unconfirmed }
        return name.takeRetainedValue() as String
    }

    /// 按 UID 重解析设备：`kAudioHardwarePropertyTranslateUIDToDevice` 的 qualifier 是
    /// `CFString`（指向 `CFStringRef` 存储的指针，大小 8），输出 `AudioDeviceID`。未知 UID 不报错
    /// 而是返回 `kAudioObjectUnknown`，这里统一抛 `.stale`。`CFString` 在调用期间保持存活。
    private static func translateUIDToDevice(_ uid: String) throws -> AudioDeviceID {
        var value: CFString = uid as CFString
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), pointer, &size, &device)
        }
        guard status == noErr, device != kAudioObjectUnknown else { throw CinemaVolumeError.stale }
        return device
    }

    private func persist() throws {
        let snapshot = Snapshot(hardware: saved, software: software,
                                pendingHardware: pendingHardware.isEmpty ? nil : pendingHardware)
        let data = try JSONEncoder().encode(snapshot)
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let temporary = fileURL.deletingLastPathComponent().appendingPathComponent(".mute-\(UUID().uuidString).tmp")
            try data.write(to: temporary, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: temporary)
            } else { try FileManager.default.moveItem(at: temporary, to: fileURL) }
        } catch {
            MTLog.warn("remote.mute.snapshot_failed", ["reason": error.localizedDescription])
            throw CinemaVolumeError.unconfirmed
        }
    }

    /// 让磁盘快照与内存状态一致（空则删除，否则写入）。用于恢复/回滚/退出等非关键路径：
    /// 写入失败只记日志，不把已成功的恢复改判为失败；下次重试/启动会幂等重放原值。
    private func syncSnapshot() {
        if saved == nil && software == nil && pendingHardware.isEmpty {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
            do { try FileManager.default.removeItem(at: fileURL) }
            catch { MTLog.warn("remote.mute.snapshot_remove_failed", ["reason": error.localizedDescription]) }
            return
        }
        do { try persist() } catch { /* persist already logged snapshot_failed */ }
    }

    private func quarantineDamagedSnapshot(_ error: Error) {
        MTLog.warn("remote.mute.snapshot_invalid", ["reason": error.localizedDescription])
        let bad = fileURL.deletingLastPathComponent().appendingPathComponent("mute-state.bad-\(UUID().uuidString).json")
        try? FileManager.default.moveItem(at: fileURL, to: bad)
    }
}
