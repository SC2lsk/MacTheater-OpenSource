// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// Logical points, not backing pixels: a 4K 1:1 desktop grows 2× while 4K HiDPI
/// with a 1920×1080 logical viewport uses the 1080p metrics. Both occupy the same screen fraction.
struct CinemaMenuLayout {
    let scale, inset, panelWidth, maxHeight, padding, gap, title, body, note, row, sceneRow, stroke: CGFloat
    init(_ viewport: CGSize) {
        let w = viewport.width.isFinite ? max(1,viewport.width) : 1
        let h = viewport.height.isFinite ? max(1,viewport.height) : 1
        scale = min(2.4, max(0.62, min(w/1920,h/1080)))
        inset = min(30*scale, w*0.04, h*0.035)
        panelWidth = min(max(1,w-2*inset),720*scale)
        maxHeight = max(1,h-2*inset)
        padding = 22*scale; gap = 8*scale
        title = 40*scale; body = 30*scale; note = 23*scale
        row = 60*scale; sceneRow = 88*scale; stroke = 3*scale
    }
}

/// 快捷菜单一级的场景入口卡片：图标 + 标题 + 简短说明。
///
/// 后续功能（浏览器、播放……）都按这个外观加一张卡片，一级不再为每个功能堆独立操作行。
struct CinemaSceneCard: View {
    let layout: CinemaMenuLayout, title: String, detail: String, icon: String
    let focused: Bool
    let action: () -> Void
    var body: some View {
        Button(action:action) {
            HStack(spacing:14*layout.scale) {
                Image(systemName:icon).font(.system(size:32*layout.scale,weight:.medium))
                    .frame(width:52*layout.scale)
                VStack(alignment:.leading,spacing:2*layout.scale) {
                    Text(verbatim:title).font(.system(size:layout.body,weight:.semibold))
                    if !detail.isEmpty {
                        Text(verbatim:detail).font(.system(size:layout.note)).foregroundStyle(.white.opacity(0.7))
                            .multilineTextAlignment(.leading).fixedSize(horizontal:false,vertical:true)
                    }
                }
                Spacer(minLength:0)
                Image(systemName:"chevron.forward").font(.system(size:layout.note,weight:.semibold))
                    .foregroundStyle(.white.opacity(0.65))
            }
            .padding(.horizontal,16*layout.scale).padding(.vertical,10*layout.scale)
            .frame(maxWidth:.infinity,minHeight:layout.sceneRow,alignment:.leading)
            .contentShape(Rectangle())
            .background(focused ? Color.mint.opacity(0.23) : .white.opacity(0.09),in:RoundedRectangle(cornerRadius:12*layout.scale))
            .overlay {if focused {RoundedRectangle(cornerRadius:12*layout.scale).strokeBorder(.mint,lineWidth:layout.stroke)}}
        }.buttonStyle(.plain).accessibilityAddTraits(focused ? .isSelected : [])
    }
}

/// Identical pointer/gamepad highlighting across the three quick-menu lists and the display picker.
struct CinemaMenuButton: View {
    let layout: CinemaMenuLayout, label: String, focused: Bool
    var icon: String? = nil
    let action: () -> Void
    var body: some View {
        Button(action:action) {
            HStack(spacing:12*layout.scale) {
                if let icon {Image(systemName:icon).frame(width:34*layout.scale)}
                Text(verbatim:label).multilineTextAlignment(.leading).fixedSize(horizontal:false,vertical:true)
                Spacer(minLength:0)
            }.font(.system(size:layout.body,weight:.medium))
                .padding(.horizontal,14*layout.scale).padding(.vertical,5*layout.scale)
                .frame(maxWidth:.infinity,minHeight:layout.row,alignment:.leading)
                .contentShape(Rectangle())
                .background(focused ? Color.mint.opacity(0.23) : .white.opacity(0.065),in:RoundedRectangle(cornerRadius:10*layout.scale))
                .overlay {if focused {RoundedRectangle(cornerRadius:10*layout.scale).strokeBorder(.mint,lineWidth:layout.stroke)}}
        }.buttonStyle(.plain).accessibilityAddTraits(focused ? .isSelected : [])
    }
}
