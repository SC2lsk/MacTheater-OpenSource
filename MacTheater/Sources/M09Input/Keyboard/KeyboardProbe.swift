// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: KeyboardProbe.swift · 责任: 屏幕键盘验收探针（无窗口自检 + 交互演示 + 真窗口耗时测量）

import AppKit
import ContractKit
import Foundation
import SwiftUI

/// 屏幕键盘验收探针。
///
/// - Note: 由 MTApp 以 `swift run MacTheater --role ui --probe-keyboard [--gamepad]` 调用
///   （接线见工作小结）。`--self-check` 无窗口运行完整 DoD 序列并以非零退出表示失败；
///   默认交互模式打开演示窗口，用手柄/键盘/鼠标操作；`--measure-window` 只测量真窗口打开耗时与内存增量。
@MainActor
public enum KeyboardProbe {
    /// 探针入口。
    ///
    /// - Parameters:
    ///   - arguments: 参数数组（可含 `--self-check`、`--interactive`、`--measure-window`、`--gamepad`、`--table <path>`）。
    ///   - gamepad: 调用方注入的手柄输入源；`nil` 表示只支持键盘/鼠标。
    /// - Returns: 进程退出码；0 表示通过，非 0 表示失败或用法错误。
    /// - Throws: 无。
    /// - Note: 只在主线程运行；交互/测量模式会创建 AppKit 窗口，但只用于本地呈现，不改系统设置。
    public static func run(arguments: [String], gamepad: (any M09ActionSource)? = nil) async -> Int32 {
        var mode = ProbeMode.interactive
        var tablePath: String?
        var wantsGamepad = false
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--self-check":
                mode = .selfCheck
            case "--interactive":
                mode = .interactive
            case "--measure-window":
                mode = .measureWindow
            case "--gamepad":
                wantsGamepad = true
            case "--table":
                index += 1
                guard index < arguments.count else {
                    M09Console.error(KeyboardStrings.Probe.usage)
                    return 64
                }
                tablePath = arguments[index]
            default:
                M09Console.error("未知参数：\(arguments[index])")
                M09Console.error(KeyboardStrings.Probe.usage)
                return 64
            }
            index += 1
        }
        if wantsGamepad && gamepad == nil {
            M09Console.error(KeyboardStrings.Probe.interactiveGamepadMissing)
        }
        switch mode {
        case .selfCheck:
            return runSelfCheck(tablePath: tablePath)
        case .measureWindow:
            return await runWindowMeasure(tablePath: tablePath)
        case .interactive:
            return await runInteractive(gamepad: gamepad, tablePath: tablePath)
        }
    }

    /// 探针模式。
    private enum ProbeMode {
        case selfCheck
        case interactive
        case measureWindow
    }

    // MARK: - 公共工具

    private static func loadTable(path: String?) throws -> PinyinTable {
        if let path {
            return try PinyinTable.load(from: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        }
        return try PinyinTable.load()
    }

    private static func report(_ error: Error) {
        if let error = error as? MTError {
            M09Console.error("屏幕键盘探针失败：\(error.code) \(error.message) \(error.detail ?? "")")
        } else {
            M09Console.error("屏幕键盘探针失败：\(error.localizedDescription)")
        }
    }

    private static func milliseconds(since startNanoseconds: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - startNanoseconds) / 1_000_000
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

    // MARK: - 无窗口自检

    @MainActor
    private static func runSelfCheck(tablePath: String?) -> Int32 {
        M09Console.line(KeyboardStrings.Probe.selfCheckTitle)
        let runner = CheckRunner()

        // 1. 数据加载 + 打开路径耗时 + 内存增量（3 次取中位；内存增量取首次加载，避免多次加载的分配器残留）。
        let memoryBefore = KeyboardMetrics.footprintBytes()
        var table: PinyinTable?
        var loadTimes: [Double] = []
        var firstLoadMemory = 0
        for attempt in 0..<3 {
            let start = DispatchTime.now().uptimeNanoseconds
            do {
                table = try loadTable(path: tablePath)
            } catch {
                report(error)
                runner.check("table-load", false, "加载失败")
                return finishCheck(runner)
            }
            loadTimes.append(milliseconds(since: start))
            if attempt == 0 { firstLoadMemory = KeyboardMetrics.footprintBytes() - memoryBefore }
        }
        guard let table else {
            runner.check("table-load", false, "无表")
            return finishCheck(runner)
        }
        let loadMs = median(loadTimes)
        let memoryDeltaMB = KeyboardMetrics.megabytes(firstLoadMemory)
        let loadRunsText = loadTimes.map(format).joined(separator: "/")
        M09Console.line("\(KeyboardStrings.Probe.metricLine) \(KeyboardStrings.Probe.loadLatency)=\(format(loadMs)) " +
                        "\(KeyboardStrings.Probe.memoryDelta)=\(format(memoryDeltaMB)) loadRuns=\(loadRunsText)")
        runner.check("table-load",
                     table.characterCount == PinyinTable.expectedCharacterCount
                        && table.wordCount >= PinyinTable.minimumWordCount
                        && !table.syllables.isEmpty,
                     "chars=\(table.characterCount) words=\(table.wordCount) syllables=\(table.syllables.count)")
        runner.check("table-syllables", table.syllables.count == 405, "syllables=\(table.syllables.count)")
        runner.check("table-memory", firstLoadMemory > 0 && memoryDeltaMB < 30,
                     "memDeltaMB=\(format(memoryDeltaMB)) (<30MB)")
        runner.check("table-file-structure", table.version >= 1, "version=\(table.version)")

        // 2. 打开路径：模型准备 + 首次候选查询（表已在 Presenter 初始化时加载，present 只做这一步）。
        var modelOpenTimes: [Double] = []
        for _ in 0..<3 {
            let start = DispatchTime.now().uptimeNanoseconds
            let model = KeyboardModel(table: table)
            model.loadInitial(text: "", mode: .text)
            _ = model.handle(.press("9"))
            modelOpenTimes.append(milliseconds(since: start))
        }
        let modelOpenMs = median(modelOpenTimes)
        let coldOpenMs = loadMs + modelOpenMs
        M09Console.line("\(KeyboardStrings.Probe.metricLine) " +
                        "\(KeyboardStrings.Probe.modelOpenLatency)=\(format(modelOpenMs)) " +
                        "coldOpenMs=\(format(coldOpenMs))")
        runner.check("open-model-path", modelOpenMs < 100, "modelOpenMs=\(format(modelOpenMs)) (<100ms)")
        runner.check("open-cold-path", coldOpenMs < 100, "tableLoad+model=\(format(coldOpenMs)) (<100ms)")

        // 3. T9 映射。
        runner.check("t9-xingji", PinyinTable.t9Digits(for: "xingji") == "946454",
                     "xingji→\(PinyinTable.t9Digits(for: "xingji"))")
        runner.check("t9-abc", PinyinTable.t9Digits(for: "abc") == "222", "abc→222")
        runner.check("t9-wxyz", PinyinTable.t9Digits(for: "wxyz") == "9999", "wxyz→9999")
        runner.check("t9-v", PinyinTable.t9Digits(for: "v") == "8", "v→8（ü 记作 v）")
        runner.check("t9-invalid", PinyinTable.t9Digits(for: "a1") == "", "非法字符返回空串")

        // 4. 候选词样本（≥20 个常用词，直接查随包数据）。
        let samples: [(word: String, spelling: String)] = [
            ("星际", "xingji"), ("穿越", "chuanyue"), ("搜索", "sousuo"), ("电影", "dianying"),
            ("音乐", "yinyue"), ("播放", "bofang"), ("设置", "shezhi"), ("网络", "wangluo"),
            ("下载", "xiazai"), ("字幕", "zimu"), ("音轨", "yingui"), ("家庭", "jiating"),
            ("影院", "yingyuan"), ("继续", "jixu"), ("文件", "wenjian"), ("媒体", "meiti"),
            ("退出", "tuichu"), ("暂停", "zanting"), ("返回", "fanhui"), ("确认", "queren"),
            ("输入", "shuru"), ("密码", "mima"), ("网址", "wangzhi"), ("视频", "shipin"),
        ]
        var sampleHits = 0
        for sample in samples {
            let candidates = table.candidates(forComposition: sample.spelling)
            let hit = candidates.contains(sample.word)
            if hit { sampleHits += 1 }
            M09Console.line("\(KeyboardStrings.Probe.wordSampleLine) \(sample.word) \(sample.spelling) " +
                            "hit=\(hit ? "yes" : "no") first=\(candidates.first ?? "-")")
        }
        runner.check("candidate-samples", sampleHits == samples.count,
                     "命中 \(sampleHits)/\(samples.count) 个常用词")
        let xingji = table.candidates(forComposition: "xingji")
        let chuanyue = table.candidates(forComposition: "chuanyue")
        runner.check("candidate-xingji-present", xingji.contains("星际"),
                     "first=\(xingji.first ?? "-") index=\(xingji.firstIndex(of: "星际") ?? -1) count=\(xingji.count)")
        runner.check("candidate-chuanyue-first", chuanyue.first == "穿越", "first=\(chuanyue.first ?? "-")")
        let t9Candidates = table.candidates(forT9: "946454")
        let t9HasHan = t9Candidates.contains("星际")
        M09Console.line("\(KeyboardStrings.Probe.metricLine) " +
                        "t9Candidates=\(t9Candidates.prefix(5).joined(separator: ","))")
        runner.check("t9-has-hanzi", t9HasHan, "946454→星际 yes")
        runner.check("t9-partial", !table.candidates(forT9: "9").isEmpty
                        && !table.candidates(forT9: "946").isEmpty,
                     "9/\(table.candidates(forT9: "9").count) 946/\(table.candidates(forT9: "946").count)")
        runner.check("spelling-prefix", !table.candidates(forComposition: "xi").isEmpty
                        && table.candidates(forComposition: "xing").contains("星"),
                     "xing→\(table.candidates(forComposition: "xing").prefix(3).joined(separator: ","))")

        // 5. 非法表结构必须拒绝（用随包真实数据派生三种不合法夹具）。
        checkTableRejections(runner: runner)

        // 6. DoD 输入序列。
        checkLettersDoD(runner: runner, table: table)
        checkT9DoD(runner: runner, table: table)
        checkEnglishAndNumbers(runner: runner, table: table)
        checkEditing(runner: runner, table: table)
        checkCandidatePaging(runner: runner, table: table)
        checkNavigation(runner: runner, table: table)
        checkSecure(runner: runner, table: table)
        checkLogging(runner: runner)
        checkInputMapping(runner: runner)

        return finishCheck(runner)
    }

    @MainActor
    private static func finishCheck(_ runner: CheckRunner) -> Int32 {
        let result = runner.failed == 0 ? KeyboardStrings.Probe.resultPass : KeyboardStrings.Probe.resultFail
        M09Console.line("\(KeyboardStrings.Probe.resultPrefix) \(result) " +
                        "passed=\(runner.passed) failed=\(runner.failed)")
        return runner.failed == 0 ? 0 : 1
    }

    @MainActor
    private static func checkTableRejections(runner: CheckRunner) {
        let environment = ProcessInfo.processInfo.environment
        guard let located = PinyinResourceLocator.locate(environment: environment),
              let rawData = try? Data(contentsOf: located.url),
              let object = try? JSONSerialization.jsonObject(with: rawData),
              let root = object as? [String: Any] else {
            runner.check("table-rejections", false, "无法读取真实数据构造夹具")
            return
        }
        runner.check("locator-env", true, "source=\(located.label)")

        func fixture(_ transform: (inout [String: Any]) -> Void) -> URL? {
            var mutated = root
            transform(&mutated)
            guard let data = try? JSONSerialization.data(withJSONObject: mutated) else { return nil }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("mt-t17-fixture-\(UUID().uuidString).json")
            do {
                try data.write(to: url)
                return url
            } catch {
                return nil
            }
        }

        let badCharCountURL = fixture { dict in
            dict["chars"] = Array((dict["chars"] as? [Any] ?? []).prefix(3))
            dict["charCount"] = 3
        }
        if let badCharCountURL {
            runner.checkThrowsMTError("reject-char-count") { _ = try PinyinTable.load(from: badCharCountURL) }
            try? FileManager.default.removeItem(at: badCharCountURL)
        }
        let badWordCountURL = fixture { dict in
            dict["words"] = Array((dict["words"] as? [Any] ?? []).prefix(3))
        }
        if let badWordCountURL {
            runner.checkThrowsMTError("reject-word-count") { _ = try PinyinTable.load(from: badWordCountURL) }
            try? FileManager.default.removeItem(at: badWordCountURL)
        }
        let badSyllablesURL = fixture { dict in
            dict["syllables"] = [String]()
        }
        if let badSyllablesURL {
            runner.checkThrowsMTError("reject-empty-syllables") { _ = try PinyinTable.load(from: badSyllablesURL) }
            try? FileManager.default.removeItem(at: badSyllablesURL)
        }
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mt-t17-missing-\(UUID().uuidString).json")
        runner.checkThrowsMTError("reject-missing-file") { _ = try PinyinTable.load(from: missingURL) }
    }

    /// 用纯手柄导航把候选焦点移到指定页内序号（上移进候选行，再左右移动）。
    ///
    /// - Parameters:
    ///   - model: 键盘模型。
    ///   - index: 目标候选页内序号。
    /// - Returns: 焦点是否到达目标序号。
    /// - Throws: 无。
    /// - Note: 只发 `navigate` 动作，模拟手柄 D-Pad；不直接按候选键。
    @MainActor
    private static func focusCandidate(_ model: KeyboardModel, at index: Int) -> Bool {
        _ = model.handle(.navigate(.up))
        guard model.isCandidateFocused else { return false }
        for _ in 0..<8 {
            guard let current = model.focusedCandidateIndex, current != index else { break }
            _ = model.handle(current < index ? .navigate(.right) : .navigate(.left))
        }
        return model.focusedCandidateIndex == index
    }

    @MainActor
    private static func checkLettersDoD(runner: CheckRunner, table: PinyinTable) {
        let model = KeyboardModel(table: table)
        model.loadInitial(text: "", mode: .text)
        runner.check("model-default-letters", model.page == .letters && model.text.isEmpty,
                     "page=\(model.page.rawValue)")
        runner.check("model-focus-first-letter", model.focusedKey == "q",
                     "focusedKey=\(model.focusedKey)")
        _ = model.handle(.togglePage)
        runner.check("model-toggle-ninegrid", model.page == .nineGrid, "page=\(model.page.rawValue)")
        _ = model.handle(.togglePage)
        runner.check("model-toggle-letters-back", model.page == .letters, "page=\(model.page.rawValue)")
        for key in ["x", "i", "n", "g", "j", "i"] { _ = model.handle(.press(key)) }
        runner.check("letters-composition", model.composition == "xingji", "composition=\(model.composition)")
        let xingjiIndex = model.candidates.firstIndex(of: "星际") ?? -1
        runner.check("letters-candidate-xingji", xingjiIndex >= 0,
                     "candidates=\(model.candidates.prefix(4).joined(separator: "/")) index=\(xingjiIndex)")
        runner.check("candidate-focus", focusCandidate(model, at: xingjiIndex) && model.isCandidateFocused,
                     "focusedKey=\(model.focusedKey) index=\(xingjiIndex)")
        _ = model.handle(.confirm)
        runner.check("candidate-confirm-xingji", model.text == "星际" && model.composition.isEmpty,
                     "text=\(model.text)")
        for key in ["c", "h", "u", "a", "n", "y", "u", "e"] { _ = model.handle(.press(key)) }
        runner.check("letters-candidate-chuanyue", model.candidates.first == "穿越",
                     "first=\(model.candidates.first ?? "-")")
        runner.check("candidate-focus-chuanyue", focusCandidate(model, at: 0), "focusedKey=\(model.focusedKey)")
        _ = model.handle(.confirm)
        runner.check("letters-two-words", model.text == "星际穿越", "text=\(model.text)")
        let effect = model.handle(.press("submit"))
        runner.check("letters-submit", effect == .commit("星际穿越"), "effect=\(effect)")
        M09Console.line("\(KeyboardStrings.Probe.metricLine) \(KeyboardStrings.Probe.textSample) \(model.text)")
    }

    @MainActor
    private static func checkT9DoD(runner: CheckRunner, table: PinyinTable) {
        let model = KeyboardModel(table: table)
        model.loadInitial(text: "", mode: .text)
        // 默认页是全键盘（26 键）；T9 用例先显式切到九宫格。
        while model.page != .nineGrid { _ = model.handle(.togglePage) }
        for digit in ["9", "4", "6", "4", "5", "4"] { _ = model.handle(.press(digit)) }
        runner.check("t9-composition", model.composition == "946454", "composition=\(model.composition)")
        let xingjiIndex = model.candidates.firstIndex(of: "星际") ?? -1
        runner.check("t9-candidate-xingji", xingjiIndex >= 0,
                     "candidates=\(model.candidates.prefix(4).joined(separator: "/")) index=\(xingjiIndex)")
        runner.check("t9-candidate-focus", focusCandidate(model, at: xingjiIndex),
                     "focusedKey=\(model.focusedKey)")
        _ = model.handle(.confirm)
        runner.check("t9-confirm-xingji", model.text == "星际", "text=\(model.text)")
        M09Console.line("\(KeyboardStrings.Probe.metricLine) \(KeyboardStrings.Probe.t9Sample) \(model.text)")
    }

    @MainActor
    private static func checkEnglishAndNumbers(runner: CheckRunner, table: PinyinTable) {
        let urlModel = KeyboardModel(table: table)
        urlModel.loadInitial(text: "", mode: .text)
        for key in ["g", "i", "t", "h", "u", "b"] { _ = urlModel.handle(.press(key)) }
        _ = urlModel.handle(.press("."))
        for key in ["c", "o", "m"] { _ = urlModel.handle(.press(key)) }
        let urlEffect = urlModel.handle(.press("submit"))
        runner.check("english-url", urlEffect == .commit("github.com"), "effect=\(urlEffect)")

        let numberModel = KeyboardModel(table: table)
        numberModel.loadInitial(text: "", mode: .text)
        for key in ["1", "2", "3", "4", "5", "6"] { _ = numberModel.handle(.press(key)) }
        runner.check("letters-number-row", numberModel.text == "123456", "text=\(numberModel.text)")

        let numberModeModel = KeyboardModel(table: table)
        numberModeModel.loadInitial(text: "", mode: .number)
        runner.check("number-mode-page", numberModeModel.page == .numbers, "page=\(numberModeModel.page.rawValue)")
        for key in ["1", "2", "3", "4", "5", "6"] { _ = numberModeModel.handle(.press(key)) }
        runner.check("number-mode-input", numberModeModel.text == "123456", "text=\(numberModeModel.text)")

        let fallbackModel = KeyboardModel(table: table)
        fallbackModel.loadInitial(text: "", mode: .text)
        for key in ["g", "i", "t", "h", "u", "b"] { _ = fallbackModel.handle(.press(key)) }
        runner.check("english-no-candidate", fallbackModel.candidates.isEmpty,
                     "candidates=\(fallbackModel.candidates.count)")
        _ = fallbackModel.handle(.press("space"))
        runner.check("english-raw-fallback", fallbackModel.text == "github ", "text=\(fallbackModel.text)")

        let symbolModel = KeyboardModel(table: table)
        symbolModel.loadInitial(text: "", mode: .text)
        _ = symbolModel.handle(.press("symbols"))
        runner.check("symbols-page", symbolModel.page == .symbols, "page=\(symbolModel.page.rawValue)")
        _ = symbolModel.handle(.press("@"))
        runner.check("symbols-input", symbolModel.text == "@", "text=\(symbolModel.text)")
        _ = symbolModel.handle(.press("letters"))
        runner.check("symbols-back-letters", symbolModel.page == .letters, "page=\(symbolModel.page.rawValue)")
    }

    @MainActor
    private static func checkEditing(runner: CheckRunner, table: PinyinTable) {
        let model = KeyboardModel(table: table)
        model.loadInitial(text: "abc", mode: .text)
        runner.check("initial-text", model.text == "abc" && model.cursor == 3 && model.displayText == "abc",
                     "text=\(model.text) cursor=\(model.cursor)")
        _ = model.handle(.press("cursorLeft"))
        runner.check("cursor-left", model.cursor == 2, "cursor=\(model.cursor)")
        _ = model.handle(.press("delete"))
        runner.check("delete-backward", model.text == "ac" && model.cursor == 1, "text=\(model.text)")
        _ = model.handle(.press("cursorRight"))
        _ = model.handle(.press("delete"))
        runner.check("delete-backward-2", model.text == "a", "text=\(model.text)")
        for _ in 0..<4 { _ = model.handle(.press("cursorLeft")) }
        runner.check("cursor-left-bound", model.cursor == 0, "cursor=\(model.cursor)")
        for _ in 0..<4 { _ = model.handle(.press("cursorRight")) }
        runner.check("cursor-right-bound", model.cursor == model.text.count, "cursor=\(model.cursor)")
        _ = model.handle(.press("clear"))
        runner.check("clear-all", model.text.isEmpty && model.cursor == 0 && model.composition.isEmpty,
                     "text=\(model.text)")

        let compositionModel = KeyboardModel(table: table)
        compositionModel.loadInitial(text: "", mode: .text)
        for key in ["x", "i", "n", "g"] { _ = compositionModel.handle(.press(key)) }
        _ = compositionModel.handle(.press("delete"))
        runner.check("delete-composition", compositionModel.composition == "xin",
                     "composition=\(compositionModel.composition)")
        _ = compositionModel.handle(.press("space"))
        runner.check("space-first-candidate", compositionModel.text == "新" || compositionModel.text == "心"
                        || compositionModel.text == "信" || compositionModel.text == "星"
                        || compositionModel.text.count == 1,
                     "text=\(compositionModel.text)")
    }

    @MainActor
    private static func checkCandidatePaging(runner: CheckRunner, table: PinyinTable) {
        let model = KeyboardModel(table: table)
        model.loadInitial(text: "", mode: .text)
        for key in ["x", "i", "n", "g"] { _ = model.handle(.press(key)) }
        let firstPage = model.candidates
        let total = model.candidateTotalCount
        runner.check("paging-full-page", firstPage.count == KeyboardModel.candidatePageSize && total > firstPage.count,
                     "pageCount=\(firstPage.count) total=\(total) pages=\(model.candidatePageCount)")
        _ = model.handle(.pagePrev)
        runner.check("paging-prev-bound", model.candidatePage == 0, "page=\(model.candidatePage)")
        _ = model.handle(.pageNext)
        runner.check("paging-next", model.candidatePage == 1 && !model.candidates.isEmpty,
                     "page=\(model.candidatePage) count=\(model.candidates.count)")
        for _ in 0..<40 { _ = model.handle(.pageNext) }
        runner.check("paging-next-bound", model.candidatePage == model.candidatePageCount - 1,
                     "page=\(model.candidatePage)/\(model.candidatePageCount)")
        for _ in 0..<40 { _ = model.handle(.pagePrev) }
        runner.check("paging-prev-back", model.candidatePage == 0, "page=\(model.candidatePage)")
        _ = model.handle(.navigate(.up))
        _ = model.handle(.confirm)
        runner.check("paging-candidate-confirm", model.text.count >= 1, "text=\(model.text)")
    }

    /// 只用方向键把焦点从当前位置挪到 `id`：先上下找到所在行，再左右到列。
    @MainActor
    private static func moveFocus(_ model: KeyboardModel, to id: String) -> Bool {
        let rows = KeyboardLayout.rows(for: model.page)
        guard let target = rows.firstIndex(where: { $0.contains { $0.id == id } }) else { return false }
        func currentRow() -> Int? { rows.firstIndex { $0.contains { $0.id == model.focusedKey } } }
        for _ in 0..<12 {
            guard let row = currentRow(), row != target else { break }
            _ = model.handle(.navigate(row < target ? .down : .up))
        }
        for _ in 0..<12 where model.focusedKey != id {
            let row = rows[target]
            guard let now = row.firstIndex(where: { $0.id == model.focusedKey }),
                  let goal = row.firstIndex(where: { $0.id == id }) else { break }
            _ = model.handle(.navigate(now < goal ? .right : .left))
        }
        return model.focusedKey == id
    }

    @MainActor
    private static func path(_ model: KeyboardModel, _ moves: [M09Direction]) -> [String] {
        moves.map { _ = model.handle(.navigate($0)); return model.focusedKey }
    }

    @MainActor
    private static func checkNavigation(runner: CheckRunner, table: PinyinTable) {
        let model = KeyboardModel(table: table)
        model.loadInitial(text: "", mode: .text)
        // 1. QWERTY 交错：上下按实际位置走，不按列号。
        _ = moveFocus(model, to: "p")
        let pDown = path(model, [.down, .down, .up, .up])
        runner.check("nav-p-down-up-returns", pDown == ["l", "m", "l", "p"], "path=\(pDown.joined(separator: ","))")
        _ = moveFocus(model, to: "w")
        let wDown = path(model, [.down, .down, .up, .up])
        runner.check("nav-w-stagger", wDown == ["s", "z", "s", "w"], "path=\(wDown.joined(separator: ","))")
        // 2. 每个键往下到底再原路回来，都必须回到出发键（无漂移）。
        var drift: [String] = []
        for (rowIndex, row) in KeyboardLayout.rows(for: .letters).enumerated() {
            for key in row {
                model.loadInitial(text: "", mode: .text)
                guard moveFocus(model, to: key.id) else { drift.append("unreachable:" + key.id); continue }
                let depth = KeyboardLayout.rows(for: .letters).count - 1 - rowIndex
                _ = path(model, Array(repeating: .down, count: depth))
                _ = path(model, Array(repeating: .up, count: depth))
                if model.focusedKey != key.id { drift.append(key.id + "→" + model.focusedKey) }
            }
        }
        runner.check("nav-letters-roundtrip-all-keys", drift.isEmpty, "drift=\(drift.joined(separator: " "))")
        // 3. 进入候选行再下来，回到原键（旧版落到数字行）。
        model.loadInitial(text: "", mode: .text)
        _ = moveFocus(model, to: "t")
        for key in ["x", "i", "n", "g"] { _ = model.handle(.press(key)) }
        _ = model.handle(.navigate(.up))
        let enteredCandidates = model.isCandidateFocused
        _ = model.handle(.navigate(.down))
        runner.check("nav-candidate-down-returns", enteredCandidates && model.focusedKey == "t",
                     "focusedKey=\(model.focusedKey)")
        // 4. 候选确认后焦点回到原键，不跳到数字行。
        _ = model.handle(.navigate(.up))
        _ = model.handle(.confirm)
        runner.check("nav-candidate-confirm-returns", model.composition.isEmpty && model.focusedKey == "t",
                     "focusedKey=\(model.focusedKey)")
        // 5. 在空格键上确认首选：焦点留在空格。
        _ = moveFocus(model, to: "space")
        for key in ["x", "i", "n"] { _ = model.handle(.press(key)) }
        _ = model.handle(.confirm)
        runner.check("nav-space-commit-stays", model.composition.isEmpty && model.focusedKey == "space",
                     "focusedKey=\(model.focusedKey)")
        // 6. 清空键：焦点留在清空键。
        _ = moveFocus(model, to: "clear")
        _ = model.handle(.confirm)
        runner.check("nav-clear-stays", model.text.isEmpty && model.focusedKey == "clear",
                     "focusedKey=\(model.focusedKey)")
        // 7. 屏幕换页键：新页焦点落在切回原页的键，可连按来回。
        _ = moveFocus(model, to: "symbols")
        _ = model.handle(.confirm)
        let onSymbols = model.page == .symbols && model.focusedKey == "letters"
        _ = model.handle(.confirm)
        runner.check("nav-page-toggle-key", onSymbols && model.page == .letters && model.focusedKey == "symbols",
                     "page=\(model.page.rawValue) focusedKey=\(model.focusedKey)")
        // 8. 九宫格：有候选时从第二行按上先到第一行（2/3/4 仍可达）。
        model.loadInitial(text: "", mode: .text)
        while model.page != .nineGrid { _ = model.handle(.togglePage) }
        _ = model.handle(.press("9"))
        _ = model.handle(.navigate(.down))
        _ = model.handle(.navigate(.up))
        runner.check("nav-ninegrid-first-row-reachable", !model.isCandidateFocused && model.focusedKey == "2",
                     "focusedKey=\(model.focusedKey)")
    }

    @MainActor
    private static func checkSecure(runner: CheckRunner, table: PinyinTable) {
        let model = KeyboardModel(table: table)
        model.loadInitial(text: "old-synthetic-secret", mode: .secure)
        runner.check("secure-ignores-seed", model.text.isEmpty && model.displayText.isEmpty, "")
        _ = model.handle(.insertText("1234"))
        runner.check("secure-no-view-snapshot-plaintext", model.snapshot.text.isEmpty && model.snapshot.textLength == 4, "")
        let letters = KeyboardLayout.rows(for:.letters)[1...3].map { $0.map(\.label).joined() }
        runner.check("fullpage-qwerty-exact-rows", letters == ["QWERTYUIOP", "ASDFGHJKL", "ZXCVBNM"], "")
        let blockedCodes: [UInt16] = [0, 6, 9, 18, 24, 42, 49, 50, 65, 82]
        runner.check("secure-window-rejects-printable-keycodes", blockedCodes.allSatisfy { !KeyboardWindow.secureNavigation($0) } && [36,53,123,124,125,126].allSatisfy { KeyboardWindow.secureNavigation($0) }, "")
        let controls = KeyboardLayout.rows(for:.symbols).flatMap { $0 }
        runner.check("symbols-explicit-return-and-cancel", controls.contains { $0.id == "letters" && $0.label.contains("ABC") } && controls.contains { $0.id == "cancel" }, "")
        runner.check("window-keys", KeyboardWindow.action(code:123,characters:nil,repeating:false) == .navigate(.left) && KeyboardWindow.action(code:36,characters:nil,repeating:false) == .confirm && KeyboardWindow.action(code:53,characters:nil,repeating:false) == .cancel, "")
        runner.check("secure-flag", model.isSecure && model.mode == .secure, "page=\(model.page.rawValue)")
        runner.check("secure-mask", model.displayText == "••••" && model.displayText.count == 4,
                     "displayText.count=\(model.displayText.count)")
        _ = model.handle(.press("a"))
        runner.check("secure-direct-insert",
                     model.text == "1234a" && model.composition.isEmpty && model.candidates.isEmpty,
                     "textLength=\(model.text.count) candidates=\(model.candidates.count)")
        runner.check("secure-mask-after", model.displayText.count == 5
                        && model.displayText.allSatisfy { $0 == "•" }
                        && !model.displayText.contains("1234"),
                     "displayText=\(model.displayText)")
        _ = model.handle(.press("delete"))
        let effect = model.handle(.press("submit"))
        let screens = [CGRect(x:-1920,y:130,width:1920,height:1080), CGRect(x:900,y:-780,width:1366,height:769), CGRect(x:0,y:0,width:800,height:600)]
        runner.check("browser-bottom-actual-display-global-points", screens.allSatisfy { display in
            let dock = ScreenKeyboardPresenter.browserFrame(on:display)
            return dock.minX == display.minX && dock.minY == display.minY && dock.width == display.width && dock.height == min(760,floor(display.height*0.5)) && display.maxY-dock.maxY >= display.height*0.5
        }, "")
        runner.check("nas-original-t17-visible-bottom-panel", screens.allSatisfy { let frame = ScreenKeyboardPresenter.pageFrame(on:$0,browser:false); return frame.minX == $0.minX && frame.minY == $0.minY && frame.width == $0.width && frame.height == max(360, min(760,$0.height * 0.8)) }, "")
        runner.check("browser-keyboard-restore-only-if-owned", [false,true].allSatisfy { active in [false,true].allSatisfy { key in [false,true].allSatisfy { visible in ScreenKeyboardPresenter.restoresOwner(active:active, keyboardIsKey:key, ownerVisible:visible) == (active && key && visible) } } }, "")
        let literal = KeyboardModel(table:table)
        for mode in [M09TextMode.secure, .literal] {
            literal.loadInitial(text:"", mode:mode)
            for key in ["shift", "a", "shift", "b", "symbols", "\\", "letters", "space", "3"] { _ = literal.handle(.press(key)) }
            runner.check("mixed-case-symbol-space-" + mode.rawValue, literal.handle(.press("submit")) == .commit("Ab\\ 3") && literal.candidates.isEmpty, "")
        }
        runner.check("secure-submit-raw", effect == .commit("1234"), "redacted")
        M09Console.line("\(KeyboardStrings.Probe.metricLine) \(KeyboardStrings.Probe.secureSample)=\(model.text.count)")
    }

    @MainActor
    private static func checkLogging(runner: CheckRunner) {
        let recorder = RecordingM09Log()
        let events = KeyboardLogEvents(log: recorder)
        events.opened(mode: .secure, initialLength: 6, openMs: 12.34)
        events.committed(secure: true, length: 6)
        events.cancelled(secure: true, length: 0)
        events.candidatePageChanged(secure: false, page: 1)
        events.failed(secure: true, reason: "unit_test")
        let entries = recorder.entries
        runner.check("log-events", entries.map(\.event) == [
            "input.keyboard.open", "input.keyboard.commit", "input.keyboard.cancel",
            "input.keyboard.page", "input.keyboard.error",
        ], "events=\(entries.map(\.event).joined(separator: ","))")
        let allowedKeys: Set<String> = ["mode", "secure", "initialLength", "openMs",
                                        "length", "page", "reason"]
        let fieldKeys = Set(entries.flatMap { $0.fields.keys })
        runner.check("log-fields-whitelist", fieldKeys.isSubset(of: allowedKeys),
                     "fields=\(fieldKeys.sorted().joined(separator: ","))")
        let joined = entries.map { entry in
            entry.event + " " + entry.fields.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        }.joined(separator: " ").lowercased()
        runner.check("log-no-plaintext",
                     !joined.contains("password") && !joined.contains("密码")
                        && !joined.contains("s3cr3t") && !joined.contains("1234"),
                     "fieldsOnlyLength=true")
        runner.check("log-secure-length", entries[1].fields["secure"] == "true"
                        && entries[1].fields["length"] == "6", "commit=secure,length=6")
    }

    @MainActor
    private static func checkInputMapping(runner: CheckRunner) {
        runner.check("map-move", KeyboardInputMapping.screenAction(for: .move(.up)) == .navigate(.up), "")
        runner.check("map-confirm", KeyboardInputMapping.screenAction(for: .confirm) == .confirm, "")
        runner.check("map-back", KeyboardInputMapping.screenAction(for: .back) == .cancel, "")
        runner.check("map-lb", KeyboardInputMapping.screenAction(for: .seek(deltaMs: -10_000)) == .pagePrev,
                     "LB→pagePrev")
        runner.check("map-rb", KeyboardInputMapping.screenAction(for: .seek(deltaMs: 10_000)) == .pageNext,
                     "RB→pageNext")
        runner.check("map-trigger-ignored",
                     KeyboardInputMapping.screenAction(for: .seek(deltaMs: -60_000)) == nil, "LT 不消费")
        runner.check("map-rt-delete",
                     KeyboardInputMapping.screenAction(for: .seek(deltaMs: 60_000)) == .press("delete"),
                     "RT→退格")
        runner.check("map-playpause-ignored",
                     KeyboardInputMapping.screenAction(for: .playPause) == nil, "")
        runner.check("haptic-move", KeyboardInputMapping.hapticLevel(for: .move(.up)) == .selection, "")
        runner.check("haptic-confirm", KeyboardInputMapping.hapticLevel(for: .confirm) == .confirm, "")
        runner.check("haptic-paging", KeyboardInputMapping.hapticLevel(for: .seek(deltaMs: 10_000)) == .selection, "")
        runner.check("haptic-rt", KeyboardInputMapping.hapticLevel(for: .seek(deltaMs: 60_000)) == .selection, "")
        runner.check("haptic-playpause-none", KeyboardInputMapping.hapticLevel(for: .playPause) == nil, "")
    }

    // MARK: - 真窗口耗时测量

    @MainActor
    private static func runWindowMeasure(tablePath: String?) async -> Int32 {
        let table: PinyinTable
        do {
            table = try loadTable(path: tablePath)
        } catch {
            report(error)
            return 1
        }
        let app = NSApplication.shared
        guard !app.isRunning else {
            M09Console.error("窗口测量需在 App 事件循环启动前调用（NSApp 已在运行）")
            return 1
        }
        app.setActivationPolicy(.accessory)
        M09Console.line("\(KeyboardStrings.Probe.windowMeasureTitle)")
        let initMemoryBefore = KeyboardMetrics.footprintBytes()
        let initStart = DispatchTime.now().uptimeNanoseconds
        let presenter: ScreenKeyboardPresenter
        do {
            presenter = try ScreenKeyboardPresenter(log: NullM09Log(), table: table)
        } catch {
            report(error)
            return 1
        }
        let initMs = milliseconds(since: initStart)
        let initMemoryDeltaMB = KeyboardMetrics.megabytes(KeyboardMetrics.footprintBytes() - initMemoryBefore)

        var latencies: [Double] = []
        var memoryDeltas: [Int] = []
        var endToEndTimes: [Double] = []
        for _ in 0..<3 {
            let cancelTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 600_000_000)
                if presenter.isPresenting { _ = presenter.handle(.back) }
            }
            let begin = DispatchTime.now().uptimeNanoseconds
            _ = await presenter.present(initial: "测量", prompt: KeyboardStrings.title, mode: .text)
            _ = await cancelTask.value
            endToEndTimes.append(milliseconds(since: begin))
            latencies.append(presenter.lastOpenLatencyMs)
            memoryDeltas.append(presenter.lastMemoryDeltaBytes)
        }
        let medianLatency = median(latencies)
        let medianMemoryBytes = Int(median(memoryDeltas.map(Double.init)))
        let medianMemoryMB = KeyboardMetrics.megabytes(medianMemoryBytes)
        let medianEndToEnd = median(endToEndTimes)
        M09Console.line("\(KeyboardStrings.Probe.metricLine) \(KeyboardStrings.Probe.windowOpenLatency)=" +
                        "\(format(medianLatency)) runs=\(latencies.map(format).joined(separator: "/")) " +
                        "initMs=\(format(initMs)) initMemDeltaMB=\(format(initMemoryDeltaMB)) " +
                        "\(KeyboardStrings.Probe.windowMemoryDelta)=\(format(medianMemoryMB)) " +
                        "endToEndMs=\(format(medianEndToEnd))")
        return 0
    }

    // MARK: - 交互演示

    @MainActor
    private static func runInteractive(gamepad: (any M09ActionSource)?, tablePath: String?) async -> Int32 {
        let table: PinyinTable
        do {
            table = try loadTable(path: tablePath)
        } catch {
            report(error)
            return 1
        }
        let controller = KeyboardProbeController(table: table, gamepad: gamepad)
        return await controller.run()
    }

    @MainActor
    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }
}

