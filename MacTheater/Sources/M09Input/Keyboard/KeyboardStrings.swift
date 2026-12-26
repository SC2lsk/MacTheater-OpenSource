// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: KeyboardStrings.swift · 责任: 屏幕键盘全部用户可见中文与探针输出文案的集中定义

import Foundation

/// 屏幕键盘的用户可见文案与探针输出模板。
///
/// - Note: 用户可见字符串一律集中在本文件，逻辑代码不得内联中文文案；日志事件名走英文点分。
enum KeyboardStrings {
    // MARK: - 标题与输入区

    /// 未指定标题时的默认标题。
    static let title = "屏幕键盘"
    /// 普通文本输入为空时的占位提示。
    static let placeholder = "请输入内容"
    /// 密码类输入为空时的占位提示。
    static let securePlaceholder = "请输入密码"
    /// 密码类输入的角标。
    static let secureBadge = "遮挡显示"
    /// 密码类输入时候选条被关闭的说明。
    static let secureCandidateDisabled = "遮挡输入模式 · 不显示候选"
    /// 当前输入位置标记，供视图在光标处显示。
    static let cursorMark = "|"
    /// 遮挡模式每个字符的掩码符号。
    static let secureMaskCharacter = "•"
    /// 组合串前缀说明。
    static let composingPrefix = "拼音："
    /// Visible page buttons and physical Page Up / Page Down do not take the app's shoulder shortcuts.
    static let candidatePageHint = "Page Up / Page Down 翻页"
    /// 候选上一页的无障碍标签。
    static let candidatePrev = "候选上一页"
    /// 候选下一页的无障碍标签。
    static let candidateNext = "候选下一页"
    /// 没有候选时的提示。
    static let candidateEmpty = "暂无候选 · 可确认英文或继续输入"
    /// 候选条页码格式。
    static func candidatePageIndicator(current: Int, total: Int) -> String {
        "\(current + 1)/\(max(1, total))"
    }
    /// 候选区标题。
    static let candidateTitle = "候选"
    /// 输入长度提示（密码模式只显示长度，不显示内容）。
    static func lengthHint(_ length: Int) -> String {
        "长度 \(length)"
    }

    // MARK: - 按键文案

    /// 按键标签。
    enum Key {
        static let delete = "删除"
        static let space = "空格"
        static let clear = "清空"
        static let language = "中英"
        static let numbers = "数字"
        static let symbols = "符号"
        static let letters = "ABC 返回"
        static let submit = "提交"
        static let cancel = "取消"
        static let cursorLeft = "◀"
        static let cursorRight = "▶"
    }

    // MARK: - 页面标题

    /// 页面标题。
    enum Page {
        static let nineGrid = "九宫格拼音"
        static let letters = "全键盘"
        static let numbers = "数字键盘"
        static let symbols = "符号键盘"
    }

    // MARK: - 错误文案（拼音词表加载失败等）

    /// 错误 message / detail 文案。
    enum Errors {
        static let tableMissing = "拼音词表不可用：未找到随包数据文件 pinyin3500.json"
        static let tableReadFailed = "拼音词表不可用：数据文件读取失败"
        static let tableDecodeFailed = "拼音词表不可用：JSON 结构解析失败"
        static let tableCharCountMismatch = "拼音词表不可用：汉字数不符合 3500 字要求"
        static let tableWordCountTooLow = "拼音词表不可用：词条数不足 10000 条"
        static let tableSyllablesEmpty = "拼音词表不可用：音节集合为空"
        static let tableEntryInvalid = "拼音词表不可用：存在非法字/词条目"
        static let locatorTried = "已按顺序尝试：环境变量 MT_M09_PINYIN_TABLE、可执行文件同级 Resources/m09、应用资源目录、当前工作目录 Resources/m09"
    }

    // MARK: - 探针输出（开发/验收可见）

    /// 探针输出文案。
    enum Probe {
        static let usage = "用法：--self-check | --interactive（默认）| --measure-window | --table <path> | --gamepad"
        static let selfCheckTitle = "T17 屏幕键盘自检（无窗口）"
        static let pass = "PASS"
        static let fail = "FAIL"
        static let resultPrefix = "RESULT:"
        static let resultPass = "ALL PASS"
        static let resultFail = "FAILED"
        static let wordsTitle = "候选词样本"
        static let numbersTitle = "关键数字"
        static let windowMeasureTitle = "打开耗时与内存增量（真窗口路径）"
        static let interactiveTitle = "T17 屏幕键盘交互探针"
        /// 左下角图例的无障碍描述（界面本身只用图标，不显示长文字）。
        static let legendAccessibility = "按键示意：十字键或左摇杆移动，A 确认，B 返回，LB 上一页，RB 下一页，RT 退格；键盘可直接输入，方向键移动光标，回车提交，Esc 退出"
        static let legendPad = "移动"
        static let legendConfirm = "确认"
        static let legendBack = "返回"
        static let legendPage = "翻页"
        static let legendDelete = "退格"
        static let legendHaptic = "轻震动"
        static let legendKeyboard = "键盘输入"
        static let interactiveGamepadMissing = "已请求 --gamepad，但调用方未注入 M09ActionSource，仅键盘/鼠标可用"
        static let interactiveStatus = "输入中"
        static let interactiveSearchSuccess = "搜索成功（模拟）"
        static let interactiveSubmitPrefix = "已提交："
        static let interactiveCancelText = "已取消"
        static let interactiveExit = "PROBE interactive exit"
        static let windowOpenLatency = "presentMs"
        static let windowMemoryDelta = "memDeltaMB"
        static let loadLatency = "tableLoadMs"
        static let modelOpenLatency = "modelOpenMs"
        static let memoryDelta = "tableMemDeltaMB"
        static let t9Sample = "T9 946454 →"
        static let textSample = "字母 xingji+chuanyue →"
        static let secureSample = "遮挡显示长度"
        static let candidateCountSample = "候选总数"
        static let wordSampleLine = "WORD"
        static let metricLine = "METRIC"
        static let invokedWithArguments = "ARGV"
    }
}
