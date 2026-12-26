// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: KeyboardModel.swift · 责任: 屏幕键盘纯状态机（文本缓冲/光标/拼音组合/候选分页/焦点导航/遮挡）

import Combine
import Foundation

/// 屏幕键盘的对外动作。
///
/// - Note: 手柄、物理键盘与鼠标最终都转换成这些动作；`handle(_:)` 是唯一入口，便于隔离测试。
public enum ScreenKeyboardAction: Sendable, Equatable {
    /// 焦点在按键网格/候选行内移动。
    case navigate(M09Direction)
    /// 确认当前焦点：焦点在按键上等价于按下该键；焦点在候选行等价于确认该候选。
    case confirm
    /// 取消输入（关闭键盘，不提交）。
    case cancel
    /// 候选上一页。
    case pagePrev
    /// 候选下一页。
    case pageNext
    /// 按 id 直接按下某个按键；候选键 id 形如 `cand.0`。
    case press(String)
    /// 物理键盘/粘贴的一次文本输入（逐字符解释为按键语义）。
    case insertText(String)
    /// 手机/远程来源的一次字面文本输入：逐字符直接插入文本缓冲，不走拼音组合；换行/回车等价提交。
    ///
    /// - Note: 1.3.8 缺陷二新增。与 `.insertText` 的区别：字母/数字不做拼音组合而是字面插入，
    ///   供手机文本框在屏幕键盘打开时「发送文字」立即落字；不改变物理键盘既有语义。
    case insertLiteral(String)
    /// 九宫格拼音 ↔ 全键盘切换（中/英）。
    case togglePage
}

/// `handle(_:)` 的处理结果。
///
/// - Note: `.changed` 表示界面需要刷新；`.commit`/`.cancel` 表示本次输入会话应结束。
public enum ScreenKeyboardEffect: Sendable, Equatable {
    /// 状态已变化（可能变化），继续等待输入。
    case changed
    /// 用户提交了最终文本（遮挡模式同样返回原始文本，由调用方决定去向）。
    case commit(String)
    /// 用户取消。
    case cancel
}

/// 屏幕键盘状态快照（供 SwiftUI 视图观察）。
///
/// - Note: 值类型、不可变；由 `KeyboardModel` 在每次状态变化后整体替换，视图据此刷新。
struct KeyboardSnapshot: Equatable, Sendable {
    /// 已确认文本（遮挡模式含明文，仅供内部使用；视图必须使用 `displayText`）。
    let text: String
    /// 光标位置（0…text.count）。
    let cursor: Int
    /// 当前拼音/T9 组合串。
    let composition: String
    /// 展示文本（遮挡模式为 `•` 掩码，不含明文）。
    let displayText: String
    /// 当前页面。
    let page: KeyboardPage
    /// 页面中文标题。
    let pageTitle: String
    /// 当前页候选。
    let candidates: [String]
    /// 候选页码（0 起）。
    let candidatePage: Int
    /// 候选总页数（至少 1）。
    let candidatePageCount: Int
    /// 焦点键 id；焦点在候选行时为 `cand.N`。
    let focusedKey: String
    /// 焦点在候选行时的页内序号；焦点在按键网格时为 `nil`。
    let focusedCandidateIndex: Int?
    /// 是否遮挡模式。
    let isSecure: Bool
    /// 输入模式。
    let mode: M09TextMode
    /// 已确认文本长度。
    let textLength: Int

    /// 空状态快照。
    static let initial = KeyboardSnapshot(text: "", cursor: 0, composition: "", displayText: "",
                                          page: .letters, pageTitle: KeyboardLayout.title(for: .letters),
                                          candidates: [], candidatePage: 0, candidatePageCount: 1,
                                          focusedKey: "2", focusedCandidateIndex: nil,
                                          isSecure: false, mode: .text, textLength: 0)
}

/// 屏幕键盘的纯逻辑状态机。
///
/// - Note: 不依赖 AppKit/SwiftUI 的输入语义（只依赖设计与布局数据），可在无窗口测试中直接驱动；
///   状态在主线程使用（`@MainActor`），SwiftUI 通过 `@ObservedObject` 观察 `snapshot`。
///   密码模式（`M09TextMode.secure`）下不产生组合串与候选，`displayText` 全为 `•`；明文只存在于
///   `text` 与提交返回值中，不得写入日志。
@MainActor
public final class KeyboardModel: ObservableObject {
    /// 候选每页数量。
    public static let candidatePageSize = 8

