// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: ScreenKeyboardView.swift · 责任: 屏幕键盘 SwiftUI 界面（候选条含 LB/RB 翻页提示、键网格、焦点高亮、遮挡掩码）

import SwiftUI

/// 屏幕键盘界面。
///
/// - Note: 暗色、底部面板式布局；主要文字字号 ≥28pt（3 米可读）。视图只渲染模型快照并通过
///   `onAction` 上报动作，不直接改状态；遮挡模式的文本用 `•` 掩码展示。
///   由 `ScreenKeyboardPresenter` 与 `KeyboardProbe` 共用。
public struct ScreenKeyboardView: View {
    @ObservedObject private var model: KeyboardModel
    private let prompt: String
    private let compact: Bool
    private let onAction: (ScreenKeyboardAction) -> Void

    /// 创建键盘视图。
    ///
    /// - Parameters:
    ///   - model: 键盘状态机；视图观察其快照刷新。
    ///   - prompt: 面向用户的标题（中文）；空串时使用默认标题。
    ///   - onAction: 用户操作回调（按键/候选/翻页/提交/取消都经此上报）。
    /// - Returns: 可放入 `NSHostingView` 的视图。
    /// - Throws: 无。
    /// - Note: 构造后应由调用方把视图装进无边框窗口；视图本身不创建窗口、不抢焦点。
    public init(model: KeyboardModel, prompt: String, compact: Bool = false, onAction: @escaping (ScreenKeyboardAction) -> Void) {
        self.compact = compact
        self._model = ObservedObject(wrappedValue: model)
        self.prompt = prompt
        self.onAction = onAction
    }

