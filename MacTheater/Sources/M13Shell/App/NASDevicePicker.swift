// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import dnssd

/// A service instance name is only a UI label. Only a resolved SRV target or an explicit
/// manual host is eligible for login. Never derive a hostname from the advertised label.
public struct NASDeviceSelection: Equatable, Sendable {
    public let host: String
    public let serviceName: String?
    public let interfaceIndex: UInt32?
}

struct NASServiceKey: Hashable { let name: String; let type: String; let domain: String; let interface: UInt32 }

private enum HostParser {
    static func parse(_ value: String) -> String? {
        var s = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.utf8.count <= 1024 else { return nil }
        if s.lowercased().hasPrefix("smb://") { s = String(s.dropFirst(6)); if s.hasSuffix("/") { s.removeLast() } }
        guard !s.isEmpty, s.utf8.allSatisfy({ $0 > 32 && $0 < 127 }),
              s.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\@?#%")) == nil else { return nil }
        if s.first == "[" {
            guard let end = s.firstIndex(of: "]"), ["", ":445"].contains(String(s[s.index(after:end)...])) else { return nil }
            return ipv6(String(s[s.index(after:s.startIndex)..<end]))
        }
        if s.filter({ $0 == ":" }).count > 1 { return ipv6(s) }
        if let colon = s.firstIndex(of: ":") { guard s[colon...] == ":445" else { return nil }; s = String(s[..<colon]) }
        if s.hasSuffix(".") { s.removeLast() }; s = s.lowercased()
        let labels = s.split(separator: ".", omittingEmptySubsequences: false)
        guard s.utf8.count <= 253, !s.isEmpty, labels.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 63 && $0.first != "-" && $0.last != "-" && $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 } }) else { return nil }
        // Reject truncated and legacy octal/integer IPv4 spellings rather than silently dialing a different address.
        let numeric = labels.allSatisfy { label in
            label.allSatisfy(\.isNumber) || (label.hasPrefix("0x") && label.count > 2 && label.dropFirst(2).allSatisfy(\.isHexDigit))
        }
        if numeric {
            var a = in_addr(); guard labels.count == 4, labels.allSatisfy({ $0.count == 1 || $0.first != "0" }), inet_pton(AF_INET,s,&a) == 1 else { return nil }
        }
        return s
    }
    private static func ipv6(_ s: String) -> String? {
        var a = in6_addr();guard inet_pton(AF_INET6,s,&a) == 1 else { return nil }
        var b = [CChar](repeating:0,count:Int(INET6_ADDRSTRLEN));guard inet_ntop(AF_INET6,&a,&b,socklen_t(b.count)) != nil else { return nil }
        // Unscoped link-local IPv6 is ambiguous on multi-interface hosts. Use its DNS name instead.
        let local = withUnsafeBytes(of:&a){ $0[0] == 0xfe && $0[1] & 0xc0 == 0x80 };guard !local else { return nil }
        return "[\(String(decoding:b.prefix(while:{$0 != 0}).map{UInt8(bitPattern:$0)},as:UTF8.self))]"
    }
}

/// Each operation and its C callback token share a lifetime. Registration and normal
/// teardown run on the main queue (the DNSService callback queue). No user data crosses DNS-SD.
private final class DNSOp {
    var ref: DNSServiceRef?
    weak var owner: NASDevicePicker?
    let key: NASServiceKey?
    init(_ owner: NASDevicePicker,_ key: NASServiceKey? = nil) { self.owner=owner;self.key=key }
    deinit { if let ref { DNSServiceRefDeallocate(ref) } }
}

@MainActor private final class DiscoveryFocusButton: NSButton { override var acceptsFirstResponder: Bool { isEnabled } }

