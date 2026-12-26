// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: PinyinTable.swift · 责任: 随包拼音词表加载、结构校验与候选索引（拼写 / T9 前缀桶）

import ContractKit
import Foundation

/// 单个汉字条目。
///
/// - Note: 内部数据模型；按常用度降序存放，索引里只存它在本数组中的下标。
struct PinyinCharacter: Sendable, Equatable {
    /// 汉字本身（单字符）。
    let character: String
    /// 常用度（越大越常用），用于候选排序。
    let frequency: Int
    /// 全部可匹配拼写（主拼写在前，去重）。
    let spellings: [String]
}

/// 单个词条。
///
/// - Note: 内部数据模型；按词频降序存放。
struct PinyinWord: Sendable, Equatable {
    /// 词本身（2–4 个汉字）。
    let word: String
    /// 全部可匹配拼写（去重）。
    let spellings: [String]
    /// 词频（越大越常用）。
    let frequency: Int
}

/// 随包拼音词表（3500 个一级常用字 + 万余常用词 + 405 个无调音节）。
///
/// - Note: 值类型、不可变、`Sendable`；加载后供屏幕键盘做候选查询。数据不写入代码字符串，
///   运行时从 `Resources/m09/pinyin3500.json` 读取（见 `PinyinResourceLocator`）。
///   候选排序：单字按常用度降序、词组按词频降序；同拼音的精确词优先于精确字，再是前缀匹配。
///   加载流程：JSON 解码 → 结构校验 → 按频率降序排序 → 建拼写/T9 精确索引与前缀桶
///   （一次完成，App 启动时加载一次即可；前缀查询不依赖全局排序，避免启动期 O(n log n) 字符串排序）。
public struct PinyinTable: Sendable {
    /// 数据要求的一级常用字数量。
    public static let expectedCharacterCount = 3500
    /// 数据要求的最少词条数量。
    public static let minimumWordCount = 10000
    /// 候选查询默认上限（防止一次返回过多字符串）。
    public static let defaultCandidateLimit = 160
    /// 前缀桶的键长：拼写按前 2 个字母分桶，T9 按前 3 个数字分桶。
    private static let spellingBucketLength = 2
    private static let t9BucketLength = 3

    /// 数据文件格式版本。
    ///
    /// - Note: 只读；来自 JSON 的 `version` 字段。
    public let version: Int
    /// 实际加载的汉字数量。
    ///
    /// - Note: 只读；加载时校验必须等于 3500。
    public let characterCount: Int
    /// 实际加载的词条数量。
    ///
    /// - Note: 只读；加载时校验必须不少于 10000。
    public let wordCount: Int
    /// 无调音节集合（升序）。
    ///
    /// - Note: 只读；随包数据为 405 个。
    public let syllables: [String]

    private let characters: [PinyinCharacter]
    private let words: [PinyinWord]
    private let characterFrequencies: [Int]
    private let wordFrequencies: [Int]
    private let characterIDsBySpelling: [String: [Int]]
    private let wordIDsBySpelling: [String: [Int]]
    private let characterIDsByT9: [String: [Int]]
    private let wordIDsByT9: [String: [Int]]
    private let characterSpellingBuckets: [String: [String]]
    private let wordSpellingBuckets: [String: [String]]
    private let characterT9Buckets: [String: [String]]
    private let wordT9Buckets: [String: [String]]

