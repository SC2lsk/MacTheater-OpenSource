// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

@MainActor public struct T19ExitView: View {
    @ObservedObject private var flow: T19ExitFlow
    public init(flow: T19ExitFlow) { self.flow = flow }
    private var heading: String { switch flow.page {
    case .keep: "保持设置退出"; case .stage: "阶段入口还原"; case .failure: "还原未通过"; case .blocked: "退户暂不可用"
    case .uninstall,.instructions: "卸载影院"; default: "退出到桌面" } }
    public var body: some View {
        if flow.isPresented {
            ZStack {
                Color.black.opacity(0.91).ignoresSafeArea().contentShape(Rectangle())
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(alignment:.leading,spacing:14) {
                            Text(heading).font(.system(size:42,weight:.bold)).accessibilityAddTraits(.isHeader)
                            content
                            if !flow.note.isEmpty { Text(flow.note).foregroundStyle(.yellow) }
                            ForEach(Array(flow.options.enumerated()), id:\.offset) { index, title in
                                Group { if flow.page == .keep && index == 0 {
                                    option(flow.held ? "持续按住中…" : title,index)
                                        .gesture(DragGesture(minimumDistance:0).onChanged { _ in flow.confirm(pressed:true) }.onEnded { _ in flow.confirm(pressed:false) })
                                        .accessibilityAddTraits(.isButton).accessibilityHint("需按住确认键两秒")
                                } else { Button { flow.choose(index) } label: { option(title,index) }.buttonStyle(.plain) }
                                }.id(index)
                            }
                        }.padding(36).frame(maxWidth:960,alignment:.leading).frame(maxWidth:.infinity)
                    }.onChange(of: flow.selection) { _, i in reader.scrollTo(i) }
                }
            }.foregroundStyle(.white).font(.system(size:24)).onDisappear { if flow.isPresented { flow.cancelHolds() } }
        }
    }
    private func option(_ title:String,_ index:Int) -> some View {
        Text(title).padding(.horizontal,18).padding(.vertical,9).frame(maxWidth:.infinity,alignment:.leading)
            .background(RoundedRectangle(cornerRadius:10).fill(Color.white.opacity(index == flow.selection ? 0.24 : 0.08)))
            .overlay(RoundedRectangle(cornerRadius:10).strokeBorder(index == flow.selection ? Color.white : .clear,lineWidth:2))
    }
    @ViewBuilder private var content: some View {
        switch flow.page {
        case .loading: Text("正在确认暂停状态和还原目标…")
        case .working: Text("正在处理，请勿关闭窗口。")
        case .choices,.stage:
            if let p = flow.plan {
                Text("将还原 \(p.keys.filter { $0.current != $0.expected }.count) 项 · 校验 \(p.keys.count) 项")
                if flow.detail || flow.page == .stage { ForEach(p.keys,id:\.name) { k in
                    Text(verbatim:"\(k.name)：\(k.current) → \(k.expected)").foregroundStyle(k.current == k.expected ? Color.gray : Color(red:1,green:0.55,blue:0.52))
                } }
                Text("将保留的设置：" + (p.preservedB.isEmpty ? "无" : p.preservedB.joined(separator:"；")))
                Text("需要手动处理的设置：" + (p.manualC.isEmpty ? "无" : p.manualC.joined(separator:"；")))
                if flow.page == .choices && flow.writable {
                    Text("无操作 \(flow.seconds) 秒后还原并退出")
                    ProgressView(value:Double(flow.seconds),total:10).accessibilityLabel("自动还原倒计时")
                } else if !flow.writable { Text("只读预览，未授权还原，不会自动退出。").foregroundStyle(.yellow) }
            }
        case .keep: Text("设置将保持当前状态。长按确认键两秒才会退出，松开可取消。")
        case .failure:
            Text("尚未确认还原的设置：" + (flow.failedKeys.isEmpty ? "没有发现差异，但还原操作尚未得到确认" : flow.failedKeys.joined(separator:"、"))).foregroundStyle(.red)
        case .uninstall: Text("确定查看卸载与还原指引？此操作不会执行卸载。")
        case .instructions: Text("请先与管理员核对基线、备份及逐项授权，再由管理员运行 Scripts/uninstall.sh --restore-baseline。影院不会代为执行。")
        default: EmptyView()
        }
    }
}
