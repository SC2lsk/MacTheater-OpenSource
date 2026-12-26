// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ContractKit
import CoreKit
import M13Shell
import M05Nas

@MainActor final class CinemaNASHome {
    struct Profile: Codable, Equatable, Sendable {
        let host, user: String
        static func ==(lhs:Self,rhs:Self) -> Bool { lhs.host == rhs.host && lhs.user.utf8.elementsEqual(rhs.user.utf8) && lhs.format == rhs.format }
        var format: String? = nil // nil: old non-secret prefill only; never access its keychain.
    }
    private struct Catalog { let id: UUID; let profile: Profile; let shares: [String]; let latencyMs: Double? }
    let broker=CinemaNASBroker()
    private let navigation = AsyncStream<Void>.makeStream(bufferingPolicy:.bufferingNewest(1))
    var serverRootRequests: AsyncStream<Void> { navigation.stream }
    deinit { navigation.continuation.finish() }
    /// 1.5.0.20：把 NAS 当前主机/已授权根接到共享媒体地图中心（本地目录由 CinemaLocalFileAccess 接）。
    init() {
        let center = MediaMapCenter.shared
        center.nasHost = { [weak self] in self?.catalog?.profile.host }
        center.nasRoots = { [weak self] share in await self?.mediaMapRoots(for: share) }
        center.nasPrepareRoot = { [weak self] root in await self?.prepareShareForMapScan(root.share) ?? false }
        center.nasScanDidFinish = { [weak self] in await self?.restoreShareAfterMapScan() }
    }
    private var selectedRoots: (share:String, paths:[[String]])?
    private var catalog: Catalog?, busy=false
    /// Modes aligned with `selectedRoots.paths`; `readWrite` is only an authorization record.
    private(set) var grantModes: [String] = []
    func grantMode(at index:Int) -> String { grantModes.indices.contains(index) ? grantModes[index] : "readOnly" }
    private static let networkVolumeConsentKey = NASNetworkVolumeLaunchProbe.consentKey
    private static let networkVolumeProbedVersionKey = NASNetworkVolumeLaunchProbe.probedVersionKey
    private var managementDefaults: UserDefaults? { UserDefaults(suiteName:DevelopmentChannel.suite("MacTheater.Management")) }
    var networkVolumeConsentGiven: Bool { managementDefaults?.bool(forKey:Self.networkVolumeConsentKey) ?? false }
    /// 已完成启动探测的 `CFBundleVersion`；nil/旧版本时新版本首次正常启动会再探测一次。
    private var networkVolumeProbedVersion: String? { managementDefaults?.string(forKey:Self.networkVolumeProbedVersionKey) }
    private var networkVolumeProbeScheduled = false
    /// macOS shows the network-volume TCC prompt the first time a mounted share is opened.
    /// Ask here, in the mouse-driven UI, immediately before that click-triggered mount so the
    /// system dialog is never a surprise and never starts from a background service.
    @discardableResult
    func confirmNetworkVolumeAccess() -> Bool {
        if networkVolumeConsentGiven { return true }
        guard NSApp.isActive else { return false }
        let alert = NSAlert()
        alert.messageText = "读取 NAS 前，macOS 会询问网络卷权限"
        alert.informativeText = "下一步系统会弹出「MacTheater 想要访问网络卷上的文件」，请选择「允许」，否则无法浏览或播放 NAS 媒体。\n之后可在 系统设置 → 隐私与安全性 → 文件与文件夹 → 网络卷 中修改。"
        alert.addButton(withTitle:"继续并授权")
        alert.addButton(withTitle:"取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        managementDefaults?.set(true, forKey:Self.networkVolumeConsentKey)
        return true
    }
    /// 影院窗口刚出现时询问。已经同意过 in-app 说明就不再弹；用户取消则本次不探测
    /// （真正进入 NAS 时仍会再问一次）。
    ///
    /// 每个新版本（`CFBundleVersion` 变化）首次正常启动、首页已显示后，探测两级网络卷：
    /// 仅首个已挂载的非本地卷，第 1 级列卷根、第 2 级列其前几个子目录，让 macOS 的
    /// 「访问网络卷上的文件」TCC 弹窗在打开 App 时提前出现。探测只读列目录，不导航、不改路由、
    /// 不弹登录；无网络卷时不记录 `probedVersion`，下次启动再试。
    func promptNetworkVolumeAccessOnLaunch() {
        guard confirmNetworkVolumeAccess() else { return }
        let version = Self.launchVersion()
        guard !networkVolumeProbeScheduled,
              NASNetworkVolumeLaunchProbe.shouldProbe(consented: networkVolumeConsentGiven,
                                                       probedVersion: networkVolumeProbedVersion,
                                                       currentVersion: version) else { return }
        networkVolumeProbeScheduled = true
        // 第 1 级是卷根（连接 NAS），第 2 级是子目录（进入具体文件夹）。探测期间放下影院窗口，
        // 系统的两级授权框才能出现在前面。只读列目录，不导航、不改路由。
        CinemaNotificationSuppression.suspendForSystemPrompt()
        Task.detached(priority: .utility) { [weak self] in
            let result = NASNetworkVolumeLaunchProbe.probeMountedNetworkVolumes()
            await MainActor.run {
                CinemaNotificationSuppression.resumeAfterSystemPrompt()
                guard result.recordsProbedVersion else { return }
                self?.recordNetworkVolumeProbedVersion(version)
            }
        }
    }
    /// 当前运行包的 `CFBundleVersion`（如 `1.3.1`）；取不到时返回空串，版本门控将跳过探测
    /// （没有版本标记就无法保证“每个新版本一次”，避免每次启动反复触碰网络卷）。
    private static func launchVersion() -> String {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    /// 仅当探测找到非本地卷并已尝试后调用；无网络卷时保持未记录，下次启动再试。
    private func recordNetworkVolumeProbedVersion(_ version: String) {
        guard !version.isEmpty else { return }
        managementDefaults?.set(version, forKey: Self.networkVolumeProbedVersionKey)
    }
    // Startup/foreground notifications never open the keychain or contact the network.
    func readyForBackgroundConnection() {}
    var shareNames: [String] { catalog?.shares ?? [] }
    var accountDescription: String {
        guard let c=catalog else {return "未连接"}; let time=c.latencyMs.map {" · 共享枚举 \(Int($0.rounded())) ms"} ?? ""
        return "\(c.profile.user) @ \(c.profile.host) · 已验证登录"+time
    }
    func makeManagementView() -> NSView { CinemaNASManagement(home:self) }
    private var accountFile:URL { broker.directory.appendingPathComponent("auto-account.json") }
    func hasSavedAccount() -> Bool { saved() != nil }
    private func saved() -> Profile? {
        // Legacy files contained only a username: there is no authenticated server identity.
        // Never guess its host or reuse a legacy share password against a discovered device.
        guard let d=try? Data(contentsOf:accountFile),d.count<=4096 else{return nil}
        return try? JSONDecoder().decode(Profile.self,from:d)
    }
    private func setSaved(_ profile:Profile?) throws {
        if let profile {try JSONEncoder().encode(profile).write(to:accountFile,options:[.atomic])}
        else if FileManager.default.fileExists(atPath:accountFile.path){try FileManager.default.removeItem(at:accountFile)}
    }
    private lazy var panel = NASLoginPanel(host:saved()?.host ?? "",share:"",user:saved()?.user ?? "",login:{[weak self] host,user,secret,remember in
        guard let self else{throw NASLoginPanel.Failure.unavailable};return try await self.authenticate("login",profile:.init(host:host,user:user),password:secret,remember:remember)
    },forget:{[weak self] host,user in guard let self else{throw NASLoginPanel.Failure.unavailable};_ = try await self.authenticate("forget",profile:.init(host:host,user:user))})
    var returnToManagement:(@MainActor () -> Void)?
    var enterCinemaHome:(@MainActor () -> Void)?
    var ordinaryText: NASLoginPanel.PadText?
    var secureText: (@MainActor () async -> String?)?
    func present(_ window:NSWindow, fromManagement:Bool=false, deferSetup: (@MainActor () -> Void)? = nil, onVerified: (@MainActor (Bool) -> Void)? = nil) {
        // Do not retarget callbacks of an already presented login (especially between Home and Wizard).
        guard window.attachedSheet == nil else { window.attachedSheet?.makeKey(); return }
        guard confirmNetworkVolumeAccess() else { return }
        if fromManagement {
            panel.onReturnToManagement = returnToManagement
            panel.onEnterCinemaHome = enterCinemaHome
        } else {
            panel.onReturnToManagement = nil
            panel.onEnterCinemaHome = nil
        }
        panel.knownShareLogin = { [weak self] host,user,share,secret,remember in
            guard let self else {throw NASLoginPanel.Failure.unavailable};return try await self.authenticate("knownShare",profile:.init(host:host,user:user),share:share,password:secret,remember:remember)
        }
        panel.ordinaryText = ordinaryText
        panel.secureText = secureText
        panel.onDeferSetup = deferSetup
        panel.onAuthenticated = { [weak self] remembered in
            if let onVerified { onVerified(remembered) }
            else { self?.navigation.continuation.yield(()) }
        }
        panel.present(relativeTo:window)
    }
    private var recoveryPrompt:NSAlert?
    /// Explicit NAS activation only: reuse the password saved for this exact host/account without
    /// asking the user to type it again; a failure falls back to retry or the manual login form.
    func activateFromMenu(_ window:NSWindow, onVerified: (@MainActor (Bool) -> Void)? = nil) {
        guard window.attachedSheet == nil, recoveryPrompt == nil else { window.attachedSheet?.makeKey(); return }
        if catalog != nil { onVerified?(true); navigation.continuation.yield(()); return }
        guard confirmNetworkVolumeAccess() else { return }
        guard let profile = saved() else { present(window, onVerified: onVerified); return }
        resumeSaved(profile, in: window, onVerified: onVerified)
    }
    // The sheet stays attached while awaiting private IPC. A user may cancel; a late result
    // can never steal their subsequent route or open the recovery dialog after cancellation.
    private func resumeSaved(_ profile:Profile, in window:NSWindow, onVerified: (@MainActor (Bool) -> Void)? = nil) {
        guard window.isVisible, window.attachedSheet == nil, recoveryPrompt == nil else { return }
        let progress = NSAlert(); progress.messageText = "正在连接 NAS…"; progress.informativeText = "使用本机保存的密码获取共享列表。"; progress.addButton(withTitle:"取消")
        recoveryPrompt = progress
        var result: Result<Void, Error>?
        progress.beginSheetModal(for:window) { [weak self,weak window] response in
            guard let self, let window, self.recoveryPrompt === progress else { return }; self.recoveryPrompt = nil
            guard response == .stop, let result, window.isVisible else { return }
            switch result {
            case .success: onVerified?(true); self.navigation.continuation.yield(())
            case .failure(let error): self.offerRetry(error, profile:profile, in:window)
            }
        }
        Task { @MainActor [weak self,weak window] in
            guard let self, let window, window.attachedSheet === progress.window else {return}
            do { _ = try await self.authenticate("resume",profile:profile); result = .success(()) }
            catch { result = .failure(error) }
            guard self.recoveryPrompt === progress, window.attachedSheet === progress.window else {return}
            window.endSheet(progress.window,returnCode:.stop)
        }
    }
    private func offerRetry(_ error:Error, profile:Profile, in window:NSWindow) {
        guard window.isVisible, window.attachedSheet == nil, recoveryPrompt == nil else {return}
        let alert = NSAlert(); alert.messageText = "未能连接到 NAS"
        let catalogIssue: NASLoginPanel.CatalogIssue?
        if case .catalog(let issue)? = error as? NASLoginPanel.Failure { catalogIssue = issue; alert.informativeText = issue.message }
        else { catalogIssue = nil; alert.informativeText = "请检查网络后重试，或手动输入密码登录。已保留本机记录。" }
        // 1.4.0：1.3.8 的 NAS 失败已确认可能是 macOS 本地网络授权未生效（NECP 丢弃出站 SMB）。
        // 网络类失败时给一个直达「隐私与安全性」的入口，用户重开本地网络开关后即可回来重试。
        let localNetwork = catalogIssue == .network
        alert.addButton(withTitle:"重试")
        if localNetwork { alert.addButton(withTitle:"打开本地网络设置") }
        alert.addButton(withTitle:"手动登录…"); alert.addButton(withTitle:"取消")
        recoveryPrompt = alert
        alert.beginSheetModal(for:window) { [weak self,weak window] response in
            guard let self, let window, self.recoveryPrompt === alert else {return}; self.recoveryPrompt = nil
            switch response {
            case .alertFirstButtonReturn: self.resumeSaved(profile,in:window)
            case .alertSecondButtonReturn where localNetwork:
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                    NSWorkspace.shared.open(url)
                }
            case .alertSecondButtonReturn: self.present(window)
            case .alertThirdButtonReturn where localNetwork: self.present(window)
            default: break
            }
        }
    }
    private var hints:CinemaNASGrantHints { CinemaNASGrantHints(directory:broker.directory) }
    func rememberedRoots(share:String) throws -> [[String]] {
        guard let c=catalog, c.shares.contains(where:{$0.utf8.elementsEqual(share.utf8)}) else {return []}
        return try hints.load(host:c.profile.host,user:c.profile.user).filter{$0.share.utf8.elementsEqual(share.utf8)}.map(\.parts)
    }
    func rememberRoot(share:String,parts:[String]) throws {
        guard let c=catalog,let scope=selectedRoots,scope.share.utf8.elementsEqual(share.utf8),scope.paths.contains(where:{$0.map{Data($0.utf8)}==parts.map{Data($0.utf8)}}) else {throw NASLoginPanel.Failure.mountDenied}
        try hints.update(host:c.profile.host,user:c.profile.user,row:.init(share:share,parts:parts),add:true)
    }
    func changeGrant(_ op:String, share:String, parts:[String]?, mode:String = "readOnly") async throws -> [[String]] {
        guard let c=catalog, c.shares.contains(where:{$0.utf8.elementsEqual(share.utf8)}), !busy else { throw NASLoginPanel.Failure.unavailable }; busy=true; defer{busy=false}
        func send(_ command:String, _ path:[String]?) async throws -> CinemaNASReply {
            let (r,_) = try await broker.perform(.init(op:command,host:c.profile.host,share:share,user:c.profile.user,password:nil,remember:nil,components:path,mode:command == "grant" ? mode : nil)); try checked(r); return r
        }
        let r: CinemaNASReply = try await CinemaNotificationSuppression.withSystemPrompt {
            if ["grant","grants","revoke"].contains(op) { _ = try await send("select", nil) }
            if op == "grant", self.selectedRoots?.share.utf8.elementsEqual(share.utf8) != true { self.selectedRoots=nil; self.grantModes=[] }
            return try await send(op, parts)
        }
        guard let grants=r.grants else {throw NASLoginPanel.Failure.unavailable}
        if op != "grants" || r.connected || selectedRoots?.share.utf8.elementsEqual(share.utf8)==true {selectedRoots=(share,grants);grantModes=r.grantModes ?? Array(repeating:"readOnly",count:grants.count)}
        if op=="revoke", let parts { try hints.update(host:c.profile.host,user:c.profile.user,row:.init(share:share,parts:parts),add:false) }
        // 首次授权/变更授权后异步刷新该 share 的媒体地图（600ms 防抖；并发合并；保留其它 share 与本地条目）。
        if op != "grants" { MediaMapCenter.shared.nasGrantsDidChange(share: share) }
        return grants
    }
    /// One click for “all directories” of a share: the share root is the widest scope.
    /// A root grant replaces narrower paths on that share and keeps other shares.
    func grantAllDirectories(share:String, mode:String) async throws -> [[String]] {
        try await changeGrant("grant", share:share, parts:[], mode:mode)
    }
    /// One click: every verified share gets a root grant, so all directories stay authorized.
    func grantAllShares(mode:String) async throws {
        guard catalog != nil else { throw NASLoginPanel.Failure.unavailable }
        for share in shareNames {
            _ = try await grantAllDirectories(share: share, mode: mode)
        }
    }
    private func checked(_ reply:CinemaNASReply) throws {
        guard !reply.ok else{return}
        if let issue = NASLoginPanel.CatalogIssue(rawValue:reply.code) { throw NASLoginPanel.Failure.catalog(issue) }
        switch reply.code {
        case "savedBlocked":throw NASLoginPanel.Failure.credentialStore
        case "savedCancelled":throw NASLoginPanel.Failure.credentialStore
        case "savedMissing":throw NASLoginPanel.Failure.credentialStore
        case "credentials":throw NASLoginPanel.Failure.authentication
        case "mountPermission", "accountPolicy":throw NASLoginPanel.Failure.mountDenied
        case "readOnlyVerification", "mountIdentity", "mountPath":throw NASLoginPanel.Failure.mountVerification
        case "cleanup":throw NASLoginPanel.Failure.cleanup
        case "forgetFailed":throw NASLoginPanel.Failure.credentialStore
        default:throw NASLoginPanel.Failure.unavailable
        }
    }
    private func authenticate(_ op:String,profile:Profile,share:String="",password:String?=nil,remember:Bool=false) async throws -> Bool {
        _ = remember
        guard !busy else{throw NASLoginPanel.Failure.unavailable};busy=true;defer{busy=false}
        if ["login","knownShare","resume","knownShareSaved"].contains(op), !confirmNetworkVolumeAccess() {
            throw NASLoginPanel.Failure.cancelled
        }
        // Queued private IPC is serial; reject all pre-change Swift completions as well.
        let canonical = Profile(host: try M05LoginIdentity.canonicalHost(profile.host), user: profile.user, format:"local-file-v1")
        if op != "forget" || catalog?.profile == canonical {selectedRoots=nil}
        let keepPassword = ["login","knownShare"].contains(op)
        let (reply,_) = try await CinemaNotificationSuppression.withSystemPrompt {
            try await self.broker.perform(.init(op:op,host:canonical.host,share:share,user:canonical.user,password:password,remember:keepPassword ? true : nil))
        }
        if !reply.ok && op != "forget" {
            catalog=nil
        }; try checked(reply)
        if op=="forget" {if saved()==canonical {try setSaved(nil)};if catalog?.profile==canonical {catalog=nil};try hints.update(host:canonical.host,user:canonical.user,row:nil,add:false);return false}
        guard ["ok", "notSaved"].contains(reply.code), reply.connected, let shares=reply.shares else {throw NASLoginPanel.Failure.unavailable}
        let remembered = reply.code == "ok" && reply.remembered
        catalog=Catalog(id:UUID(),profile:canonical,shares:shares,latencyMs:reply.verifiedLatencyMs)
        if ["login","knownShare","resume","knownShareSaved"].contains(op) {
            // 登录成功后永远记住账号和密码，下次启动直接复用，不再要求重新输入。
            try? setSaved(canonical)
        }
        await restorePersistedSelection()
        // 登录/恢复/重登成功：重启 7 天周更 Task，并立刻补刷缺失/过期地图。
        MediaMapCenter.shared.nasConnectionDidChange()
        return remembered || saved() == canonical
    }
    /// After login, remount each share just long enough to reload persisted grants.
    private func restorePersistedSelection() async {
        guard let c = catalog else { return }
        var chosen: (share:String, paths:[[String]], modes:[String])?
        for share in c.shares {
            do {
                let (mounted, _) = try await broker.perform(.init(op:"select",host:c.profile.host,share:share,user:c.profile.user,password:nil,remember:nil))
                guard mounted.ok, mounted.connected else { continue }
                let (reply, _) = try await broker.perform(.init(op:"grants",host:c.profile.host,share:share,user:c.profile.user,password:nil,remember:nil))
                guard let grants = reply.grants, !grants.isEmpty else { continue }
                chosen = (share, grants, reply.grantModes ?? Array(repeating:"readOnly", count:grants.count))
            } catch { continue }
        }
        if let chosen {
            selectedRoots = (chosen.share, chosen.paths)
            grantModes = chosen.modes
            _ = try? await broker.perform(.init(op:"select",host:c.profile.host,share:chosen.share,user:c.profile.user,password:nil,remember:nil))
        }
    }
    /// A module gets a fresh set of capabilities from the private child, never a local mount path.
    func moduleRoots() async throws -> [(uri:String,share:String,endpoint:MTServiceEndpoint)] {
        guard let scope=selectedRoots, !scope.paths.isEmpty else { return [] }
        guard let c=catalog, !busy else { throw NASLoginPanel.Failure.unavailable }
        busy=true; defer {busy=false}
        let (mounted, _) = try await broker.perform(.init(op:"select",host:c.profile.host,share:scope.share,user:c.profile.user,password:nil,remember:nil))
        try checked(mounted)
        let (r,route)=try await broker.perform(.init(op:"grants",host:c.profile.host,share:scope.share,user:c.profile.user,password:nil,remember:nil))
        try checked(r); guard r.connected, !r.name.isEmpty, let grants=r.grants else {throw NASLoginPanel.Failure.unavailable}
        let safe=CharacterSet(charactersIn:"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return try grants.map { parts in
            let path=try ([scope.share]+parts).map { part in guard let escaped=part.addingPercentEncoding(withAllowedCharacters:safe) else {throw NASLoginPanel.Failure.unavailable};return escaped }.joined(separator:"/")
            return ("smb://\(c.profile.host)/\(path)",r.name,MTServiceEndpoint("nas",route.nas))
        }
    }
    func makeServerPage() -> MTServerRootPage? {
        guard let c=catalog else{return nil}
        // 旧状态已授权但还没有地图 / 地图已过期：进入 NAS 页时补生成（后台，不阻塞展示）。
        MediaMapCenter.shared.ensureFreshOnEntry()
        let scope=selectedRoots
        let rows=CinemaNASChoice.rows(shares:c.shares, selectedShare:scope?.share, paths:scope?.paths ?? [])
        return MTServerRootPage(title:"共享与只读授权 · \(c.profile.host)",shares:rows.map(\.label),historyIdentifier:{ label in rows.first(where:{$0.label.utf8.elementsEqual(label.utf8)})?.historyPath },existingGrantLabel:{ path in CinemaNASChoice.existingLabel(path,rows:rows) }) { [weak self] label in
            guard let self,self.catalog?.id==c.id,!self.busy,let row=rows.first(where:{$0.label.utf8.elementsEqual(label.utf8)}) else {throw NASLoginPanel.Failure.unavailable}
            let share=row.share, root=row.parts
            guard self.catalog?.id==c.id,!self.busy else {throw NASLoginPanel.Failure.unavailable}
            self.busy=true
            var opened = false
            defer { if !opened { self.busy=false } }
            // 打开已授权共享前先切回该共享：地图扫描可能刚把会话挂载切到别处。
            let (mounted, _) = try await self.broker.perform(.init(op:"select",host:c.profile.host,share:share,user:c.profile.user,password:nil,remember:nil))
            try self.checked(mounted)
            guard mounted.connected else { throw NASLoginPanel.Failure.unavailable }
            var (snapshot,route) = try await self.broker.perform(.init(op:"grants",host:c.profile.host,share:share,user:c.profile.user,password:nil,remember:nil))
            if snapshot.grants?.isEmpty != false {
                self.busy=false
                _ = try await self.changeGrant("grant",share:share,parts:[])
                guard self.catalog?.id==c.id,!self.busy else {throw NASLoginPanel.Failure.unavailable}
                self.busy=true
                (snapshot,route) = try await self.broker.perform(.init(op:"grants",host:c.profile.host,share:share,user:c.profile.user,password:nil,remember:nil))
            }
            var openRoot = root
            if openRoot.isEmpty, let grants = snapshot.grants, !grants.isEmpty,
               !grants.contains(where: { $0.isEmpty }) {
                openRoot = grants[0]
            }
            let allowed = snapshot.grants?.contains(where:{ grant in
                openRoot.map{Data($0.utf8)}.starts(with: grant.map{Data($0.utf8)})
            }) == true
            guard snapshot.connected, allowed else {throw NASLoginPanel.Failure.mountDenied}
            let safe=CharacterSet(charactersIn:"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
            let path=([share]+openRoot).compactMap { $0.addingPercentEncoding(withAllowedCharacters:safe) }.joined(separator:"/")
            opened = true
            self.busy=false
            return try FilePageFactory.make(rootURI:"smb://\(c.profile.host)/\(path)",shareName:snapshot.name,nas:MTServiceEndpoint("nas",route.nas),library:MTServiceEndpoint("library",route.library))
        }
    }

    // MARK: - 1.5.0.20 媒体地图：NAS 已授权根（只读 grants，不改授权）

    private static let mediaMapPathSafe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    /// 供 `MediaMapCenter` 使用的 NAS 扫描根：对每个 share 读取 broker 的当前 grants（只读，
    /// 不 grant/revoke，不改 `selectedRoots`/`grantModes`）。`share == nil` 时扫描旧地图中出现过的
    /// share（避免无谓切换挂载）；没有旧地图时遍历全部 share。
    /// 返回 nil = NAS 未连接/不可用（调用方保留旧地图）；返回 [] = 已连接但没有已授权目录。
    func mediaMapRoots(for share: String? = nil) async -> [MediaMapScanRoot]? {
        guard let c = catalog else { return nil }
        let allShares = c.shares
        var targets: [String]
        if let share {
            targets = allShares.filter { $0.utf8.elementsEqual(share.utf8) }
        } else {
            let known = Set((MediaMapCenter.shared.store.load()?.entries ?? [])
                .filter { $0.source == .nas }.map(\.share))
            targets = allShares.filter { known.contains($0) }
            if targets.isEmpty { targets = allShares }
        }
        if targets.isEmpty { return [] }
        let previousSelected = selectedRoots?.share
        var result: [MediaMapScanRoot] = []
        var reachedShare = false
        for target in targets {
            // 用户正在 NAS 文件页里浏览：立刻停扫并切回其共享，避免第三级目录掉线。
            if MediaMapCenter.shared.nasFilePageOpen {
                await restoreSelectedShare(previousSelected, host: c.profile.host, user: c.profile.user, shares: allShares)
                return nil
            }
            do {
                // select 与现有授权动作相同：只切换会话挂载，不改授权记录。
                let (sel, _) = try await broker.perform(.init(op: "select", host: c.profile.host, share: target,
                                                               user: c.profile.user, password: nil, remember: nil))
                guard sel.ok, sel.connected else { continue }
                let (r, route) = try await broker.perform(.init(op: "grants", host: c.profile.host, share: target,
                                                                user: c.profile.user, password: nil, remember: nil))
                try checked(r)
                guard r.connected, let grants = r.grants else { continue }
                reachedShare = true
                let endpoint = MTServiceEndpoint("nas", route.nas)
                // `/browse` 认 M05 配置名（reply.name = ui-…），地图条目仍记远端共享名。
                let browseShare = r.name.isEmpty ? target : r.name
                for parts in grants {
                    let encoded = ([target] + parts).map {
                        $0.addingPercentEncoding(withAllowedCharacters: Self.mediaMapPathSafe) ?? ""
                    }.joined(separator: "/")
                    result.append(MediaMapScanRoot(
                        share: target, grantLabel: ([target] + parts).joined(separator: "/"),
                        rootURI: "smb://\(c.profile.host)/\(encoded)", endpoint: endpoint,
                        browseShare: browseShare))
                }
            } catch { continue }
        }
        // 尽量切回扫描前的已选共享，避免周更改变用户当前选择（未连接/无权限时失败无妨）。
        await restoreSelectedShare(previousSelected, host: c.profile.host, user: c.profile.user, shares: allShares,
                                   lastScanned: targets.last)
        // 全部 share 都没问到授权：当作 NAS 暂不可用，让调用方保留旧地图，不要写成 0 条成功空图。
        if !reachedShare { return nil }
        return result
    }

    private func restoreSelectedShare(_ previousSelected: String?, host: String, user: String, shares: [String],
                                      lastScanned: String? = nil) async {
        guard let previousSelected,
              shares.contains(where: { $0.utf8.elementsEqual(previousSelected.utf8) }) else { return }
        if let lastScanned, lastScanned.utf8.elementsEqual(previousSelected.utf8) { return }
        _ = try? await broker.perform(.init(op: "select", host: host, share: previousSelected,
                                            user: user, password: nil, remember: nil))
    }

    /// 扫描某一个已授权根之前挂上对应共享。文件页打开时拒绝切换。
    private func prepareShareForMapScan(_ share: String) async -> Bool {
        guard !MediaMapCenter.shared.nasFilePageOpen, let c = catalog,
              c.shares.contains(where: { $0.utf8.elementsEqual(share.utf8) }) else { return false }
        do {
            let (sel, _) = try await broker.perform(.init(op: "select", host: c.profile.host, share: share,
                                                           user: c.profile.user, password: nil, remember: nil))
            return sel.ok && sel.connected
        } catch { return false }
    }

    private func restoreShareAfterMapScan() async {
        guard let c = catalog else { return }
        await restoreSelectedShare(selectedRoots?.share, host: c.profile.host, user: c.profile.user, shares: c.shares)
    }

    // MARK: - 1.5.0 设置环境自检：只读扫已授权 NAS 根下最多三级文件夹名

    struct NASFolderScan: Sendable {
        var roots = 0
        var names: [String] = []
        var truncated = false
        var error: String?
    }

    /// 环境自检用：对当前已授权 NAS 根逐层只读 `browse`，收集最多 `maxDepth` 级以内的文件夹名。
    /// 不读文件内容、不写、不挂载、不改授权；超时/超量置 `truncated`。NAS 未连接或没有授权目录时
    /// 返回中文 `error`，供自检弹窗直接展示“还有什么没设置”。
    func environmentFolderScan(maxDepth: Int = 3) async -> NASFolderScan {
        guard catalog != nil else {
            var r = NASFolderScan(); r.error = "NAS 未连接：请到「网络与 NAS」登录并授权目录"; return r
        }
        if selectedRoots == nil {
            for share in shareNames {
                _ = try? await changeGrant("grants", share: share, parts: nil)
                if selectedRoots != nil { break }
            }
        }
        let roots: [(uri: String, share: String, endpoint: MTServiceEndpoint)]
        do { roots = try await moduleRoots() }
        catch {
            var r = NASFolderScan(); r.error = "NAS 不可用：" + error.localizedDescription; return r
        }
        guard !roots.isEmpty else {
            var r = NASFolderScan(); r.error = "NAS 没有已授权目录：请到「网络与 NAS」授权目录"; return r
        }
        var result = NASFolderScan(); result.roots = roots.count
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        var timedOut = false, overflow = false
        for root in roots where !timedOut {
            let client = MTServiceClient(endpoint: root.endpoint, timeout: 3, maxRetries: 0)
            var stack: [(uri: String, depth: Int)] = [(root.uri, 0)]
            while let (uri, depth) = stack.popLast() {
                if ContinuousClock.now >= deadline { timedOut = true; break }
                var page = 1
                while true {
                    let route = Self.environmentBrowseRoute(share: root.share, uri: uri, page: page)
                    guard let entries = try? await client.get(route, as: [MTBrowseEntry].self) else { timedOut = true; break }
                    for entry in entries where entry.isDir && !entry.name.hasPrefix(".") {
                        if result.names.count >= 300 { overflow = true } else { result.names.append(entry.name) }
                        if depth < maxDepth { stack.append((entry.path, depth + 1)) }
                    }
                    if entries.count < 200 { break }
                    page += 1
                }
            }
        }
        result.truncated = timedOut || overflow
        return result
    }

    private nonisolated static func environmentBrowseRoute(share: String, uri: String, page: Int) -> String {
        var route = URLComponents(); route.path = "/browse"
        route.queryItems = [URLQueryItem(name: "share", value: share),
                            URLQueryItem(name: "path", value: uri),
                            URLQueryItem(name: "page", value: String(page))]
        guard let encoded = route.string else { return "/browse" }
        return encoded.replacingOccurrences(of: "+", with: "%2B")
    }

}
