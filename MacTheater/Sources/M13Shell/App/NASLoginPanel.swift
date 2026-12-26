// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// The entered secret goes only to the injected local authentication operation.
/// This window never writes credentials, accesses the network, or formats backend errors.
/// The panel stays intentionally short: connect, optional share name, remember, show password.
@MainActor private final class LoginSheetWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    var routeKey: ((NSEvent) -> Bool)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, routeKey?(event) == true { return }
        super.sendEvent(event)
    }
}

@MainActor private final class LoginFormDocument: NSView { override var isFlipped: Bool { true } }

@MainActor public final class NASLoginPanel: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    public enum Failure: Error { case authentication, unavailable, credentialStore, mountDenied, mountVerification, cleanup, cancelled, catalog(CatalogIssue) }
    public enum CatalogIssue: String, Sendable {
        case catalogAccessDenied, catalogNoPasswordPrompt, catalogRepeatedPrompt, catalogTTY, catalogTool, catalogAuthRejected, catalogUnverified, accountPolicy, network, timeout
        case incompatible = "protocol"
        public var message: String {
            switch self {
            case .catalogAccessDenied: "服务器拒绝列出共享；如知道共享名，可在下方填写后直接连接。"
            case .catalogNoPasswordPrompt: "系统未请求密码，无法确认本次身份。"
            case .catalogRepeatedPrompt: "系统重复请求密码，已停止本次认证。"
            case .catalogTTY: "本机安全输入通道未就绪。"
            case .catalogTool: "本机 SMB 目录工具未正常完成。"
            case .catalogAuthRejected: "服务器拒绝了登录，请核对账号和密码。"
            case .catalogUnverified: "无法核实共享列表，未接受该列表。"
            case .accountPolicy: "服务器账号策略拒绝了登录。"
            // 1.4.0 NAS 排查：1.3.8 新包的 NAS 失败是 macOS 本地网络授权（NECP 丢弃出站 SMB）
            // 而非路径变化；此提示直接引导用户检查/重开本地网络开关，避免只看到“网络不可达”。
            case .network: "网络或服务器不可达。若同一 Wi-Fi 下其他设备能访问 NAS，请到 系统设置 → 隐私与安全性 → 本地网络，确认 MacTheater 已开启；将 MacTheater 开关关再开（或重新打开 App）后重试。"
            case .timeout: "服务器没有及时响应。"
            case .incompatible: "当前 SMB 协议或目录响应不兼容。"
            }
        }
    }
    public typealias Login = @MainActor (_ host: String, _ user: String, _ password: String, _ remember: Bool) async throws -> Bool
    public typealias Forget = @MainActor (_ host: String, _ user: String) async throws -> Void

    public var knownShareLogin: (@MainActor (String,String,String,String,Bool) async throws -> Bool)?
    private let knownShare=NSTextField(), softShare=NSButton()
    private let initialHost: String, initialShare: String, initialUser: String
    private let picker = NASDevicePicker()
    private let login: Login, forget: Forget
    private var panel: NSPanel?
    public var onDeferSetup: (@MainActor () -> Void)? { didSet { later.isHidden = onDeferSetup == nil } }
    private let later = NSButton(), managementBack = NSButton(), cinemaHome = NSButton()
    public var onReturnToManagement: (@MainActor () -> Void)? { didSet { managementBack.isHidden = onReturnToManagement == nil } }
    public var onEnterCinemaHome: (@MainActor () -> Void)? { didSet { cinemaHome.isHidden = onEnterCinemaHome == nil } }
    @objc private func managementNavigation(_ sender:NSButton) {
        guard !busy || submission != nil, let action = (sender === managementBack ? onReturnToManagement : onEnterCinemaHome) else { return }
        dismiss(); action()
    }
    public var onDismissed: (@MainActor () -> Void)?
    public var onAuthenticated: (@MainActor (Bool) -> Void)?
    private var selectionRevision: UInt64 = 0
    private var submission: UUID?
    private var busy = false, confirmingForget = false
    private let account = NSTextField()
    private var password = NASMaskedPasswordInput()
    private let remember = NSButton(checkboxWithTitle: "记住密码（下次自动连接）", target: nil, action: nil)
    private let showPassword = NSButton(checkboxWithTitle: "显示密码", target: nil, action: nil)
    private let status = NSTextField(wrappingLabelWithString: "")
    public var ordinaryText: PadText? { didSet { softHost.isHidden = ordinaryText == nil; softUser.isHidden = ordinaryText == nil; softShare.isHidden = ordinaryText == nil } }
    private let softHost = NSButton(), softUser = NSButton()
    public var secureText: (@MainActor () async -> String?)? { didSet { softSecret.isHidden = secureText == nil } }
    private let softSecret = NSButton(), scroll = NSScrollView()
    private let document = LoginFormDocument()
    var windowAcceptsPadInput: (NSWindow) -> Bool = { NSApp.isActive && $0.isKeyWindow }
    private let connect = NSButton(), remove = NSButton(), closeButton = NSButton()

    public init(host: String = "", share: String = "", user: String = "",
                login: @escaping Login, forget: @escaping Forget) {
        self.initialHost = host; self.initialShare = share; self.initialUser = user
        self.login = login; self.forget = forget
        super.init()
    }

    // For window-local responder tests only; production always uses real system secure input.
    func usePasswordControlForTesting(_ input:NASMaskedPasswordInput) { precondition(panel == nil);password=input }

    public func present(relativeTo parent: NSWindow? = nil) {
        let window = makeWindow()
        if window.isVisible || window.sheetParent != nil { window.makeKey(); return }
        // Do not supersede a different sheet belonging to the host.
        if let parent, let other = parent.attachedSheet { other.makeKey(); return }
        selectionRevision &+= 1; clearPassword(); remember.state = .on; showPassword.state = .off; password.revealsPassword = false
        connect.title = "连接"; resetForget(); status.stringValue = "输入服务器和账号即可连接；共享名可留空。"
        closeButton.title = "取消"
        // A panel attached to a borderless cinema host occupies its available page. On a
        // small host the viewport shrinks, not the form: Tab/pad focuses and scrolls controls.
        let screen = parent?.screen ?? NSScreen.main
        let available = parent?.contentLayoutRect.size ?? screen?.visibleFrame.size ?? NSSize(width: 960, height: 640)
        let ceiling = screen?.frame.size ?? available
        let viewport = NSSize(width:max(1,min(available.width,ceiling.width)),height:max(1,min(available.height,ceiling.height)))
        window.contentMinSize = .zero;window.contentMaxSize = NSSize(width:100_000,height:100_000)
        window.setContentSize(viewport);window.contentMinSize = viewport;window.contentMaxSize = viewport
        if let actions = later.superview as? NSStackView { actions.orientation = available.width < 600 ? .vertical : .horizontal }
        if let cell = remember.cell as? NSButtonCell { cell.wraps = true; cell.lineBreakMode = .byWordWrapping }
        if let parent { parent.beginSheet(window) } else { window.center(); window.makeKeyAndOrderFront(nil) }
        let initial: NSControl = picker.discoveryButton
        window.contentView?.layoutSubtreeIfNeeded();window.makeFirstResponder(initial);initial.scrollToVisible(initial.bounds)
    }

    // Internal so offscreen tests exercise the actual controls without opening the user's window.
    func makeWindow() -> NSPanel {
        if let panel { return panel }
        let window = LoginSheetWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        window.title = "NAS 登录"; window.isReleasedWhenClosed = false; window.isRestorable = false
        window.sharingType = .none; window.delegate = self
        account.delegate = self; account.stringValue = initialUser; account.placeholderString = "共享账号"; account.identifier = .init("nas.user")
        password.identifier = .init("nas.password")
        account.setAccessibilityLabel("NAS 账号"); password.setAccessibilityLabel("NAS 密码")
        remember.state = .on; remember.identifier = .init("nas.remember")
        showPassword.state = .off; showPassword.identifier = .init("nas.showPassword"); showPassword.target = self; showPassword.action = #selector(toggleShowPassword)
        func button(_ b: NSButton, _ title: String, _ action: Selector, _ id: String) {
            b.title = title; b.bezelStyle = .rounded; b.target = self; b.action = action; b.identifier = .init(id)
        }
        knownShare.stringValue=initialShare; knownShare.placeholderString="可选：已知共享名（不含路径）";knownShare.identifier = .init("nas.knownShare");knownShare.setAccessibilityLabel("已知共享名");knownShare.delegate=self
        button(softShare,"共享名屏幕键盘",#selector(requestOrdinary(_:)),"nas.keyboard.share");softShare.isHidden=ordinaryText == nil
        button(connect, "连接", #selector(submit), "nas.connect"); connect.keyEquivalent = "\r"
        button(remove, "忘记此账号", #selector(forgetPressed), "nas.forget")
        button(closeButton, "取消", #selector(dismiss), "nas.close"); closeButton.keyEquivalent = "\u{1b}"
        status.identifier = .init("nas.status"); status.maximumNumberOfLines = 0
        picker.identifier = .init("nas.picker"); picker.setManualHost(initialHost)
        picker.onSelectionChange = { [weak self] in
            guard let self else { return }; self.selectionRevision &+= 1; self.clearPassword(); self.resetForget()
            self.status.stringValue = self.picker.host == nil ? "请选择设备或填写 SMB 服务器地址。" : "设备已更改，请核对账号和密码。"
        }
        let title = NSTextField(labelWithString:"连接 NAS"), endpoint = NSTextField(labelWithString: "SMB 服务器")
        title.font = .systemFont(ofSize: 32, weight: .semibold)
        button(softHost, "地址屏幕键盘", #selector(requestOrdinary(_:)), "nas.keyboard.host");softHost.isHidden = ordinaryText == nil
        button(softUser, "账号屏幕键盘", #selector(requestOrdinary(_:)), "nas.keyboard.user");softUser.isHidden = ordinaryText == nil
        button(softSecret, "使用手柄密码键盘", #selector(requestSecureKeyboard), "nas.keyboard.secret"); softSecret.isHidden = secureText == nil
        button(later, "稍后设置 NAS", #selector(deferSetup), "nas.defer"); later.isHidden = onDeferSetup == nil
        let userTitle = NSTextField(labelWithString:"账号"), secretTitle = NSTextField(labelWithString:"密码")
        for field in [endpoint,userTitle,secretTitle,status] { field.font = .systemFont(ofSize:20) }; account.font = .systemFont(ofSize:23)
        for button in [remember,showPassword,connect,remove,closeButton,later,softSecret,softHost,softUser] { button.font = .systemFont(ofSize:18); button.controlSize = .large }
        let buttons = NSStackView(views:[later,remove,closeButton,connect]);buttons.spacing=8
        let options = NSStackView(views:[remember,showPassword]); options.orientation = .horizontal; options.spacing = 18
        let stack = NSStackView(views:[title,endpoint,picker,softHost,userTitle,account,softUser,knownShare,softShare,secretTitle,password,softSecret,options,status,buttons]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        button(managementBack,"返回管理主窗口",#selector(managementNavigation(_:)),"nas.management"); managementBack.isHidden = onReturnToManagement == nil
        button(cinemaHome,"关闭管理并进入影院主页",#selector(managementNavigation(_:)),"nas.cinema"); cinemaHome.isHidden = onEnterCinemaHome == nil
        stack.addArrangedSubview(managementBack); stack.addArrangedSubview(cinemaHome)
        let content = NSView(); window.contentView = content; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        scroll.documentView = document; content.addSubview(scroll); document.addSubview(stack)
        for view in [scroll,document,stack] { view.translatesAutoresizingMaskIntoConstraints = false }
        let guide = NSStackView(); guide.orientation = .horizontal; guide.spacing = 10; guide.wantsLayer = true
        guide.layer?.cornerRadius = 8; guide.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.76).cgColor
        guide.edgeInsets = NSEdgeInsets(top:4,left:10,bottom:4,right:10)
        for (key,action) in [("↕","选择"),("← →","切换设备"),("A","确认"),("B","返回"),("LB/RB","系统音量")] {
            let cap = NSTextField(labelWithString:key), label = NSTextField(labelWithString:action)
            cap.font = .systemFont(ofSize:13,weight:.bold); cap.textColor = .white; cap.alignment = .center; cap.wantsLayer = true
            cap.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor; cap.layer?.cornerRadius = 3
            cap.widthAnchor.constraint(greaterThanOrEqualToConstant:19).isActive = true
            label.font = .systemFont(ofSize:13,weight:.medium); label.textColor = .white
            let item = NSStackView(views:[cap,label]); item.spacing = 4; guide.addArrangedSubview(item)
        }
        guide.translatesAutoresizingMaskIntoConstraints = false; content.addSubview(guide)
        NSLayoutConstraint.activate([guide.leadingAnchor.constraint(equalTo:content.leadingAnchor,constant:20),guide.bottomAnchor.constraint(equalTo:content.bottomAnchor,constant:-6)])
        let clip = scroll.contentView
        NSLayoutConstraint.activate([scroll.leadingAnchor.constraint(equalTo:content.leadingAnchor),scroll.trailingAnchor.constraint(equalTo:content.trailingAnchor),scroll.topAnchor.constraint(equalTo:content.topAnchor),scroll.bottomAnchor.constraint(equalTo:guide.topAnchor,constant:-4),document.widthAnchor.constraint(equalTo:clip.widthAnchor),stack.centerXAnchor.constraint(equalTo:document.centerXAnchor),stack.leadingAnchor.constraint(greaterThanOrEqualTo:document.leadingAnchor,constant:16),stack.topAnchor.constraint(equalTo:document.topAnchor,constant:16),stack.bottomAnchor.constraint(equalTo:document.bottomAnchor,constant:-20),picker.widthAnchor.constraint(equalTo:stack.widthAnchor),account.widthAnchor.constraint(equalTo:stack.widthAnchor),knownShare.widthAnchor.constraint(equalTo:stack.widthAnchor),password.widthAnchor.constraint(equalTo:stack.widthAnchor),status.widthAnchor.constraint(equalTo:stack.widthAnchor)])
        let wide = stack.widthAnchor.constraint(equalTo:document.widthAnchor,constant:-32);wide.priority = .defaultHigh;wide.isActive = true
        picker.discoveryButton.nextKeyView = picker.deviceMenu; picker.deviceMenu.nextKeyView = picker.manualField; picker.manualField.nextKeyView = account; account.nextKeyView = password; password.nextKeyView = remember; remember.nextKeyView = showPassword
        showPassword.nextKeyView = connect; connect.nextKeyView = remove; remove.nextKeyView = closeButton; closeButton.nextKeyView = picker.discoveryButton
        window.initialFirstResponder = picker.discoveryButton
        window.routeKey = { [weak self] in self?.routeKey($0) ?? false }
        self.panel = window; return window
    }

    public func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === account || notification.object as? NSTextField === knownShare else { return }
        selectionRevision &+= 1; clearPassword(); resetForget()
    }

    /// Tab and controller use exactly the same displayed, enabled controls and traversal order.
    private var focusableControls: [NSControl] {
        [picker.discoveryButton, picker.deviceMenu, picker.manualField, softHost, account, softUser, knownShare, softShare, password, softSecret, remember, showPassword, later, remove, closeButton, connect, managementBack, cinemaHome].filter { $0.isEnabled && !$0.isHiddenOrHasHiddenAncestor }
    }

    // Local field editors keep normal typing, selection, paste and IME keys. Tab explicitly
    // cycles buttons even when macOS full keyboard access is off; no global event monitor.
    private func routeKey(_ event: NSEvent) -> Bool {
        guard let window = panel,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if busy { if event.keyCode == 53 { dismiss(); return true }; return false }
        if let editor = window.firstResponder as? NSTextView, editor.hasMarkedText() { return false }
        let chain = focusableControls
        let current = chain.firstIndex { view in
            if window.firstResponder === view { return true }
            if let editor = (view as? NSTextField)?.currentEditor() { return window.firstResponder === editor }
            return false
        }
        switch event.keyCode {
        case 48:
            guard !chain.isEmpty else { return true }
            let step = event.modifierFlags.contains(.shift) ? -1 : 1
            let i = ((current ?? (step == 1 ? -1 : 0)) + step + chain.count) % chain.count
            window.makeFirstResponder(chain[i]); chain[i].scrollToVisible(chain[i].bounds); return true
        case 36,76:
            // Preserve the explicit focus action (e.g. Done), not always the default Connect.
            guard !event.isARepeat else { return true }
            if let current, chain[current] === picker.deviceMenu { picker.deviceMenu.performClick(nil) }
            else if let current, let button = chain[current] as? NSButton { button.performClick(nil) }
            else if let current, chain[current] === picker.manualField { window.makeFirstResponder(account) }
            else if let current, chain[current] === account { window.makeFirstResponder(knownShare) }
            else if let current, chain[current] === knownShare { window.makeFirstResponder(password) }
            else { submit() }
            return true
        case 53: dismiss(); return true
        default: return false
        }
    }

    /// Only the foreground NAS sheet can consume these inputs; never dispatch synthetic OS events.
    public enum PadKey { case previous, next, left, right, confirm, back }
    public typealias PadText = @MainActor (String, String, Bool) async -> String?
    private var editingViaPad = false
    public func handlePad(_ key: PadKey, text: @escaping PadText) {
        guard !editingViaPad, let window = panel, windowAcceptsPadInput(window) else { return }; if busy { if key == .back { dismiss() }; return }
        let chain = focusableControls
        guard !chain.isEmpty else { return }
        let index = chain.firstIndex { control in
            if window.firstResponder === control { return true }
            guard let editor = (control as? NSTextField)?.currentEditor() else { return false }
            return window.firstResponder === editor
        }
        switch key {
        case .previous, .next, .left, .right:
            let step = key == .previous || key == .left ? -1 : 1
            if let index, chain[index] === picker.deviceMenu, key == .left || key == .right {
                let menu = picker.deviceMenu, next = menu.indexOfSelectedItem + step
                guard next >= 0, next < menu.numberOfItems else { return }
                menu.selectItem(at: next); _ = menu.sendAction(menu.action, to: menu.target)
            } else {
                let next = ((index ?? (step > 0 ? -1 : 0)) + step + chain.count) % chain.count
                window.makeFirstResponder(chain[next]); chain[next].scrollToVisible(chain[next].bounds)
            }
        case .back: dismiss()
        case .confirm:
            guard let index else { window.makeFirstResponder(chain[0]); return }
            let control = chain[index]
            if control === picker.deviceMenu { window.makeFirstResponder(picker.selection?.serviceName == nil ? picker.manualField : account); return }
            if let button = control as? NSButton { button.performClick(nil); return }
            confirmPadField(control, in: window, text: text)
        }
    }

    /// Passwords never enter the generic presenter, even in its masked mode.
    func confirmPadField(_ control: NSControl, in window: NSWindow, text: @escaping PadText) {
        if control === password { requestSecureKeyboard(); return }
        let host = control === picker.manualField
        guard host || control === account || control === knownShare, let field = control as? NSTextField else { return }
        let isShare=control === knownShare
        let initial = field.stringValue, revision = selectionRevision, user = account.stringValue
        editingViaPad = true
        Task { @MainActor [weak self, weak window] in
            guard let self else { return }; defer { editingViaPad = false }
            guard let window, windowAcceptsPadInput(window) else { return }
            let value = await text(initial, host ? "输入服务器地址" : (isShare ? "输入共享名" : "输入 NAS 账号"), false)
            guard let value, windowAcceptsPadInput(window), !busy,
                  selectionRevision == revision, account.stringValue == user else { return }
            if host { picker.setManualHost(value) }
            else if isShare {self.knownShare.stringValue=value; self.clearPassword()}
            else { if account.stringValue != value { clearPassword() }; account.stringValue = value }
        }
    }

    @objc private func requestOrdinary(_ sender: NSButton) {
        guard !busy,!editingViaPad,let panel,windowAcceptsPadInput(panel),let ordinaryText else { return }
        let field = sender === softHost ? picker.manualField : (sender === softShare ? knownShare : account)
        panel.makeFirstResponder(field);confirmPadField(field,in:panel,text:ordinaryText)
    }

    @objc private func requestSecureKeyboard() {
        guard !busy, !editingViaPad, let panel, windowAcceptsPadInput(panel), panel.makeFirstResponder(password) else { return }
        password.updateProtection()
        guard let secureText else { status.stringValue = "请用实体键盘在本机输入密码。"; return }
        guard password.secureEntryHeld else { status.stringValue = "安全输入未就绪，请重新聚焦。"; return }
        let revision = selectionRevision, user = account.stringValue, selected = picker.selection
        editingViaPad = true
        Task { @MainActor [weak self,weak panel] in
            guard let self else { return }; defer { editingViaPad = false }
            guard let panel, windowAcceptsPadInput(panel), panel.firstResponder === password,
                  revision == selectionRevision, user == account.stringValue, selected == picker.selection else { return }
            guard let value = await secureText(), !busy, windowAcceptsPadInput(panel), panel.firstResponder === password,
                  revision == selectionRevision, user == account.stringValue, selected == picker.selection else { return }
            password.updateProtection(); password.acceptSecureReplacement(value)
        }
    }
    @objc private func toggleShowPassword() { password.revealsPassword = showPassword.state == .on }
    @objc private func deferSetup() {
        guard !busy, let action = onDeferSetup else { return }
        onDeferSetup = nil; dismiss(); action()
    }
    private func clearPassword() { password.clear() }
    private func resetForget() { confirmingForget = false; remove.title = "忘记此账号"; account.isEnabled = !busy }
    private func setBusy(_ value: Bool) {
        busy = value
        if value {password.suspendProtection()}
        [account, knownShare, softShare, password, remember, showPassword, connect, remove, softSecret, softHost, softUser, later].forEach { $0.isEnabled = !value }
        picker.discoveryButton.isEnabled = !value; picker.deviceMenu.isEnabled = !value; picker.manualField.isEnabled = !value
        closeButton.isEnabled = !value || submission != nil; panel?.standardWindowButton(.closeButton)?.isEnabled = closeButton.isEnabled
    }
    private func username() -> String? {
        let value = account.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 255, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            status.stringValue = "请输入有效的共享账号。"; return nil
        }
        return value
    }
    @objc func submit() {
        guard !busy else { return }; guard let host = picker.host else { clearPassword(); status.stringValue = "请选择设备或填写有效的服务器地址。"; return }; guard let user = username() else { return }; resetForget()
        let selection = picker.selection, revision = selectionRevision
        let secret = password.takePassword(), requested = remember.state == .on
        let share=knownShare.stringValue
        guard share.isEmpty || (share != "." && share != ".." && share.utf8.count<=255 && !share.contains("/") && !share.contains("\\") && !share.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains)) else {status.stringValue="请输入单个共享名，而不是路径或网址。";return}
        guard !secret.isEmpty, secret.utf8.count <= 4096, !secret.utf8.contains(0) else {
            clearPassword(); status.stringValue = "请输入密码。"; return
        }
        let attempt = UUID(), completion = onAuthenticated; submission = attempt
        clearPassword(); setBusy(true); status.stringValue = "正在连接…"
        Task { @MainActor in
            defer {
                if submission == attempt { submission = nil; setBusy(false) }
            }
            do {
                let remembered:Bool
                if !share.isEmpty {guard let knownShareLogin else {throw Failure.unavailable}; remembered=try await knownShareLogin(host,user,share,secret,requested)}
                else {remembered=try await login(host,user,secret,requested)}
                guard submission == attempt else { return }
                guard revision == selectionRevision, picker.selection == selection, username() == user else {
                    status.stringValue = "设备选择已变化，请重新确认。"; return
                }
                status.stringValue = remembered ? "已连接，下次自动复用密码。" : "已连接（本次未保存密码）。"
                // Dismiss the authenticated sheet before dispatching exactly one route. A failed
                // credential save still represents a verified connection, never a saved password.
                guard let panel, panel.sheetParent != nil || panel.isVisible else { return }
                submission = nil; setBusy(false); dismiss(); completion?(remembered)
            } catch let reason as Failure {
                guard submission == attempt else { return }
                connect.title = "重新输入并连接"
                switch reason {
                case .catalog(let issue): status.stringValue = issue.message
                case .authentication: status.stringValue = "账号或密码不正确。"
                case .unavailable: status.stringValue = "无法连接，请检查网络或服务器；若其他设备可访问 NAS，请检查本地网络授权。"
                case .mountDenied: status.stringValue = "系统或共享拒绝访问；这不表示密码错误。"
                case .mountVerification: status.stringValue = "未能确认本次只读挂载，已停止。"
                case .cleanup: status.stringValue = "上次连接未清理，请先检查。"
                case .credentialStore: status.stringValue = "无法复用或保存本机密码。"
                case .cancelled: status.stringValue = "已取消；本次未访问 NAS。"
                }
            } catch { guard submission == attempt else { return }; connect.title="重新输入并连接"; status.stringValue = "登录未完成，请核对服务器、账号和共享。" }
        }
    }
    @objc func forgetPressed() {
        guard !busy else { return }; guard let host = picker.host else { clearPassword(); status.stringValue = "请先选择服务器。"; return }; guard let user = username() else { return }; clearPassword()
        if !confirmingForget {
            confirmingForget = true; remove.title = "确认忘记"; status.stringValue = "再按一次将删除本机保存的密码。"
            account.isEnabled = false; return
        }
        resetForget(); setBusy(true); status.stringValue = "正在删除本机密码…"
        Task { @MainActor in
            defer { self.setBusy(false) }
            do { try await forget(host, user); status.stringValue = "已删除本机保存的密码。"; closeButton.title = "完成" }
            catch { status.stringValue = "删除失败，请重试。" }
        }
    }
    @objc func dismiss() {
        guard let panel, !busy || submission != nil else { return }
        submission = nil; setBusy(false)
        selectionRevision &+= 1; clearPassword(); resetForget(); account.isEnabled = true
        password.suspendProtection()
        picker.stopDiscovery()
        if let parent = panel.sheetParent { parent.endSheet(panel); panel.orderOut(nil) } else { panel.orderOut(nil) }
        let notify = onDismissed; onDismissed = nil; notify?()
    }
    public private(set) var padFocusSince: TimeInterval?
    public func windowDidBecomeKey(_ n:Notification) { padFocusSince = ProcessInfo.processInfo.systemUptime; password.updateProtection() }
    public func windowDidResignKey(_ n:Notification) { padFocusSince = nil; password.suspendProtection() }
    public func windowWillClose(_ n:Notification) { selectionRevision &+= 1; submission=nil;password.suspendProtection();clearPassword() }
    public func windowShouldClose(_ sender: NSWindow) -> Bool { dismiss(); return false }
}
