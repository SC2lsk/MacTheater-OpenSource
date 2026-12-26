// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: KeyboardLayout.swift · 责任: 屏幕键盘的页面、按键与行布局定义（纯数据，无 UI 依赖）

import Foundation

/// 屏幕键盘的页面。
public enum KeyboardPage: String, Sendable, Equatable, CaseIterable {
    /// 九宫格拼音键盘：2–9 收数字串作 T9 组合串。
    ///
    /// - Note: 由全键盘的“中英/九宫格”切换键进入；普通文本默认页是全键盘。
    case nineGrid
    /// 全键盘（26 键）：QWERTY 字母 + 数字行 + 常用符号。
    ///
    /// - Note: 普通文本与遮挡模式的默认页；中文拼音与英文回退都在此页输入字母。
    case letters
    /// 数字键盘：只落数字。
    ///
    /// - Note: `M09TextMode.number` 的默认页。
    case numbers
    /// 符号键盘：常用标点符号。
    ///
    /// - Note: 由字母页/九宫格的“符号”键进入。
    case symbols
}

/// 动作类按键的语义标识。
///
/// - Note: 原始值同时是按键 id，供 `ScreenKeyboardAction.press` 直接驱动；大小写固定为小驼峰。
enum KeyboardActionKey: String, Sendable, Equatable {
    case delete
    case space
    case clear
    case shift
    case language
    case numbers
    case symbols
    case letters
    case submit
    case cancel
    case cursorLeft
    case cursorRight
}

/// 一个屏幕按键。
///
/// - Note: `id` 在单个页面内唯一；字符类按键的 id 就是它落下的字符，动作类按键的 id 是动作原始值。
struct KeyboardKey: Sendable, Equatable, Identifiable {
    /// 按键行为。
    enum Kind: Sendable, Equatable {
        /// 字母键：非遮挡模式下进入拼音组合串；遮挡模式直接落字。
        case letter(String)
        /// 字符键（数字/符号）：九宫格页的数字键进入 T9 组合串，其它页直接落字。
        case character(String)
        /// 数字键；九宫格页按 T9 组合处理，其它页直接落字。
        case digit(Int)
        /// 动作键。
        case action(KeyboardActionKey)
    }

    /// 按键稳定 id（字符本身或动作原始值）。
    let id: String
    /// 按键显示标签（中文或字符）。
    let label: String
    /// 按键辅助说明（如九宫格字母提示）；空串表示无。
    let hint: String
    /// 按键行为。
    let kind: Kind

    init(id: String, label: String, hint: String = "", kind: Kind) {
        self.id = id
        self.label = label
        self.hint = hint
        self.kind = kind
    }
}

/// 屏幕键盘的静态行布局。
///
/// - Note: 行可以不等宽（例如 QWERTY 的 ASDF 行）且每行居中；焦点上下移动按键的实际水平位置
///   （`centerX`/`nearestColumn`）选目标键，不按列号。
enum KeyboardLayout {
    /// 候选键 id 前缀；`press("cand.3")` 表示确认第 4 个候选。
    static let candidateKeyPrefix = "cand."

    /// 构造候选键 id。
    ///
    /// - Parameter index: 当前页内的候选序号（0 起）。
    /// - Returns: 形如 `cand.0` 的键 id。
    /// - Note: 纯字符串拼接。
    static func candidateKeyID(_ index: Int) -> String {
        candidateKeyPrefix + String(index)
    }

    /// 从候选键 id 解析候选序号。
    ///
    /// - Parameter id: 按键 id。
    /// - Returns: 候选序号；不是候选键时返回 `nil`。
    /// - Note: 负数与非法数字返回 `nil`，不抛错。
    static func candidateIndex(fromKeyID id: String) -> Int? {
        guard id.hasPrefix(candidateKeyPrefix) else { return nil }
        let digits = id.dropFirst(candidateKeyPrefix.count)
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(digits)
    }

    /// 返回指定页面的行布局。
    ///
    /// - Parameter page: 页面。
    /// - Returns: 自顶向下的按键行。
    /// - Note: 纯函数，返回常量结构；调用方不得假设每行等宽。
    static func rows(for page: KeyboardPage) -> [[KeyboardKey]] {
        switch page {
        case .nineGrid: return nineGridRows
        case .letters: return letterRows
        case .numbers: return numberRows
        case .symbols: return symbolRows
        }
    }

