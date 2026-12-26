// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: MockNavigationView.swift · 责任: 渲染焦点引擎提供的页面与可视行
import SwiftUI

@MainActor final class EdgeState: ObservableObject { @Published var visible = false }

@MainActor struct MockNavigationView: View {
    @ObservedObject var router: Router
    @ObservedObject private var edgeState: EdgeState
    private let showCardFocus: Bool
    init(router: Router, edgeState: EdgeState, showCardFocus: Bool = true) { self.router = router; self.edgeState = edgeState; self.showCardFocus = showCardFocus }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if router.page == .home {
                HomeView(fixture: HomeFixture(pixelSize: HomeFixture.hd1080.pixelSize, backingScale: 1,
                                              safeAreaFraction: 0.05, focusedIndex: router.focusedIndex ?? 0), showFocus: showCardFocus)
            } else {
                GeometryReader { g in
                    VStack(alignment: .leading, spacing: MTDesign.space24) {
                        Text(verbatim: Strings.Navigation.banner).foregroundStyle(MTDesign.secondaryText)
                        Text(verbatim: router.title).font(.system(size: MTDesign.title, weight: .bold))
                        if router.items.isEmpty {
                            Text(verbatim: Strings.Navigation.empty).font(.system(size: MTDesign.body))
                        } else {
                            switch router.page {
                            case .detail: Text(verbatim: Strings.Navigation.detailHint)
                            case .playback: Text(verbatim: Strings.Navigation.playbackHint)
                            default: EmptyView()
                            }
                            listViewport(width: max(0, g.size.width - 2 * MTDesign.space48), height: g.size.height)
                        }
                        Spacer(minLength: 0)
                        Text(verbatim: Strings.Navigation.keys).foregroundStyle(MTDesign.secondaryText)
                    }.font(.system(size: MTDesign.secondary)).padding(MTDesign.space48)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }.foregroundStyle(MTDesign.primaryText).background(MTDesign.background)
            }
            if let message = router.overlay ?? router.toast { notice(message) }
            if edgeState.visible { notice(Strings.Navigation.edge) }
        }.task(id: router.boundaryPulse) {
            guard router.boundaryPulse > 0 else { return }; edgeState.visible = true
            do { try await Task.sleep(for: .milliseconds(350)); edgeState.visible = false } catch {}
        }
    }

    private func listViewport(width: CGFloat, height: CGFloat) -> some View {
        // 预留整行在中心缩放后每侧的扩张，再加阴影余量；按设计间距向上取整。
        let unit = MTDesign.space8
        let inset = ceil((width * (MTDesign.focusScale - 1) / 2 + MTDesign.focusShadowRadius) / unit) * unit
        let slot = max(96, min(112, height * 0.12))
        return VStack(spacing: 0) {
            ForEach(router.visibleListItems) { item in
                MTListRow(title: item.title, isFocused: item.id == router.focusedID)
                    .frame(height: slot)
            }
        }
        .frame(height: slot * CGFloat(Router.visibleRows), alignment: .top)
        .padding(.horizontal, inset).padding(.vertical, unit)
    }

    private func notice(_ message: String) -> some View {
        Text(verbatim: message).font(.system(size: MTDesign.secondary, weight: .bold))
            .foregroundStyle(MTDesign.primaryText).padding(MTDesign.space16)
            .background(MTDesign.card, in: Capsule()).padding(MTDesign.space32)
    }
}
