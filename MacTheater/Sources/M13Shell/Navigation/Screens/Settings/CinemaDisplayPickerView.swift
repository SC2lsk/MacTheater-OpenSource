// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

@MainActor struct CinemaDisplayPickerView: View {
    @ObservedObject var picker: CinemaDisplayPicker
    // The quick menu passes the actual window metrics. Settings provides its own available area.
    var layout: CinemaMenuLayout? = nil
    var body: some View {
        GeometryReader { area in
            let l = layout ?? CinemaMenuLayout(area.size)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment:.leading,spacing:l.gap) {
                        Text(picker.t("投影显示模式","Projector display mode")).font(.system(size:l.title,weight:.bold))
                        if let current=picker.snapshot?.current {Text(picker.t("当前：","Active: ")+CinemaDisplayPicker.label(current)).monospacedDigit()}
                        if let proposed=picker.proposed {Text(picker.t("所选：","Selected: ")+CinemaDisplayPicker.label(proposed)).monospacedDigit()}
                        switch picker.step {
                        case .resolutions: Text(picker.t("先选输出分辨率；HiDPI 同时标出界面大小。","Choose output resolution. HiDPI also shows the logical UI size."))
                        case .rates: Text(picker.t("选择此分辨率支持的刷新率","Choose a refresh rate offered at this resolution."))
                        case .proposal: Text(picker.t("切换时可能短暂黑屏。未确认将自动还原。","The projector may briefly go dark. The change reverts unless confirmed."))
                        case .trial: Text(picker.t("画面正常？请在 \(picker.seconds) 秒内保留，否则自动还原。","Picture OK? Keep within \(picker.seconds) s or the mode will revert."))
                        }
                        if picker.busy {ProgressView()}
                        if let msg=picker.message {Text(msg).foregroundStyle(.yellow)}
                        ForEach(Array(picker.options.enumerated()),id:\.element.id) { i,row in
                            CinemaMenuButton(layout:l,label:row.title,focused:i==picker.cursor) {picker.choose(row.id)}.id(row.id)
                        }
                    }.font(.system(size:l.note)).frame(maxWidth:.infinity,alignment:.leading).padding(l.stroke)
                }.scrollBounceBehavior(.basedOnSize)
                    .onChange(of:picker.options.indices.contains(picker.cursor) ? picker.options[picker.cursor].id : nil,initial:true) { _,id in
                        if let id {reader.scrollTo(id)}
                    }
            }
        }
    }
}
