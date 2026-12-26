// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ContractKit
import M14Ops
import M13Shell

@MainActor final class CinemaModuleManagement {
    let library: MTModuleLibrary
    let panel = MTModulePanel()
    private(set) var directories: [URL] = []
    private var filter = 0
    weak var nasHome: CinemaNASHome?
    var query = ""
    init(root: URL) {
        library = MTModuleLibrary(root: root)
        panel.refresh = { [weak self] in try await self?.refresh() }
    }
    func refresh() async throws {
        let dirs = try await library.authorizedDirectories()
        directories = dirs
        let records = try await library.list()
        var scanError: String?
        let packages: [MTModulePackage]
        do { packages = try await library.scan().filter { package in !records.contains { $0.sha256 == package.sha256 } } }
        catch { scanError = "扫描未完成：" + error.localizedDescription; packages = [] }
        let labels = ["全部", "待导入", "已安装", "已禁用", "失败"]
        var rows: [MTManagementRow] = [
            .init("refresh", "刷新授权目录") { [weak self] in try await self?.refresh() },
            .init("filter", "筛选：\(labels[filter])") { [weak self] in guard let self else { return }; filter = (filter+1)%labels.count; try await refresh() }
        ]
        if filter < 2 {
            for package in packages where query.isEmpty || package.sourceURL.lastPathComponent.localizedCaseInsensitiveContains(query) {
                rows.append(.init("pkg:"+package.sourceURL.path, (records.contains { $0.source == package.sourceURL.lastPathComponent } ? "可能更新：" : "待导入：") + package.sourceURL.lastPathComponent) { [weak self] in try await self?.preview(package) })
            }
        }
        if filter < 2, let nasHome {
            do { rows += try await scanNASModules(home:nasHome) }
            catch { rows.append(.init("nas-unavailable","NAS 扫描不可用",detail:error.localizedDescription) { [weak self] in try await self?.refresh() }) }
        }
        for record in records where filter != 1 && (filter != 4 || record.lastError != nil) && (filter != 3 || !record.enabled) && (query.isEmpty || record.manifest.name.localizedCaseInsensitiveContains(query)) {
            let id = record.id, enabled = record.enabled
            rows.append(.init("record:"+id, record.manifest.name + " · " + record.installedVersion, detail: record.lastError ?? (enabled ? "已启用" : "已禁用")) { [weak self] in
                guard let self else { return }
                panel.display(record.manifest.name, detail: [id,"来源："+record.source,"已信任 SHA-256："+record.sha256,"能力："+record.manifest.capabilities.joined(separator:", ")].joined(separator:"\n"), rows: [
                    .init("toggle", enabled ? "禁用" : "启用") { [weak self] in try await self?.library.setEnabled(!enabled, id:id); try await self?.refresh() },
                    .init("rollback", "回滚至上一版本") { [weak self] in _ = try await self?.library.rollback(id:id); try await self?.refresh() },
                    .init("uninstall", "卸载并撤销信任…") { [weak self] in self?.confirmUninstall(id) }, backRow
                ], back: panel.refresh)
            })
        }
        // First pending package is the initial controller focus, for both local and NAS sources.
        func pending(_ row: MTManagementRow) -> Bool { row.id.hasPrefix("pkg:") || row.id.hasPrefix("nas-pkg:") }
        let ordered = rows.filter(pending) + rows.filter { !pending($0) }
        let pendingCount = packages.count + rows.filter { $0.id.hasPrefix("nas-pkg:") }.count
        panel.display("待预览 \(pendingCount) · 已安装 \(records.count) · 已启用 \(records.filter(\.enabled).count)", detail: ([scanError].compactMap { $0 } + (dirs.isEmpty ? ["无授权目录；请先在管理窗口添加。"] : dirs.map(\.path))).joined(separator:"\n"), rows: ordered)
    }
    private var backRow: MTManagementRow { .init("back", "返回列表") { [weak self] in try await self?.refresh() } }
    private func confirmUninstall(_ id:String) {
        panel.display("确认卸载？", detail: "默认保留模块数据。", rows: [backRow,.init("remove", "确认卸载并保留数据") { [weak self] in try await self?.library.uninstall(id:id, removeData:false); try await self?.refresh() }, .init("erase-options", "同时删除本模块数据…") { [weak self] in
            guard let self else { return }; panel.display("永久删除模块数据？",detail:"此操作不能撤销，仅影响模块："+id,rows:[backRow,.init("erase", "确认永久删除数据并卸载") { [weak self] in try await self?.library.uninstall(id:id,removeData:true); try await self?.refresh() }],back:panel.refresh)
        }], back:panel.refresh)
    }
    func open(_ url:URL) async throws {
        // Finder opening is not directory consent: never authorize a parent implicitly.
        guard let package = try await library.scan().first(where: { $0.sourceURL.standardizedFileURL == url.standardizedFileURL }) else {
            panel.display("未授权或无效的模块包", detail:"请在授权目录页明确添加来源目录，再重新扫描。", rows:[backRow], back:panel.refresh); return
        }
        try await preview(package)
    }
    func preview(_ package:MTModulePackage) async throws {
        let manifestPreview = try await library.inspect(package)
        try await preview(manifestPreview:manifestPreview,source:package.sourceURL.path,sha256:package.sha256) { [library] approval,update in
            if update { _ = try await library.update(package,approval:approval) } else { _ = try await library.install(package,approval:approval) }
        }
    }
    func preview(manifestPreview preview:MTModuleInstallPreview, source:String, sha256:String,
                 commit:@escaping @MainActor (MTModuleApproval,Bool) async throws -> Void) async throws {
        let m = preview.manifest
        let update = try await library.list().contains { $0.id == m.id }
        let verb = update ? "升级" : "安装"
        let sites = m.sitePatterns.map { $0.hosts.joined(separator:", ") + ($0.pathPrefix ?? "") }.joined(separator:"; ")
        let info = [m.id + " · " + m.version, "来源：" + source, "SHA-256：" + sha256,
                    "签名：" + preview.signatureStatus, "能力：" + m.capabilities.joined(separator:", "), "作用站点：" + sites] + preview.warnings
        var actions = [backRow]
        for enable in [false,true] { actions.append(.init(enable ? "enable":"install", "信任本包并"+verb+(enable ? "且启用":"（禁用）")) { [weak self] in
            guard let self else { return }; let approval = MTModuleApproval(sha256:sha256,enable:enable)
            try await commit(approval,update)
            try await refresh()
        }) }
        panel.display(m.name + " · 权限确认", detail:info.joined(separator:"\n"), rows:actions, back:panel.refresh)
    }
}