    /// 当前状态快照；视图观察它刷新。
    @Published private(set) var snapshot: KeyboardSnapshot

    private let table: PinyinTable
    private var textCharacters: [Character] = []
    private var cursorIndex = 0
    private var compositionText = ""
    private var currentPage: KeyboardPage = .letters
    private var focusRow = 0
    private var focusColumn = 0
    /// 上下移动时记住的水平位置（键距单位，见 `KeyboardLayout.centerX`）。
    /// 只在左右移动、换页或重置时更新，连续上下移动不改它，所以跨短行往返不会漂移。
    private var anchorX = 0.0
    /// 焦点进入候选行前所在的按键行；离开候选行时回到这一行和 `anchorX` 对应的键。
    private var candidateReturnRow = 0
    private var candidateList: [String] = []
    private var currentCandidatePage = 0
    private var modeValue: M09TextMode = .text
    private var secureFlag = false
    public private(set) var uppercase = false

    /// 创建状态机。
    ///
    /// - Parameter table: 已加载的拼音词表；候选查询只读取它，不修改。
    /// - Returns: 初始状态（空白文本、普通模式、九宫格页）。
    /// - Throws: 无。
    /// - Note: 初始化后应调用 `loadInitial(text:mode:)` 设置本次会话的初值与模式。
    public init(table: PinyinTable) {
        self.table = table
        self.snapshot = KeyboardSnapshot.initial
        loadInitial(text: "", mode: .text)
    }

    // MARK: - 对外只读状态

    /// 已确认文本（遮挡模式包含明文，调用方不得写入日志）。
    ///
    /// - Note: 只读；遮挡模式的展示必须使用 `displayText`。
    public var text: String { String(textCharacters) }

    /// 展示文本：遮挡模式下按字符数显示 `•`，否则等于 `text`。
    ///
    /// - Note: 只读；任何模式下都不含未确认的组合串。
    public var displayText: String {
        secureFlag ? String(repeating: KeyboardStrings.secureMaskCharacter, count: textCharacters.count) : text
    }

    /// 光标位置（0…text.count）。
    ///
    /// - Note: 只读；由 `cursorLeft/cursorRight` 动作移动。
    public var cursor: Int { cursorIndex }

    /// 当前拼音/T9 组合串。
    ///
    /// - Note: 只读；确认候选或提交后清空。
    public var composition: String { compositionText }

    /// 是否遮挡模式。
    ///
    /// - Note: 只读；遮挡模式下候选始终为空且日志只记长度。
    public var isSecure: Bool { secureFlag }

    /// 输入模式。
    ///
    /// - Note: 只读；来自 `loadInitial(text:mode:)`。
    public var mode: M09TextMode { modeValue }

    /// 当前页面。
    ///
    /// - Note: 只读；通过页面键或 `togglePage` 动作切换。
    public var page: KeyboardPage { currentPage }

    /// 当前页面中文标题。
    ///
    /// - Note: 只读；用于视图标题。
    public var pageTitle: String { KeyboardLayout.title(for: currentPage) }

    /// 当前页候选（最多 `candidatePageSize` 个）。
    ///
    /// - Note: 只读；遮挡模式下恒为空数组。
    public var candidates: [String] { currentPageCandidates }

    /// 候选页码（0 起）。
    ///
    /// - Note: 只读；由 LB/RB（`pagePrev/pageNext`）改变，边界自动收敛。
    public var candidatePage: Int { currentCandidatePage }

    /// 候选总页数（至少 1）。
    ///
    /// - Note: 只读；无候选时为 1。
    public var candidatePageCount: Int {
        max(1, (candidateList.count + Self.candidatePageSize - 1) / Self.candidatePageSize)
    }

    /// 候选总数（所有页）。
    ///
    /// - Note: 只读；用于显示页码与判断是否需要翻页。
    public var candidateTotalCount: Int { candidateList.count }

    /// 焦点键 id；焦点在候选行时为 `cand.N`。
    ///
    /// - Note: 只读；视图据此画焦点高亮。
    public var focusedKey: String { focusedKeyValue }

    /// 焦点在候选行时的页内序号；焦点在按键网格时为 `nil`。
    ///
    /// - Note: 只读；候选行只在有候选时可进入。
    public var focusedCandidateIndex: Int? { focusRow == -1 && !currentPageCandidates.isEmpty ? focusColumn : nil }