    /// 从定位到的随包数据加载词表。
    ///
    /// - Parameter environment: 环境变量表；默认取进程环境。可用 `MT_M09_PINYIN_TABLE` 覆盖文件路径。
    /// - Returns: 已完成结构校验与索引构建的词表。
    /// - Throws: `MTError(code: .dependencyUnavailable)`：文件缺失、读取失败、JSON 非法或结构不符合要求。
    /// - Note: 同步加载约 380KB JSON；建议在 App 启动时调用一次并复用，不要在每次开键盘时重复加载。
    public static func load(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> PinyinTable {
        let url = try PinyinResourceLocator.locateOrThrow(environment: environment)
        return try load(from: url)
    }

    /// 从指定文件加载词表。
    ///
    /// - Parameter url: `pinyin3500.json` 的文件 URL（测试可直接传真实资源路径）。
    /// - Returns: 已完成结构校验与索引构建的词表。
    /// - Throws: `MTError(code: .dependencyUnavailable)`：读取/解析失败或结构不符合 3500 字 / ≥10000 词 / 音节非空。
    /// - Note: 只读文件；不写任何缓存。错误 detail 只含文件名，不含绝对路径。
    public static func load(from url: URL) throws -> PinyinTable {
        let data: Data
        do {
            data = try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            throw MTError(code: .dependencyUnavailable,
                          message: KeyboardStrings.Errors.tableReadFailed,
                          detail: "文件：\(url.lastPathComponent)")
        }
        let raw: RawTable
        do {
            raw = try JSONDecoder().decode(RawTable.self, from: data)
        } catch {
            throw MTError(code: .dependencyUnavailable,
                          message: KeyboardStrings.Errors.tableDecodeFailed,
                          detail: "文件：\(url.lastPathComponent)")
        }
        return try build(from: raw)
    }

    /// 返回单个拼写的候选汉字（按常用度降序）。
    ///
    /// - Parameter spelling: 无声调小写拼写，如 `xing`。
    /// - Returns: 候选汉字数组；无匹配返回空数组。
    /// - Throws: 无。
    /// - Note: O(1) 字典查询；返回顺序稳定。
    public func characterCandidates(forSpelling spelling: String) -> [String] {
        guard let normalized = Self.normalizedSpelling(spelling),
              let ids = characterIDsBySpelling[normalized] else { return [] }
        return ids.map { characters[$0].character }
    }

    /// 返回单个拼写的候选词（按词频降序）。
    ///
    /// - Parameter spelling: 无声调小写拼写，如 `xingji`。
    /// - Returns: 候选词数组；无匹配返回空数组。
    /// - Throws: 无。
    /// - Note: O(1) 字典查询；返回顺序稳定。
    public func wordCandidates(forSpelling spelling: String) -> [String] {
        guard let normalized = Self.normalizedSpelling(spelling),
              let ids = wordIDsBySpelling[normalized] else { return [] }
        return ids.map { words[$0].word }
    }

    /// 查询拼音组合串的候选（精确词 → 精确字 → 前缀词 → 前缀字）。
    ///
    /// - Parameters:
    ///   - composition: 组合串。全为数字时按 T9 处理，否则按拼音拼写处理。
    ///   - limit: 返回上限，必须大于 0。
    /// - Returns: 去重后的候选字符串数组；无匹配返回空数组。
    /// - Throws: 无。
    /// - Note: 前缀匹配用 2 字母桶定位候选键，单次查询不随词表规模做全局排序。
    public func candidates(forComposition composition: String,
                            limit: Int = PinyinTable.defaultCandidateLimit) -> [String] {
        guard limit > 0, !composition.isEmpty else { return [] }
        if composition.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return candidates(forT9: composition, limit: limit)
        }
        guard let spelling = Self.normalizedSpelling(composition) else { return [] }
        var output: [String] = []
        var seen = Set<String>()
        func append(_ text: String) {
            guard output.count < limit, seen.insert(text).inserted else { return }
            output.append(text)
        }
        for id in wordIDsBySpelling[spelling] ?? [] { append(words[id].word) }
        for id in characterIDsBySpelling[spelling] ?? [] { append(characters[id].character) }
        if output.count < limit {
            for id in prefixSpellingIDs(spelling, buckets: wordSpellingBuckets, index: wordIDsBySpelling,
                                        frequencies: wordFrequencies) {
                append(words[id].word)
            }
        }
        if output.count < limit {
            for id in prefixSpellingIDs(spelling, buckets: characterSpellingBuckets,
                                        index: characterIDsBySpelling,
                                        frequencies: characterFrequencies) {
                append(characters[id].character)
            }
        }
        return output
    }

