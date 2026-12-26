// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: Components.swift · 责任: 用同一组令牌渲染六种静态组件
import SwiftUI

/// 只渲染传入的焦点状态；不注册平台焦点、不抢键盘事件。
private struct Surface: ViewModifier {
    let focused: Bool
    let radius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .foregroundStyle(MTDesign.primaryText)
            .background(shape.fill(MTDesign.card))
            .overlay(shape.strokeBorder(MTDesign.primaryText, lineWidth: focused ? MTDesign.focusStroke : 0).opacity(focused ? 1 : 0))
            .shadow(color: focused ? .black.opacity(0.55) : .clear, radius: MTDesign.focusShadowRadius, y: 4)
            .scaleEffect(focused ? MTDesign.focusScale : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: MTDesign.focusDuration), value: focused)
            .zIndex(focused ? 1 : 0)
    }
    init(_ focused: Bool, radius: CGFloat = MTDesign.cardRadius) { self.focused = focused; self.radius = radius }
}

/// 自定义内容卡片：内边距、宽高由内容布局决定。
public struct MTCard<Label: View>: View {
    private let isFocused: Bool
    private let label: Label
    public init(isFocused: Bool = false, @ViewBuilder label: () -> Label) {
        self.isFocused = isFocused; self.label = label()
    }
    public var body: some View { label.modifier(Surface(isFocused)) }
}

/// 显式注入操作，文案由调用方提供。
public struct MTButton: View {
    private let title: String, isFocused: Bool, action: () -> Void
    public init(title: String, isFocused: Bool = false, action: @escaping () -> Void) {
        self.title = title; self.isFocused = isFocused; self.action = action
    }
    public var body: some View {
        Button(action: action) {
            Text(verbatim: title).font(.system(size: MTDesign.body, weight: .semibold))
                .padding(.horizontal, MTDesign.space24).padding(.vertical, MTDesign.space16)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).modifier(Surface(isFocused, radius: MTDesign.buttonRadius))
    }
}

/// 单行入口容器，自动占满提议的宽度。
public struct MTListRow: View {
    private let title: String, isFocused: Bool
    public init(title: String, isFocused: Bool = false) { self.title = title; self.isFocused = isFocused }
    public var body: some View {
        Text(verbatim: title).font(.system(size: MTDesign.body)).padding(MTDesign.space24)
            .frame(maxWidth: .infinity, alignment: .leading).modifier(Surface(isFocused))
    }
}

/// 无网络依赖的海报占位卡，图面保留 2:3 比例。
public struct MTPosterCard: View {
    private let title: String, systemImage: String, isFocused: Bool
    public init(title: String, systemImage: String, isFocused: Bool = false) {
        self.title = title; self.systemImage = systemImage; self.isFocused = isFocused
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: MTDesign.space16) {
            RoundedRectangle(cornerRadius: MTDesign.buttonRadius).fill(MTDesign.background)
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .overlay(Image(systemName: systemImage).font(.system(size: MTDesign.title))).accessibilityHidden(true)
            Text(verbatim: title).font(.system(size: MTDesign.body, weight: .semibold))
        }.padding(MTDesign.space16).modifier(Surface(isFocused))
    }
}

/// 有界比例进度；异常/缺失值按零绘制，不将非法宽度传入布局。
public struct MTProgressBar: View {
    private let value: Double, isFocused: Bool
    public init(value: Double, isFocused: Bool = false) {
        self.value = value.isFinite ? min(1, max(0, value)) : 0; self.isFocused = isFocused
    }
    public var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(MTDesign.secondaryText.opacity(0.35))
                Capsule().fill(MTDesign.primaryText).frame(width: proxy.size.width * value)
            }
        }.frame(height: MTDesign.space16).padding(MTDesign.space8).modifier(Surface(isFocused))
            .accessibilityRepresentation { ProgressView(value: value) }
    }
}

/// 弹窗内容容器；宿主决定显示/关闭时机及按钮，不创建新窗口。
public struct MTDialog<Actions: View>: View {
    private let title: String, message: String, isFocused: Bool, actions: Actions
    public init(title: String, message: String, isFocused: Bool = false, @ViewBuilder actions: () -> Actions) {
        self.title = title; self.message = message; self.isFocused = isFocused; self.actions = actions()
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: MTDesign.space24) {
            Text(verbatim: title).font(.system(size: MTDesign.title, weight: .bold))
            Text(verbatim: message).font(.system(size: MTDesign.body))
            HStack(spacing: MTDesign.space16) { actions }
        }.padding(MTDesign.space32).modifier(Surface(isFocused))
    }
}
