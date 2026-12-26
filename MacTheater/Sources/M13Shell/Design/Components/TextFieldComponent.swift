// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: TextFieldComponent.swift · 责任: 输入域组件：文本/光标/遮罩/mode 与屏幕键盘唤起（不注册平台焦点）

import SwiftUI

/// 输入域模式。`secure` 只影响显示与日志：明文不得出现在界面遮挡层之外的日志或快照里。
public enum MTTextFieldMode: Sendable, Equatable {
    case text
    case number
    case secure
}

/// 输入域的可观察状态。
///
/// - Note: 只维护文本与光标，不注册 AppKit 焦点、不监听全局键盘事件；焦点由 M13 焦点引擎与外壳决定。
@MainActor
public final class MTTextFieldState: ObservableObject {
    /// 输入模式；创建后不变。
    public let mode: MTTextFieldMode
    @Published public private(set) var text: String
    /// 光标字符偏移，范围 `0...text.count`。
    @Published public private(set) var cursor: Int

    /// 创建输入域状态。
    ///
    /// - Parameters:
    ///   - text: 初始文本。
    ///   - mode: 输入模式。
    /// - Note: 光标初始化在文本末尾。
    public init(text: String = "", mode: MTTextFieldMode = .text) {
        self.mode = mode
        self.text = text
        self.cursor = text.count
    }

    /// 是否密码/敏感输入。
    public var isSecure: Bool { mode == .secure }

    /// 界面显示文本；`secure` 模式对每个字符显示一个 `•`，字符数不变（光标位置可直接复用）。
    public var displayText: String { isSecure ? String(repeating: "•", count: text.count) : text }

    /// 日志安全值：绝不包含明文，只给长度。
    public var logSafeValue: String { "mode=\(mode) len=\(text.count)" }

    /// 是否为空。
    public var isEmpty: Bool { text.isEmpty }

    /// 在光标处插入文本并把光标移到插入内容之后。
    ///
    /// - Parameter value: 待插入文本；空串不改变状态。
    /// - Note: 纯内存操作，O(n)。
    public func insert(_ value: String) {
        guard !value.isEmpty else { return }
        var chars = Array(text)
        let at = min(max(0, cursor), chars.count)
        chars.insert(contentsOf: Array(value), at: at)
        text = String(chars)
        cursor = at + value.count
    }

    /// 在末尾追加文本。
    ///
    /// - Parameter value: 待追加文本。
    public func append(_ value: String) {
        text += value
        cursor = text.count
    }

    /// 删除光标前一个字符。
    ///
    /// - Note: 光标在开头时无变化。
    public func deleteBackward() {
        guard cursor > 0 else { return }
        var chars = Array(text)
        let at = min(cursor, chars.count)
        chars.remove(at: at - 1)
        text = String(chars)
        cursor = at - 1
    }

    /// 删除光标后一个字符。
    public func deleteForward() {
        guard cursor < text.count else { return }
        var chars = Array(text)
        chars.remove(at: cursor)
        text = String(chars)
    }

    /// 光标左移一格。
    public func moveCursorLeft() {
        cursor = max(0, cursor - 1)
    }

    /// 光标右移一格。
    public func moveCursorRight() {
        cursor = min(text.count, cursor + 1)
    }

    /// 清空文本与光标。
    public func clear() {
        text = ""
        cursor = 0
    }

    /// 用一次确认结果替换文本（光标置于末尾）。
    ///
    /// - Parameter value: 新文本。
    public func replace(with value: String) {
        text = value
        cursor = value.count
    }

    /// 应用屏幕键盘返回：`nil` = 取消（保持不变）；非 nil = 用返回值替换。
    ///
    /// - Parameter result: 屏幕键盘返回值。
    public func apply(result: String?) {
        guard let result else { return }
        replace(with: result)
    }

    /// 唤起屏幕键盘，确认后把结果写回本输入域。
    ///
    /// - Parameters:
    ///   - presenter: 屏幕键盘呈现方（M09 提供，UI 层注入）。
    ///   - prompt: 键盘标题；由调用方提供中文文案。
    /// - Returns: 用户是否确认（`false` 表示取消或presenter 不可用）。
    /// - Note: 在主线程等待；`secure` 模式只能借用 `.text` 协议通道，原始明文由本组件负责遮挡，
    ///   故屏幕键盘不会收到密码模式的候选策略——这是 M13 冻结协议只有 text/number 两档的已知限制。
    @discardableResult
    public func present(using presenter: any MTTextInputPresenting, prompt: String) async -> Bool {
        let inputMode: MTTextInputMode = mode == .number ? .number : .text
        let result = await presenter.present(initial: text, prompt: prompt, mode: inputMode)
        let confirmed = result != nil
        apply(result: result)
        return confirmed
    }
}

/// 客厅输入域。只按传入焦点状态描边；不抢键盘事件、不创建系统输入控件。
public struct MTTextField: View {
    @ObservedObject private var state: MTTextFieldState
    private let placeholder: String
    private let isFocused: Bool

    /// 创建输入域视图。
    ///
    /// - Parameters:
    ///   - state: 输入域状态。
    ///   - placeholder: 空值时的灰色占位文案；由调用方提供。
    ///   - isFocused: 是否由外壳焦点引擎聚焦；只用于描边与光标显示。
    public init(state: MTTextFieldState, placeholder: String = "", isFocused: Bool = false) {
        self.state = state
        self.placeholder = placeholder
        self.isFocused = isFocused
    }

    public var body: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: MTDesign.buttonRadius, style: .continuous)
                .fill(MTDesign.card)
                .overlay(RoundedRectangle(cornerRadius: MTDesign.buttonRadius, style: .continuous)
                    .strokeBorder(MTDesign.primaryText, lineWidth: isFocused ? MTDesign.focusStroke : 0)
                    .opacity(isFocused ? 1 : 0))
            content
                .padding(.horizontal, MTDesign.space24)
                .padding(.vertical, MTDesign.space16)
        }
        .frame(minHeight: MTDesign.title, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: state.isSecure ? "密码输入框" : "文本输入框"))
        .accessibilityValue(Text(verbatim: state.isSecure ? "已输入 \(state.text.count) 个字符" : state.text))
    }

    @ViewBuilder private var content: some View {
        let shown = state.displayText
        if shown.isEmpty && !isFocused {
            Text(verbatim: placeholder)
                .font(.system(size: MTDesign.body))
                .foregroundStyle(MTDesign.secondaryText)
                .lineLimit(1)
        } else {
            let split = splitDisplay(shown)
            HStack(spacing: 2) {
                Text(verbatim: split.0)
                    .font(.system(size: MTDesign.body))
                    .foregroundStyle(MTDesign.primaryText)
                    .lineLimit(1)
                Rectangle()
                    .fill(MTDesign.primaryText)
                    .frame(width: 3, height: MTDesign.body + 6)
                    .opacity(isFocused ? 1 : 0)
                    .accessibilityHidden(true)
                Text(verbatim: split.1)
                    .font(.system(size: MTDesign.body))
                    .foregroundStyle(MTDesign.primaryText)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    /// 按字符偏移切开显示文本，光标两侧分别渲染。
    private func splitDisplay(_ value: String) -> (String, String) {
        let chars = Array(value)
        let at = min(max(0, state.cursor), chars.count)
        return (String(chars[..<at]), String(chars[at...]))
    }
}
