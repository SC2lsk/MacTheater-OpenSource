// SPDX-License-Identifier: GPL-3.0-or-later

import CoreAudio
import Dispatch
import Foundation

/// Read-only view of the CoreAudio HAL. Each change stream owns its listeners.
public struct CoreAudioOutputSource: MTAudioOutputSource {
    public init() {}

    public func snapshot() throws -> MTAudioOutputSnapshot {
        let ids = try OutputHAL.deviceIDs()
        let defaultID = try OutputHAL.read(OutputHAL.system, OutputHAL.defaultOutput, initial: AudioDeviceID(0))
        var devices: [MTAudioDevice] = []
        var defaultUID: String?
        for id in ids {
            guard let device = OutputHAL.outputDevice(id) else { continue }
            devices.append(device)
            if id == defaultID { defaultUID = device.id }
        }
        return MTAudioOutputSnapshot(devices: devices.sorted { $0.id < $1.id }, defaultDeviceId: defaultUID)
    }

    /// Resolve again at click time: an output's transient HAL object ID can change after reconnect.
    public func liveObjectID(for uid: String) throws -> AudioDeviceID {
        try Self.uniqueLiveObject(uid, in: OutputHAL.deviceIDs().compactMap { id in OutputHAL.outputDevice(id).map { ($0.id, id) } })
    }

    package static func uniqueLiveObject(_ uid: String, in candidates: [(String, AudioDeviceID)]) throws -> AudioDeviceID {
        let matches = candidates.filter { $0.0 == uid }
        guard !uid.isEmpty, matches.count == 1, let object = matches.first?.1, object != kAudioObjectUnknown else { throw MTAudioRoutingError.unavailableDevice(uid) }
        return object
    }

    public func changes() throws -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observation = OutputHALObservation(continuation)
        continuation.onTermination = { _ in observation.cancel() }
        try observation.start()
        return stream
    }
}

private enum OutputHAL {
    struct Property: Hashable {
        let selector: AudioObjectPropertySelector
        let scope: AudioObjectPropertyScope
        let element: AudioObjectPropertyElement

        init(_ selector: AudioObjectPropertySelector,
             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
             _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) {
            self.selector = selector
            self.scope = scope
            self.element = element
        }

        var address: AudioObjectPropertyAddress {
            .init(mSelector: selector, mScope: scope, mElement: element)
        }
    }

    struct Failure: LocalizedError {
        let operation: String
        let object: AudioObjectID
        let property: Property
        let status: OSStatus

        var errorDescription: String? {
            "CoreAudio \(operation) failed for object \(object), selector 0x\(String(property.selector, radix: 16)): OSStatus \(status)."
        }
    }

    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let deviceList = Property(kAudioHardwarePropertyDevices)
    static let defaultOutput = Property(kAudioHardwarePropertyDefaultOutputDevice)
    static let uid = Property(kAudioDevicePropertyDeviceUID)
    static let name = Property(kAudioObjectPropertyName)
    static let alive = Property(kAudioDevicePropertyDeviceIsAlive)
    static let transport = Property(kAudioDevicePropertyTransportType)
    static let sampleRate = Property(kAudioDevicePropertyNominalSampleRate)
    static let controls = Property(kAudioObjectPropertyControlList)
    static let outputScope = kAudioDevicePropertyScopeOutput
    static let streamConfiguration = Property(kAudioDevicePropertyStreamConfiguration, outputScope)
    static let outputStreams = Property(kAudioDevicePropertyStreams, outputScope)
    static let dataSource = Property(kAudioDevicePropertyDataSource, outputScope)
    static let jack = Property(kAudioDevicePropertyJackIsConnected, outputScope)
    static let terminal = Property(kAudioStreamPropertyTerminalType)
    static let streamFormat = Property(kAudioStreamPropertyVirtualFormat)

