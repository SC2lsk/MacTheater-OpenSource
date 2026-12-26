// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import CoreKit

@MainActor struct CinemaHomeView: View {
    let items: [CinemaHomeItem?]
    let selection: Int
    let page: Int
    let pageCount: Int
    let activate: (Int) -> Void
    let changePage: (Int) -> Bool
    let voice: CinemaHomeVoiceState?
    let activateVoice: () -> Void
    let primaryVoiceAction: () -> Void
    let cancelVoice: () -> Void

    private let mint = Color(red: 0.43, green: 0.96, blue: 0.82)
    private let slate = Color(red: 0.66, green: 0.74, blue: 0.82)

    var body: some View {
        GeometryReader { pane in
            let scale = min(1.65, max(0.53, min(pane.size.width / 1000, pane.size.height / 600)))
            let inset = max(20, min(120, pane.size.width * 0.071))
            ZStack {
                VStack(alignment: .leading, spacing: 15 * scale) {
                    masthead(scale)
                    Spacer(minLength: 2)
                    heading(scale)
                    VStack(spacing: 11 * scale) {
                        ForEach(0..<2) { row in
                            HStack(spacing: 13 * scale) {
                                ForEach(0..<3) { column in
                                    tile(row * 3 + column, scale: scale)
                                }
                            }
                        }
                    }.frame(height: 272 * scale)
                    Spacer(minLength: 2)
                    footer(scale)
                }
                .padding(.horizontal, inset)
                .padding(.top, 25 * scale)
                .padding(.bottom, 55 * scale)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { backdrop }
                .foregroundStyle(.white)
                .colorScheme(.dark)
                .allowsHitTesting(voice == nil)

                if let voice {
                    CinemaHomeVoiceOverlay(state: voice, scale: scale,
                                           primary: primaryVoiceAction, cancel: cancelVoice)
                }
            }
        }
    }