    /// 视图主体。
    ///
    /// - Returns: 标题 + 输入区 + 候选条 + 键网格的纵向布局。
    /// - Throws: 无。
    /// - Note: 布局自适应窗口尺寸；键高在 [keyMinHeight, keyMaxHeight] 内按可用高度收敛。
    public var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : KeyboardDesign.space8) {
            if compact {
                HStack { Text(prompt).lineLimit(1).font(.headline); Divider(); displayTextContent; Spacer(minLength:0) }
                    .padding(.horizontal,8).frame(height:40)
            } else { header; displayRow }
            if !compact || !model.candidates.isEmpty { candidateRow }
            keyboardGrid
            KeyboardProbeLegend(secure:model.isSecure).frame(maxWidth:.infinity,alignment:.leading)
        }
        .padding(compact ? 8 : KeyboardDesign.panelPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(LinearGradient(colors:[KeyboardDesign.background, Color(.sRGB,white:0.075,opacity:1)], startPoint:.top,endPoint:.bottom))
        .environment(\.colorScheme, .dark)
    }

    // MARK: - 标题

    private var header: some View {
        HStack(spacing: KeyboardDesign.space16) {
            Text(prompt.isEmpty ? KeyboardStrings.title : prompt)
                .font(.system(size: KeyboardDesign.body + 4, weight: .semibold))
                .foregroundStyle(KeyboardDesign.primaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 0)
            Text(model.isSecure ? "手柄或鼠标选键 · 实体密码请返回登录框" : model.pageTitle)
                .font(.system(size: KeyboardDesign.secondary))
                .foregroundStyle(model.isSecure ? KeyboardDesign.danger : KeyboardDesign.secondaryText)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 输入显示区

    private var displayRow: some View {
        HStack(alignment: .center, spacing: KeyboardDesign.space8) {
            displayTextContent
            Spacer(minLength: 0)
            if model.isSecure {
                Text(KeyboardStrings.lengthHint(model.snapshot.textLength))
                    .font(.system(size: KeyboardDesign.secondary))
                    .foregroundStyle(KeyboardDesign.secondaryText)
            }
        }
        .padding(.horizontal, KeyboardDesign.space16)
        .padding(.vertical, KeyboardDesign.space8)
        .frame(maxWidth: .infinity, minHeight: KeyboardDesign.space64, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: KeyboardDesign.buttonRadius).fill(KeyboardDesign.card))
    }

    @ViewBuilder private var displayTextContent: some View {
        let placeholder = model.isSecure ? KeyboardStrings.securePlaceholder : KeyboardStrings.placeholder
        if model.isSecure {
            Text(model.displayText.isEmpty ? placeholder : model.displayText)
                .font(.system(size: KeyboardDesign.displayFont, weight: .medium))
                .foregroundStyle(model.displayText.isEmpty ? KeyboardDesign.secondaryText : KeyboardDesign.primaryText)
                .lineLimit(1)
        } else if model.text.isEmpty && model.composition.isEmpty {
            Text(placeholder)
                .font(.system(size: KeyboardDesign.displayFont))
                .foregroundStyle(KeyboardDesign.secondaryText)
                .lineLimit(1)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                let head = String(model.text.prefix(model.cursor))
                let tail = String(model.text.dropFirst(model.cursor))
                Text(head)
                    .font(.system(size: KeyboardDesign.displayFont, weight: .medium))
                    .foregroundStyle(KeyboardDesign.primaryText)
                Text(KeyboardStrings.cursorMark)
                    .font(.system(size: KeyboardDesign.displayFont, weight: .light))
                    .foregroundStyle(KeyboardDesign.focus)
                Text(tail)
                    .font(.system(size: KeyboardDesign.displayFont, weight: .medium))
                    .foregroundStyle(KeyboardDesign.primaryText)
                if !model.composition.isEmpty {
                    Text(KeyboardStrings.composingPrefix + model.composition)
                        .font(.system(size: KeyboardDesign.body))
                        .foregroundStyle(KeyboardDesign.focus)
                        .padding(.leading, KeyboardDesign.space8)
                }
            }
            .lineLimit(1)
        }
    }

    // MARK: - 候选条

    private var candidateRow: some View {
        HStack(spacing: KeyboardDesign.space8) {
            if model.isSecure {
                Text(KeyboardStrings.secureCandidateDisabled)
                    .font(.system(size: KeyboardDesign.secondary))
                    .foregroundStyle(KeyboardDesign.secondaryText)
                    .lineLimit(1)
            } else if model.candidates.isEmpty {
                Text(KeyboardStrings.candidateEmpty)
                    .font(.system(size: KeyboardDesign.secondary))
                    .foregroundStyle(KeyboardDesign.secondaryText)
                    .lineLimit(1)
            } else {
                ForEach(Array(model.candidates.enumerated()), id: \.offset) { item in
                    candidateButton(item.element, index: item.offset)
                }
            }
            Spacer(minLength: 0)
            if !model.isSecure && model.candidateTotalCount > 0 {
                Button { onAction(.pagePrev) } label: {
                    Text("◀")
                        .font(.system(size: KeyboardDesign.secondary))
                        .foregroundStyle(KeyboardDesign.primaryText)
                        .padding(.horizontal, KeyboardDesign.space8)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .disabled(model.candidatePage <= 0)
                .opacity(model.candidatePage <= 0 ? 0.35 : 1)
                .accessibilityLabel(KeyboardStrings.candidatePrev)
                Text(KeyboardStrings.candidatePageIndicator(current: model.candidatePage,
                                                            total: model.candidatePageCount))
                    .font(.system(size: KeyboardDesign.secondary))
                    .foregroundStyle(KeyboardDesign.secondaryText)
                Button { onAction(.pageNext) } label: {
                    Text("▶")
                        .font(.system(size: KeyboardDesign.secondary))
                        .foregroundStyle(KeyboardDesign.primaryText)
                        .padding(.horizontal, KeyboardDesign.space8)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .disabled(model.candidatePage >= model.candidatePageCount - 1)
                .opacity(model.candidatePage >= model.candidatePageCount - 1 ? 0.35 : 1)
                .accessibilityLabel(KeyboardStrings.candidateNext)
            }
            Text(KeyboardStrings.candidatePageHint)
                .font(.system(size: KeyboardDesign.secondary))
                .foregroundStyle(KeyboardDesign.secondaryText)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: KeyboardDesign.space48, alignment: .leading)
    }

    private func candidateButton(_ candidate: String, index: Int) -> some View {
        let focused = model.focusedCandidateIndex == index
        return Button { onAction(.press(KeyboardLayout.candidateKeyID(index))) } label: {
            Text(candidate)
                .font(.system(size: KeyboardDesign.candidateFont, weight: focused ? .semibold : .regular))
                .foregroundStyle(KeyboardDesign.primaryText)
                .lineLimit(1)
                .padding(.horizontal, KeyboardDesign.space16)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: KeyboardDesign.buttonRadius).fill(KeyboardDesign.card))
                .overlay(RoundedRectangle(cornerRadius: KeyboardDesign.buttonRadius)
                    .strokeBorder(focused ? KeyboardDesign.focus : Color.clear,
                                  lineWidth: focused ? KeyboardDesign.focusStroke : 0))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 键网格

    private var keyboardGrid: some View {
        GeometryReader { geometry in
            let rows = KeyboardLayout.rows(for: model.page)
            let columnCount = max(1, KeyboardLayout.maxColumnCount(for: model.page))
            let columnSpacing = KeyboardDesign.keyColumnSpacing
            let rowSpacing: CGFloat = compact ? 3 : KeyboardDesign.keyRowSpacing
            let rowCount = max(1, rows.count)
            let keyWidth = max(1, (geometry.size.width - CGFloat(columnCount - 1) * columnSpacing)
                / CGFloat(columnCount))
            let rawHeight = (geometry.size.height - CGFloat(rowCount - 1) * rowSpacing) / CGFloat(rowCount)
            let keyHeight = max(1, min(KeyboardDesign.keyMaxHeight, rawHeight))
            VStack(spacing: rowSpacing) {
                ForEach(Array(rows.enumerated()), id: \.offset) { rowItem in
                    HStack(spacing: columnSpacing) {
                        ForEach(Array(rowItem.element.enumerated()), id: \.offset) { keyItem in
                            keyButton(keyItem.element, width: keyWidth, height: keyHeight)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func keyButton(_ key: KeyboardKey, width: CGFloat, height: CGFloat) -> some View {
        let focused = model.focusedKey == key.id
        return Button { onAction(.press(key.id)) } label: {
            VStack(spacing: 0) {
                Text(key.kind == .letter(key.id) ? (model.uppercase ? key.label.uppercased() : key.label.lowercased()) : key.label)
                    .font(.system(size: compact ? min(KeyboardDesign.keyFont,max(12,height * 0.64)) : KeyboardDesign.keyFont, weight: focused ? .semibold : .regular))
                    .foregroundStyle(KeyboardDesign.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                if !key.hint.isEmpty {
                    Text(key.hint)
                        .font(.system(size: KeyboardDesign.keyHintFont))
                        .foregroundStyle(KeyboardDesign.secondaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
            }
            .frame(width: width, height: height)
            .background(RoundedRectangle(cornerRadius: KeyboardDesign.buttonRadius)
                .fill(focused ? KeyboardDesign.card : KeyboardDesign.card.opacity(0.85)))
            .overlay(RoundedRectangle(cornerRadius: KeyboardDesign.buttonRadius)
                .strokeBorder(focused ? KeyboardDesign.focus : KeyboardDesign.secondaryText.opacity(0.18),
                              lineWidth: focused ? KeyboardDesign.focusStroke : 1))
            .shadow(color: focused ? KeyboardDesign.focus.opacity(0.6) : Color.clear,
                    radius: KeyboardDesign.focusGlowRadius)
        }
        .buttonStyle(.plain)
    }
}
