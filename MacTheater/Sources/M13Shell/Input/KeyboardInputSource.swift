// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Foundation

/// Input owned by one window. No local/global event monitor, focus interception, or device polling.
public final class KeyboardInputSource: MTInputSource, @unchecked Sendable {
    private let lock = NSLock()
    private var subscriber: (id: UUID, sink: AsyncStream<MTInputEvent>.Continuation)?
    private var closed = false

    @MainActor var suppressNavigation: () -> Bool = { false }

    public init() {}

    /// One live subscriber; a competing subscription is finished without stealing events.
    public func events() -> AsyncStream<MTInputEvent> {
        let (stream, sink) = AsyncStream<MTInputEvent>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let id = UUID()
        sink.onTermination = { [weak self] _ in self?.unsubscribe(id) }
        let accepted = lock.withLock {
            guard !closed, subscriber == nil else { return false }
            subscriber = (id, sink)
            return true
        }
        if !accepted { sink.finish() }
        return stream
    }

    private func unsubscribe(_ id: UUID) {
        lock.withLock { if subscriber?.id == id { subscriber = nil } }
    }

    /// Call only from this window's event dispatch; on false forward the original event to AppKit.
    @MainActor @discardableResult public func handle(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift, .help]).isEmpty else { return false }
        func isArrow(_ scalar: UInt32) -> Bool {
            event.charactersIgnoringModifiers?.unicodeScalars.first?.value == scalar
        }
        let input: MTInputEvent
        switch event.keyCode {
        case 123 where isArrow(0xf702): input = .move(.left)
        case 124 where isArrow(0xf703): input = .move(.right)
        case 125 where isArrow(0xf701): input = .move(.down)
        case 126 where isArrow(0xf700): input = .move(.up)
        // Numeric-pad and function flags can be intrinsic to ordinary arrow key events.
        case 36, 76:
            guard !event.modifierFlags.contains(.function) else { return false }
            input = .confirm
        case 53 where !event.modifierFlags.contains(.function): input = .back
        default: return false
        }
        guard let sink = lock.withLock({ subscriber?.sink }) else { return false }
        // AppKit repeats keyDown while the key stays held. Consume but emit no second action.
        if event.isARepeat || suppressNavigation() { return true }
        if case .terminated = sink.yield(input) { return false }
        return true
    }

    /// End the window's input lifecycle permanently. Subscriber cancellation alone allows reconnection.
    public func finish() {
        let sink = lock.withLock { closed = true; let old = subscriber; subscriber = nil; return old?.sink }
        sink?.finish()
    }

    deinit { finish() }
}