// MARK: - 自检记录器

/// 自检结果记录器。
///
/// - Note: PASS/FAIL 写标准输出，便于 check.sh 解析与人工核对。
@MainActor
private final class CheckRunner {
    private(set) var passed = 0
    private(set) var failed = 0

    /// 记录一条断言。
    ///
    /// - Parameters:
    ///   - identifier: 断言标识（英文短横线）。
    ///   - condition: 是否通过。
    ///   - detail: 数字/证据说明。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 失败不会中断后续断言，便于一次看到全部问题。
    func check(_ identifier: String, _ condition: Bool, _ detail: String = "") {
        let suffix = detail.isEmpty ? "" : " " + detail
        if condition {
            passed += 1
            M09Console.line("\(KeyboardStrings.Probe.pass) \(identifier)\(suffix)")
        } else {
            failed += 1
            M09Console.line("\(KeyboardStrings.Probe.fail) \(identifier)\(suffix)")
        }
    }

    /// 断言闭包抛出 `MTError` 且错误码为 `dependencyUnavailable`。
    ///
    /// - Parameters:
    ///   - identifier: 断言标识。
    ///   - body: 应抛错的闭包。
    /// - Returns: 无。
    /// - Throws: 无。
    /// - Note: 用于验证非法词表被拒绝。
    func checkThrowsMTError(_ identifier: String, _ body: () throws -> Void) {
        do {
            try body()
            check(identifier, false, "未抛错")
        } catch let error as MTError {
            check(identifier, error.code == MTErrorCode.dependencyUnavailable.rawValue,
                  "code=\(error.code) message=\(error.message)")
        } catch {
            check(identifier, false, "错误类型不符")
        }
    }
}

