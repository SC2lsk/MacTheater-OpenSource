// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import M13Shell

/// The page is passive until a button is pressed. All results stay inside the page.
@MainActor final class CinemaNASManagement: NSStackView {
    private let home: CinemaNASHome
    private let identity = NSTextField(labelWithString: ""), share = NSPopUpButton()
    private let path = NSTextField(), granted = NSPopUpButton(), status = NSTextField(wrappingLabelWithString: "")
    private let suggestions=NSPopUpButton()
    private var candidates:[[String]]=[]
    private var displayed: [[String]] = []
    private var running = false

    init(home: CinemaNASHome) {
        self.home=home; super.init(frame:.zero)
        orientation = .vertical; alignment = .leading; spacing = 8
        let description = NSTextField(wrappingLabelWithString:"连接 NAS 后先选择共享，再授权目录。一键授权会给全部共享的所有目录读写权限。新授权会保留以前的目录。登录成功后会记住密码和授权，下次不用重新输入。")
        addArrangedSubview(description); addArrangedSubview(identity)
        func button(_ text:String,_ action:Selector)->NSButton { NSButton(title:text,target:self,action:action) }
        addArrangedSubview(button("连接 NAS（发现 / 手动）",#selector(login)))
        addArrangedSubview(NSTextField(labelWithString:"已验证的共享")); addArrangedSubview(share)
        share.target=self; share.action = #selector(changed)
        path.placeholderString="/影片/动画（输入 / 授权整个共享）"; path.widthAnchor.constraint(greaterThanOrEqualToConstant:230).isActive=true
        addArrangedSubview(path)
        addArrangedSubview(NSStackView(views:[button("授予此目录只读权限",#selector(add)), button("授予此目录读写权限",#selector(addReadWrite))]))
        addArrangedSubview(NSStackView(views:[button("一键授权全部目录（只读）",#selector(grantAllReadOnly)), button("一键授权全部目录（读写）",#selector(grantAllReadWrite))]))
        addArrangedSubview(NSTextField(labelWithString:"已授权目录")); addArrangedSubview(granted)
        addArrangedSubview(NSStackView(views:[button("刷新授权",#selector(refresh)), button("撤销所选",#selector(remove)),button("记住所选路径",#selector(rememberPath))]));
        addArrangedSubview(NSTextField(labelWithString:"已记住的路径（不是访问权限）")); addArrangedSubview(suggestions)
        addArrangedSubview(button("重新验证并授予所选路径",#selector(restore))); addArrangedSubview(status)
        updateIdentity()
    }
    required init?(coder:NSCoder) { fatalError("Programmatic view") }
    private func updateIdentity() {
        identity.stringValue=home.accountDescription; share.removeAllItems(); share.addItems(withTitles:home.shareNames); changed()
    }
    private func loadCandidates() {
        suggestions.removeAllItems(); candidates=[];guard let s=share.titleOfSelectedItem else{return}
        do {candidates=try home.rememberedRoots(share:s);for p in candidates {suggestions.addItem(withTitle:"/"+p.joined(separator:"/"))}}
        catch {status.stringValue="无法安全读取已记住的路径；未授予任何新权限。"}
    }
    @objc private func rememberPath(){let i=granted.indexOfSelectedItem;guard !running,let s=share.titleOfSelectedItem,displayed.indices.contains(i) else{return};do {try home.rememberRoot(share:s,parts:displayed[i]);loadCandidates();status.stringValue="已记住路径。登录和目录授权都会保留到下次。"} catch {status.stringValue="路径未保存，请检查本机目录权限。"}}
    @objc private func restore(){let i=suggestions.indexOfSelectedItem;guard let s=share.titleOfSelectedItem,candidates.indices.contains(i) else{return};let p=candidates[i];perform {self.show(try await self.home.changeGrant("grant",share:s,parts:p));return "已恢复该目录授权。"}}
    @objc private func changed(){
        displayed=[]; granted.removeAllItems(); loadCandidates()
        guard let s=share.titleOfSelectedItem, !home.shareNames.isEmpty else {
            status.stringValue="选择共享后可输入路径并授权。"; return
        }
        perform {
            let rows=try await self.home.changeGrant("grants",share:s,parts:nil)
            self.show(rows)
            return rows.isEmpty ? "这个共享还没有授权目录。" : "共有 \(rows.count) 项目录授权"
        }
    }
    private func show(_ rows:[[String]]) {
        displayed=rows; granted.removeAllItems()
        for (index,row) in rows.enumerated() {
            let mode = home.grantMode(at:index) == "readWrite" ? "读写" : "只读"
            granted.addItem(withTitle:"/"+row.joined(separator:"/")+" · "+mode)
        }
    }
    private func perform(_ body:@escaping @MainActor () async throws -> String) {
        guard !running else {return};running=true; share.isEnabled=false;status.stringValue="正在处理…"
        Task { defer {running=false;share.isEnabled=true}; do {status.stringValue=try await body()}
            catch {switch error as? NASLoginPanel.Failure {
                case .catalog(let issue):status.stringValue=issue.message
                case .mountDenied:status.stringValue="系统或共享拒绝访问；若为网络卷权限，请到 系统设置 → 隐私与安全性 → 文件与文件夹 → 网络卷 允许 MacTheater。"
                case .mountVerification:status.stringValue="未能确认本次只读挂载，已停止。"
                case .authentication:status.stringValue="账号或密码不正确。"
                case .credentialStore:status.stringValue="本机没有可复用的密码，请重新输入一次。"
                case .cancelled:status.stringValue="已取消。"
                default:status.stringValue="未完成：请确认共享在线、目录存在且不与现有授权重叠。"
            }} }
    }
    @objc private func login(){
        guard !running, let window else {return}
        if home.hasSavedAccount() {
            home.activateFromMenu(window, onVerified:{[weak self] _ in self?.updateIdentity()})
        } else {
            home.present(window,fromManagement:true,onVerified:{[weak self] _ in self?.updateIdentity()})
        }
    }
    @objc private func refresh(){guard let s=share.titleOfSelectedItem else{return}; perform {let rows=try await self.home.changeGrant("grants",share:s,parts:nil);self.show(rows);return "共有 \(rows.count) 项目录授权"}}
    @objc private func grantAllReadOnly(){ grantAll("readOnly") }
    @objc private func grantAllReadWrite(){ grantAll("readWrite") }
    private func grantAll(_ mode:String){
        guard !home.shareNames.isEmpty else{status.stringValue="请先连接 NAS。";return}
        perform {
            try await self.home.grantAllShares(mode:mode)
            if let s=self.share.titleOfSelectedItem {
                self.show(try await self.home.changeGrant("grants",share:s,parts:nil))
            }
            return mode == "readWrite"
                ? "已授权全部共享的所有目录（读写记录已保存）。"
                : "已授权全部共享的所有目录（只读），可返回影院打开。"
        }
    }
    @objc private func add(){ grantPath(mode:"readOnly") }
    @objc private func addReadWrite(){ grantPath(mode:"readWrite") }
    private func grantPath(mode:String){
        guard let s=share.titleOfSelectedItem else{return}; let raw=path.stringValue
        guard raw.hasPrefix("/"), raw=="/" || !raw.hasSuffix("/") else {status.stringValue="请输入以 / 开头的共享内路径。";return}
        let parts=raw=="/" ? [] : raw.dropFirst().split(separator:"/",omittingEmptySubsequences:false).map(String.init)
        perform {
            self.show(try await self.home.changeGrant("grant",share:s,parts:parts,mode:mode))
            return mode == "readWrite" ? "已验证并授予读写访问，以前的授权仍保留。" : "已验证并授予只读访问，以前的授权仍保留。"
        }
    }
    @objc private func remove(){let i=granted.indexOfSelectedItem; guard let s=share.titleOfSelectedItem, displayed.indices.contains(i) else{return}; let parts=displayed[i]
        perform {self.show(try await self.home.changeGrant("revoke",share:s,parts:parts));self.loadCandidates();return "目录授权已撤销。"}
    }
}
