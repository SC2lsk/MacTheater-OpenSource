// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// The list receives the space left by the actual header, status and footer, not a fixed screen preset.
struct DirectoryDensity {
    let inset: CGFloat, gap: CGFloat, font: CGFloat, row: CGFloat
    init(_ size: CGSize) {
        inset = min(36, max(12, size.width * 0.022))
        font = min(32, max(20, min(size.width / 48, size.height / 30)))
        gap = min(8, max(4, font / 4))
        row = ceil(font * 1.64)
    }
    func capacity(height: CGFloat) -> Int { max(1, Int((max(0, height) + gap) / (row + gap))) }
    static func start(count: Int, selected: Int, first: Int, capacity: Int) -> Int {
        min(max(0, count - capacity), max(0, min(selected, max(first, selected - capacity + 1))))
    }
}

/// The server-root chooser contains share names only; do not invent file metadata there.
struct DirectoryItemLabel: View {
    let title: String, icon: String, selected: Bool, density: DirectoryDensity
    var body: some View {
        HStack(spacing: density.font * 0.55) {
            Image(systemName: icon).frame(width: density.font * 1.25).accessibilityHidden(true)
            Text(verbatim: title).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if selected { Image(systemName: "chevron.right").accessibilityHidden(true) }
        }
        .font(.system(size: density.font, weight: selected ? .semibold : .regular))
        .padding(.horizontal, density.font * 0.6).frame(maxWidth: .infinity).frame(height: density.row)
        .foregroundStyle(MTDesign.primaryText)
        .background(selected ? Color(white: 0.22) : MTDesign.card, in: RoundedRectangle(cornerRadius: 9))
        .overlay { if selected { RoundedRectangle(cornerRadius: 9).strokeBorder(MTDesign.primaryText, lineWidth: 2) } }
        .contentShape(Rectangle())
    }
}