    /// 查询 T9 数字串的候选（精确词 → 精确字 → 前缀词 → 前缀字）。
    ///
    /// - Parameters:
    ///   - digits: 只含 2–9 的数字串，如 `946454`（对应 `xingji`）。
    ///   - limit: 返回上限，必须大于 0。
    /// - Returns: 去重后的候选字符串数组；无匹配返回空数组。
    /// - Throws: 无。
    /// - Note: T9 映射为 abc→2 … wxyz→9（v 归 8）；非 2–9 字符返回空数组。
    ///   前缀匹配用 3 数字桶定位候选拼写键，再按真实拼写做前缀过滤。
    public func candidates(forT9 digits: String,
                            limit: Int = PinyinTable.defaultCandidateLimit) -> [String] {
        guard limit > 0, !digits.isEmpty else { return [] }
        guard digits.allSatisfy({ $0.isASCII && $0 >= "2" && $0 <= "9" }) else { return [] }
        var output: [String] = []
        var seen = Set<String>()
        func append(_ text: String) {
            guard output.count < limit, seen.insert(text).inserted else { return }
            output.append(text)
        }
        for id in wordIDsByT9[digits] ?? [] { append(words[id].word) }
        for id in characterIDsByT9[digits] ?? [] { append(characters[id].character) }
        if output.count < limit {
            for id in prefixT9IDs(digits, buckets: wordT9Buckets, index: wordIDsBySpelling,
                                  frequencies: wordFrequencies) {
                append(words[id].word)
            }
        }
        if output.count < limit {
            for id in prefixT9IDs(digits, buckets: characterT9Buckets, index: characterIDsBySpelling,
                                  frequencies: characterFrequencies) {
                append(characters[id].character)
            }
        }
        return output
    }

    /// 把无声调拼写转换为 T9 数字串。
    ///
    /// - Parameter spelling: 小写 a-z（含 v）拼写，如 `xingji`。
    /// - Returns: 数字串，如 `946454`；含非 a-z 字符时返回空串。
    /// - Throws: 无。
    /// - Note: 纯函数；映射 abc→2、def→3、ghi→4、jkl→5、mno→6、pqrs→7、tuv→8、wxyz→9，v 归 8。
    public static func t9Digits(for spelling: String) -> String {
        var output = ""
        output.reserveCapacity(spelling.count)
        for scalar in spelling.lowercased().unicodeScalars {
            switch scalar.value {
            case 97...99: output.append("2") // a b c
            case 100...102: output.append("3") // d e f
            case 103...105: output.append("4") // g h i
            case 106...108: output.append("5") // j k l
            case 109...111: output.append("6") // m n o
            case 112...115: output.append("7") // p q r s
            case 116...118: output.append("8") // t u v
            case 119...122: output.append("9") // w x y z
            default: return ""
            }
        }
        return output
    }

    // MARK: - JSON 解码结构

    /// 词表 JSON 根结构。
    private struct RawTable: Decodable {
        let version: Int
        let charCount: Int?
        let chars: [RawCharacter]
        let words: [RawWord]
        let syllables: [String]
    }

