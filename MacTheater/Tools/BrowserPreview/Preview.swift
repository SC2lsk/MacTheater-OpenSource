// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreKit
import M08Browser
import M09Input
import M13Shell
import SwiftUI

/// Local opt-in trace: fixed vocabulary only (no URL, title, coordinates on the web page, or text).
@MainActor final class InputTrace {
    private let started = ContinuousClock.now
    private let file: FileHandle?
    init(_ path: URL) {
        _ = FileManager.default.createFile(atPath: path.path, contents: nil, attributes: [.posixPermissions: 0o600])
        file = try? FileHandle(forWritingTo: path)
        try? file?.write(contentsOf: Data("ms\tinput\texpected\tobserved\tduration_ms\n".utf8))
    }
    func record(_ key: String, _ expected: String, _ observed: String, elapsed: Duration? = nil) {
        let ms = milliseconds(ContinuousClock.now - started)
        let duration = elapsed.map { String(milliseconds($0)) } ?? ""
        try? file?.write(contentsOf: Data("\(ms)\t\(key)\t\(expected)\t\(observed)\t\(duration)\n".utf8))
    }
    private func milliseconds(_ value: Duration) -> Int64 {
        value.components.seconds * 1000 + value.components.attoseconds / 1_000_000_000_000_000
    }
}

@MainActor final class Preview: NSObject, NSWindowDelegate {
    let window: NSWindow
    let browser: BrowserController
    let pad: WorkspaceGamepad
    let trace: InputTrace
    let readyFile: URL
    var input: Task<Void, Never>?
    var states: Task<Void, Never>?
    private var confirmDown: ContinuousClock.Instant?
    private var menuDown = false
    private var stickActive = false
    private var actionTail: Task<Void, Never>?
    private var pending = 0
    private var closed = false
    private var inputEpoch: UInt64 = 0

    init(directory: URL) {
        readyFile = directory.appendingPathComponent("window.ready")
        trace = InputTrace(directory.appendingPathComponent("input.tsv"))
        browser = BrowserController(recentsURL: directory.appendingPathComponent("recents.json"))
        pad = WorkspaceGamepad(backend: GameControllerBackend(), mapping: .default, onSystemVolumeStep: { step, instant in
            _ = try? await CinemaSystemVolume.adjust(increase: step > 0, pressedAt: instant)
        })
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1120, height: 720),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.title = "MacTheater 浏览器试用 ③ · 摇杆悬停 / A 点击 / LT RT 翻页"
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BrowserView(controller: browser, dockedKeyboard: { [weak self] initial, prompt, frame in
            await self?.pad.presentBrowser(initial: initial, prompt: prompt, mode: .text, onOcclusion: frame)
        }, onExit: { [weak self] in self?.window.close() }, keyboardFallback: true, submitOnInsert: true))
    }

    func show() {
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let updates = browser.updates()
        states = Task { @MainActor [weak self] in
            var previous: Bool? = nil
            for await state in updates {
                guard let self, !Task.isCancelled else { return }
                guard previous != state.isLoading else { continue }; previous = state.isLoading
                trace.record("page", "navigation", state.isLoading ? "loading" : state.lastError == nil ? "idle" : "error")
            }
        }
        input = Task { @MainActor [weak self, stream = pad.stream] in
            for await signal in stream {
                guard let self, !Task.isCancelled else { return }
                if case .cancelHolds = signal { resetInput(); continue }
                guard window.isKeyWindow, NSApp.isActive else { continue }
                switch signal {
                case .browserKeyboard:
                    await browser.summonKeyboard()
                case .browserFullscreen:
                    dispatch(.toggleVideoFullscreen, key: "R3", expected: "toggle-video-fullscreen")
                case .stick(let x, let y):
                    browser.steerCursor(x: x, y: y)
                    let active = hypot(x, y) > 0.16
                    if active != stickActive {
                        stickActive = active
                        trace.record("left-stick", active ? "continuous-motion" : "stop", "sample-forwarded")
                    }
                case .stickMove: break // Drop legacy steps for analog steering.
                case .trigger(let direction, _):
                    let up = direction == .up
                    dispatch(.triggerPage(up ? .up : .down), key: up ? "LT" : "RT", expected: up ? "page-up" : "page-down")
                case .event(let event):
                    switch event {
                    case .textInput: break // Never trace text.
                    default:
                        if let action = CinemaBrowserRoute.action(for: event) {
                            let key: String
                            switch action {
                            case .move(let direction): key = "D-pad-\(direction)"
                            case .back: key = "B"
                            case .zoomIn: key = "X"
                            case .zoomOut: key = "Y"
                            default: key = "mapped"
                            }
                            dispatch(action, key: key, expected: String(describing: action))
                        }
                    }
                case .confirmDown:
                    confirmDown = .now; trace.record("A-down", "arm-click", "received")
                case .confirmUp:
                    if let down = confirmDown {
                        trace.record("A-up", "click-or-show-cursor", "received", elapsed: .now - down)
                        dispatch(.confirm, key: "A", expected: "click-or-show-cursor")
                    }
                    confirmDown = nil
                case .menuDown: menuDown = true
                case .menuUp:
                    if menuDown { dispatch(.toggleReadingMode, key: "Menu", expected: "reading-mode") }; menuDown = false
                case .cancelHolds: break
                }
            }
        }
    }

    private func dispatch(_ action: MTBrowserInputEvent, key: String, expected: String) {
        guard pending < 32 else { trace.record(key, expected, "queue-full"); return }
        let last = actionTail, received = ContinuousClock.now, epoch = inputEpoch
        pending += 1
        actionTail = Task { @MainActor [weak self] in
            await last?.value
            guard let self else { return }; defer { pending -= 1 }
            guard !closed, inputEpoch == epoch, window.isKeyWindow, NSApp.isActive else { return }
            let result = await browser.handle(action)
            let observed: String
            switch result {
            case .opened: observed = "opened" // Never stringify associated URL values.
            case .clicked: observed = "click-dispatched" // Navigation is traced separately.
            default: observed = String(describing: result)
            }
            trace.record(key, expected, observed, elapsed: .now - received)
        }
    }

    private func resetInput() {
        inputEpoch &+= 1
        confirmDown = nil; menuDown = false; stickActive = false
        browser.steerCursor(x: 0, y: 0)
        trace.record("input", "stop-and-clear", "reset")
    }
    func windowDidBecomeKey(_ notification: Notification) {
        pad.focus(true)
        try? "window is key\n".write(to: readyFile, atomically: true, encoding: .utf8)
    }
    func windowDidResignKey(_ notification: Notification) { resetInput(); pad.focus(false) }
    func windowWillClose(_ notification: Notification) {
        closed = true; input?.cancel(); states?.cancel(); pad.close()
        window.contentView = nil; browser.shutdown(); MTLog.flush()
        NSApp.terminate(nil)
    }
}

@main @MainActor struct BrowserPreviewMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let preview = Preview(directory: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
        Task { @MainActor in preview.show() }
        withExtendedLifetime(preview) { app.run() }
    }
}
