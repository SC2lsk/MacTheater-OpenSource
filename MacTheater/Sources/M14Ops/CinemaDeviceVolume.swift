// SPDX-License-Identifier: GPL-3.0-or-later
// M14 · Foreground physical-key gesture, default output only, never a mute or routing writer.
import AudioToolbox
import CoreAudio
import Foundation

public enum CinemaVolumeError: Error, LocalizedError {
    case unsupported, stale, unconfirmed, pending
    public var errorDescription: String? {
        switch self {
        case .unsupported: "当前设备不支持 Mac 系统音量调节，请使用设备自身的音量控制。"
        case .stale: "当前音频输出已变化，本次按键已取消。"
        case .unconfirmed: "无法确认系统音量，请检查设备后重试。"
        case .pending: "系统设置有未完成的操作，本次未调节音量。"
        }
    }
}
/// 只读的硬件音量快照：当前默认输出 + 可写 Hardware HAL 音量。不写设备、不写 journal。
public struct CinemaDeviceLevel: Sendable, Equatable {
    public let uid: String
    public let percent: Int
    public init(uid: String, percent: Int) { self.uid = uid; self.percent = percent }
}
public enum CinemaDeviceVolume {
    package struct Reading: Equatable {
        package let uid: String, object: AudioDeviceID, control: UInt32, value: Float32
        package init(uid:String,object:AudioDeviceID,control:UInt32,value:Float32) { self.uid=uid; self.object=object; self.control=control; self.value=value }
        func sameControl(_ other: Self) -> Bool { uid == other.uid && object == other.object && control == other.control }
    }
    package static let reason = "interactive-system-volume"
    /// Read-only display value for the UI. Never mutates the device or journal.
    @MainActor public static func currentPercent() throws -> Int {
        let reading = try hardwareRead()
        guard valid(reading) else { throw CinemaVolumeError.unconfirmed }
        return Int((reading.value * 100).rounded())
    }
    /// 只读能力查询：当前默认输出没有可写硬件音量时返回 nil，调用方据此改用播放器软件音量。
    /// 与 `currentPercent` 同一份 HAL 读取，绝不写设备或 journal。
    @MainActor public static func currentLevel() -> CinemaDeviceLevel? {
        guard let reading = try? hardwareRead(), valid(reading) else { return nil }
        return .init(uid: reading.uid, percent: Int((reading.value * 100).rounded()))
    }
    /// No retries of the mutation. The returned value is the HAL readback (including device quantisation).
    @MainActor public static func step(increase:Bool, pressedAt: ContinuousClock.Instant = .now) async throws -> Int {
        try await apply(planned:{ value in max(0,min(1,value + (increase ? 0.05 : -0.05))) },
                        paths:.init(),pressedAt:pressedAt,read:hardwareRead,write:{ try hardwareWrite($0,$1) })
    }
    /// 0…30 档位映射出的绝对系统音量百分比（0…100）：一次肩键按键写绝对目标，保证
    /// 0 档=0%、30 档=100%，不靠累计 5% 步进；方向只用于回读校验。
    @MainActor public static func set(percent: Int, pressedAt: ContinuousClock.Instant = .now) async throws -> Int {
        let target = Float32(min(100,max(0,percent))) / 100
        return try await apply(planned:{ _ in target },
                               paths:.init(),pressedAt:pressedAt,read:hardwareRead,write:{ try hardwareWrite($0,$1) })
    }
    /// 正式 HAL 写入：再次确认默认输出未变化后写同一个 control，失败不重试。
    private static func hardwareWrite(_ baseline:Reading,_ target:Float32) throws {
        guard try hardwareRead() == baseline else { throw CinemaVolumeError.stale }
        var address = volumeAddress(baseline.control), value = target
        let status = AudioObjectSetPropertyData(baseline.object,&address,0,nil,UInt32(MemoryLayout<Float32>.size),&value)
        guard status == noErr else { throw CinemaVolumeError.unconfirmed }
    }
    @MainActor private static var inFlight = false
    @MainActor package static func step(increase:Bool,paths:MTStatePaths,pressedAt:ContinuousClock.Instant = .now,read:() throws -> Reading,write:(Reading,Float32)throws->Void) async throws -> Int {
        try await apply(planned:{ value in max(0,min(1,value + (increase ? 0.05 : -0.05))) },
                        paths:paths,pressedAt:pressedAt,read:read,write:write)
    }
    @MainActor package static func set(percent:Int,paths:MTStatePaths,pressedAt:ContinuousClock.Instant = .now,read:() throws -> Reading,write:(Reading,Float32)throws->Void) async throws -> Int {
        let target = Float32(min(100,max(0,percent))) / 100
        return try await apply(planned:{ _ in target },paths:paths,pressedAt:pressedAt,read:read,write:write)
    }
    /// Journaled absolute write. `planned` is evaluated from a fresh read; a target equal to the
    /// current value is a no-op (e.g. holding up at 30 档 / 100%).
    @MainActor package static func apply(planned:(Float32)->Float32,paths:MTStatePaths,pressedAt:ContinuousClock.Instant = .now,read:() throws -> Reading,write:(Reading,Float32)throws->Void) async throws -> Int {
        func fresh() -> Bool { let age = pressedAt.duration(to:.now); return age >= .zero && age <= .milliseconds(400) }
        guard fresh(), !inFlight else { throw CinemaVolumeError.stale }
        inFlight = true; defer { inFlight = false }
        let first = try read(); guard valid(first) else { throw CinemaVolumeError.unconfirmed }
        let journal = try MTStateJournal(paths:paths), lock = try journal.acquireExecutionLock()
        defer { lock.release(); journal.close() }
        let pending = try journal.pending()
        guard pending.allSatisfy({$0.change.key == "audio.volume" && $0.change.reason == reason}) else { throw CinemaVolumeError.pending }
        let before = try read(); guard before == first else { throw CinemaVolumeError.stale }
        func percent(_ v:Float32) -> Int { Int((v*100).rounded()) }
        for e in pending {
            let reached = e.change.scope == before.uid && e.change.after?.value == .int(Int64(percent(before.value)))
            try journal.finish(e.id,state: reached ? .done : .failed,error:reached ? nil : "Key gesture interrupted; never replayed")
        }
        let target = max(0,min(1,planned(before.value)))
        let increase = target > before.value
        guard target != before.value else { return percent(before.value) }
        func record(_ v:Float32) -> MTStateRecord { .init(type:.int,value:.int(Int64(percent(v))),stateClass:.a,source:"CoreAudio output scalar") }
        let change = MTStatePlannedChange(key:"audio.volume",action:.set,before:record(before.value),after:record(target),stateClass:.a,requiresRoot:false,bestEffort:false,scope:before.uid,reason:reason)
        let id = try journal.begin(change)
        do {
            try Task.checkCancellation()
            guard fresh(), try read() == before else { throw CinemaVolumeError.stale }
            try write(before,target)
            for attempt in 0...10 {
                let after = try read(); guard before.sameControl(after) else { throw CinemaVolumeError.stale }
                guard valid(after) else { throw CinemaVolumeError.unconfirmed }
                if increase ? after.value > before.value : after.value < before.value {
                    try journal.finish(id,state:.done,error: percent(after.value) == percent(target) ? nil : "Readback: \(percent(after.value))%")
                    return percent(after.value)
                }
                guard attempt < 10, after.value == before.value else { throw CinemaVolumeError.unconfirmed }
                try await Task.sleep(for:.milliseconds(20))
            }
            throw CinemaVolumeError.unconfirmed
        } catch {
            try journal.finish(id,state:.failed,error:"Volume not confirmed on the same device; never automatically retry")
            throw error
        }
    }
    private static func valid(_ s:Reading) -> Bool { !s.uid.isEmpty && s.object != kAudioObjectUnknown && s.value.isFinite && (0...1).contains(s.value) }
    private static func volumeAddress(_ control: UInt32) -> AudioObjectPropertyAddress {
        .init(mSelector:control,mScope:kAudioDevicePropertyScopeOutput,mElement:kAudioObjectPropertyElementMain)
    }
    private static func hardwareRead() throws -> Reading {
        var address = AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
        var id: AudioDeviceID = 0, size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),&address,0,nil,&size,&id) == noErr, id != 0, size == MemoryLayout<AudioDeviceID>.size else { throw CinemaVolumeError.unconfirmed }
        address.mSelector = kAudioDevicePropertyDeviceUID
        var name: Unmanaged<CFString>?; size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id,&address,0,nil,&size,&name) == noErr, let name else { throw CinemaVolumeError.unconfirmed }
        let uid = name.takeRetainedValue() as String
        for control in [kAudioDevicePropertyVolumeScalar,kAudioHardwareServiceDeviceProperty_VirtualMainVolume] {
            address = volumeAddress(control); var canSet = DarwinBoolean(false)
            guard AudioObjectHasProperty(id,&address),AudioObjectIsPropertySettable(id,&address,&canSet) == noErr,canSet.boolValue else { continue }
            var level:Float32 = 0; size = UInt32(MemoryLayout<Float32>.size)
            guard AudioObjectGetPropertyData(id,&address,0,nil,&size,&level) == noErr, size == MemoryLayout<Float32>.size else { throw CinemaVolumeError.unconfirmed }
            return .init(uid:uid,object:id,control:control,value:level)
        }
        throw CinemaVolumeError.unsupported
    }
}
