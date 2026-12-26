// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// 快捷菜单的项目。1005 起一级只留通用项，浏览器/播放的操作收进场景入口卡片的二级菜单；
/// 音量快捷项已移除（LB/RB 系统音量手势、音量 HUD 和设置→音频页保持原行为）。
enum CinemaQuickItem: CaseIterable, Sendable {
    // 一级通用项
    case modules, management, address, audio, output, display, nas, home, quit, dismiss
    // 浏览器二级
    case webBack, webBackLock, webReload, webForward, webKeyboard, webStart, webClose, webSites, reading
    // 播放二级
    case subtitle, decoder, decodeMode
    // 网站与收藏三级：当前网页的收藏/固定开关，标题由快照决定
    case siteFavorite, sitePinned
    /// 二级/三级通用的“返回上一级”；一级返回即关闭菜单。
    case back

    /// 一级通用项，顺序即菜单顺序。
    static let rootMenu: [CinemaQuickItem] = [.modules, .management, .audio, .output, .display,
                                               .nas, .home, .quit, .dismiss]
    /// 浏览器二级：上一页、刷新、下一页、屏幕键盘、起始页、关闭网页、网站与收藏、阅读模式、返回。
    static let browserMenu: [CinemaQuickItem] = [.webBack, .webBackLock, .webReload, .webForward,
                                                 .webKeyboard, .webStart, .webClose, .webSites, .reading, .back]
    /// 播放二级：字幕、解码器、解码模式、返回。
    static let playerMenu: [CinemaQuickItem] = [.subtitle, .decoder, .decodeMode, .back]

    var title: String {
        switch self {
        case .modules: "模块管理"; case .management: "管理窗口…"; case .address: "打开网址 / 搜索"
        case .webBack: "上一页"; case .webBackLock: "禁用 B 键后退"
        case .webReload: "刷新当前网页"; case .webForward: "下一页"
        case .webKeyboard: "呼出屏幕键盘"; case .webStart: "返回浏览器起始页"
        case .webClose: "关闭当前网页（清空前进/后退记录）"; case .webSites: "网站与收藏…"
        case .reading: "切换网页阅读模式"; case .subtitle: "切换影片字幕"
        case .decoder: "视频解码器…"; case .decodeMode: "视频解码模式…"
        case .display: "显示分辨率与刷新率…"; case .output: "切换音频输出…"
        case .audio: "音频设置"; case .nas: "连接 NAS"; case .home: "退回主菜单"
        case .quit: "退出影院"; case .dismiss: "关闭菜单"; case .back: "返回快捷菜单"
        case .siteFavorite: "收藏当前网页"; case .sitePinned: "固定到影院首页"
        }
    }
    var icon: String {
        switch self {
        case .modules: "shippingbox"; case .management: "gearshape"; case .address: "magnifyingglass"
        case .webBack: "chevron.backward"; case .webBackLock: "lock"; case .webReload: "arrow.clockwise"
        case .webForward: "chevron.forward"
        case .webKeyboard: "keyboard"; case .webStart: "globe"; case .webClose: "xmark.square"
        case .webSites: "star"; case .reading: "doc.plaintext"; case .subtitle: "captions.bubble"
        case .decoder: "film"; case .decodeMode: "cpu"; case .display: "display"; case .output: "hifispeaker"
        case .audio: "slider.horizontal.3"; case .nas: "externaldrive"; case .home: "house"
        case .quit: "power"; case .dismiss: "xmark"; case .back: "arrow.uturn.backward"
        case .siteFavorite: "star"; case .sitePinned: "house"
        }
    }
    var isBrowserItem: Bool {
        switch self { case .webBack, .webBackLock, .webReload, .webForward, .webKeyboard, .webStart, .webClose, .webSites, .reading: true; default: false }
    }
    var isPlayerItem: Bool { switch self { case .subtitle, .decoder, .decodeMode: true; default: false } }
}

/// 快捷菜单当前层级。返回键逐级回退：三级（网站与收藏）→二级→一级→关闭。
enum CinemaQuickLevel: Equatable, Sendable { case root, browser, player, sites }

