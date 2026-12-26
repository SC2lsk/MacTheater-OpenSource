// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: CinemaDownloadsView.swift · 责任: 手柄可操作的本机 BT 下载任务页
import SwiftUI

@MainActor struct CinemaDownloadsView: View {
    @ObservedObject var page: CinemaDownloadsPage
    private let mint = Color(red: 0.43, green: 0.96, blue: 0.82)
    private let slate = Color(red: 0.66, green: 0.74, blue: 0.82)
    private let danger = Color(red: 1.0, green: 0.48, blue: 0.44)

    var body: some View {
        GeometryReader { pane in
            let scale = min(1.55, max(0.55, min(pane.size.width / 1100, pane.size.height / 650)))
            VStack(alignment: .leading, spacing: 14 * scale) {
                if let picker = page.torrentPicker {
                    seedPicker(picker, scale)
                } else if page.settingsOpen {
                    downloadSettings(scale)
                } else {
                    header(scale)
                    if page.rows.isEmpty { empty(scale) } else { list(scale) }
                    actions(scale)
                    footer(scale)
                }
            }
            .padding(.horizontal, max(24, pane.size.width * 0.065))
            .padding(.top, 30 * scale)
            .padding(.bottom, 58 * scale)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background { backdrop }
            .foregroundStyle(.white)
            .colorScheme(.dark)
        }
    }