    private var backdrop: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.06, green: 0.12, blue: 0.18), Color(red: 0.032, green: 0.049, blue: 0.078), Color(red: 0.04, green: 0.05, blue: 0.10)], startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [Color(red: 0.10, green: 0.57, blue: 0.54).opacity(0.22), .clear], center: .topTrailing, startRadius: 0, endRadius: 780)
            Canvas { context, size in
                var lines = Path()
                for y in stride(from: 0.0, to: size.height, by: 8) {
                    lines.move(to: CGPoint(x: 0, y: y)); lines.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(lines, with: .color(.white.opacity(0.025)), lineWidth: 0.5)
            }
        }.ignoresSafeArea().accessibilityHidden(true)
    }

    private func masthead(_ s: CGFloat) -> some View {
        HStack(spacing: 11 * s) {
            Image(systemName: "play.fill")
                .font(.system(size: 13 * s, weight: .bold)).foregroundStyle(Color.black.opacity(0.84))
                .frame(width: 34 * s, height: 34 * s)
                .background(mint.gradient, in: RoundedRectangle(cornerRadius: 10 * s))
                .accessibilityHidden(true)
            Text("MacTheater").font(.system(size: 19 * s, weight: .bold, design: .rounded))
            Spacer()
            HStack(spacing: 8 * s) {
                let listening = voice?.phase == .listening
                let voiceFocused = selection == CinemaHomeLayout.voice
                Button(action: activateVoice) {
                    Image(systemName: listening ? "waveform" : "mic.fill")
                        .font(.system(size: 17 * s, weight: .semibold))
                        .frame(width: max(44, 42 * s), height: max(44, 42 * s))
                        .foregroundStyle(listening || voiceFocused ? Color.black : .white)
                        .background(listening || voiceFocused ? mint : Color.white.opacity(0.085), in: Circle())
                        .overlay { Circle().strokeBorder(listening || voiceFocused ? Color.clear : .white.opacity(0.20)) }
                        .contentShape(Circle())
                }.buttonStyle(.plain)
                    .accessibilityLabel("语音指令")
                    .accessibilityHint("方向键向上后按 ← 选中语音，按确认开始；也可点一下说话")
                    .accessibilityAddTraits(voiceFocused ? .isSelected : [])
                let focused = selection == CinemaHomeLayout.settings
                Button { activate(CinemaHomeLayout.settings) } label: {
                    Image(systemName: "gearshape.fill").font(.system(size: 17 * s, weight: .semibold))
                        .frame(width: max(44, 42 * s), height: max(44, 42 * s))
                        .foregroundStyle(focused ? Color.black : .white)
                        .background(focused ? mint : Color.white.opacity(0.085), in: Circle())
                        .overlay { Circle().strokeBorder(focused ? Color.clear : .white.opacity(0.20)) }
                        .contentShape(Circle())
                }.buttonStyle(.plain).accessibilityLabel("设置").accessibilityHint("方向键向上后按确认；按 ← 可切到语音")
                    .accessibilityAddTraits(focused ? .isSelected : [])
            }
            CinemaClock().scaleEffect(max(0.85, min(s, 1.2)), anchor: .trailing)
        }
    }

    private func heading(_ s: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 5 * s) {
            Text("你的个人影院").font(.system(size: 13 * s, weight: .semibold)).tracking(3 * s).foregroundStyle(mint)
            Text("放映厅").font(.system(size: 51 * s, weight: .heavy)).tracking(1.5 * s)
                .accessibilityAddTraits(.isHeader)
            Text("从共享媒体继续播放，打开本机文件，或开始一次 BT 下载。")
                .font(.system(size: 15 * s, weight: .medium)).foregroundStyle(slate)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
    }

    private func tile(_ slot: Int, scale s: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18 * s)
        let focused = slot == selection
        return Group {
            if let item = items[slot] {
                Button { activate(slot) } label: {
                    VStack(alignment: .leading, spacing: 4 * s) {
                        Group {
                            if case .game(let game) = item, let icon = game.icon {
                                Image(nsImage: icon).resizable().scaledToFit()
                            } else { Image(systemName: item.symbol) }
                        }
                            .font(.system(size: 19 * s, weight: .semibold))
                            .foregroundStyle(item.tint)
                            .frame(width: 35 * s, height: 35 * s)
                            .background(item.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10 * s))
                        Spacer(minLength: 2)
                        Text(verbatim: item.title).font(.system(size: 23 * s, weight: .bold)).lineLimit(1)
                        Text(verbatim: item.subtitle).font(.system(size: 13 * s, weight: .medium))
                            .foregroundStyle(slate).lineLimit(1).truncationMode(.middle)
                    }
                    .padding(14 * s).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .background {
                        if item == .add { shape.fill(focused ? mint.opacity(0.14) : Color.white.opacity(0.024)) }
                        else {
                            shape.fill(LinearGradient(colors: [item.tint.opacity(focused ? 0.27 : 0.12), Color(red: 0.071, green: 0.098, blue: 0.145)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        }
                    }
                    .overlay { shape.strokeBorder(focused ? mint : Color.white.opacity(item == .add ? 0.32 : 0.12), style: StrokeStyle(lineWidth: focused ? 2.5 : 1, dash: item == .add ? [7, 5] : [])) }
                    .contentShape(shape)
                }.buttonStyle(.plain).accessibilityAddTraits(focused ? .isSelected : [])
                    .accessibilityHint(item.subtitle)
            } else {
                shape.fill(.white.opacity(0.016))
                    .overlay { shape.strokeBorder(.white.opacity(0.055)) }
                    .overlay { Image(systemName: "circle.grid.cross").font(.system(size: 16 * s)).foregroundStyle(.white.opacity(0.12)) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true).allowsHitTesting(false)
            }
        }
    }

    private func footer(_ s: CGFloat) -> some View {
        HStack(spacing: 9 * s) {
            pageButton("chevron.left", name: "上一页", amount: -1, enabled: page > 0, s)
            Text("第 \(page + 1) / \(pageCount) 页").font(.system(size: 13 * s, weight: .semibold, design: .monospaced))
                .foregroundStyle(slate).monospacedDigit().fixedSize()
            pageButton("chevron.right", name: "下一页", amount: 1, enabled: page + 1 < pageCount, s)
            Spacer(minLength: 12)
            CinemaMemoryGauge(scale: s)
        }
    }

    private func pageButton(_ symbol: String, name: String, amount: Int, enabled: Bool, _ s: CGFloat) -> some View {
        Button { _ = changePage(amount) } label: {
            Image(systemName: symbol).font(.system(size: 12 * s, weight: .bold))
                .frame(width: max(32, 34 * s), height: max(30, 34 * s))
                .background(.white.opacity(0.075), in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.40).accessibilityLabel(name)
    }
}

public struct CinemaGameTile: Equatable {
    let id: UUID
    let name, status: String
    let icon: NSImage?
    public init(id: UUID, name: String, status: String, icon: NSImage?) {
        self.id = id; self.name = name; self.status = status; self.icon = icon
    }
}

/// No file locations or launch parameters cross into the shell.
@MainActor public final class CinemaGameShelf {
    private(set) var tiles: [CinemaGameTile] = []
    let select: @MainActor (UUID?) -> Void
    var changed: (([CinemaGameTile]) -> Void)?
    public init(select: @escaping @MainActor (UUID?) -> Void) { self.select = select }
    public func update(_ next: [CinemaGameTile]) {
        let previous = tiles
        tiles = next
        changed?(previous)
    }
}

enum CinemaHomeItem: Equatable {
    case game(CinemaGameTile), manageGames
    case nas, browser, localFiles, downloads, phone, history, site(CinemaWebLink), add
    var title: String {
        switch self {
        case .nas: "NAS 媒体库"; case .browser: "浏览器"; case .localFiles: "本地文件"
        case .downloads: "BT 下载"; case .phone: "连接手机"; case .history: "观看记录"
        case .site(let link): link.title; case .add: "添加网站"
        case .game(let tile): tile.name; case .manageGames: "添加游戏"
        }
    }
    var subtitle: String {
        switch self {
        case .nas: "浏览共享影片与照片"; case .browser: "搜索、浏览与管理收藏"
        case .localFiles: "浏览本机磁盘上的影片与照片"; case .downloads: "种子与磁力任务、进度与做种"
        case .phone: "扫码配对，用手机遥控影院"
        case .history: "按文件夹找回上次看的那一集"; case .site(let link): link.url.absoluteString
        case .add: "进入浏览器，将网页固定到首页"
        case .game(let tile): tile.status; case .manageGames: "选择本机应用，管理游戏顺序"
        }
    }
    var symbol: String {
        switch self {
        case .nas: "externaldrive.connected.to.line.below"; case .browser: "safari"
        case .localFiles: "folder"; case .downloads: "arrow.down.circle"
        case .phone: "iphone.radiowaves.left.and.right"
        case .history: "clock.arrow.circlepath"; case .site: "globe"; case .add: "plus"
        case .game: "gamecontroller.fill"; case .manageGames: "plus.app"
        }
    }
    var tint: Color {
        switch self {
        case .nas: .mint; case .browser: Color(red: 0.51, green: 0.75, blue: 1)
        case .localFiles: Color(red: 0.98, green: 0.78, blue: 0.36)
        case .downloads: Color(red: 0.52, green: 0.87, blue: 1)
        case .phone: Color(red: 0.45, green: 0.93, blue: 0.64)
        case .history: .orange; case .site: Color(red: 0.79, green: 0.74, blue: 1); case .add: .mint
        case .game, .manageGames: .cyan
        }
    }

    static var builtIns: [Self] { [.nas, .browser, .localFiles, .downloads, .phone] }
    /// 观看记录卡片只在设置里打开该功能时出现，紧跟内置卡片。
    static func builtIns(history: Bool) -> [Self] { history ? builtIns + [.history] : builtIns }
}

enum CinemaHomeLayout {
    /// 首页右上角顶栏（语音、设置）共用两个非卡片选择值：上→设置，设置←→语音。
    static let voice = -2
    static let settings = -1
    static let capacity = 6
    static let columns = 3

    static func pageCount(for count: Int) -> Int { max(1, (count + capacity - 1) / capacity) }

    static func slots(for entries: [CinemaHomeItem], page: Int) -> [CinemaHomeItem?] {
        let visible = entries.dropFirst(page * capacity).prefix(capacity)
        var slots = visible.map(Optional.some)
        if slots.count < capacity {
            slots += Array(repeating: nil, count: capacity - slots.count - 1)
            slots.append(.add)
        }
        return slots
    }

    static func move(_ selection: Int, in slots: [CinemaHomeItem?], direction: FocusDirection) -> Int {
        let available = slots.indices.filter { slots[$0] != nil }
        func nearest(in choices: [Int], to column: Int) -> Int? {
            choices.min { abs($0 % columns - column) < abs($1 % columns - column) }
        }
        if selection == voice {
            switch direction {
            case .right: return settings
            case .down: return nearest(in: available.filter { $0 < columns }, to: columns - 1) ?? available.first ?? settings
            default: return voice
            }
        }
        if selection == settings {
            switch direction {
            case .left: return voice
            case .down: return nearest(in: available.filter { $0 < columns }, to: columns - 1) ?? available.first ?? settings
            default: return settings
            }
        }
        guard available.contains(selection) else { return available.first ?? settings }
        let row = selection / columns
        switch direction {
        case .left: return available.last { $0 / columns == row && $0 < selection } ?? selection
        case .right: return available.first { $0 / columns == row && $0 > selection } ?? selection
        case .up: return row == 0 ? settings : (nearest(in: available.filter { $0 < columns }, to: selection % columns) ?? settings)
        case .down: return row == 1 ? selection : (nearest(in: available.filter { $0 >= columns }, to: selection % columns) ?? selection)
        }
    }
}

/// 首页语音指令的模态卡片。音频和转写都留在本机控制器里；这里只展示阶段、识别文本与 AI 回复。
/// 主按钮在聆听时表示“说完了”，取消可用 Esc（由 ShellPageSession 的事件处理映射）。
private struct CinemaHomeVoiceOverlay: View {
    let state: CinemaHomeVoiceState
    let scale: CGFloat
    let primary: () -> Void
    let cancel: () -> Void

    private let mint = Color(red: 0.43, green: 0.96, blue: 0.82)
    private let slate = Color(red: 0.66, green: 0.74, blue: 0.82)

    private var title: String {
        switch state.phase {
        case .listening: "正在聆听…"
        case .transcribing: "正在本机转写…"
        case .thinking: "AI 正在处理…"
        case .done: "已完成"
        case .failed: "语音指令没有完成"
        }
    }
    private var symbol: String {
        switch state.phase {
        case .listening: "waveform"
        case .transcribing: "keyboard"
        case .thinking: "sparkles"
        case .done: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }
    private var accent: Color {
        switch state.phase {
        case .done: .green
        case .failed: .orange
        case .listening: mint
        default: Color(red: 0.51, green: 0.75, blue: 1)
        }
    }
    private var primaryTitle: String {
        switch state.phase {
        case .listening: "说完了"
        case .done, .failed: "关闭"
        default: "取消"
        }
    }
    private var defaultDetail: String {
        switch state.phase {
        case .listening: "请直接说指令，例如「暂停播放」「返回首页」「现在下载到哪了」。说完会自动停止。"
        case .transcribing: "正在用内置的离线语音模型把刚才的话转成文字。音频只在本机处理。"
        case .thinking: "已识别，正在交给 AI 处理。"
        case .done: "AI 已处理完这条语音指令。"
        case .failed: "请重试，或到管理窗口的 AI 助手检查模型服务。"
        }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.74).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 16) {
                    Image(systemName: symbol)
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(accent == mint ? Color.black : accent)
                        .frame(width: 64, height: 64)
                        .background(accent.opacity(0.92), in: Circle())
                    VStack(alignment: .leading, spacing: 5) {
                        Text(title).font(.system(size: 28, weight: .bold))
                        if state.phase == .transcribing || state.phase == .thinking || state.phase == .listening {
                            ProgressView().controlSize(.small)
                        }
                    }
                    Spacer(minLength: 8)
                }
                Text(state.detail.isEmpty ? defaultDetail : state.detail)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(slate)
                    .fixedSize(horizontal: false, vertical: true)
                if !state.transcript.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("你说").font(.system(size: 12, weight: .semibold)).foregroundStyle(mint)
                        Text(state.transcript).font(.system(size: 21, weight: .semibold))
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14))
                }
                if !state.reply.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("AI 回复").font(.system(size: 12, weight: .semibold)).foregroundStyle(slate)
                        ScrollView {
                            Text(state.reply).font(.system(size: 16))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }.frame(maxHeight: 180)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
                }
                HStack(spacing: 12) {
                    Button(primaryTitle, action: primary)
                        .buttonStyle(.borderedProminent).tint(accent == mint ? mint : accent)
                        .keyboardShortcut(.defaultAction)
                    if state.phase == .listening {
                        Button("取消", action: cancel).buttonStyle(.bordered)
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: 620, alignment: .leading)
            .background(Color(red: 0.055, green: 0.09, blue: 0.14), in: RoundedRectangle(cornerRadius: 24))
            .overlay { RoundedRectangle(cornerRadius: 24).strokeBorder(.white.opacity(0.14)) }
            .shadow(color: .black.opacity(0.45), radius: 30, y: 12)
            .padding(32)
            .foregroundStyle(.white)
            .colorScheme(.dark)
        }
        .accessibilityElement(children: .contain)
    }
}
