// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: CinemaLocalFileManagement.swift · 责任: 管理窗口的本地文件授权页
import AppKit
import M13Shell
import SwiftUI

@MainActor final class CinemaLocalFileManagement: ObservableObject {
    let access: any MTLocalFileAccessControlling
    @Published private(set) var grants: [MTLocalFileGrant] = []
    @Published var path = ""
    @Published var mode: MTLocalFileMode = .readOnly
    @Published private(set) var message = ""
    @Published private(set) var busy = false

    init(access: any MTLocalFileAccessControlling) {
        self.access = access
        reload()
    }

    var summary: String {
        guard let widest = grants.first else { return "当前没有任何本地文件授权。首页的「本地文件」卡片会提示先授权。" }
        if widest.path == "/" { return "全部本地文件 · \(widest.mode.title)" }
        return "已授权 \(grants.count) 个本地文件夹；根目录未授权时只能浏览这些目录。"
    }

    func reload() {
        grants = access.grants
    }

    private func perform(_ body: () throws -> Void) {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            try body()
            grants = access.grants
            message = "授权已保存。返回影院首页的「本地文件」卡片即可浏览。"
        } catch {
            message = "未完成：" + error.localizedDescription
        }
    }

    func grantAll(_ mode: MTLocalFileMode) {
        perform { try access.grantAll(mode) }
    }

    func grantTypedPath() {
        let value = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { message = "请先输入或选择一个本地文件夹。"; return }
        perform { try access.grant(path: value, mode: mode) }
    }

    func revoke(_ grant: MTLocalFileGrant) {
        perform { try access.revoke(path: grant.path) }
    }

    func revokeAll() {
        perform {
            for grant in access.grants { try access.revoke(path: grant.path) }
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "选择要授权的文件夹"
        panel.message = "只授予所选文件夹；不会扩大父目录。macOS 仍可能单独询问受保护文件夹。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        path = url.path
        message = "已选择文件夹，选择模式后点「授权此文件夹」。"
    }
}

struct CinemaLocalFileManagementView: View {
    @ObservedObject var model: CinemaLocalFileManagement
    private let mint = Color(red: 0.30, green: 0.72, blue: 0.62)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(model.summary).font(.system(size: 15, weight: .semibold))
                Text("授权只决定影院是否允许浏览/播放或写入某个本地路径，不等于 macOS 系统权限。首次读取桌面、文稿、下载等受保护目录时，系统仍会单独询问；可在 系统设置 → 隐私与安全性 → 文件与文件夹 中核对。")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 12) {
                    Button("一键授权全部本地文件（只读）") { model.grantAll(.readOnly) }
                        .controlSize(.large)
                    Button("一键授权全部本地文件（读写）") { model.grantAll(.readWrite) }
                        .controlSize(.large).tint(mint)
                    Button("撤销全部授权") { model.revokeAll() }.disabled(model.grants.isEmpty)
                    Spacer()
                    if model.busy { ProgressView().controlSize(.small) }
                }

                GroupBox("授权指定文件夹") {
                    HStack(spacing: 10) {
                        TextField("/Users/你/影片（绝对路径）", text: $model.path).frame(minWidth: 320)
                        Button("浏览…") { model.chooseFolder() }
                        Picker("权限", selection: $model.mode) {
                            ForEach(MTLocalFileMode.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.pickerStyle(.segmented).frame(width: 150)
                        Button("授权此文件夹") { model.grantTypedPath() }
                    }.padding(6)
                }

                GroupBox("当前授权（最具体的路径优先）") {
                    if model.grants.isEmpty {
                        Text("暂无授权。未授权时「本地文件」卡片不会打开任何目录。")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(model.grants) { grant in
                                HStack {
                                    Image(systemName: grant.mode == .readWrite ? "pencil.and.list.clipboard" : "lock")
                                        .foregroundStyle(grant.mode == .readWrite ? mint : .secondary)
                                    Text(verbatim: grant.path).font(.system(size: 12, design: .monospaced))
                                        .lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(grant.mode.title).font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(grant.mode == .readWrite ? mint : .secondary)
                                    Button("撤销") { model.revoke(grant) }.buttonStyle(.link)
                                }.padding(.vertical, 5)
                                Divider()
                            }
                        }.padding(6)
                    }
                }

                if !model.message.isEmpty {
                    Text(verbatim: model.message).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(model.message.hasPrefix("未完成") ? .red : .secondary)
                }

                Text("提示：读写授权目前用于 BT 下载暂存目录等明确写入点；播放器仍只读取媒体。授权记录保存在本机 Application Support，删除记录不会删除任何文件。")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(4)
        }
        .onAppear { model.reload() }
    }
}