// MARK: - 交互探针状态与视图

/// 交互探针的可观察状态。
@MainActor
private final class KeyboardProbeStatus: ObservableObject {
    /// 状态行（输入过程/提示）。
    @Published var line = KeyboardStrings.Probe.interactiveStatus
    /// 结果行（提交后显示“搜索成功（模拟）”）。
    @Published var result = ""
}

/// 交互探针界面：极简状态条 + 屏幕键盘本体 + 左下角图标化按键示意。
///
/// - Note: 按键示意只用 SF Symbols 与键帽徽标，不放大段说明文字；字号刻意压到 12pt，
///   位置固定在键盘左下角，避免遮挡按键网格。
private struct KeyboardProbeView: View {
    @ObservedObject var model: KeyboardModel
    @ObservedObject var status: KeyboardProbeStatus
    let prompt: String
    let onAction: (ScreenKeyboardAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScreenKeyboardView(model: model, prompt: prompt, onAction: onAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            LinearGradient(colors: [KeyboardDesign.background, Color(.sRGB, white: 0.075, opacity: 1)],
                           startPoint: .top, endPoint: .bottom)
        )
        .environment(\.colorScheme, .dark)
    }

    /// 顶部一行：应用标题 + 右侧状态药丸（输入中/搜索成功）。
    private var header: some View {
        HStack(spacing: KeyboardDesign.space16) {
            Text(KeyboardStrings.Probe.interactiveTitle)
                .font(.system(size: 22, weight: .semibold, design: .rounded))
                .foregroundStyle(KeyboardDesign.primaryText)
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Circle()
                    .fill(status.result.isEmpty ? KeyboardDesign.secondaryText.opacity(0.7) : KeyboardDesign.success)
                    .frame(width: 7, height: 7)
                Text(status.result.isEmpty ? status.line : status.result)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(status.result.isEmpty ? KeyboardDesign.secondaryText : KeyboardDesign.success)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.white.opacity(0.06)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
        }
        .padding(.horizontal, KeyboardDesign.panelPadding)
        .padding(.top, 10)
        .padding(.bottom, 2)
    }
}