    private var backdrop: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.05, green: 0.11, blue: 0.16), Color(red: 0.03, green: 0.05, blue: 0.08)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [mint.opacity(0.18), .clear], center: .topTrailing, startRadius: 0, endRadius: 760)
        }.ignoresSafeArea().accessibilityHidden(true)
    }

    private func header(_ s: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6 * s) {
            HStack(spacing: 10 * s) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 22 * s, weight: .semibold)).foregroundStyle(mint)
                Text("BT 下载").font(.system(size: 43 * s, weight: .heavy)).tracking(1 * s)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if page.busy { ProgressView().controlSize(.small).tint(mint) }
            }
            Text("种子与磁力在本机暂存，完成后可直接播放；删除任务不会删除已下载文件。")
                .font(.system(size: 14 * s, weight: .medium)).foregroundStyle(slate)
                .lineLimit(1).minimumScaleFactor(0.75)
            if let message = page.message {
                Text(verbatim: message).font(.system(size: 13 * s, weight: .semibold))
                    .foregroundStyle(mint).lineLimit(1).minimumScaleFactor(0.75)
            }
        }
    }

    private func downloadSettings(_ s: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 14 * s) {
            Label("BT 下载设置", systemImage: "gearshape")
                .font(.system(size: 35 * s, weight: .heavy))
                .accessibilityAddTraits(.isHeader)
            Text("只清理播放器管理的 Torrents 目录中已完成下载的种子。不会删除已下载的内容，也不会清理其他目录里的种子。")
                .font(.system(size: 15 * s)).foregroundStyle(slate)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(CinemaDownloadsPage.SettingAction.allCases.enumerated()), id: \.offset) { index, item in
                let focused = page.settingSelection == index
                Button { page.activateSetting(at: index) } label: {
                    HStack(spacing: 12 * s) {
                        Label(item == .cleanup ? "下载完成后清理种子文件" : "返回 BT 下载",
                              systemImage: item == .cleanup ? "doc.badge.minus" : "arrow.left")
                        Spacer()
                        if item == .cleanup {
                            Text(page.removeCompletedSeedFiles ? "开启" : "关闭")
                                .foregroundStyle(page.removeCompletedSeedFiles ? mint : slate)
                        }
                    }
                    .font(.system(size: 17 * s, weight: .semibold))
                    .padding(.horizontal, 16 * s).padding(.vertical, 12 * s)
                    .background(focused ? mint.opacity(0.13) : Color.white.opacity(0.035),
                                in: RoundedRectangle(cornerRadius: 12 * s))
                    .overlay(RoundedRectangle(cornerRadius: 12 * s)
                        .strokeBorder(focused ? mint : Color.white.opacity(0.10), lineWidth: focused ? 2 : 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(focused ? .isSelected : [])
            }
            Spacer()
            Text("上下选择 · 确认切换 · 返回 BT 下载")
                .font(.system(size: 12 * s, weight: .medium)).foregroundStyle(slate)
        }
    }

    private func seedPicker(_ picker: CinemaTorrentPicker, _ s: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12 * s) {
            HStack {
                Label("选择种子文件", systemImage: "doc.badge.plus")
                    .font(.system(size: 35 * s, weight: .heavy))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if page.busy { ProgressView().controlSize(.small).tint(mint) }
            }
            Text(verbatim: picker.directory?.url.path ?? "选择一个位置")
                .font(.system(size: 14 * s, weight: .medium)).foregroundStyle(slate)
                .lineLimit(1).truncationMode(.middle)
            if picker.directory != nil {
                Text("种子按修改时间从新到旧排列 · 返回可选其他位置")
                    .font(.system(size: 12 * s, weight: .medium)).foregroundStyle(slate)
            }
            if let message = page.message {
                Text(verbatim: message).font(.system(size: 13 * s, weight: .semibold)).foregroundStyle(danger)
                    .lineLimit(2)
            }
            if picker.rows.isEmpty {
                Text(picker.directory == nil
                     ? "没有可用的种子位置。可在影院设置 →「本地文件」授权读取，或先用影院浏览器下载种子。"
                     : picker.directory?.managed == true
                       ? "Torrents 暂无种子。可用影院浏览器下载种子，或按返回选择其他位置。"
                       : "这个目录没有可选的 .torrent 文件或子文件夹。")
                    .font(.system(size: 16 * s)).foregroundStyle(slate)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 8 * s) {
                            ForEach(Array(picker.rows.enumerated()), id: \.element.id) { index, row in
                                let focused = index == picker.selection
                                Button { Task { await page.chooseTorrentRow(index) } } label: {
                                    HStack(spacing: 12 * s) {
                                        Image(systemName: row.folder ? "folder" : "doc")
                                            .foregroundStyle(mint)
                                        Text(verbatim: row.title).lineLimit(1).truncationMode(.middle)
                                        Spacer()
                                        if row.folder { Image(systemName: "chevron.right").foregroundStyle(slate) }
                                        else if let date = row.modifiedAt {
                                            Text(date, format: .dateTime.month().day().hour().minute())
                                                .font(.system(size: 12 * s, weight: .medium)).foregroundStyle(slate)
                                        }
                                    }
                                    .font(.system(size: 17 * s, weight: .semibold))
                                    .padding(.horizontal, 14 * s).padding(.vertical, 11 * s)
                                    .background(focused ? mint.opacity(0.13) : Color.white.opacity(0.035),
                                                in: RoundedRectangle(cornerRadius: 12 * s))
                                    .overlay(RoundedRectangle(cornerRadius: 12 * s)
                                        .strokeBorder(focused ? mint : Color.white.opacity(0.10), lineWidth: focused ? 2 : 1))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).disabled(page.busy)
                                .accessibilityAddTraits(focused ? .isSelected : [])
                                .id(row.id)
                            }
                        }.padding(.vertical, 2)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: picker.selected?.id, initial: true) { _, id in
                        if let id { reader.scrollTo(id) }
                    }
                }.frame(maxHeight: .infinity)
            }
            HStack {
                Button(picker.directory == nil ? "取消" : "上一级") { page.backFromTorrentPicker() }
                    .disabled(page.busy)
                Spacer()
                Text("上下选择 · 确认打开目录或添加种子 · 返回上一级 / 取消")
            }
            .font(.system(size: 12 * s, weight: .medium)).foregroundStyle(slate)
        }
    }

    private func empty(_ s: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12 * s) {
            Image(systemName: "tray").font(.system(size: 34 * s, weight: .light)).foregroundStyle(mint)
            Text("还没有下载任务").font(.system(size: 22 * s, weight: .semibold))
            Text("选择「添加种子文件…」浏览本机种子；粘贴磁力链接可使用桌面管理窗口的「BT 下载」页。")
                .font(.system(size: 14 * s)).foregroundStyle(slate)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(22 * s).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 16 * s))
        .overlay(RoundedRectangle(cornerRadius: 16 * s).strokeBorder(Color.white.opacity(0.10)))
    }

    private func list(_ s: CGFloat) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(spacing: 9 * s) {
                    ForEach(Array(page.rows.enumerated()), id: \.element.id) { index, row in
                        taskRow(row, selected: index == page.selection, index: index, scale: s)
                            .id(row.id)
                            .onTapGesture { select(index) }
                    }
                }.padding(.vertical, 2)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: page.selection, initial: true) { _, index in
                guard page.rows.indices.contains(index) else { return }
                reader.scrollTo(page.rows[index].id)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func select(_ index: Int) {
        guard page.rows.indices.contains(index) else { return }
        let delta = index - page.selection
        page.moveSelection(delta)
    }

    private func taskRow(_ row: MTDownloadTaskView, selected: Bool, index: Int, scale s: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 13 * s)
        return HStack(alignment: .center, spacing: 13 * s) {
            Text("\(index + 1)").font(.system(size: 12 * s, weight: .bold, design: .monospaced))
                .foregroundStyle(slate).frame(width: 23 * s)
            VStack(alignment: .leading, spacing: 6 * s) {
                HStack(spacing: 8 * s) {
                    Text(verbatim: row.name).font(.system(size: 17 * s, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text(verbatim: row.stateText).font(.system(size: 12 * s, weight: .bold))
                        .foregroundStyle(row.errorText != nil ? danger : (row.isFinished ? mint : slate))
                }
                Text(verbatim: row.detail + (row.isSeeding ? " · 做种中" : ""))
                    .font(.system(size: 12 * s, weight: .medium)).foregroundStyle(slate)
                    .lineLimit(1).minimumScaleFactor(0.75)
                GeometryReader { bar in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.09))
                        Capsule().fill(LinearGradient(colors: [mint, Color(red: 0.33, green: 0.73, blue: 1.0)],
                                                      startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(row.isFinished ? bar.size.width : 3, bar.size.width * min(max(row.progress, 0), 1)))
                    }
                }.frame(height: 5 * s)
                if let error = row.errorText {
                    Text(verbatim: error).font(.system(size: 11 * s)).foregroundStyle(danger).lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 14 * s).padding(.vertical, 11 * s)
        .background(selected ? mint.opacity(0.13) : Color.white.opacity(0.035), in: shape)
        .overlay { shape.strokeBorder(selected ? mint : Color.white.opacity(0.10), lineWidth: selected ? 2.2 : 1) }
        .contentShape(shape)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityLabel("\(row.name)，\(row.stateText)，\(row.detail)")
    }

    private func actions(_ s: CGFloat) -> some View {
        HStack(spacing: 11 * s) {
            ForEach(Array(page.actions.enumerated()), id: \.offset) { index, action in
                let focused = index == page.action
                Button { Task { await page.runAction(at: index) } } label: {
                    HStack(spacing: 7 * s) {
                        Image(systemName: action.icon).font(.system(size: 14 * s, weight: .semibold))
                        Text(action.title).font(.system(size: 14 * s, weight: .semibold))
                    }
                    .padding(.horizontal, 15 * s).padding(.vertical, 10 * s)
                    .foregroundStyle(focused ? Color.black : .white)
                    .background(focused ? mint : Color.white.opacity(0.075), in: Capsule())
                    .overlay(Capsule().strokeBorder(focused ? .clear : .white.opacity(0.16)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(page.busy)
                .accessibilityAddTraits(focused ? .isSelected : [])
            }
            Spacer()
        }
    }

    private func footer(_ s: CGFloat) -> some View {
        HStack(spacing: 8 * s) {
            if let row = page.selectedRow {
                Label(row.isPaused ? "确认继续" : "确认暂停", systemImage: row.isPaused ? "play.fill" : "pause.fill")
                Text("·").foregroundStyle(slate)
            }
            Text("左右切换动作 · 上下选择任务 · 返回离开")
            Spacer()
        }
        .font(.system(size: 12 * s, weight: .medium)).foregroundStyle(slate)
    }
}