    static func read<T>(_ object: AudioObjectID, _ property: Property, initial: T) throws -> T {
        var address = property.address
        var result = initial
        let expectedSize = UInt32(MemoryLayout<T>.size)
        var size = expectedSize
        let status = withUnsafeMutableBytes(of: &result) { bytes in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, bytes.baseAddress!)
        }
        guard status == noErr, size == expectedSize else {
            throw Failure(operation: "read", object: object, property: property,
                          status: status == noErr ? kAudioHardwareBadPropertySizeError : status)
        }
        return result
    }

    static func string(_ object: AudioObjectID, _ property: Property) -> String? {
        // UID and name are returned retained by HAL.
        let value = try? read(object, property, initial: Optional<Unmanaged<CFString>>.none)
        return value.map { $0.takeRetainedValue() as String }
    }

    static func has(_ object: AudioObjectID, _ property: Property) -> Bool {
        var address = property.address
        return AudioObjectHasProperty(object, &address)
    }

    static func withPropertyBytes<Result>(
        _ object: AudioObjectID, _ property: Property, alignment: Int,
        _ body: (UnsafeMutableRawPointer, Int) throws -> Result
    ) throws -> Result {
        var address = property.address
        // The property can resize between the HAL's size and data calls (for example,
        // while a device is plugged in). Give the read one bounded retry in that case.
        for attempt in 0...1 {
            var size: UInt32 = 0
            let sizeStatus = AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size)
            guard sizeStatus == noErr else {
                throw Failure(operation: "read size", object: object, property: property, status: sizeStatus)
            }
            let capacity = Int(size)
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: max(1, capacity), alignment: alignment)
            defer { buffer.deallocate() }
            if capacity == 0 { return try body(buffer, 0) }
            let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, buffer)
            if status == kAudioHardwareBadPropertySizeError, attempt == 0 { continue }
            guard status == noErr, Int(size) <= capacity else {
                throw Failure(operation: "read", object: object, property: property,
                              status: status == noErr ? kAudioHardwareBadPropertySizeError : status)
            }
            return try body(buffer, Int(size))
        }
        throw Failure(operation: "read", object: object, property: property, status: kAudioHardwareBadPropertySizeError)
    }

    static func objectIDs(_ object: AudioObjectID, _ property: Property) throws -> [AudioObjectID] {
        let stride = MemoryLayout<AudioObjectID>.stride
        return try withPropertyBytes(object, property, alignment: MemoryLayout<AudioObjectID>.alignment) { bytes, size in
            guard size.isMultiple(of: stride) else {
                throw Failure(operation: "read", object: object, property: property,
                              status: kAudioHardwareBadPropertySizeError)
            }
            let count = size / stride
            guard count > 0 else { return [] }
            let values = bytes.bindMemory(to: AudioObjectID.self, capacity: count)
            return Array(UnsafeBufferPointer(start: values, count: count))
        }
    }

    static func deviceIDs() throws -> [AudioDeviceID] {
        try objectIDs(system, deviceList).filter { $0 != kAudioObjectUnknown }
    }

    static func channels(_ device: AudioDeviceID) -> Int? {
        try? withPropertyBytes(device, streamConfiguration, alignment: MemoryLayout<AudioBufferList>.alignment) {
            bytes, size in
            let offset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!
            guard size >= offset else { return 0 }
            let count = Int(bytes.load(as: UInt32.self))
            let stride = MemoryLayout<AudioBuffer>.stride
            guard count > 0, count <= (size - offset) / stride else { return 0 }
            let buffers = bytes.advanced(by: offset).bindMemory(to: AudioBuffer.self, capacity: count)
            return UnsafeBufferPointer(start: buffers, count: count).reduce(0) { $0 + Int($1.mNumberChannels) }
        }
    }

    static func outputDevice(_ id: AudioDeviceID) -> MTAudioDevice? {
        // HAL can report a disconnected device as not alive before removing its object ID.
        // Some drivers omit this property; in that case the output configuration is enough.
        if has(id, alive) {
            guard let alive = try? read(id, alive, initial: UInt32(0)), alive != 0 else { return nil }
        }
        guard let channels = channels(id), channels > 0,
              let uid = string(id, uid), !uid.isEmpty else { return nil }
        let nominalRate = try? read(id, sampleRate, initial: Float64(0))
        let rate = nominalRate.flatMap { Int(exactly: $0.rounded()) }.map { max(0, $0) } ?? 0
        return MTAudioDevice(
            id: uid, name: string(id, name).flatMap { $0.isEmpty ? nil : $0 } ?? uid,
            kind: kind(id), channels: channels, sampleRate: rate, supportsMultiChannel: channels > 2,
            supportsHardwareVolume: hasVolumeControl(id, channels: channels))
    }

    static func kind(_ device: AudioDeviceID) -> String {
        let bus = (try? read(device, transport, initial: UInt32(0))) ?? kAudioDeviceTransportTypeUnknown
        switch bus {
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "hdmi"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "bluetooth"
        case kAudioDeviceTransportTypeAirPlay: return "airplay"
        default: break
        }
        // Some display and analog outputs are described more precisely by the stream.
        let terminals = ((try? objectIDs(device, outputStreams)) ?? []).compactMap {
            try? read($0, terminal, initial: UInt32(0))
        }
        if terminals.contains(kAudioStreamTerminalTypeHDMI) || terminals.contains(kAudioStreamTerminalTypeDisplayPort) {
            return "hdmi"
        }
        switch bus {
        case kAudioDeviceTransportTypeUSB: return "usb"
        case kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUnknown:
            if terminals.contains(kAudioStreamTerminalTypeHeadphones) || terminals.contains(kAudioStreamTerminalTypeLine)
                || ((try? read(device, jack, initial: UInt32(0))) ?? 0) != 0 {
                return "jack"
            }
            return bus == kAudioDeviceTransportTypeBuiltIn ? "builtin" : "unknown"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        case kAudioDeviceTransportTypeThunderbolt: return "thunderbolt"
        default: return "other"
        }
    }

    static func hasVolumeControl(_ device: AudioDeviceID, channels: Int) -> Bool {
        for element in 0...channels {
            for selector in [kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyVolumeDecibels] {
                var address = Property(selector, outputScope, AudioObjectPropertyElement(element)).address
                var settable = DarwinBoolean(false)
                if AudioObjectHasProperty(device, &address),
                   AudioObjectIsPropertySettable(device, &address, &settable) == noErr, settable.boolValue {
                    return true
                }
            }
        }
        return false
    }
}

