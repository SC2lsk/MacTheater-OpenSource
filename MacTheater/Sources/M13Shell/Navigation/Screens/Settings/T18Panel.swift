// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

struct T18Button: View {
    let title: String, focused: Bool; let action: () -> Void
    var body: some View { Button(action: action) { HStack { Text(verbatim: title).lineLimit(2); Spacer(); if focused { Image(systemName:"chevron.right") } }.padding(.horizontal,18).padding(.vertical,10).frame(maxWidth:.infinity, alignment:.leading).foregroundStyle(.white).background(focused ? Color.teal.opacity(0.58) : .white.opacity(0.07), in: RoundedRectangle(cornerRadius:12)).overlay { if focused { RoundedRectangle(cornerRadius:12).strokeBorder(.mint, lineWidth:2) } } }.buttonStyle(.plain).accessibilityAddTraits(focused ? .isSelected : []) }
}
@MainActor public struct T18Panel: View {
    @ObservedObject private var model: T18ShellModel
    public init(model: T18ShellModel) { self.model = model }
    public var body: some View {
        if model.page != .none {
            GeometryReader { geo in
                let base = max(18,min(model.largeText ? 40 : 32, geo.size.height / (model.largeText ? 23 : 30)))
                VStack(alignment: .leading, spacing: max(8,base*0.48)) {
                    Text("MacTheater").font(.system(size:base*0.72, weight:.medium)).foregroundStyle(.mint)
                    if model.page == .wizard { T18WizardView(model:model) }
                    else if model.displayPicker.origin == .settings { CinemaDisplayPickerView(picker:model.displayPicker) }
                    else {
                        Text(verbatim: model.section.map(model.title) ?? model.t("设置", "Settings")).font(.system(size:base*1.65, weight:.bold))
                        Text(verbatim:model.summary).foregroundStyle(.secondary)
                        if model.busy { Text(verbatim:model.section == .audio ? model.t("正在读取音频偏好…", "Reading audio preferences…") : model.t("正在核验…", "Verifying…")) }
                        if let msg = model.stateMessage ?? model.notice { Text(verbatim:msg).foregroundStyle(.yellow) }
                        ScrollViewReader { proxy in
                            ScrollView {
                                VStack(alignment: .leading, spacing: 7) {
                                    // Settings → 手机遥控 embeds the host-injected QR card above the
                                    // service rows. The card itself activates/deactivates the remote
                                    // service on appear/disappear.
                                    if model.section == .remote, let card = model.remoteCardView {
                                        card.id("remote-card-anchor")
                                    }
                                    LazyVStack(spacing:7) {
                                        ForEach(Array(model.choices.enumerated()), id:\.element.id) { i, item in
                                            T18Button(title:item.title, focused:model.cursor == i, action:item.action).id(item.id)
                                        }
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }.onChange(of: model.cursor, initial:true) { _,i in
                                guard model.choices.indices.contains(i) else { return }
                                // On the 手机遥控 page keep the QR card at the top when the cursor sits on
                                // the first row; moving down scrolls to the focused service row as before.
                                if model.section == .remote, i == 0, model.remoteCardView != nil {
                                    proxy.scrollTo("remote-card-anchor", anchor: .top)
                                } else {
                                    proxy.scrollTo(model.choices[i].id)
                                }
                            }
                        }
                    }
                    Spacer(minLength:0)
                    Color.clear.frame(height:24).accessibilityHidden(true)
                }.padding(max(18,min(60,geo.size.width*0.04))).font(.system(size:base)).frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
                    .foregroundStyle(.white).background(Color(red:0.035,green:0.065,blue:0.085)).colorScheme(.dark)
                    .overlay { if model.page == .wizard && model.step == 1 { T18Corners() } }
            }
        }
    }
}
