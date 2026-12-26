// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Carbon

/// A sheet-local responder, not a text field, field editor or NSTextInputClient. AppKit
/// password AutoFill therefore has no editable credential field to decorate. Draw only dots;
/// do not publish the secret via NSControl values, accessibility, drag, Undo or pasteboard.
final class NASSecureInputLease {
    private let acquire: () -> OSStatus, release: () -> OSStatus
    private(set) var held = false
    init(acquire: @escaping () -> OSStatus = { EnableSecureEventInput() },
         release: @escaping () -> OSStatus = { DisableSecureEventInput() }) {
        self.acquire = acquire; self.release = release
    }
    func update(_ needed: Bool) {
        if needed && !held { held = acquire() == noErr }
        if !needed && held { held = release() != noErr }
    }
    deinit { if held { _ = release() } }
}

@MainActor final class NASMaskedPasswordInput: NSControl {
    private let lease: NASSecureInputLease
    private let activeKey: (NSWindow) -> Bool
    private let pastedText: () -> String?
    private var secret = "", caret = 0, selectedAll = false
    var hasPassword: Bool { !secret.isEmpty }
    var secureEntryHeld: Bool { lease.held }
    /// Local display choice only: dots by default, plaintext after the user ticks “显示密码”.
    var revealsPassword = false { didSet { if revealsPassword != oldValue { needsDisplay = true } } }
    /// Exactly what the box shows for the current secret; exposed for panel checks.
    var visibleText: String {
        guard !secret.isEmpty else { return "" }
        return revealsPassword ? secret : String(repeating:"•",count:min(64,secret.count))
    }
    private func displayWidth(_ prefix:Int, _ attrs:[NSAttributedString.Key:Any]) -> CGFloat {
        let text = revealsPassword ? String(secret.prefix(prefix)) : String(repeating:"•",count:min(64,prefix))
        return (text as NSString).size(withAttributes:attrs).width
    }
    init(lease: NASSecureInputLease = NASSecureInputLease(),
         activeKey: @escaping (NSWindow) -> Bool = { $0.isKeyWindow && NSApp.isActive },
         pastedText: @escaping () -> String? = { NSPasteboard.general.string(forType:.string) }) {
        self.lease = lease; self.activeKey = activeKey; self.pastedText = pastedText
        super.init(frame:.zero); setAccessibilityElement(true); setAccessibilityRole(.textField)
        setAccessibilityLabel("NAS 密码（掩码输入）"); setAccessibilityHelp("可直接键入、按退格修改，或使用 Command-V 粘贴。")
        focusRingType = .exterior
        NotificationCenter.default.addObserver(self, selector:#selector(applicationResigned), name:NSApplication.didResignActiveNotification,object:NSApp)
        NotificationCenter.default.addObserver(self, selector:#selector(applicationActivated), name:NSApplication.didBecomeActiveNotification,object:NSApp)
    }
    required init?(coder:NSCoder) { return nil }
    override var intrinsicContentSize: NSSize { NSSize(width:NSView.noIntrinsicMetric,height:38) }
    override var acceptsFirstResponder: Bool { isEnabled }
    override var needsPanelToBecomeKey: Bool { true }
    override var undoManager: UndoManager? { nil }
    override func accessibilityValue() -> Any? { hasPassword ? "已输入密码" : "" }
    override func draw(_ dirtyRect:NSRect) {
        let box = NSBezierPath(roundedRect:bounds.insetBy(dx:1,dy:1),xRadius:5,yRadius:5)
        NSColor.textBackgroundColor.setFill();box.fill()
        let focused = window?.firstResponder === self
        (focused ? NSColor.keyboardFocusIndicatorColor : NSColor.separatorColor).setStroke();box.lineWidth = focused ? 2 : 1;box.stroke()
        let hint = focused && !lease.held ? "安全输入未就绪，请重新聚焦" : "在本机输入密码，或按 ⌘V 粘贴"
        let text = secret.isEmpty ? hint : visibleText
        let attrs:[NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:23),.foregroundColor:secret.isEmpty ? NSColor.secondaryLabelColor : NSColor.labelColor]
        NSGraphicsContext.saveGraphicsState();NSBezierPath(rect:bounds.insetBy(dx:5,dy:2)).addClip()
        if focused && selectedAll {NSColor.selectedTextBackgroundColor.setFill();NSBezierPath(rect:NSRect(x:7,y:4,width:displayWidth(secret.count,attrs),height:20)).fill()}
        (text as NSString).draw(at:NSPoint(x:7,y:6),withAttributes:attrs)
        if focused && !selectedAll && lease.held { let offset = displayWidth(caret,attrs);NSColor.labelColor.setFill();NSBezierPath(rect:NSRect(x:7+offset,y:5,width:1,height:18)).fill() };NSGraphicsContext.restoreGraphicsState()
    }
    override func becomeFirstResponder() -> Bool { guard isEnabled else {return false}; updateProtection(focusing:true);return true }
    override func resignFirstResponder() -> Bool { suspendProtection();return true }
    override func viewWillMove(toWindow newWindow:NSWindow?) { if newWindow !== window {suspendProtection()};super.viewWillMove(toWindow:newWindow) }
    override func mouseDown(with event:NSEvent) { if isEnabled { window?.makeFirstResponder(self) } }
    func updateProtection(focusing:Bool = false) { let ok = window.map{activeKey($0) && (focusing || $0.firstResponder === self)} ?? false;lease.update(ok && isEnabled);needsDisplay = true }
    @objc private func applicationResigned() { suspendProtection() }
    @objc private func applicationActivated() { updateProtection() }
    func suspendProtection(){lease.update(false);needsDisplay = true}
    func clear(){secret.removeAll(keepingCapacity:false);caret=0;selectedAll=false;needsDisplay=true}
    func takePassword() -> String {let result=secret;clear();return result}
    /// Commit a new value from the dedicated secure keyboard only. Never export the old buffer.
    func acceptSecureReplacement(_ value: String) {
        guard isEnabled, let window, activeKey(window), window.firstResponder === self, lease.held,
              value.utf8.count <= 4096, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return }
        clear(); if !value.isEmpty { replace(value) }
    }
    private func replace(_ text:String) {
        guard !text.isEmpty, text.utf8.count<=4096, !text.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains) else {return}
        let base = selectedAll ? "" : secret, at=selectedAll ? 0 : caret;guard base.utf8.count+text.utf8.count<=4096 else{return}
        let i=base.index(base.startIndex,offsetBy:at);let left=String(base[..<i])+text;secret=left+base[i...];caret=min(secret.count,left.count);selectedAll=false;needsDisplay=true
    }
    // Only process events dispatched to this sheet while this control holds secure input.
    fileprivate func consume(_ event:NSEvent) -> Bool {
        guard event.type == .keyDown, let window, window.firstResponder === self else{return false}
        guard event.keyCode != 48 && event.keyCode != 36 && event.keyCode != 76 && event.keyCode != 53 else{return false}
        updateProtection();guard isEnabled, lease.held, activeKey(window) else{return true}
        if event.modifierFlags.contains(.command) {
            if event.modifierFlags.intersection([.option,.control,.shift]).isEmpty {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "a":selectedAll=true;needsDisplay=true
                case "v": if let text=pastedText(){replace(text)}
                case "c","x","z":break
                default:return false
                }
            };return true
        }
        if event.modifierFlags.contains(.control) {return true}
        switch event.keyCode {
        case 51,117:
            if selectedAll { clear() } else {
                let pos = event.keyCode==51 ? caret-1 : caret
                if pos>=0 && pos<secret.count { let index=secret.index(secret.startIndex,offsetBy:pos);secret.remove(at:index);caret=pos;needsDisplay=true }
            }
        case 123:caret=selectedAll ? 0 : max(0,caret-1);selectedAll=false;needsDisplay=true
        case 124:caret=selectedAll ? secret.count : min(secret.count,caret+1);selectedAll=false;needsDisplay=true
        case 115:caret=0;selectedAll=false;needsDisplay=true
        case 119:caret=secret.count;selectedAll=false;needsDisplay=true
        default:if let s=event.characters, !s.unicodeScalars.contains(where:{(0xf700...0xf8ff).contains($0.value)}) {replace(s)}
        };return true
    }
    override func keyDown(with event:NSEvent) {if !consume(event) { super.keyDown(with:event) }}
    override func performKeyEquivalent(with event:NSEvent)->Bool { consume(event) || super.performKeyEquivalent(with:event) }
}
