// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// Informational only. Keycaps mirror the in-app keyboard; they are not focus targets.
struct CinemaGuideBar: View {
    let items: [(String,String)]
    var body: some View {
        ViewThatFits(in:.horizontal) {
            row(spacing:14); row(spacing:6)
        }.font(.system(size:13,weight:.medium)).foregroundStyle(.white.opacity(0.84))
            .padding(.horizontal,12).padding(.vertical,6)
            .background(Color(red: 0.035, green: 0.072, blue: 0.113).opacity(0.94),in:RoundedRectangle(cornerRadius:11))
            .overlay { RoundedRectangle(cornerRadius:11).strokeBorder(.mint.opacity(0.22)) }
            .accessibilityElement(children:.ignore).accessibilityLabel(items.map { "\($0.0) \($0.1)" }.joined(separator:"，"))
            .allowsHitTesting(false)
    }
    private func row(spacing:CGFloat) -> some View {
        HStack(spacing:spacing) { ForEach(items.indices,id:\.self) { i in
            let (key,label) = items[i]
            HStack(spacing:4) {
                if key == "✥" { Image(systemName:"dpad.fill").accessibilityHidden(true) }
                else { Text(verbatim:key).font(.system(size:12,weight:.bold,design:.rounded)).padding(.horizontal,5).padding(.vertical,1).background(.white.opacity(0.12),in:RoundedRectangle(cornerRadius:4)).overlay { RoundedRectangle(cornerRadius:4).strokeBorder(.white.opacity(0.15)) } }
                Text(verbatim:label)
            }.lineLimit(1).minimumScaleFactor(0.78)
        } }
    }
}