    /// 焦点是否在候选行。
    ///
    /// - Note: 只读；`navigate(.up)` 在有候选时进入候选行。
    public var isCandidateFocused: Bool { focusRow == -1 && !currentPageCandidates.isEmpty }

    // MARK: - 会话初始化

    /// 载入本次输入会话的初值。
    ///
    /// - Parameters:
    ///   - text: 初始文本；光标置于末尾。
    ///   - mode: 输入模式。`.secure` 关闭候选并掩码展示；`.number` 默认打开数字键盘。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 会清空组合串、候选与焦点；普通模式默认打开 26 键全键盘页（现场反馈：九宫格不习惯），
    ///   九宫格仍可通过“中英/九宫格”切换键进入。
    public func loadInitial(text: String, mode: M09TextMode) {
        textCharacters = mode == .secure ? [] : Array(text)
        cursorIndex = textCharacters.count
        compositionText = ""
        candidateList = []
        currentCandidatePage = 0
        modeValue = mode
        secureFlag = mode == .secure
        uppercase = false
        currentPage = defaultPage(for: mode)
        resetFocus()
        publish()
    }

    // MARK: - 动作入口

    /// 处理一个屏幕键盘动作。
    ///
    /// - Parameter action: 动作。
    /// - Returns: 处理结果；提交/取消时界面应结束本次会话。
    /// - Throws: 无。
    /// - Note: 所有状态变化都通过本方法或 `selectCandidate(at:)` 发生，便于直接断言。
    public func handle(_ action: ScreenKeyboardAction) -> ScreenKeyboardEffect {
        switch action {
        case .navigate(let direction):
            navigate(direction)
            publish()
            return .changed
        case .confirm:
            return confirmFocusedKey()
        case .cancel:
            return .cancel
        case .pagePrev:
            changeCandidatePage(by: -1)
            return .changed
        case .pageNext:
            changeCandidatePage(by: 1)
            return .changed
        case .press(let keyID):
            return press(keyID: keyID)
        case .insertText(let text):
            return insertText(text)
        case .insertLiteral(let text):
            return insertLiteralText(text)
        case .togglePage:
            toggleLanguagePage()
            return .changed
        }
    }

    /// 确认当前页内的某个候选。
    ///
    /// - Parameter index: 当前页内序号（0 起）。
    /// - Returns: `.changed`；序号越界时不做修改。
    /// - Throws: 无。
    /// - Note: 把候选插入光标处并清空组合串、候选与页码；隐私模式候选为空，调用无效。
    @discardableResult
    public func selectCandidate(at index: Int) -> ScreenKeyboardEffect {
        confirmCandidate(at: index)
    }

    // MARK: - 内部状态

    private var currentPageCandidates: [String] {
        let start = currentCandidatePage * Self.candidatePageSize
        guard start >= 0, start < candidateList.count else { return [] }
        let end = min(start + Self.candidatePageSize, candidateList.count)
        return Array(candidateList[start..<end])
    }

    private var focusedKeyValue: String {
        if focusRow < 0 {
            guard !currentPageCandidates.isEmpty else { return "" }
            return KeyboardLayout.candidateKeyID(focusColumn)
        }
        let rows = KeyboardLayout.rows(for: currentPage)
        guard focusRow < rows.count, focusColumn < rows[focusRow].count else { return "" }
        return rows[focusRow][focusColumn].id
    }

    private var keyRowCount: Int { KeyboardLayout.rows(for: currentPage).count }

    private func rowCount(_ row: Int) -> Int {
        let rows = KeyboardLayout.rows(for: currentPage)
        guard row >= 0, row < rows.count else { return 0 }
        return rows[row].count
    }

    private func defaultPage(for mode: M09TextMode) -> KeyboardPage {
        switch mode {
        case .number: return .numbers
        case .secure, .literal: return .letters
        case .text: return .letters
        }
    }

    private func publish() {
        let candidates = currentPageCandidates
        snapshot = KeyboardSnapshot(text: secureFlag ? "" : text,
                                    cursor: cursorIndex,
                                    composition: compositionText,
                                    displayText: displayText,
                                    page: currentPage,
                                    pageTitle: KeyboardLayout.title(for: currentPage),
                                    candidates: candidates,
                                    candidatePage: currentCandidatePage,
                                    candidatePageCount: candidatePageCount,
                                    focusedKey: focusedKeyValue,
                                    focusedCandidateIndex: focusRow == -1 && !candidates.isEmpty ? focusColumn : nil,
                                    isSecure: secureFlag,
                                    mode: modeValue,
                                    textLength: textCharacters.count)
    }