/// 一级最上面的场景入口卡片。后续功能卡片按同样的字段（图标+标题+简短说明+目标层级）加进
/// `CinemaWorkspace.quickSceneCards`，一级会自动出现、进入后就是该功能的二级菜单。
struct CinemaQuickSceneCard: Equatable, Identifiable, Sendable {
    let id: String
    let level: CinemaQuickLevel
    let title: String
    let detail: String
    let icon: String
}

/// 快捷菜单里一行的身份。收藏/固定条目的内容来自打开“网站与收藏”时取得的快照。
enum CinemaQuickRow: Equatable, Identifiable {
    case scene(String)
    case item(CinemaQuickItem)
    case favorite(MTBrowserLink)
    case removeFavorite(MTBrowserLink)
    case pinned(MTBrowserLink)
    case removePinned(MTBrowserLink)
    var id: String {
        switch self {
        case .scene(let id): "scene:\(id)"
        case .item(let item): "item:\(item)"
        case .favorite(let link): "favorite:\(link.url.absoluteString)"
        case .removeFavorite(let link): "removeFavorite:\(link.url.absoluteString)"
        case .pinned(let link): "pinned:\(link.url.absoluteString)"
        case .removePinned(let link): "removePinned:\(link.url.absoluteString)"
        }
    }
}

/// 一行菜单的渲染数据。禁用行仍在列表里（变灰、不可确认），但方向键移动会跳过。
struct CinemaQuickMenuRow: Equatable, Identifiable {
    let row: CinemaQuickRow
    let title: String
    let detail: String?
    let icon: String
    let enabled: Bool
    var id: String { row.id }
    var isSceneCard: Bool { if case .scene = row { return true }; return false }
}

