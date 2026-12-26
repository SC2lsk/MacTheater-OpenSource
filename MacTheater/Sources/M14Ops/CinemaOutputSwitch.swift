// SPDX-License-Identifier: GPL-3.0-or-later
// M14 · Only the user-selected default media output. Not a generic restore/backend writer.
import CoreAudio
import Foundation

public enum CinemaOutputSwitchError: Error { case stale, unavailable, pending, mismatch, hal(OSStatus) }
public enum CinemaOutputSwitch {
    /// Explicit user gesture only. Reuses the M14 execution lock and journal; never resumes/replays a write.
    @MainActor public static func performSelection(from original: String, to target: String,
                                                  current: () throws -> String?, resolve: (String) throws -> AudioDeviceID) async throws {
        try await perform(from:original,to:target,current:current,resolve:resolve,set:{ object in
            // The host's enumerator is not authority to substitute an arbitrary device ID or stale origin.
            guard try hardwareUID(of: hardwareCurrent()) == original, try hardwareUID(of: object) == target else { throw CinemaOutputSwitchError.stale }
            try setMediaOutput(object)
        })
    }

    @MainActor package static func perform(from original: String, to target: String, paths: MTStatePaths = .init(),
                               current: () throws -> String?, resolve: (String) throws -> AudioDeviceID,
                               set: (AudioDeviceID) throws -> Void) async throws {
        guard !original.isEmpty, !target.isEmpty, try current() == original else { throw CinemaOutputSwitchError.stale }
        guard original != target else { return }
        let journal = try MTStateJournal(paths: paths); let lock = try journal.acquireExecutionLock()
        defer { lock.release(); journal.close() }
        let pending = try journal.pending()
        guard pending.allSatisfy({ $0.change.key == "audio.defaultDevice" && $0.change.reason == "interactive-output-selection" }) else { throw CinemaOutputSwitchError.pending }
        for entry in pending {
            let reached = try current().map(MTStateValue.string) == entry.change.after?.value && entry.change.after?.value != nil
            try journal.finish(entry.id,state:reached ? .done : .failed,error:reached ? nil : "Interrupted selection: never replayed")
        }
        func record(_ uid: String) -> MTStateRecord { .init(type:.string,value:.string(uid),stateClass:.a,source:"CoreAudio UID") }
        let change = MTStatePlannedChange(key:"audio.defaultDevice",action:.set,before:record(original),after:record(target),stateClass:.a,requiresRoot:false,bestEffort:false,reason:"interactive-output-selection")
        let transaction = try journal.begin(change)
        do {
            try Task.checkCancellation()
            let object = try resolve(target)
            guard object != kAudioObjectUnknown, try current() == original else { throw CinemaOutputSwitchError.stale }
            try set(object)
            // HAL notification/commit may lag the synchronous set. Re-read only; do not retry the mutation.
            for attempt in 0...12 {
                let live = try current()
                if live == target { try journal.finish(transaction,state:.done,error:nil); return }
                guard live == original, attempt != 12 else { throw CinemaOutputSwitchError.mismatch }
                try await Task.sleep(for:.milliseconds(25))
            }
        } catch {
            try journal.finish(transaction,state:.failed,error:"Default media output not confirmed; refresh before selecting again.")
            throw error
        }
    }
    private static func hardwareCurrent() throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              size == MemoryLayout<AudioDeviceID>.size, id != kAudioObjectUnknown else { throw CinemaOutputSwitchError.unavailable }
        return id
    }
    private static func hardwareUID(of object: AudioDeviceID) throws -> String {
        var address = AudioObjectPropertyAddress(mSelector:kAudioDevicePropertyDeviceUID,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object,&address,0,nil,&size,&name) == noErr, let name else { throw CinemaOutputSwitchError.unavailable }
        return name.takeRetainedValue() as String
    }
    /// One compiled-in write selector. No system-alert/default-input/mute/volume writes, no sudo.
    private static func setMediaOutput(_ device: AudioDeviceID) throws {
        var address = AudioObjectPropertyAddress(mSelector:kAudioHardwarePropertyDefaultOutputDevice,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
        var id = device, settable = DarwinBoolean(false)
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectIsPropertySettable(system,&address,&settable) == noErr, settable.boolValue else { throw CinemaOutputSwitchError.unavailable }
        let rc = AudioObjectSetPropertyData(system,&address,0,nil,UInt32(MemoryLayout.size(ofValue:id)),&id)
        guard rc == noErr else { throw CinemaOutputSwitchError.hal(rc) }
    }
}
