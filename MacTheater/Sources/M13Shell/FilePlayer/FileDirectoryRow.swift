// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// A single column calculation for both header and rows. The metadata never borrows filename space.
struct FileColumnWidths {
    let name, date, detail, gap, inset: CGFloat
    let withTime: Bool
    init(width: CGFloat, density d: DirectoryDensity) {
        withTime = width >= 800
        gap = d.gap * 1.5; inset = d.font * 0.6
        let available = max(0, width - 2 * (gap + inset))
        date = min(available * 0.26, d.font * (withTime ? 8.9 : 5.9))
        detail = min(available * (width < 500 ? 0.39 : 0.31), d.font * 8)
        name = max(0, available - date - detail)
    }
}

struct FileDirectoryHeader: View {
    let density: DirectoryDensity
    var body: some View {
        GeometryReader { g in
            let c = FileColumnWidths(width: g.size.width, density: density)
            HStack(spacing: c.gap) {
                Text("文件名").frame(width:c.name,alignment:.leading)
                Text("修改日期").frame(width:c.date,alignment:.leading)
                Text("类型 / 大小").frame(width:c.detail,alignment:.trailing)
            }.padding(.horizontal,c.inset)
        }
        .frame(height: density.row * 0.7)
        .font(.system(size: density.font * 0.76, weight: .semibold))
        .foregroundStyle(FileSelectionPalette.secondary)
        .background(FileSelectionPalette.header, in: RoundedRectangle(cornerRadius: 9))
    }
}

/// Only a focused, overflowing filename advances. Recreate the animated child on focus/title change;
/// Reduce Motion and short titles never create a timeline.
struct FileNameMarquee: View {
    let name: String, selected: Bool, font: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    static func offset(elapsed: TimeInterval, overflow: CGFloat) -> CGFloat {
        guard elapsed > 0, overflow > 0 else { return 0 }
        let travel = overflow / 42, hold = 1.15
        let t = elapsed.truncatingRemainder(dividingBy: 2 * (hold + travel))
        if t <= hold { return 0 }; if t < hold + travel { return CGFloat(t - hold) * 42 }
        if t < 2 * hold + travel { return overflow }
        return max(0, overflow - CGFloat(t - 2 * hold - travel) * 42)
    }
    var body: some View {
        GeometryReader { g in
            let text = Text(verbatim:name).lineLimit(1).font(.system(size:font, weight:selected ? .semibold : .regular))
            ViewThatFits(in:.horizontal) {
                text.fixedSize()
                if selected && !reduceMotion {
                    ScrollingTitle(text:text,width:g.size.width).id(name)
                } else {
                    text.truncationMode(.middle).frame(width:g.size.width,alignment:.leading)
                }
            }.frame(width:g.size.width,height:g.size.height,alignment:.leading).clipped()
        }.accessibilityLabel(Text(verbatim:name))
    }
    private final class Metrics: ObservableObject {
        let start = Date()
        @Published var measured: CGFloat = 0
    }
    private struct ScrollingTitle<Label: View>: View {
        let text: Label, width: CGFloat
        @StateObject private var metrics = Metrics()
        var body: some View {
            TimelineView(.animation(minimumInterval:1.0/30)) { tick in
                text.fixedSize().background { GeometryReader { g in
                    Color.clear.onChange(of:g.size.width,initial:true) { _, value in metrics.measured = value }
                } }.offset(x: -FileNameMarquee.offset(elapsed:tick.date.timeIntervalSince(metrics.start), overflow:max(0,metrics.measured-width)))
            }.frame(width:width,alignment:.leading).clipped()
        }
    }
}

struct FileDirectoryRow: View {
    let row: FileBrowserRow, selected: Bool, density: DirectoryDensity
    var body: some View {
        GeometryReader { g in
            let c = FileColumnWidths(width:g.size.width,density:density)
            HStack(spacing:c.gap) {
                HStack(spacing:density.gap) {
                    Image(systemName: icon)
                        .foregroundStyle(selected ? FileSelectionPalette.mint : FileSelectionPalette.secondary)
                        .frame(width: density.font * 1.2)
                        .accessibilityHidden(true)
                    FileNameMarquee(name:row.title,selected:selected,font:density.font)
                }.frame(width:c.name,alignment:.leading)
                Text(verbatim:row.modifiedLabel(withTime:c.withTime)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8).frame(width:c.date,alignment:.leading)
                    .foregroundStyle(FileSelectionPalette.secondary)
                HStack(spacing:density.gap) {
                    Text(verbatim:row.typeText).lineLimit(1).truncationMode(.tail)
                    Text(verbatim:row.sizeText).lineLimit(1).minimumScaleFactor(0.75).layoutPriority(1)
                }.frame(width:c.detail,alignment:.trailing).foregroundStyle(FileSelectionPalette.secondary)
            }.font(.system(size:density.font * 0.85)).padding(.horizontal,c.inset)
             .frame(height:density.row).foregroundStyle(FileSelectionPalette.text)
        }.frame(height:density.row)
        .background(selected ? FileSelectionPalette.selectedRow : FileSelectionPalette.row, in: RoundedRectangle(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(selected ? FileSelectionPalette.mint : FileSelectionPalette.divider, lineWidth: selected ? 2 : 1)
        }
        .overlay(alignment: .leading) {
            if selected {
                Capsule().fill(FileSelectionPalette.mint).frame(width: 3, height: density.row * 0.43).padding(.leading, 6)
            }
        }
        .contentShape(Rectangle()).accessibilityElement(children:.ignore)
        .accessibilityLabel(Text(verbatim:"\(row.title)，修改日期 \(row.modifiedText)，\(row.typeText)，\(row.sizeText)"))
    }
    private var icon: String { switch row { case .directory: "folder"; case .media: "doc" } }
}