    /// `chars[i] = [汉字, 主拼写, 常用度, 其他拼写*]`。
    private struct RawCharacter: Decodable {
        let character: String
        let spelling: String
        let frequency: Int
        let alternatives: [String]

        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            character = try container.decode(String.self)
            spelling = try container.decode(String.self)
            frequency = try container.decode(Int.self)
            alternatives = container.isAtEnd ? [] : (try? container.decode([String].self)) ?? []
        }
    }

    /// `words[i] = [词, 可匹配拼写数组, 词频]`。
    private struct RawWord: Decodable {
        let word: String
        let spellings: [String]
        let frequency: Int

        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            word = try container.decode(String.self)
            spellings = try container.decode([String].self)
            frequency = try container.decode(Int.self)
        }
    }

    // MARK: - 构建

    /// 校验解码后的原始结构并构建索引。
    ///
    /// - Parameter raw: 解码后的 JSON 原始结构。
    /// - Returns: 词表。
    /// - Throws: `MTError(code: .dependencyUnavailable)`：任一结构校验失败。
    /// - Note: 校验顺序：字符数 → 词条数 → 音节 → 逐条解析 → 按频率排序 → 精确索引 → 前缀桶。
    ///   先按频率降序排序再建索引，可让每个键的 id 数组天然按常用度/词频降序。
    private static func build(from raw: RawTable) throws -> PinyinTable {
        guard raw.chars.count == expectedCharacterCount,
              raw.charCount == nil || raw.charCount == expectedCharacterCount else {
            throw MTError(code: .dependencyUnavailable,
                          message: KeyboardStrings.Errors.tableCharCountMismatch,
                          detail: "实际 \(raw.chars.count) 字，声明 \(raw.charCount.map(String.init) ?? "缺失") 字")
        }
        guard raw.words.count >= minimumWordCount else {
            throw MTError(code: .dependencyUnavailable,
                          message: KeyboardStrings.Errors.tableWordCountTooLow,
                          detail: "实际 \(raw.words.count) 词")
        }
        guard !raw.syllables.isEmpty else {
            throw MTError(code: .dependencyUnavailable, message: KeyboardStrings.Errors.tableSyllablesEmpty)
        }

        var characters: [PinyinCharacter] = []
        characters.reserveCapacity(raw.chars.count)
        for item in raw.chars {
            guard item.character.count == 1,
                  let mainSpelling = normalizedSpelling(item.spelling),
                  item.frequency >= 0 else {
                throw MTError(code: .dependencyUnavailable, message: KeyboardStrings.Errors.tableEntryInvalid,
                              detail: "字典条目格式非法")
            }
            var spellings = [mainSpelling]
            for alternative in item.alternatives {
                guard let normalized = normalizedSpelling(alternative) else {
                    throw MTError(code: .dependencyUnavailable,
                                  message: KeyboardStrings.Errors.tableEntryInvalid, detail: "拼音含非法字符")
                }
                if !spellings.contains(normalized) { spellings.append(normalized) }
            }
            characters.append(PinyinCharacter(character: item.character, frequency: item.frequency,
                                              spellings: spellings))
        }

        var words: [PinyinWord] = []
        words.reserveCapacity(raw.words.count)
        for item in raw.words {
            guard !item.word.isEmpty, !item.spellings.isEmpty, item.frequency >= 0 else {
                throw MTError(code: .dependencyUnavailable, message: KeyboardStrings.Errors.tableEntryInvalid,
                              detail: "词条格式非法")
            }
            var spellings: [String] = []
            spellings.reserveCapacity(item.spellings.count)
            for rawSpelling in item.spellings {
                guard let normalized = normalizedSpelling(rawSpelling) else {
                    throw MTError(code: .dependencyUnavailable,
                                  message: KeyboardStrings.Errors.tableEntryInvalid, detail: "词组拼音含非法字符")
                }
                if !spellings.contains(normalized) { spellings.append(normalized) }
            }
            words.append(PinyinWord(word: item.word, spellings: spellings, frequency: item.frequency))
        }

        var syllables: [String] = []
        syllables.reserveCapacity(raw.syllables.count)
        var syllableSeen = Set<String>()
        for rawSyllable in raw.syllables {
            guard let normalized = normalizedSpelling(rawSyllable) else {
                throw MTError(code: .dependencyUnavailable,
                              message: KeyboardStrings.Errors.tableEntryInvalid, detail: "音节含非法字符")
            }
            if syllableSeen.insert(normalized).inserted { syllables.append(normalized) }
        }
        syllables.sort()

        // 按频率降序排序：索引数组天然有序（同频的相对顺序无所谓）。
        characters = sortByFrequencyDescending(characters, frequency: { $0.frequency })
        words = sortByFrequencyDescending(words, frequency: { $0.frequency })
        let characterFrequencies = characters.map(\.frequency)
        let wordFrequencies = words.map(\.frequency)

        var characterIDsBySpelling: [String: [Int]] = [:]
        characterIDsBySpelling.reserveCapacity(characters.count * 2)
        for (index, character) in characters.enumerated() {
            for spelling in character.spellings {
                characterIDsBySpelling[spelling, default: []].append(index)
            }
        }
        var wordIDsBySpelling: [String: [Int]] = [:]
        wordIDsBySpelling.reserveCapacity(words.count)
        for (index, word) in words.enumerated() {
            for spelling in word.spellings {
                wordIDsBySpelling[spelling, default: []].append(index)
            }
        }

        // 精确 T9 索引：按条目频率顺序追加，再压缩同一 T9 串内的相邻重复 id。
        var characterIDsByT9: [String: [Int]] = [:]
        for (index, character) in characters.enumerated() {
            for spelling in character.spellings {
                let digits = t9Digits(for: spelling)
                guard !digits.isEmpty else { continue }
                characterIDsByT9[digits, default: []].append(index)
            }
        }
        var wordIDsByT9: [String: [Int]] = [:]
        for (index, word) in words.enumerated() {
            for spelling in word.spellings {
                let digits = t9Digits(for: spelling)
                guard !digits.isEmpty else { continue }
                wordIDsByT9[digits, default: []].append(index)
            }
        }
        compactAdjacentDuplicates(&characterIDsByT9)
        compactAdjacentDuplicates(&wordIDsByT9)

        // 前缀桶：拼写按前 2 字母、T9 按前 3 数字分桶；查询时在桶内做前缀过滤，加载期无需全局排序。
        let characterSpellingBuckets = makeSpellingBuckets(characterIDsBySpelling)
        let wordSpellingBuckets = makeSpellingBuckets(wordIDsBySpelling)
        let characterT9Buckets = makeT9Buckets(characterIDsBySpelling)
        let wordT9Buckets = makeT9Buckets(wordIDsBySpelling)

        return PinyinTable(version: raw.version,
                           characterCount: characters.count,
                           wordCount: words.count,
                           syllables: syllables,
                           characters: characters,
                           words: words,
                           characterFrequencies: characterFrequencies,
                           wordFrequencies: wordFrequencies,
                           characterIDsBySpelling: characterIDsBySpelling,
                           wordIDsBySpelling: wordIDsBySpelling,
                           characterIDsByT9: characterIDsByT9,
                           wordIDsByT9: wordIDsByT9,
                           characterSpellingBuckets: characterSpellingBuckets,
                           wordSpellingBuckets: wordSpellingBuckets,
                           characterT9Buckets: characterT9Buckets,
                           wordT9Buckets: wordT9Buckets)
    }

    /// 按频率降序排序，用轻量 tuple 排序避免搬动含字符串的条目结构。
    ///
    /// - Parameter entries: 含 `frequency` 字段的条目数组。
    /// - Returns: 重排后的条目数组。
    /// - Throws: 无。
    /// - Note: 泛型内部实现；同频相对顺序不保证。
    private static func sortByFrequencyDescending<T>(_ entries: [T],
                                                     frequency: (T) -> Int) -> [T] {
        var order = entries.indices.map { (value: frequency(entries[$0]), index: $0) }
        order.sort { $0.value > $1.value }
        return order.map { entries[$0.index] }
    }

    /// 压缩索引数组内相邻重复的条目 id。
    ///
    /// - Parameter index: 键 → 条目 id（已按频率降序）。
    /// - Returns: 无（原地修改）。
    /// - Throws: 无。
    /// - Note: 同一 T9 串可能由同一条目的多个拼写产生；追加顺序保证重复必然相邻。
    private static func compactAdjacentDuplicates(_ index: inout [String: [Int]]) {
        for key in Array(index.keys) {
            guard let ids = index[key], ids.count > 1 else { continue }
            var compact: [Int] = []
            compact.reserveCapacity(ids.count)
            for id in ids where compact.last != id { compact.append(id) }
            index[key] = compact
        }
    }

    /// 构建拼写前缀桶。
    ///
    /// - Parameter index: 拼写 → 条目 id。
    /// - Returns: 前 2 字母（不足 2 时取全部）→ 拼写键数组。
    /// - Throws: 无。
    /// - Note: 桶内保留全部拼写键，查询时用 `hasPrefix` 过滤。
    private static func makeSpellingBuckets(_ index: [String: [Int]]) -> [String: [String]] {
        var buckets: [String: [String]] = [:]
        buckets.reserveCapacity(512)
        for key in index.keys {
            buckets[String(key.prefix(spellingBucketLength)), default: []].append(key)
        }
        return buckets
    }

    /// 构建 T9 前缀桶。
    ///
    /// - Parameter index: 拼写 → 条目 id。
    /// - Returns: 前 3 数字（不足 3 时取全部）→ 拼写键数组。
    /// - Throws: 无。
    /// - Note: 桶内保留拼写键（查询时换算 T9 再按前缀过滤），不复制 id 数组。
    private static func makeT9Buckets(_ index: [String: [Int]]) -> [String: [String]] {
        var buckets: [String: [String]] = [:]
        buckets.reserveCapacity(1024)
        for key in index.keys {
            let digits = t9Digits(for: key)
            guard !digits.isEmpty else { continue }
            buckets[String(digits.prefix(t9BucketLength)), default: []].append(key)
        }
        return buckets
    }

    // MARK: - 前缀查询

    /// 收集拼写前缀命中的条目 id（按频率降序）。
    ///
    /// - Parameters:
    ///   - prefix: 拼写前缀。
    ///   - buckets: 拼写前缀桶。
    ///   - index: 拼写 → 条目 id。
    ///   - frequencies: 条目 id → 频率。
    /// - Returns: 条目 id 数组（频率降序、去重）。
    /// - Throws: 无。
    /// - Note: 前缀长度 ≤2 时遍历匹配的桶键；更长时在 2 字母桶内做 `hasPrefix` 过滤。
    private func prefixSpellingIDs(_ prefix: String,
                                   buckets: [String: [String]],
                                   index: [String: [Int]],
                                   frequencies: [Int]) -> [Int] {
        var matchedKeys: [String] = []
        if prefix.count <= Self.spellingBucketLength {
            for (bucketKey, keys) in buckets where bucketKey.hasPrefix(prefix) {
                matchedKeys.append(contentsOf: keys)
            }
        } else if let keys = buckets[String(prefix.prefix(Self.spellingBucketLength))] {
            matchedKeys = keys.filter { $0.hasPrefix(prefix) }
        }
        return rankedIDs(matchedKeys, index: index, frequencies: frequencies)
    }

    /// 收集 T9 前缀命中的条目 id（按频率降序）。
    ///
    /// - Parameters:
    ///   - digits: T9 数字前缀。
    ///   - buckets: T9 前缀桶。
    ///   - index: 拼写 → 条目 id。
    ///   - frequencies: 条目 id → 频率。
    /// - Returns: 条目 id 数组（频率降序、去重）。
    /// - Throws: 无。
    /// - Note: 数字前缀 ≤3 时遍历匹配桶键（桶键即 T9 前缀）；更长时在 3 数字桶内换算真实 T9 再过滤。
    private func prefixT9IDs(_ digits: String,
                             buckets: [String: [String]],
                             index: [String: [Int]],
                             frequencies: [Int]) -> [Int] {
        var matchedKeys: [String] = []
        if digits.count <= Self.t9BucketLength {
            for (bucketKey, keys) in buckets where bucketKey.hasPrefix(digits) {
                matchedKeys.append(contentsOf: keys)
            }
        } else if let keys = buckets[String(digits.prefix(Self.t9BucketLength))] {
            matchedKeys = keys.filter { Self.t9Digits(for: $0).hasPrefix(digits) }
        }
        return rankedIDs(matchedKeys, index: index, frequencies: frequencies)
    }

    /// 把候选键集合展开成按频率降序的条目 id。
    ///
    /// - Parameters:
    ///   - keys: 拼写键数组。
    ///   - index: 拼写 → 条目 id。
    ///   - frequencies: 条目 id → 频率。
    /// - Returns: 条目 id 数组（频率降序、去重）。
    /// - Throws: 无。
    /// - Note: 仅在桶内做合并排序；桶规模远小于全表。
    private func rankedIDs(_ keys: [String], index: [String: [Int]], frequencies: [Int]) -> [Int] {
        var seen = Set<Int>()
        var matched: [(frequency: Int, id: Int)] = []
        for key in keys {
            for id in index[key] ?? [] where seen.insert(id).inserted {
                matched.append((frequencies[id], id))
            }
        }
        matched.sort { lhs, rhs in
            if lhs.frequency != rhs.frequency { return lhs.frequency > rhs.frequency }
            return lhs.id > rhs.id
        }
        return matched.map(\.id)
    }

    /// 把拼写规范化为小写 a-z（含 v）。
    ///
    /// - Parameter raw: 原始拼写。
    /// - Returns: 规范化拼写；含其他字符或为空时返回 `nil`。
    /// - Throws: 无。
    /// - Note: 纯函数；数据文件里的 ü 已由生成脚本记作 v。
    private static func normalizedSpelling(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        var needsLowercasing = false
        for byte in raw.utf8 {
            if byte >= 65, byte <= 90 {
                needsLowercasing = true
            } else if byte < 97 || byte > 122 {
                return nil
            }
        }
        return needsLowercasing ? raw.lowercased() : raw
    }
}
