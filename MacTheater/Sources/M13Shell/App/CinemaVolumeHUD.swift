// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Combine
import ContractKit
import SwiftUI

/// Feedback from a device read-back, never a requested delta or an mpv software-volume value.
public enum MTSystemVolumeFeedback: Equatable, Sendable {
    case readBack(percent: Int), unsupported, unavailable
}

/// Display only; owns no input, audio device, network, or process-wide event subscription.
@MainActor public final class MTSystemVolumeHUD: ObservableObject {
    @Published private(set) var feedback: MTSystemVolumeFeedback?
    private var dismissal: Task<Void,Never>?
    private var revision: UInt64 = 0
    private let lifetime: Duration
    public init() { lifetime = .milliseconds(1800) }
    init(lifetime: Duration) { self.lifetime = lifetime }
    public func show(_ value: MTSystemVolumeFeedback) {
        dismissal?.cancel(); revision &+= 1; let current = revision, duration = lifetime
        if case .readBack(let percent) = value, !(0...100).contains(percent) { feedback = .unavailable }
        else { feedback = value }
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for:duration) } catch { return }
            guard let self, self.revision == current else { return }; self.feedback = nil
        }
    }
    public func clear() { revision &+= 1; dismissal?.cancel(); dismissal = nil; feedback = nil }
    deinit { dismissal?.cancel() }
}

@MainActor struct CinemaVolumeBadge: View {
    @ObservedObject var hud: MTSystemVolumeHUD
    static let size = CGSize(width:178,height:98)
    /// 回读百分比 → 显示档位（0…30）。与写入层共用 `MTVolumeScale`：0 档=0%、30 档=100%。
    static func level(_ percent: Int) -> Int { MTVolumeScale.levelIndex(percent: percent) }
    var body: some View {
        GeometryReader { area in
            let scale = max(0,min(1, area.size.width / Self.size.width, area.size.height / Self.size.height))
            if let value = hud.feedback {
                VStack(alignment:.leading,spacing:1) {
                    Image(systemName:symbol(value)).font(.system(size:15,weight:.semibold)).foregroundStyle(.mint)
                    switch value {
                    case .readBack(let percent):
                        HStack(alignment:.firstTextBaseline,spacing:0) {
                            Text(verbatim:"\(Self.level(percent))").font(.system(size:47,weight:.medium))
                            Text(verbatim:"/30").font(.system(size:25,weight:.regular)).foregroundStyle(.white.opacity(0.80))
                        }.monospacedDigit()
                    case .unsupported: Text("此输出不可调").font(.title3)
                    case .unavailable: Text("无法确认音量").font(.title3)
                    }
                }.padding(.horizontal,18).frame(width:Self.size.width,height:Self.size.height,alignment:.leading)
                    .foregroundStyle(.white).background(.black.opacity(0.83),in:RoundedRectangle(cornerRadius:18))
                    .overlay(RoundedRectangle(cornerRadius:18).strokeBorder(.white.opacity(0.12)))
                    .scaleEffect(scale,anchor:.topLeading).transition(.opacity)
            }
        }.animation(.easeOut(duration:0.18),value:hud.feedback != nil)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
    private func symbol(_ value: MTSystemVolumeFeedback) -> String {
        switch value { case .readBack(0): "speaker.slash.fill"; case .readBack: "speaker.wave.2.fill"; default: "speaker.badge.exclamationmark" }
    }
}

/// One non-interactive view in the owner's foreground content or its frontmost attached sheet.
@MainActor final class CinemaVolumeOverlay {
    static func badgeFrame(in safe: CGRect, flipped: Bool) -> CGRect {
        guard !safe.isNull, safe.width > 0, safe.height > 0 else { return .zero }
        let inset = min(28, max(12, min(safe.width,safe.height) * 0.026), min(safe.width,safe.height)/8)
        let space = safe.insetBy(dx:inset,dy:inset), base = CinemaVolumeBadge.size
        let scale = min(1, space.width/base.width, space.height/base.height)
        let w = floor(base.width*scale), h = floor(base.height*scale)
        return CGRect(x:floor(space.maxX-w), y:flipped ? ceil(space.minY) : floor(space.maxY-h), width:w, height:h)
    }
    final class PassiveHost: NSHostingView<CinemaVolumeBadge> {
        override var acceptsFirstResponder: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
    }
    /// This transparent container follows parent resizing and safe-area changes without taking focus.
    final class Layer: NSView {
        let badge: PassiveHost
        init(_ hud: MTSystemVolumeHUD) {
            badge = PassiveHost(rootView:.init(hud:hud)); super.init(frame:.zero)
            sizingSetup()
        }
        required init?(coder: NSCoder) { nil }
        private func sizingSetup() {
            autoresizingMask = [.width,.height]; badge.sizingOptions = []
            addSubview(badge); setAccessibilityElement(false); badge.setAccessibilityElement(false)
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override var acceptsFirstResponder: Bool { false }
        override func layout() {
            super.layout(); guard let parent = superview else { return }
            var safe = parent.bounds.intersection(parent.safeAreaRect).intersection(parent.visibleRect)
            if let w = parent.window, let screen = w.screen {
                let screenInView = parent.convert(w.convertFromScreen(screen.visibleFrame), from:nil)
                safe = safe.intersection(screenInView)
            }
            let rect = safe.isNull ? CGRect.zero : convert(safe,from:parent)
            badge.frame = CinemaVolumeOverlay.badgeFrame(in:rect,flipped:isFlipped)
        }
    }
    private let layer: Layer
    private var subscription: AnyCancellable?
    private var showing = false
    init(_ hud: MTSystemVolumeHUD, window: NSWindow) {
        layer = Layer(hud)
        subscription = hud.$feedback.sink { [weak self, weak window] next in
            // A whole-window transparent host on top of an OpenGL movie still creates an
            // AppKit layer subtree. Keep the HUD's view instance but attach only for a real badge.
            // Use publisher's new value: @Published sends before assignment.
            guard let self, let window else { return }; self.showing = next != nil
            self.refresh(window:window)
        }
    }
    func refresh(window: NSWindow) {
        guard showing else { if layer.superview != nil { layer.removeFromSuperview() }; return }
        var foremost = window
        while let sheet = foremost.attachedSheet { foremost = sheet }
        guard let parent = foremost.contentView else { return }
        if layer.superview !== parent {
            layer.removeFromSuperview(); layer.frame = parent.bounds
            parent.addSubview(layer,positioned:.above,relativeTo:nil)
        }
        layer.needsLayout = true
    }
    func detach() { subscription = nil; layer.removeFromSuperview() }
}
