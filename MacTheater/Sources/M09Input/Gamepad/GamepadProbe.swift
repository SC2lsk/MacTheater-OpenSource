// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: GamepadProbe.swift · 责任: --probe-gamepad 命令行探针（设备/映射/语义动作/断连提示/空闲 CPU 自报）

import ContractKit
import CoreKit
import Darwin
import Foundation

/// 手柄探针。供 MTApp 在 `--role ui --probe-gamepad` 时调用。
///
/// - 打印已连接设备（id/厂商/类别/电量/连接方式）与生效映射；
/// - 先空闲 `--idle-seconds` 秒并用 `getrusage` 自报 CPU%，作为「空闲 CPU <0.3%」证据；
/// - 逐条打印语义动作（时间戳/来源按键/是否重复）与状态（断连提示、重连、低电量、延迟、映射回退）；
/// - 支持 `--once`、`--timeout` 非交互退出，`--mapping-file` / `--config` 隔离验收。
/// - Note: 输出只走 `M09Console`（文件句柄），不产生被门禁禁止的 `print` 调用。
public enum GamepadProbe {
    /// 用真实 GameController 后端运行探针。
    ///
    /// - Parameter arguments: `--probe-gamepad` 之后的参数。
    /// - Returns: 进程退出码；0 正常、2 参数错误、65 映射文件错误、78 配置打不开。
    /// - Throws: 无；错误转为退出码与 stderr 提示。
    /// - Note: 无手柄时也会正常运行：设备列表为空属正常，热插拔后自动出现在状态流里。
    public static func run(arguments: [String]) async -> Int32 {
        await run(arguments: arguments, backend: nil)
    }

    /// 用可注入后端运行探针（隔离测试与自动化用）。
    ///
    /// - Parameters:
    ///   - arguments: `--probe-gamepad` 之后的参数。
    ///   - backend: 后端；`nil` 表示使用真实 `GameControllerBackend`。
    /// - Returns: 进程退出码。
    /// - Throws: 无。
    /// - Note: 注入假后端时无需真实手柄，用于验证打印格式与退出行为。
    public static func run(arguments: [String], backend injected: (any GamepadBackend)?) async -> Int32 {
        switch parse(arguments) {
        case .help:
            M09Console.line(GamepadStrings.probeUsage)
            return 0
        case .invalid(let reason):
            M09Console.error("\(GamepadStrings.probeUsageError)：\(reason)")
            M09Console.line(GamepadStrings.probeUsage)
            return 2
        case .options(let options):
            return await run(options: options, backend: injected)
        }
    }

    // MARK: - 参数

    private struct Options {
        var idleSeconds: Double = 10
        var timeoutSeconds: Double?
        var once = false
        var mappingFile: URL?
        var configFile: URL?
    }

    private enum ParseResult {
        case options(Options)
        case help
        case invalid(String)
    }

    private static func parse(_ arguments: [String]) -> ParseResult {
        var options = Options()
        var index = 0
        func date(_ raw: String) -> URL { URL(fileURLWithPath: (raw as NSString).expandingTildeInPath) }
        while index < arguments.count {
            switch arguments[index] {
            case "--help", "-h":
                return .help
            case "--idle-seconds":
                guard index + 1 < arguments.count, let value = Double(arguments[index + 1]), value >= 0 else {
                    return .invalid("--idle-seconds 需要非负数字")
                }
                options.idleSeconds = value
                index += 2
            case "--timeout":
                guard index + 1 < arguments.count, let value = Double(arguments[index + 1]), value > 0 else {
                    return .invalid("--timeout 需要正数秒")
                }
                options.timeoutSeconds = value
                index += 2
            case "--once":
                options.once = true
                index += 1
            case "--mapping-file":
                guard index + 1 < arguments.count, !arguments[index + 1].isEmpty else {
                    return .invalid("--mapping-file 需要路径")
                }
                options.mappingFile = date(arguments[index + 1])
                index += 2
            case "--config":
                guard index + 1 < arguments.count, !arguments[index + 1].isEmpty else {
                    return .invalid("--config 需要路径")
                }
                options.configFile = date(arguments[index + 1])
                index += 2
            default:
                return .invalid("未知参数 \(arguments[index])")
            }
        }
        return .options(options)
    }

    // MARK: - 主流程