/// 左下角按键示意：纯图标 + 键帽徽标，小字号，不遮挡键网格。
struct KeyboardProbeLegend: View {
    var secure = false
    var body: some View {
        HStack(spacing: 14) {
            item(KeyboardStrings.Probe.legendPad) { Image(systemName: "dpad.fill") }
            item(KeyboardStrings.Probe.legendConfirm) { keycap("A") }
            item(KeyboardStrings.Probe.legendBack) { keycap("B") }
            item(KeyboardStrings.Probe.legendPage) { keycap("LB/RB") }
            item(KeyboardStrings.Probe.legendDelete) { keycap("RT") }
            item(KeyboardStrings.Probe.legendHaptic) { Image(systemName: "waveform") }
            divider
            if !secure { item(KeyboardStrings.Probe.legendKeyboard) { Image(systemName: "keyboard") } }
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(KeyboardDesign.secondaryText)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.white.opacity(0.07), lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: secure ? "方向移动，A 确认、B 返回、RT 退格。" : KeyboardStrings.Probe.legendAccessibility))
    }

    /// 一个图例项：键帽/图标 + 10pt 短标签（比纯图标更直白，又不占地方）。
    private func item<Glyph: View>(_ label: String, @ViewBuilder glyph: () -> Glyph) -> some View {
        HStack(spacing: 4) {
            glyph()
                .font(.system(size: 11, weight: .semibold))
            Text(verbatim: label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(KeyboardDesign.secondaryText.opacity(0.95))
        }
    }

    /// 键帽徽标：小圆角方块 + 等宽小字。
    private func keycap(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .bold, design: .rounded))
            .foregroundStyle(KeyboardDesign.primaryText.opacity(0.92))
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.white.opacity(0.10)))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
    }

    private var divider: some View {
        Rectangle().fill(Color.white.opacity(0.10)).frame(width: 1, height: 12).padding(.horizontal, 2)
    }
}

