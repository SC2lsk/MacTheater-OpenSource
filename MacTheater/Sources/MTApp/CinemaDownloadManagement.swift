// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: CinemaDownloadManagement.swift · 责任: 管理窗口的 BT 下载页（添加/暂停/继续/删除/暂存目录）
import AppKit
import M13Shell
import SwiftUI

@MainActor final class CinemaDownloadManagement: ObservableObject {
    let control: any MTDownloadControlling
    let seedDirectory: URL?
    @Published private(set) var tasks: [MTDownloadTaskView] = []
    @Published var magnet = ""
    @Published private(set) var directory = ""
    @Published private(set) var message = ""
    @Published private(set) var busy = false
    @Published var pendingDelete: MTDownloadTaskView?
    var pendingDeleteFiles = true

    init(control: any MTDownloadControlling, seedDirectory: URL? = nil) {
        self.control = control
        self.seedDirectory = seedDirectory
        directory = control.downloadDirectory
        reload()
    }

    var summary: String {
        let active = tasks.filter(\.isActive).count
        return "\(tasks.count) 个任务" + (active > 0 ? "，\(active) 个下载中" : "") + (directory.isEmpty ? "" : " · 暂存 " + directory)
    }

    func reload() {
        tasks = control.snapshot()
        directory = control.downloadDirectory
    }

    /// The window starts the engine only when this page is actually shown, so a fresh launch does
    /// not open the BT listener (or trigger a firewall prompt) before the user asks for downloads.
    func start() {
        Task { @MainActor in
            await control.start()
            reload()
        }
    }

    private func run(_ text: String, _ work: @escaping @MainActor () async throws -> String) {
        guard !busy else { return }
        busy = true; message = text
        Task { @MainActor in
            defer { busy = false; reload() }
            do { message = try await work() }
            catch { message = "未完成：" + error.localizedDescription }
        }
    }

    func addMagnet() {
        let lines = magnet.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { message = "请粘贴磁力链接（每行一条）。"; return }
        run("正在添加 \(lines.count) 条磁力链接…") {
            var added = 0
            for line in lines {
                guard line.lowercased().hasPrefix("magnet:?") else {
                    throw MTErrorLike("不是磁力链接：" + String(line.prefix(40)))
                }
                try await self.control.addMagnet(line)
                added += 1
            }
            self.magnet = ""
            return "已添加 \(added) 个任务；解析到元数据后开始下载。"
        }
    }

    func addTorrentFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.init(filenameExtension: "torrent") ?? .data]
        panel.directoryURL = seedDirectory
        panel.prompt = "添加种子"
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        guard !urls.isEmpty else { return }
        run("正在读取 \(urls.count) 个种子…") {
            for url in urls { try await self.control.addTorrentFile(url) }
            return "已添加 \(urls.count) 个种子任务。"
        }
    }

    func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "设为下载暂存目录"
        panel.message = "下载只写入已获本地读写授权的目录。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run("正在设置暂存目录…") {
            try await self.control.setDownloadDirectory(url.path)
            return "暂存目录已设为：" + url.path
        }
    }

    func pause(_ task: MTDownloadTaskView) {
        run("正在暂停…") { await self.control.pause(id: task.id); return "已暂停：" + task.name }
    }

    func resume(_ task: MTDownloadTaskView) {
        run("正在继续…") { await self.control.resume(id: task.id); return "已继续：" + task.name }
    }

    func remove(_ task: MTDownloadTaskView, deleteFiles: Bool) {
        run(deleteFiles ? "正在删除任务和文件…" : "正在删除任务…") {
            await self.control.remove(id: task.id, deleteFiles: deleteFiles)
            return (deleteFiles ? "已删除任务和文件：" : "已删除任务（保留文件）：") + task.name
        }
    }

    func pauseAll() {
        run("正在暂停全部任务…") { await self.control.setPausedAll(true); return "已请求暂停全部任务。" }
    }

    func resumeAll() {
        run("正在继续全部任务…") { await self.control.setPausedAll(false); return "已请求继续全部任务。" }
    }

    func openDirectory() {
        guard !directory.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: directory)])
    }
}

