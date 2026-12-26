// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: CinemaHistoryPage.swift · 责任: 观看记录页：按文件夹列出最近看过的视频，选中后打开所在文件夹并定位（不播放）
import Combine
import CoreKit
import SwiftUI

extension CinemaWatchHistory: T18WatchHistoryToggle {
    var toggleChanges: AnyPublisher<Void, Never> { objectWillChange.map { _ in () }.eraseToAnyPublisher() }
}

@MainActor final class CinemaHistoryPage: ObservableObject {
    let store: CinemaWatchHistory
    @Published private(set) var selection = 0
    @Published private(set) var loading = false
    @Published var message: String?
    private var subscription: AnyCancellable?

    init(store: CinemaWatchHistory) {
        self.store = store
        subscription = store.$entries.sink { [weak self] entries in
            guard let self else { return }
            self.selection = min(self.selection, max(0, entries.count - 1))
        }
    }
    var entries: [CinemaWatchEntry] { store.entries }
    var selected: CinemaWatchEntry? { entries.indices.contains(selection) ? entries[selection] : nil }
    func select(_ index: Int) {
        guard !loading, !entries.isEmpty else { return }
        let next = min(max(0, index), entries.count - 1)
        if next != selection { selection = next; message = nil }
    }
    func setLoading(_ value: Bool, message text: String? = nil) { loading = value; message = text }
}

@MainActor struct CinemaHistoryView: View {
    @ObservedObject var page: CinemaHistoryPage
    @ObservedObject var store: CinemaWatchHistory
    let choose: (Int) -> Void
    init(page: CinemaHistoryPage, choose: @escaping (Int) -> Void) {
        self.page = page; self.store = page.store; self.choose = choose
    }

    var body: some View {
        GeometryReader { pane in
            let d = DirectoryDensity(pane.size)
            VStack(alignment: .leading, spacing: d.gap * 1.5) {
                HStack(spacing: 10) {
                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(.orange)
                        .font(.system(size: d.font, weight: .semibold))
                        .frame(width: d.row, height: d.row)
                        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("按文件夹记录 · 同一文件夹只保留最近一集").font(.system(size: d.font * 0.68, weight: .semibold)).foregroundStyle(.orange)
                        Text("观看记录").font(.system(size: d.font * 1.25, weight: .bold)).accessibilityAddTraits(.isHeader)
                    }
                    Spacer(minLength: 8); CinemaClock()
                }
                if store.entries.isEmpty {
                    Text("还没有记录。在 NAS 媒体库里播放视频后，这里会按文件夹显示最近看的一集。")
                        .font(.system(size: d.font * 0.8)).foregroundStyle(MTDesign.secondaryText)
                    Spacer(minLength: 0)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: d.gap) {
                                ForEach(Array(store.entries.enumerated()), id: \.element.id) { i, entry in
                                    Button { choose(i) } label: { row(entry, selected: i == page.selection, d: d) }
                                        .buttonStyle(.plain).disabled(page.loading).id(i)
                                        .accessibilityAddTraits(i == page.selection ? .isSelected : [])
                                }
                            }
                        }.onChange(of: page.selection, initial: true) { _, id in proxy.scrollTo(id) }
                         .onChange(of: pane.size) { _, _ in proxy.scrollTo(page.selection) }
                    }
                }
                if page.loading { Text("正在打开文件夹…").font(.system(size: d.font * 0.8)) }
                if let message = page.message { Text(verbatim: message).font(.system(size: d.font * 0.8)).foregroundStyle(.orange) }
                Color.clear.frame(height: 20).accessibilityHidden(true)
            }.padding(d.inset).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }.foregroundStyle(MTDesign.primaryText).background {
            LinearGradient(colors: [Color(red: 0.16, green: 0.11, blue: 0.06), Color(red: 0.035, green: 0.04, blue: 0.06)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
        }.colorScheme(.dark)
    }

    private func row(_ entry: CinemaWatchEntry, selected: Bool, d: DirectoryDensity) -> some View {
        HStack(spacing: d.font * 0.55) {
            Image(systemName: "folder").frame(width: d.font * 1.25).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: entry.folderTitle).font(.system(size: d.font, weight: selected ? .semibold : .regular)).lineLimit(1)
                Text(verbatim: "上次看到：" + entry.fileTitle + "　·　" + Self.when(entry.watchedAt))
                    .font(.system(size: d.font * 0.66)).foregroundStyle(MTDesign.secondaryText)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 4)
            Text(verbatim: entry.location).font(.system(size: d.font * 0.62)).foregroundStyle(MTDesign.secondaryText)
                .lineLimit(1).truncationMode(.head).frame(maxWidth: d.font * 14, alignment: .trailing)
            if selected { Image(systemName: "chevron.right").accessibilityHidden(true) }
        }
        .padding(.horizontal, d.font * 0.6).padding(.vertical, d.gap).frame(maxWidth: .infinity)
        .frame(minHeight: d.row * 1.45)
        .background(selected ? Color(white: 0.22) : MTDesign.card, in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Color.orange : .white.opacity(0.11), lineWidth: selected ? 2 : 1) }
        .contentShape(Rectangle())
    }

    static func when(_ date: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN"); f.dateFormat = "M月d日 HH:mm"
        return f.string(from: date)
    }
}