    private func resetFocus() {
        // 26 键全键盘的默认焦点落在 Q 行（第一行是数字行，避免一开始停在数字上）；
        // 九宫格/数字/符号页仍从第一行第一列开始。
        focusRow = currentPage == .letters ? 1 : 0
        focusColumn = 0
        candidateReturnRow = focusRow
        syncAnchor()
    }

    /// 把 `anchorX` 设为当前焦点键的水平中心（仅焦点在按键网格时）。
    private func syncAnchor() {
        guard focusRow >= 0 else { return }
        anchorX = KeyboardLayout.centerX(column: focusColumn, count: rowCount(focusRow))
    }

    private var focusX: Double {
        focusRow >= 0 ? KeyboardLayout.centerX(column: focusColumn, count: rowCount(focusRow)) : anchorX
    }

    /// 焦点移到 `row`，列取水平位置最接近 `anchorX` 的键；`anchorX` 不变。
    private func moveFocus(toRow row: Int, preferRight: Bool) {
        let current = focusX
        focusRow = row
        focusColumn = KeyboardLayout.nearestColumn(to: anchorX, count: rowCount(row),
                                                   current: current, preferRight: preferRight)
    }

    /// 焦点离开候选行（按下、选定候选、候选消失），回到进入候选行前的按键行与水平位置。
    private func leaveCandidateRow() {
        guard focusRow == -1 else { return }
        let rows = keyRowCount
        guard rows > 0 else { focusRow = 0; focusColumn = 0; return }
        let row = min(max(0, candidateReturnRow), rows - 1)
        focusRow = row
        focusColumn = KeyboardLayout.nearestColumn(to: anchorX, count: rowCount(row),
                                                   current: anchorX, preferRight: true)
    }

    // MARK: - 焦点导航

    private func navigate(_ direction: M09Direction) {
        let rows = KeyboardLayout.rows(for: currentPage)
        guard !rows.isEmpty else { return }
        let candidateCount = currentPageCandidates.count
        switch direction {
        case .up:
            if focusRow == -1 { return }
            // 全键盘：候选条在键盘上方，从字母首行按上直接进候选，而不是先跳数字行。
            let entersCandidates = candidateCount > 0
                && (focusRow == 0 || (focusRow == 1 && currentPage == .letters))
            if entersCandidates {
                candidateReturnRow = focusRow
                focusRow = -1
                focusColumn = 0
            } else if focusRow > 0 {
                moveFocus(toRow: focusRow - 1, preferRight: false)
            }
        case .down:
            if focusRow == -1 {
                leaveCandidateRow()
            } else if focusRow < rows.count - 1 {
                moveFocus(toRow: focusRow + 1, preferRight: true)
            }
        case .left:
            let limit = focusRow == -1 ? candidateCount : rowCount(focusRow)
            guard limit > 0 else { return }
            if focusRow == -1, focusColumn == 0, currentCandidatePage > 0 {
                changeCandidatePage(by: -1)
                focusColumn = max(0, currentPageCandidates.count - 1)
            } else { focusColumn = max(0, focusColumn - 1) }
            syncAnchor()
        case .right:
            let limit = focusRow == -1 ? candidateCount : rowCount(focusRow)
            guard limit > 0 else { return }
            if focusRow == -1, focusColumn == limit - 1, currentCandidatePage < candidatePageCount - 1 {
                changeCandidatePage(by: 1)
                focusColumn = 0
            } else { focusColumn = min(limit - 1, focusColumn + 1) }
            syncAnchor()
        }
    }

    // MARK: - 按键处理

    private func press(keyID: String) -> ScreenKeyboardEffect {
        if let candidateIndex = KeyboardLayout.candidateIndex(fromKeyID: keyID) {
            return confirmCandidate(at: candidateIndex)
        }
        switch keyID {
        case KeyboardActionKey.submit.rawValue:
            return submit()
        case KeyboardActionKey.cancel.rawValue:
            return .cancel
        default:
            break
        }
        let rows = KeyboardLayout.rows(for: currentPage)
        for row in rows {
            for key in row where key.id == keyID {
                return perform(key: key)
            }
        }
        return .changed
    }