@MainActor public final class NASDevicePicker: NSView, NSTextFieldDelegate {
    public let manualField = NSTextField(), deviceMenu = NSPopUpButton()
    public var onSelectionChange: (() -> Void)?
    public let discoveryButton: NSButton = DiscoveryFocusButton()
    private var toggle: NSButton { discoveryButton }
    private let hint = NSTextField(labelWithString: "未发现设备也可直接输入 IP 或 DNS 名称。")
    private var browser: DNSOp?, resolvers = [NASServiceKey:DNSOp](), hosts = [NASServiceKey:String]()
    private var selected: NASServiceKey?, menuKeys = [NASServiceKey](), expanded = false
    public var selection: NASDeviceSelection? {
        if let k=selected {
            guard let h=hosts[k], !hosts.contains(where:{ $0.key.interface != k.interface && $0.value == h }) else {return nil}
            return .init(host:h,serviceName:k.name,interfaceIndex:k.interface)
        }
        return HostParser.parse(manualField.stringValue).map{.init(host:$0,serviceName:nil,interfaceIndex:nil)}
    }
    public var host: String? { selection?.host }
    public convenience init() { self.init(frame:.zero) }
    public override init(frame:NSRect) { super.init(frame:frame);configure() }
    public required init?(coder:NSCoder) { super.init(coder:coder);configure() }
    private func configure() {
        manualField.placeholderString="IP、DNS 名称或 smb://主机/";manualField.identifier = .init("nas.host");manualField.setAccessibilityLabel("SMB 服务器地址");manualField.delegate=self
        toggle.identifier = .init("nas.discover");toggle.title="查找局域网设备";toggle.target=self;toggle.action=#selector(disclose);toggle.bezelStyle = .rounded
        deviceMenu.target=self;deviceMenu.action=#selector(chooseMenu);deviceMenu.identifier = .init("nas.devices");deviceMenu.setAccessibilityLabel("已发现的 SMB 设备")
        manualField.font = .systemFont(ofSize:23); toggle.controlSize = .large; deviceMenu.controlSize = .large; toggle.font = .systemFont(ofSize:20); deviceMenu.font = .systemFont(ofSize:20); hint.font = .systemFont(ofSize:16);hint.textColor = .secondaryLabelColor;hint.lineBreakMode = .byTruncatingTail
        let row=NSStackView(views:[toggle,deviceMenu]);row.orientation = .horizontal;row.spacing=6
        let stack=NSStackView(views:[row,manualField,hint]);stack.alignment = .leading;stack.orientation = .vertical;stack.spacing=3;stack.translatesAutoresizingMaskIntoConstraints=false;addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo:leadingAnchor),stack.trailingAnchor.constraint(equalTo:trailingAnchor),stack.topAnchor.constraint(equalTo:topAnchor),stack.bottomAnchor.constraint(equalTo:bottomAnchor),manualField.widthAnchor.constraint(equalTo:stack.widthAnchor),row.widthAnchor.constraint(lessThanOrEqualTo:stack.widthAnchor),hint.widthAnchor.constraint(lessThanOrEqualTo:stack.widthAnchor)]);rebuild()
    }
    public func setManualHost(_ raw:String) {let change=selected != nil || manualField.stringValue != raw;selected=nil;manualField.stringValue=raw;rebuild();if change {onSelectionChange?()}}
    public func controlTextDidChange(_ notification:Notification) {selected=nil;deviceMenu.selectItem(at:0);onSelectionChange?()}
    var startDiscoveryFixture: (() -> Void)?
    @objc private func disclose() {if expanded {stopDiscovery()} else {startDiscovery()}}
    public func startDiscovery() {
        guard !expanded else {return};expanded=true;toggle.title="停止查找";hint.stringValue="正在查找本地 SMB 服务；也可以手动输入。"
        if let startDiscoveryFixture { startDiscoveryFixture(); return }
        let op=DNSOp(self);let rc=DNSServiceBrowse(&op.ref,0,0,"_smb._tcp","local.",{_,flags,index,error,name,type,domain,ctx in
            guard let ctx else{return};let token=Unmanaged<DNSOp>.fromOpaque(ctx).takeUnretainedValue()
            let k:NASServiceKey? = if let name,let type,let domain,let n=String(validatingCString:name),let t=String(validatingCString:type),let d=String(validatingCString:domain) {.init(name:n,type:t,domain:d,interface:index)} else {nil}
            MainActor.assumeIsolated { guard let p=token.owner,p.browser === token else{return};if error != 0 {p.discoveryFailed();return};guard let k else{return};p.browse(k,add: flags & kDNSServiceFlagsAdd != 0) }
        },Unmanaged.passUnretained(op).toOpaque());guard rc==0,let ref=op.ref,DNSServiceSetDispatchQueue(ref,.main)==0 else {discoveryFailed();return};browser=op
    }
    private func discoveryFailed(){stopDiscovery();hint.stringValue="局域网发现不可用，可手动输入 IP 或 DNS 名称。"}
    public func stopDiscovery(){expanded=false;browser=nil;resolvers.removeAll();let wasSelected=selected != nil;selected=nil;hosts.removeAll();if wasSelected {manualField.stringValue=""};toggle.title="查找局域网设备";hint.stringValue="未发现设备也可直接输入 IP 或 DNS 名称。";rebuild();if wasSelected {onSelectionChange?()}}
    public override func viewDidMoveToWindow() {super.viewDidMoveToWindow();if window==nil && expanded { stopDiscovery() }}
    private func browse(_ k:NASServiceKey,add:Bool){
        guard k.interface>0,k.domain.lowercased()=="local.",k.type.lowercased().trimmingCharacters(in:CharacterSet(charactersIn:"."))=="_smb._tcp" else {return}
        if !add {resolvers[k]=nil;record(k,host:nil,port:0);return}
        guard resolvers[k]==nil, resolvers.count<64 else{return};let op=DNSOp(self,k)
        let rc=DNSServiceResolve(&op.ref,0,k.interface,k.name,k.type,k.domain,{_,_,ifid,err,_,hostname,port,_,_,ctx in
            guard let ctx else{return};let token=Unmanaged<DNSOp>.fromOpaque(ctx).takeUnretainedValue();let h=hostname.flatMap{String(validatingCString:$0)}
            MainActor.assumeIsolated{guard let p=token.owner,let key=token.key,p.resolvers[key] === token else{return};p.record(key,host:err==0 && ifid==key.interface ? h:nil,port:UInt16(bigEndian:port))}
        },Unmanaged.passUnretained(op).toOpaque());guard rc==0,let ref=op.ref,DNSServiceSetDispatchQueue(ref,.main)==0 else{return};resolvers[k]=op
    }
    /// Testable SRV boundary. Preserve service+interface identity and invalidate a vanished/remapped selection.
    func record(_ k:NASServiceKey,host raw:String?,port:UInt16){
        let before=selection;let old=hosts[k];let h = port==445 ? raw.flatMap { host -> String? in
            guard host.rangeOfCharacter(from:CharacterSet(charactersIn:"/:@?#[]%"))==nil else{return nil};return HostParser.parse(host)
        }:nil;hosts[k]=h
        if let chosen=selected, (chosen==k && old != h || selection==nil) {selected=nil;manualField.stringValue="";hint.stringValue="所选设备已变化，请重新选择并确认地址。"}
        rebuild();if expanded && selected == nil && !hosts.isEmpty {hint.stringValue="发现 \(hosts.count) 台 SMB 设备。Tab 或手柄向下到列表，用左右键选择，A 确认。"};if before != selection {onSelectionChange?()}
    }
    private func rebuild(){
        deviceMenu.isHidden = hosts.isEmpty;deviceMenu.removeAllItems();deviceMenu.addItem(withTitle:"手动输入");menuKeys=hosts.keys.sorted{($0.name,$0.interface)<($1.name,$1.interface)}
        for k in menuKeys {let label=k.name.unicodeScalars.filter{!CharacterSet.controlCharacters.contains($0)}.map(String.init).joined();var buf=[CChar](repeating:0,count:Int(IF_NAMESIZE));let iface=if_indextoname(k.interface,&buf).map{String(cString:$0)} ?? "#\(k.interface)";deviceMenu.addItem(withTitle:"\(label) — \(hosts[k] ?? "") (\(iface))")}
        if let selected,let index=menuKeys.firstIndex(of:selected){deviceMenu.selectItem(at:index+1)}else{deviceMenu.selectItem(at:0)}
    }
    @objc private func chooseMenu(){let i=deviceMenu.indexOfSelectedItem;selectService(i>0 && i<=menuKeys.count ? menuKeys[i-1]:nil)}
    func selectService(_ key:NASServiceKey?) {let prior=selection;selected=key;manualField.stringValue=key.flatMap{hosts[$0]} ?? "";if key != nil && selection==nil {selected=nil;manualField.stringValue="";hint.stringValue="设备地址在不同网卡上重复，请明确输入唯一地址。";rebuild()};if prior != selection {onSelectionChange?()}}
}