/// 管理页自己的小错误类型，避免把 M10 的内部错误 Leak 到界面。
private struct MTErrorLike: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct CinemaDownloadManagementView: View {
    @ObservedObject var model: CinemaDownloadManagement
    private let ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox("添加任务") {
                    VStack(alignment: .leading, spacing: 8) {
                        TextEditor(text: $model.magnet)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(minHeight: 58, maxHeight: 90)
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
                        HStack {
                            Button("添加磁力链接（可多行）") { model.addMagnet() }
                            Button("选择 .torrent 文件…") { model.addTorrentFile() }
                            Spacer()
                            if model.busy { ProgressView().controlSize(.small) }
                        }
                        Text("只支持带 tracker 的磁力链接（magnet:?xt=urn:btih:…&tr=…）与 .torrent；DHT 直连发现尚未启用。不会内置或推荐任何资源站点。")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }.padding(6)
                }

                GroupBox("暂存目录") {
                    HStack {
                        Text(model.directory.isEmpty ? "未设置" : model.directory)
                            .font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("在 Finder 中显示") { model.openDirectory() }.disabled(model.directory.isEmpty)
                        Button("更改…") { model.chooseDirectory() }
                    }.padding(6)
                }

                GroupBox("任务（\(model.tasks.count)）") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Button("全部暂停") { model.pauseAll() }
                            Button("全部继续") { model.resumeAll() }
                            Spacer()
                            Text(model.message).font(.system(size: 12)).foregroundStyle(model.message.hasPrefix("未完成") ? .red : .secondary)
                                .lineLimit(2)
                        }
                        if model.tasks.isEmpty {
                            Text("暂无任务。可添加磁力链接或选择 .torrent。").foregroundStyle(.secondary).padding(8)
                        }
                        ForEach(model.tasks) { task in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(verbatim: task.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                                    Spacer()
                                    Text(task.stateText).font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
                                }
                                Text(task.detail).font(.system(size: 11)).foregroundStyle(.secondary)
                                ProgressView(value: min(max(task.progress, 0), 1))
                                    .tint(task.isFinished ? .green : .accentColor)
                                HStack(spacing: 10) {
                                    if task.isPaused { Button("继续") { model.resume(task) } }
                                    else { Button("暂停") { model.pause(task) } }
                                    Button("删除任务") { model.remove(task, deleteFiles: false) }
                                    Button("删除任务与文件", role: .destructive) {
                                        model.pendingDelete = task; model.pendingDeleteFiles = true
                                    }
                                    Spacer()
                                    if let error = task.errorText {
                                        Text(error).font(.system(size: 11)).foregroundStyle(.red).lineLimit(1)
                                    }
                                }
                            }
                            .padding(8)
                            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }.padding(6)
                }

                Text("下载先写入本机暂存目录；完成后可在影院首页的「本地文件」中打开，或后续搬迁到 NAS。做种会继续占用上传带宽，删除任务默认保留文件。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .padding(4)
        }
        .onAppear { model.start(); model.reload() }
        .onReceive(ticker) { _ in model.reload() }
        .alert("删除任务与文件？", isPresented: Binding(get: { model.pendingDelete != nil },
                                                   set: { if !$0 { model.pendingDelete = nil } })) {
            Button("删除任务与文件", role: .destructive) {
                if let task = model.pendingDelete { model.remove(task, deleteFiles: model.pendingDeleteFiles) }
                model.pendingDelete = nil
            }
            Button("取消", role: .cancel) { model.pendingDelete = nil }
        } message: {
            Text("这会删除已下载的数据，且不可恢复。只删任务请用「删除任务」。")
        }
    }
}