    /// 返回指定页面单行最多按键数。
    ///
    /// - Parameter page: 页面。
    /// - Returns: 最大列数，用于视图等比计算键宽。
    /// - Note: 纯函数。
    static func maxColumnCount(for page: KeyboardPage) -> Int {
        rows(for: page).map(\.count).max() ?? 1
    }

    /// 返回某键在视图中的水平中心（以“键距”为单位，0 = 键网格中线）。
    ///
    /// - Parameters:
    ///   - column: 行内列号（0 起）。
    ///   - count: 该行按键数。
    /// - Returns: 中心偏移；负数在中线左侧。
    /// - Note: 与 `ScreenKeyboardView` 一致：所有键等宽等距、每行居中，因此第 c 列中心 = c - (count-1)/2。
    static func centerX(column: Int, count: Int) -> Double {
        Double(column) - Double(count - 1) / 2
    }

    /// 在目标行里找出水平位置最接近 `anchor` 的列。
    ///
    /// - Parameters:
    ///   - anchor: 记住的水平位置（键距单位）。
    ///   - count: 目标行按键数。
    ///   - current: 当前焦点的水平位置；距离相同时优先离它更近的键（保证上下往返回到原键）。
    ///   - preferRight: 前两项都相同时是否取右侧键。
    /// - Returns: 列号；`count <= 0` 时返回 0。
    /// - Note: 纯函数。替代旧的“按列号收敛”，避免错位行（QWERTY 交错、短行居中）上下移动时焦点漂移。
    static func nearestColumn(to anchor: Double, count: Int, current: Double, preferRight: Bool) -> Int {
        guard count > 1 else { return 0 }
        var best = 0
        var bestKey = (Double.infinity, Double.infinity, 1)
        for column in 0..<count {
            let x = centerX(column: column, count: count)
            let side = (x > current) == preferRight ? 0 : 1
            let key = ((abs(x - anchor) * 1000).rounded(), (abs(x - current) * 1000).rounded(), side)
            if key < bestKey { bestKey = key; best = column }
        }
        return best
    }

    /// 返回页面的中文标题。
    ///
    /// - Parameter page: 页面。
    /// - Returns: 中文标题。
    /// - Note: 文案集中在 `KeyboardStrings.Page`。
    static func title(for page: KeyboardPage) -> String {
        switch page {
        case .nineGrid: return KeyboardStrings.Page.nineGrid
        case .letters: return KeyboardStrings.Page.letters
        case .numbers: return KeyboardStrings.Page.numbers
        case .symbols: return KeyboardStrings.Page.symbols
        }
    }

    // MARK: - 各页布局

    private static func digitKey(_ digit: Int, hint: String = "") -> KeyboardKey {
        KeyboardKey(id: String(digit), label: String(digit), hint: hint, kind: .digit(digit))
    }

    private static func symbolKey(_ symbol: String) -> KeyboardKey {
        KeyboardKey(id: symbol, label: symbol, kind: .character(symbol))
    }

    private static func letterKey(_ letter: String) -> KeyboardKey {
        KeyboardKey(id: letter, label: letter.uppercased(), kind: .letter(letter))
    }

    private static func actionKey(_ action: KeyboardActionKey, label: String) -> KeyboardKey {
        KeyboardKey(id: action.rawValue, label: label, kind: .action(action))
    }

    private static let nineGridLetters: [String: String] = [
        "2": "ABC", "3": "DEF", "4": "GHI", "5": "JKL",
        "6": "MNO", "7": "PQRS", "8": "TUV", "9": "WXYZ",
    ]

    private static let nineGridRows: [[KeyboardKey]] = [
        ["2", "3", "4"].map { digitKey(Int($0) ?? 0, hint: nineGridLetters[$0] ?? "") },
        ["5", "6", "7"].map { digitKey(Int($0) ?? 0, hint: nineGridLetters[$0] ?? "") },
        [
            digitKey(8, hint: nineGridLetters["8"] ?? ""),
            digitKey(9, hint: nineGridLetters["9"] ?? ""),
            actionKey(.delete, label: KeyboardStrings.Key.delete),
        ],
        [
            actionKey(.cursorLeft, label: KeyboardStrings.Key.cursorLeft),
            actionKey(.cursorRight, label: KeyboardStrings.Key.cursorRight),
            actionKey(.space, label: KeyboardStrings.Key.space),
            actionKey(.clear, label: KeyboardStrings.Key.clear),
        ],
        [
            actionKey(.language, label: KeyboardStrings.Key.language),
            actionKey(.symbols, label: KeyboardStrings.Key.symbols),
            actionKey(.numbers, label: KeyboardStrings.Key.numbers),
            actionKey(.submit, label: KeyboardStrings.Key.submit),
            actionKey(.cancel, label: KeyboardStrings.Key.cancel),
        ],
    ]