/// All mutable state and HAL listener registration are confined to `queue`.
private final class OutputHALObservation: @unchecked Sendable {
    private struct Listener: Hashable {
        let object: AudioObjectID
        let property: OutputHAL.Property
    }

    private let queue = DispatchQueue(label: "org.mactheater.audio.hal-observation")
    private let continuation: AsyncStream<Void>.Continuation
    private var installed: Set<Listener> = []
    private var active = true

    // Keep the exact same block and queue for each corresponding remove call.
    // HAL retains the block; its weak capture leaves lifetime ownership with the stream.
    private lazy var callback: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        guard let self, self.active else { return }
        // Reconcile before signaling: newly added devices/streams must already be watched
        // when the consumer takes its next snapshot. If the HAL list read fails temporarily,
        // keep the previous listeners and let the next HAL notification retry.
        try? self.refresh()
        self.continuation.yield(())
    }

    init(_ continuation: AsyncStream<Void>.Continuation) {
        self.continuation = continuation
    }

    func start() throws {
        try queue.sync {
            do {
                for listener in systemListeners { try add(listener) }
                try refresh()
            } catch {
                stop()
                continuation.finish()
                throw error
            }
        }
    }

    func cancel() {
        // onTermination can run on the observation queue (e.g. during finish).
        queue.async { self.stop() }
    }

    private var systemListeners: Set<Listener> {
        [Listener(object: OutputHAL.system, property: OutputHAL.deviceList),
         Listener(object: OutputHAL.system, property: OutputHAL.defaultOutput)]
    }

    private func refresh() throws {
        var desired = systemListeners
        for id in try OutputHAL.deviceIDs() {
            // Monitor device topology even on input-only or temporarily offline devices:
            // they may later advertise outputs without getting a new HAL object ID.
            for property in [OutputHAL.uid, OutputHAL.name, OutputHAL.alive, OutputHAL.transport,
                             OutputHAL.sampleRate, OutputHAL.controls, OutputHAL.streamConfiguration,
                             OutputHAL.outputStreams, OutputHAL.dataSource, OutputHAL.jack]
                where OutputHAL.has(id, property) {
                desired.insert(Listener(object: id, property: property))
            }
            for stream in (try? OutputHAL.objectIDs(id, OutputHAL.outputStreams)) ?? [] {
                for property in [OutputHAL.terminal, OutputHAL.streamFormat] where OutputHAL.has(stream, property) {
                    desired.insert(Listener(object: stream, property: property))
                }
            }
        }
        for listener in installed.subtracting(desired) { remove(listener) }
        // An optional listener can fail if its device vanished during registration.
        // Only record successful adds; subsequent topology events can try again.
        for listener in desired.subtracting(installed) { try? add(listener) }
    }

    private func add(_ listener: Listener) throws {
        var address = listener.property.address
        let status = AudioObjectAddPropertyListenerBlock(listener.object, &address, queue, callback)
        guard status == noErr else {
            throw OutputHAL.Failure(operation: "add listener", object: listener.object,
                                    property: listener.property, status: status)
        }
        installed.insert(listener)
    }

    private func remove(_ listener: Listener) {
        var address = listener.property.address
        // A device/stream that has already disappeared may no longer accept removal.
        _ = AudioObjectRemovePropertyListenerBlock(listener.object, &address, queue, callback)
        installed.remove(listener)
    }

    private func stop() {
        guard active else { return }
        active = false
        for listener in installed { remove(listener) }
    }
}