    private static func run(options: Options, backend injected: (any GamepadBackend)?) async -> Int32 {
        let load: GamepadMappingLoad
        switch resolveMapping(options) {
        case .success(let resolved):
            load = resolved
        case .failure(let failure):
            M09Console.error(failure.message)
            return failure.exitCode
        }
        let backend = injected ?? GameControllerBackend()
        let source = GamepadInputSource(backend: backend, mapping: load.mapping, mappingIssues: load.issues)
        let statuses = source.statuses()
        let actions = source.actionEvents()
        source.start()
        let startedAt = ProcessInfo.processInfo.systemUptime
        M09Console.line(GamepadStrings.probeTitle)
        if load.usedFallback {
            for issue in load.issues {
                M09Console.line("\(GamepadStrings.mappingIssuePrefix)：\(issue)")
            }
        }
        return await withTaskGroup(of: Int32?.self) { group in
            group.addTask {
                await printStatuses(statuses, since: startedAt)
                return nil
            }
            group.addTask {
                await printActions(actions, since: startedAt, once: options.once)
                return options.once ? 0 : nil
            }
            if let timeout = options.timeoutSeconds {
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    return Int32(0)
                }
            }
            // 空闲测量放在消费任务启动之后：空闲期后端没有任何轮询，CPU 读数即为纯回调驱动证据。
            let cpuBefore = cpuSeconds()
            let wallBefore = ProcessInfo.processInfo.systemUptime
            try? await Task.sleep(nanoseconds: UInt64(max(0, options.idleSeconds) * 1_000_000_000))
            let cpuAfter = cpuSeconds()
            let wallAfter = ProcessInfo.processInfo.systemUptime
            let wall = wallAfter - wallBefore
            let cpuPercent = wall > 0 ? (cpuAfter - cpuBefore) / wall * 100 : 0
            M09Console.line(GamepadStrings.idleCPUTitle
                + GamepadStrings.idleCPULine(seconds: wall, cpuPercent: cpuPercent))
            printDevicesAndMapping(source: source, mapping: load.mapping)
            M09Console.line(GamepadStrings.waitingActions)
            for await code in group {
                if let code {
                    source.close()
                    group.cancelAll()
                    return code
                }
            }
            source.close()
            return 0
        }
    }

    // MARK: - 映射来源

    private struct MappingFailure: Error {
        let message: String
        let exitCode: Int32
    }

    private static func resolveMapping(_ options: Options) -> Result<GamepadMappingLoad, MappingFailure> {
        if let file = options.mappingFile {
            do {
                return .success(try GamepadMapping.load(fileURL: file))
            } catch {
                return .failure(MappingFailure(
                    message: "读取映射文件失败：\(error.localizedDescription)", exitCode: 65))
            }
        }
        if let config = options.configFile {
            do {
                let store = try ConfigStore(fileURL: config)
                return .success(GamepadMapping.load(from: store))
            } catch {
                return .failure(MappingFailure(
                    message: "打开配置文件失败：\(error.localizedDescription)", exitCode: 78))
            }
        }
        guard let store = try? ConfigStore(fileURL: MTConfigPath.fileURL) else {
            // 配置客户端不可用时退回默认映射；探针仍可展示设备与动作。
            return .success(GamepadMappingLoad(mapping: .default, issues: []))
        }
        return .success(GamepadMapping.load(from: store))
    }

    // MARK: - 打印

    private static func printDevicesAndMapping(source: GamepadInputSource, mapping: GamepadMapping) {
        M09Console.line(GamepadStrings.devicesTitle)
        let devices = source.devices()
        if devices.isEmpty {
            M09Console.line("  " + GamepadStrings.noDevicesHint)
        } else {
            for device in devices {
                M09Console.line("  " + GamepadStrings.deviceLine(device))
            }
        }
        M09Console.line(GamepadStrings.effectiveMappingTitle)
        for button in GamepadButton.allCases {
            guard let action = mapping.action(for: button) else { continue }
            let token = mapping.jsonObject[button.configName] ?? ""
            M09Console.line("  " + GamepadStrings.mappingLine(
                button: button, actionToken: token, actionName: GamepadStrings.actionName(action)))
        }
    }

    private static func printStatuses(_ stream: AsyncStream<M09InputStatus>, since startedAt: TimeInterval) async {
        for await status in stream {
            let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
            M09Console.line(GamepadStrings.statusLine(status, elapsed: elapsed))
        }
    }

    private static func printActions(
        _ stream: AsyncStream<GamepadActionEvent>,
        since startedAt: TimeInterval,
        once: Bool
    ) async {
        for await event in stream {
            let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
            M09Console.line(GamepadStrings.actionLine(event, elapsed: elapsed))
            if once { return }
        }
    }

    // MARK: - CPU 自报

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
        return user + system
    }
}