/// 交互探针窗口控制器。
///
/// - Note: 负责建档、NSEvent 物理键盘、手柄动作消费与退出；窗口只本地呈现。
@MainActor
private final class KeyboardProbeController: NSObject, NSWindowDelegate {
    private let model: KeyboardModel
    private let status = KeyboardProbeStatus()
    private let gamepad: (any M09ActionSource)?
    /// 手柄触觉能力；不支持时为 nil（物理键盘/无手柄场景不反馈）。
    private let haptics: (any M09HapticFeedback)?
    private var window: KeyboardWindow?
    private var eventMonitor: Any?
    private var gamepadTask: Task<Void, Never>?
    private var finished = false
    private var exitCode: Int32 = 0
    private var openLatencyMs: Double = 0
    private var openMemoryDelta = 0

    init(table: PinyinTable, gamepad: (any M09ActionSource)?) {
        self.model = KeyboardModel(table: table)
        self.gamepad = gamepad
        self.haptics = gamepad as? (any M09HapticFeedback)
        super.init()
        model.loadInitial(text: "", mode: .text)
    }

    /// 打开演示窗口并运行事件循环，直到用户提交/退出。
    ///
    /// - Returns: 退出码（正常退出为 0）。
    /// - Throws: 无。
    /// - Note: 若 App 事件循环已在运行则返回错误；否则自行 run/stop。
    func run() async -> Int32 {
        let app = NSApplication.shared
        guard !app.isRunning else {
            M09Console.error("交互探针需在 App 事件循环启动前调用（NSApp 已在运行）")
            return 1
        }
        app.setActivationPolicy(.regular)
        start()
        NSApplication.shared.run()
        cleanup()
        M09Console.line(KeyboardStrings.Probe.interactiveExit)
        return exitCode
    }