/// Single overlay, not a sheet/window: keep native video and the current navigation session attached.
@MainActor struct CinemaQuickPanel: View {
    @ObservedObject var workspace: CinemaWorkspace
    static func decodeLabel(_ id: String) -> String {
        switch id {
        case "auto": "自动选择"
        case "no": "软件解码（自动线程）"
        case "software-1": "软件解码（请求 1 线程）"
        case "software-2": "软件解码（请求 2 线程）"
        case "software-4": "软件解码（请求 4 线程）"
        case "videotoolbox": "硬件解码（VideoToolbox）"
        case "videotoolbox-copy": "硬件解码（复制模式）"
        default: id
        }
    }
    var body: some View {
        GeometryReader { bounds in
            let l = CinemaMenuLayout(bounds.size)
            ZStack(alignment:.topTrailing) {
                Color.black.opacity(0.14).ignoresSafeArea().onTapGesture { workspace.toggleQuickMenu() }
                Group {
                    if workspace.quickQuitPrompt { quit(l) }
                    else if workspace.settings.displayPicker.origin == .quick {
                        CinemaDisplayPickerView(picker:workspace.settings.displayPicker, layout:l)
                    } else if let picker=workspace.decodePicker { decoder(picker,l) }
                    else { menu(l) }
                }
                .padding(l.padding).frame(width:l.panelWidth,height:workspace.quickQuitPrompt ? min(l.maxHeight,300*l.scale) : min(l.maxHeight,1010*l.scale),alignment:.topLeading)
                .foregroundStyle(.white).background(.black.opacity(0.85),in:RoundedRectangle(cornerRadius:20*l.scale))
                .padding(l.inset)
            }
        }
    }
    // Use the bounded outer viewport for the entire card, not just the rows: on a short screen
    // even a long explanation can scroll away. A focus change always reveals its row.
    private func menu(_ l:CinemaMenuLayout) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment:.leading,spacing:l.gap) {
                    Text(verbatim:workspace.quickMenuTitle).font(.system(size:l.title,weight:.bold))
                    if workspace.quickLevel == .sites, let message=workspace.sitesMessage {
                        Text(verbatim:message).font(.system(size:l.note)).foregroundStyle(.yellow)
                    }
                    ForEach(workspace.quickMenuNotes,id:\.self) { Text(verbatim:$0).font(.system(size:l.note)) }
                    Divider()
                    ForEach(workspace.quickMenuRows) { row in
                        Group {
                            if row.isSceneCard {
                                CinemaSceneCard(layout:l,title:row.title,detail:row.detail ?? "",icon:row.icon,
                                                focused:row.enabled && workspace.quickSelection == row.row) { act(row) }
                            } else {
                                CinemaMenuButton(layout:l,label:row.title,focused:row.enabled && workspace.quickSelection == row.row,icon:row.icon) { act(row) }
                                    .disabled(!row.enabled || workspace.quickBusy).opacity(row.enabled ? 1 : 0.50)
                            }
                        }.id(row.id)
                    }
                }.padding(l.stroke)
            }.scrollBounceBehavior(.basedOnSize)
                .onChange(of:workspace.quickSelection,initial:true) { _,selection in
                    if let selection { reader.scrollTo(selection.id) }
                }
        }
    }
    private func act(_ row:CinemaQuickMenuRow) {
        Task { @MainActor in await workspace.selectQuickRow(row.row) }
    }
    private func quit(_ l:CinemaMenuLayout) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment:.leading,spacing:l.gap) {
                    Text("退出影院？").font(.system(size:l.title,weight:.bold))
                    Text("关闭影院应用，不还原系统设置，也不卸载影院。").font(.system(size:l.note))
                    HStack {ForEach([false,true],id:\.self) { yes in
                        CinemaMenuButton(layout:l,label:yes ? "退出影院" : "取消",focused:workspace.quitSelected==yes) {workspace.answerQuit(yes)}.id(yes)
                    }}
                }.padding(l.stroke)
            }.scrollBounceBehavior(.basedOnSize).onChange(of:workspace.quitSelected,initial:true){_,v in reader.scrollTo(v)}
        }
    }
    private func decoder(_ picker:CinemaQuickItem,_ l:CinemaMenuLayout) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment:.leading,spacing:l.gap) {
                    Text(picker == .decoder ? "视频解码器" : "视频解码模式").font(.system(size:l.title,weight:.bold))
                    if let state=workspace.decodeOptions {
                        Text("实际解码器：\(state.activeDecoder ?? "未知")")
                        Text("实际解码模式：\(state.activeHardware == "no" ? "软件解码" : Self.decodeLabel(state.activeHardware ?? "未知"))")
                        if let speed=state.playbackSpeed,speed.isFinite {Text(String(format:"实际播放速度：%.5f×",speed)).monospacedDigit()}
                        if picker == .decodeMode {
                            Text(state.motionInterpolationEnabled == nil ? "运动补偿：本片不适用（需低帧率、8 位 SDR，最高 1080p）" : "外屏刷新率保持不变，由 mpv 同步画面和声音。MEMC 默认关闭；手动开启只对本片生效，在兼容输出上补到 60 fps，可能有重影。")
                            if state.motionInterpolationEnabled==true,let fps=state.motionOutputFPS,fps.isFinite {Text(String(format:"滤镜输出采样：%.1f fps",fps))}
                        }
                        if state.activeHardware == "no",let threads=state.softwareThreadRequest {Text("FFmpeg 线程配置：\(threads == 0 ? "自动" : String(threads))")}
                    }
                    if workspace.quickBusy {ProgressView()}
                    if let message=workspace.decodeMessage {Text(verbatim:message).foregroundStyle(.yellow)}
                    ForEach(Array(workspace.decodeChoices.enumerated()),id:\.offset) { i,value in
                        let motion=value==CinemaWorkspace.motionCommandID, selected=motion ? workspace.decodeOptions?.motionInterpolationEnabled==true : value==workspace.selectedDecodeID
                        CinemaMenuButton(layout:l,label:motion ? (selected ? "关闭本片运动补偿" : "试用本片运动补偿 · 60 fps") : Self.decodeLabel(value),focused:i==workspace.decodeFocus,icon:selected ? "checkmark.circle.fill" : "circle") {Task {await workspace.applyDecode(i)}}.disabled(workspace.quickBusy).id(i)
                    }
                    CinemaMenuButton(layout:l,label:"返回快捷菜单",focused:false,icon:"arrow.uturn.backward") {workspace.backFromDecode()}
                }.font(.system(size:l.note)).padding(l.stroke)
            }.scrollBounceBehavior(.basedOnSize).onChange(of:workspace.decodeFocus,initial:true){_,i in reader.scrollTo(i)}
        }
    }
}