    private static let letterRows: [[KeyboardKey]] = [
        ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"].map { digitKey(Int($0) ?? 0) },
        ["q", "w", "e", "r", "t", "y", "u", "i", "o", "p"].map(letterKey),
        ["a", "s", "d", "f", "g", "h", "j", "k", "l"].map(letterKey),
        ["z", "x", "c", "v", "b", "n", "m"].map(letterKey),
        [".", ":", "/", "-", "_", "?", "=", "@"].map(symbolKey) + [
            actionKey(.cursorLeft, label: KeyboardStrings.Key.cursorLeft),
            actionKey(.cursorRight, label: KeyboardStrings.Key.cursorRight),
            actionKey(.delete, label: KeyboardStrings.Key.delete),
        ],
        [
            actionKey(.shift, label: "⇧ 大小写"),
            actionKey(.space, label: KeyboardStrings.Key.space),
            actionKey(.clear, label: KeyboardStrings.Key.clear),
            actionKey(.language, label: KeyboardStrings.Key.language),
            actionKey(.numbers, label: KeyboardStrings.Key.numbers),
            actionKey(.symbols, label: KeyboardStrings.Key.symbols),
            actionKey(.submit, label: KeyboardStrings.Key.submit),
            actionKey(.cancel, label: KeyboardStrings.Key.cancel),
        ],
    ]

    private static func letterKeyOrSymbol(_ text: String) -> KeyboardKey {
        guard let scalar = text.unicodeScalars.first, text.count == 1,
              scalar.value >= 97, scalar.value <= 122 else { return symbolKey(text) }
        return letterKey(text)
    }

    private static let numberRows: [[KeyboardKey]] = [
        [1, 2, 3, 4, 5].map { digitKey($0) },
        [6, 7, 8, 9, 0].map { digitKey($0) },
        [
            actionKey(.cursorLeft, label: KeyboardStrings.Key.cursorLeft),
            actionKey(.cursorRight, label: KeyboardStrings.Key.cursorRight),
            actionKey(.space, label: KeyboardStrings.Key.space),
            actionKey(.delete, label: KeyboardStrings.Key.delete),
        ],
        [
            actionKey(.clear, label: KeyboardStrings.Key.clear),
            actionKey(.symbols, label: KeyboardStrings.Key.symbols),
            actionKey(.letters, label: KeyboardStrings.Key.letters),
            actionKey(.submit, label: KeyboardStrings.Key.submit),
            actionKey(.cancel, label: KeyboardStrings.Key.cancel),
        ],
    ]

    private static let symbolRows: [[KeyboardKey]] = [
        [".", ",", ":", ";", "/", "-"].map(symbolKey),
        ["_", "?", "!", "=", "@", "#"].map(symbolKey),
        ["%", "&", "*", "+", "(", ")"].map(symbolKey),
        [ "[", "]", "\"", "'", "~", "`", "\\", "|", "^", "$" ].map(symbolKey),
        ["{", "}", "<", ">"].map(symbolKey),
        [
            actionKey(.letters, label: KeyboardStrings.Key.letters),
            actionKey(.cancel, label: KeyboardStrings.Key.cancel),
            actionKey(.cursorLeft, label: KeyboardStrings.Key.cursorLeft),
            actionKey(.cursorRight, label: KeyboardStrings.Key.cursorRight),
            actionKey(.space, label: KeyboardStrings.Key.space),
            actionKey(.delete, label: KeyboardStrings.Key.delete),
            actionKey(.clear, label: KeyboardStrings.Key.clear),
            actionKey(.numbers, label: KeyboardStrings.Key.numbers),
            actionKey(.submit, label: KeyboardStrings.Key.submit),
        ],
    ]
}
