// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: HomeView.swift · 责任: 展示六个模拟播放入口及状态占位
import SwiftUI

/// 静态放映厅；不获取输入设备、不导航、不读取业务服务。
/// - Returns: 显示指定夹具的首页。
/// - Throws: 无。
/// - Note: 主线程渲染；固定六入口，布局 O(1)。
public struct HomeView: View {
    private let showFocus: Bool
    private let fixture: HomeFixture
    private let symbols = ["film", "tv", "pencil.and.outline", "globe.asia.australia", "music.note", "photo.on.rectangle"]

    /// 注入显示与焦点夹具。
    /// - Parameter fixture: 指定像素、逻辑比例、安全区及模拟焦点，默认 1080p。
    /// - Returns: 不执行外部操作的首页。
    /// - Throws: 无。
    /// - Note: 主线程构造，O(1)。
    public init(fixture: HomeFixture = .hd1080, showFocus: Bool = true) { self.fixture = fixture; self.showFocus = showFocus }

    /// 在宿主可用区域等比居中；输出像素从不直接参与 SwiftUI 布局。
    /// - Returns: 带背景、状态栏及六个模拟入口的视图树。
    /// - Throws: 无。
    /// - Note: 主线程布局，O(1)。
    public var body: some View {
        GeometryReader { proxy in
            let size = fixture.logicalSize
            let fit = min(proxy.size.width / size.width, proxy.size.height / size.height)
            ZStack {
                MTDesign.background
                content
                    .padding(32) // 焦点放大与阴影仍在安全区内；不据物理像素调整字号。
                    .frame(width: fixture.safeRect.width, height: fixture.safeRect.height)
                    .frame(width: size.width, height: size.height)
                    .scaleEffect(fit)
                    .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 24) {
                HStack(spacing: 16) {
                    Image(systemName: "play.rectangle.fill").accessibilityHidden(true)
                    Text(verbatim: Strings.brand)
                }.font(.system(size: MTDesign.body, weight: .semibold))
                Spacer()
                ForEach([Strings.network, Strings.nas, Strings.cache, Strings.downloads, Strings.temperature], id: \.self) { name in
                    HStack(spacing: 8) {
                        Text(verbatim: name)
                        Text(verbatim: Strings.unavailable)
                    }.foregroundStyle(MTDesign.secondaryText)
                }
            }.font(.system(size: MTDesign.secondary))
            Rectangle().fill(MTDesign.secondaryText.opacity(0.35)).frame(height: 1)
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: Strings.preview).font(.system(size: MTDesign.secondary)).foregroundStyle(MTDesign.secondaryText)
                Text(verbatim: Strings.homeTitle).font(.system(size: MTDesign.largeTitle, weight: .bold))
            }.padding(.vertical, 16)
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: Strings.section).font(.system(size: MTDesign.body, weight: .semibold))
                Spacer()
                Text(verbatim: Strings.count(Strings.entries.count)).font(.system(size: MTDesign.secondary)).foregroundStyle(MTDesign.secondaryText)
            }
            ForEach(0..<2, id: \.self) { row in
                HStack(spacing: 32) {
                    ForEach(0..<3, id: \.self) { column in
                        tile(at: row * 3 + column)
                    }
                }.frame(maxHeight: .infinity)
            }
        }.foregroundStyle(MTDesign.primaryText)
    }

    private func tile(at index: Int) -> some View {
        MTCard(isFocused: showFocus && index == fixture.focusedIndex) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top) {
                    Image(systemName: symbols[index]).font(.system(size: MTDesign.title, weight: .light))
                    Spacer()
                    Text(verbatim: Strings.ordinal(index + 1)).monospacedDigit().font(.system(size: MTDesign.secondary)).foregroundStyle(MTDesign.primaryText)
                }.accessibilityHidden(true)
                Spacer(minLength: 8)
                Text(verbatim: Strings.entries[index]).font(.system(size: MTDesign.title, weight: .semibold))
            }.padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }.accessibilityElement(children: .combine)
    }
}
