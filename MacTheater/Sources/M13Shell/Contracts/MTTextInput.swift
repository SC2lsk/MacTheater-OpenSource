// Sources/M13Shell/Contracts/MTTextInput.swift —— T09 交付
public enum MTTextInputMode: String, Sendable {
    case text      // 普通文本（搜索/网址）
    case number    // 纯数字
}

/// 外壳 → 屏幕键盘。返回 nil 表示用户取消；返回 "" 表示确认但为空。
public protocol MTTextInputPresenting: Sendable {
    @MainActor
    func present(initial: String, prompt: String, mode: MTTextInputMode) async -> String?
}