    private func confirmFocusedKey() -> ScreenKeyboardEffect {
        if focusRow == -1 {
            return confirmCandidate(at: focusColumn)
        }
        let rows = KeyboardLayout.rows(for: currentPage)
        guard focusRow >= 0, focusRow < rows.count else { return .changed }
        let row = rows[focusRow]
        guard focusColumn >= 0, focusColumn < row.count else { return .changed }
        return perform(key: row[focusColumn])
    }

    private func perform(key: KeyboardKey) -> ScreenKeyboardEffect {
        switch key.kind {
        case .letter(let letter):
            if uppercase { commitRawComposition(); insertLiteral(letter.uppercased()) } else { appendLetter(letter) }
            publish()
            return .changed
        case .character(let character):
            insertLiteralCharacter(character)
            publish()
            return .changed
        case .digit(let digit):
            handleDigit(digit)
            publish()
            return .changed
        case .action(let action):
            switch action {
            case .delete:
                deleteBackward()
                publish()
                return .changed
            case .space:
                commitSpace()
                return .changed
            case .clear:
                clearAll()
                publish()
                return .changed
            case .shift:
                uppercase.toggle(); publish(); return .changed
            case .language:
                switchPage(currentPage == .nineGrid ? .letters : .nineGrid, viaKey: true)
                return .changed
            case .numbers:
                switchPage(.numbers, viaKey: true)
                return .changed
            case .symbols:
                switchPage(.symbols, viaKey: true)
                return .changed
            case .letters:
                switchPage(.letters, viaKey: true)
                return .changed
            case .submit:
                return submit()
            case .cancel:
                return .cancel
            case .cursorLeft:
                moveCursor(by: -1)
                publish()
                return .changed
            case .cursorRight:
                moveCursor(by: 1)
                publish()
                return .changed
            }
        }
    }

    private func appendLetter(_ letter: String) {
        guard !letter.isEmpty else { return }
        let lowered = letter.lowercased()
        if secureFlag || modeValue == .literal {
            insertLiteral(letter)
            return
        }
        if currentPage == .nineGrid {
            // 物理键盘在全键盘外直接打字母：切到全键盘页，保持界面与输入法状态一致。
            currentPage = .letters
            resetFocus()
        }
        compositionText += lowered
        updateCandidates()
    }

    private func handleDigit(_ digit: Int) {
        if secureFlag || modeValue == .literal || currentPage != .nineGrid {
            commitRawComposition()
            insertLiteral(String(digit))
            return
        }
        compositionText += String(digit)
        updateCandidates()
    }

    private func insertLiteralCharacter(_ character: String) {
        if secureFlag {
            insertLiteral(character)
            return
        }
        commitRawComposition()
        insertLiteral(character)
    }

    private func insertLiteral(_ text: String) {
        guard !text.isEmpty else { return }
        textCharacters.insert(contentsOf: text, at: cursorIndex)
        cursorIndex += text.count
    }

    // Optional only for a canvas keyboard: an empty buffer has no access to the page text.
    var onBoundaryDelete: (() -> Void)?

    private func deleteBackward() {
        if !compositionText.isEmpty {
            compositionText.removeLast()
            updateCandidates()
            return
        }
        guard cursorIndex > 0 else {
            if textCharacters.isEmpty { onBoundaryDelete?() }
            return
        }
        textCharacters.remove(at: cursorIndex - 1)
        cursorIndex -= 1
    }

    private func moveCursor(by delta: Int) {
        let target = cursorIndex + delta
        cursorIndex = min(max(0, target), textCharacters.count)
    }

    private func clearAll() {
        textCharacters = []
        cursorIndex = 0
        compositionText = ""
        candidateList = []
        currentCandidatePage = 0
        // 焦点留在「清空」键上（焦点在候选行时回到原键），不再跳回首键。
        leaveCandidateRow()
    }

    /// 外部切换（手柄/物理键 `togglePage`）：焦点回到新页默认键。
    private func toggleLanguagePage() {
        currentPage = currentPage == .nineGrid ? .letters : .nineGrid
        resetFocus()
    }

    /// 屏幕上按下换页键：新页焦点落在“切回原页”的键上，便于来回切换；没有对应键时用默认键。
    private func switchPage(_ page: KeyboardPage, viaKey: Bool) {
        let previous = currentPage
        currentPage = page
        resetFocus()
        guard viaKey, let returnID = Self.returnKeyID(from: previous, to: page) else { return }
        for (rowIndex, row) in KeyboardLayout.rows(for: page).enumerated() {
            if let column = row.firstIndex(where: { $0.id == returnID }) {
                focusRow = rowIndex
                focusColumn = column
                candidateReturnRow = rowIndex
                syncAnchor()
                return
            }
        }
    }

