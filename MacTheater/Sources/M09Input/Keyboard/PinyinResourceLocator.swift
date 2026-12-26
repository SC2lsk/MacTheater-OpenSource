// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: PinyinResourceLocator.swift · 责任: 按固定顺序定位随包拼音数据 pinyin3500.json

import ContractKit
import Foundation

/// 拼音数据文件定位器。
///
/// - Note: 优先显式测试环境覆写和正式 SwiftPM 资源包，其次兼容旧位置（第一个可读文件胜出）：
///   1. 环境变量 `MT_M09_PINYIN_TABLE`（绝对路径，调试/验收用）；
///   2. 可执行文件同级的 `Resources/m09/pinyin3500.json`（打包后的位置）；
///   3. 应用资源目录下的 `m09/pinyin3500.json`（App bundle）；
///   4. 当前工作目录的 `Resources/m09/pinyin3500.json`（`swift run` 开发态）；
///   5. 开发时可从当前工作目录解析；不嵌入编译机器的源码路径。
enum PinyinResourceLocator {
    /// 环境变量名：拼音数据文件的绝对路径。
    static let environmentKey = "MT_M09_PINYIN_TABLE"
    /// 相对资源路径。
    static let resourceRelativePath = "Resources/m09/pinyin3500.json"
    /// App bundle 内的相对资源路径。
    static let bundleResourceRelativePath = "m09/pinyin3500.json"

    /// 一个候选位置。
    struct Candidate {
        /// 文件 URL。
        let url: URL
        /// 面向错误详情的来源标签（不含绝对路径，避免泄漏用户名）。
        let label: String
    }

    /// 返回按优先级排列的候选位置。
    ///
    /// - Parameter environment: 环境变量表；默认取进程环境。
    /// - Returns: 去重后的候选位置（可能为空列表，也可能为空）。
    /// - Note: 纯计算，不访问文件系统。
    static func candidates(environment: [String: String] = ProcessInfo.processInfo.environment) -> [Candidate] {
        var result: [Candidate] = []
        var seen = Set<String>()

        func add(_ url: URL, _ label: String) {
            let standardized = url.standardizedFileURL
            guard seen.insert(standardized.path).inserted else { return }
            result.append(Candidate(url: standardized, label: label))
        }

        if let raw = environment[environmentKey], !raw.isEmpty {
            add(URL(fileURLWithPath: (raw as NSString).expandingTildeInPath), "环境变量 \(environmentKey)")
        }
        // SwiftPM's generated resource bundle is shipped alongside the CLI (or in an app's resources).
        // Avoid Bundle.module here: standalone source-only M09 checks deliberately do not create one.
        let bundleName = "MacTheater_M09Input.bundle"
        for parent in [Bundle.main.executableURL?.deletingLastPathComponent(), Bundle.main.resourceURL, Bundle.main.bundleURL].compactMap({ $0 }) {
            let bundle = parent.appendingPathComponent(bundleName, isDirectory: true)
            if let root = Bundle(url: bundle)?.resourceURL { add(root.appendingPathComponent(bundleResourceRelativePath), "SwiftPM 随包资源") }
            add(bundle.appendingPathComponent(bundleResourceRelativePath), "SwiftPM 随包资源")
        }
        let executableDirectory = Bundle.main.bundleURL
        add(executableDirectory.appendingPathComponent(resourceRelativePath), "可执行文件同级 Resources/m09")
        if let executable = Bundle.main.executableURL {
            add(executable.deletingLastPathComponent().appendingPathComponent(resourceRelativePath),
                "可执行文件同级 Resources/m09")
        }
        if let resources = Bundle.main.resourceURL {
            add(resources.appendingPathComponent(bundleResourceRelativePath), "应用资源目录")
        }
        add(URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(resourceRelativePath), "当前工作目录 Resources/m09")
        return result
    }

    /// 定位第一个可读的拼音数据文件。
    ///
    /// - Parameter environment: 环境变量表；默认取进程环境。
    /// - Returns: 命中的文件 URL 与来源标签。
    /// - Throws: 无。
    /// - Note: 只读探测；不创建目录、不修改文件。
    static func locate(environment: [String: String] = ProcessInfo.processInfo.environment)
        -> (url: URL, label: String)? {
        for candidate in candidates(environment: environment)
        where FileManager.default.isReadableFile(atPath: candidate.url.path) {
            return (candidate.url, candidate.label)
        }
        return nil
    }

    /// 定位拼音数据文件，失败时抛出契约错误。
    ///
    /// - Parameter environment: 环境变量表；默认取进程环境。
    /// - Returns: 可读的文件 URL。
    /// - Throws: `MTError(code: .dependencyUnavailable)`，message 为中文说明，detail 只含来源标签。
    /// - Note: detail 不写入绝对路径，避免日志出现用户名。
    static func locateOrThrow(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> URL {
        if let hit = locate(environment: environment) { return hit.url }
        let labels = candidates(environment: environment).map(\.label).joined(separator: "、")
        throw MTError(code: .dependencyUnavailable,
                      message: KeyboardStrings.Errors.tableMissing,
                      detail: KeyboardStrings.Errors.locatorTried + "；本次候选：" + labels)
    }
}