    private func start() {
        let memoryBefore = KeyboardMetrics.footprintBytes()
        let begin = DispatchTime.now().uptimeNanoseconds
        let view = KeyboardProbeView(model: model, status: status,
                                     prompt: KeyboardStrings.title) { [weak self] action in
            self?.apply(action)
        }
        let frame = probeWindowFrame()
        let window = KeyboardWindow(contentRect: frame, styleMask: [.borderless],
                                    backing: .buffered, defer: false)
        window.level = .floating
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.delegate = self
        let hosting = NSHostingView(rootView: view)
        hosting.sizingOptions = []
        window.contentView = hosting
        self.window = window
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        NSApplication.shared.activate(ignoringOtherApps: true)
        openLatencyMs = Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000
        openMemoryDelta = KeyboardMetrics.footprintBytes() - memoryBefore
        let openMsText = String(format: "%.2f", openLatencyMs)
        let openMemText = String(format: "%.2f", KeyboardMetrics.megabytes(openMemoryDelta))
        M09Console.line("\(KeyboardStrings.Probe.metricLine) " +
                        "\(KeyboardStrings.Probe.windowOpenLatency)=\(openMsText) " +
                        "\(KeyboardStrings.Probe.windowMemoryDelta)=\(openMemText)")
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // NSEvent 不是 Sendable：先把 Sendable 字段取出，再在主线程内解释，避免把事件对象跨隔离域传递。
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags
            let characters = event.charactersIgnoringModifiers
            let consumed = MainActor.assumeIsolated {
                self.handleKey(keyCode: keyCode, modifiers: modifiers, characters: characters)
            }
            return consumed ? nil : event
        }
        if let gamepad {
            gamepadTask = Task { [weak self] in
                guard let self else { return }
                for await action in gamepad.actions() {
                    await self.consume(gamepadAction: action)
                }
            }
        }
    }

    private func probeWindowFrame() -> NSRect {
        let fallback = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? fallback
        return CGRect(x:visible.minX,y:visible.minY,width:visible.width,height:min(visible.height,max(400,min(856,visible.height*0.94))))
    }

    private func apply(_ action: ScreenKeyboardAction) {
        guard !finished else { return }
        switch model.handle(action) {
        case .changed:
            status.line = "\(KeyboardStrings.Probe.interactiveStatus) · \(model.pageTitle)"
        case .commit:
            status.result = KeyboardStrings.Probe.interactiveSearchSuccess
            status.line = KeyboardStrings.Probe.interactiveSearchSuccess
        case .cancel:
            status.line = KeyboardStrings.Probe.interactiveCancelText
            finish()
        }
    }

    private func consume(gamepadAction: M09InputAction) async {
        guard let mapped = KeyboardInputMapping.screenAction(for: gamepadAction) else { return }
        // 现场反馈：每次键盘上下文消费手柄动作时给一下很轻的震动提示（选择/确认两档）。
        if let level = KeyboardInputMapping.hapticLevel(for: gamepadAction) {
            haptics?.pulse(level)
        }
        apply(mapped)
    }

    private func handleKey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, characters: String?) -> Bool {
        guard window?.isKeyWindow == true else { return false }
        let blocked: NSEvent.ModifierFlags = [.command, .control, .option]
        guard modifiers.intersection(blocked).isEmpty else { return false }
        switch keyCode {
        case 51:
            apply(.press("delete"))
        case 123:
            apply(.press("cursorLeft"))
        case 124:
            apply(.press("cursorRight"))
        case 125:
            apply(.navigate(.down))
        case 126:
            apply(.navigate(.up))
        case 36, 76:
            apply(.press("submit"))
        case 53:
            apply(.cancel)
        default:
            guard let characters, !characters.isEmpty else { return false }
            apply(.insertText(characters))
        }
        return true
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        gamepadTask?.cancel()
        gamepadTask = nil
        window?.delegate = nil
        window?.orderOut(nil)
        window?.close()
        window = nil
        if NSApplication.shared.isRunning { NSApplication.shared.stop(nil) }
    }

    private func cleanup() {
        if !finished { finish() }
    }

    func windowWillClose(_ notification: Notification) {
        if !finished { finish() }
    }
}