    private static func returnKeyID(from previous: KeyboardPage, to page: KeyboardPage) -> String? {
        switch previous {
        case .letters: return page == .nineGrid ? KeyboardActionKey.language.rawValue : KeyboardActionKey.letters.rawValue
        case .nineGrid: return page == .letters ? KeyboardActionKey.language.rawValue : KeyboardActionKey.letters.rawValue
        case .numbers: return KeyboardActionKey.numbers.rawValue
        case .symbols: return KeyboardActionKey.symbols.rawValue
        }
    }

    private func commitRawComposition() {
        guard !compositionText.isEmpty else { return }
        insertLiteral(compositionText)
        compositionText = ""
        candidateList = []
        currentCandidatePage = 0
        leaveCandidateRow()
    }

    private func commitSpace() {
        if !secureFlag, !compositionText.isEmpty, !candidateList.isEmpty {
            _ = confirmCandidate(at: 0)
            return
        }
        commitRawComposition()
        insertLiteral(" ")
        publish()
    }

    private func submit() -> ScreenKeyboardEffect {
        commitRawComposition()
        publish()
        return .commit(text)
    }

    // MARK: - 候选

    private func updateCandidates() {
        if secureFlag || compositionText.isEmpty {
            candidateList = []
        } else if compositionText.allSatisfy({ $0.isASCII && $0.isNumber }) {
            candidateList = table.candidates(forT9: compositionText)
        } else {
            candidateList = table.candidates(forComposition: compositionText)
        }
        currentCandidatePage = 0
        if focusRow == -1 {
            if currentPageCandidates.isEmpty {
                leaveCandidateRow()
            } else {
                focusColumn = min(focusColumn, currentPageCandidates.count - 1)
            }
        }
    }

    private func confirmCandidate(at index: Int) -> ScreenKeyboardEffect {
        let pageCandidates = currentPageCandidates
        guard index >= 0, index < pageCandidates.count else { return .changed }
        insertLiteral(pageCandidates[index])
        compositionText = ""
        candidateList = []
        currentCandidatePage = 0
        // 从候选行确认：回到进入候选行前的那个键；在键网格上（空格/鼠标）确认：焦点不动。
        leaveCandidateRow()
        publish()
        return .changed
    }

    private func changeCandidatePage(by delta: Int) {
        let target = currentCandidatePage + delta
        if target < 0 { currentCandidatePage = 0 }
        else if target >= candidatePageCount { currentCandidatePage = candidatePageCount - 1 }
        else { currentCandidatePage = target }
        if focusRow == -1, !currentPageCandidates.isEmpty {
            focusColumn = min(focusColumn, currentPageCandidates.count - 1)
        }
        publish()
    }

    // MARK: - 物理键盘文本输入

    /// 字面文本输入（手机/远程转发）：逐字符直接插入，不走拼音组合；换行/回车立即提交。
    ///
    /// - Parameter text: 待插入的字面文本。
    /// - Returns: `.changed`；文本中出现换行/回车时返回 `.commit`（与 `insertText` 一致，后续字符不再处理）。
    /// - Note: 逐字符走 `insertLiteralCharacter`：非遮挡模式下先结算已有组合串再字面插入；遮挡模式直接字面插入。
    private func insertLiteralText(_ text: String) -> ScreenKeyboardEffect {
        for character in text {
            if character == "\n" || character == "\r" { return submit() }
            insertLiteralCharacter(String(character))
        }
        publish()
        return .changed
    }

    private func insertText(_ text: String) -> ScreenKeyboardEffect {
        for character in text {
            if character == "\n" || character == "\r" {
                return submit()
            }
            if secureFlag || modeValue == .literal {
                insertLiteral(String(character))
                continue
            }
            if character.isASCII, character.isLetter {
                appendLetter(String(character))
            } else if character.isASCII, character.isNumber {
                if currentPage == .nineGrid {
                    compositionText += String(character)
                    updateCandidates()
                } else {
                    commitRawComposition()
                    insertLiteral(String(character))
                }
            } else if character == " " {
                commitRawComposition()
                insertLiteral(" ")
            } else {
                commitRawComposition()
                insertLiteral(String(character))
            }
        }
        publish()
        return .changed
    }
}
