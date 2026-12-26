// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: GamepadMapping.swift · 责任: 手柄按键 → 语义动作映射、配置键 m09.input.mapping 的读写与逐项回退

import ContractKit
import CoreKit
import Foundation

/// 手柄可映射的物理键与方向源。
///
/// - `a`/`b`/`x`/`y`：面键；`menu`（≡）/`start`：功能键；`lb`/`rb`：肩键；`lt`/`rt`：扳机。
/// - `dpad.*`：十字键四向；`leftStick.*`：左摇杆过死区后按主轴量化出的方向虚拟键。
/// - Note: 摇杆方向是输入源量化后的虚拟键，配置文件同样可以覆盖其映射。
public enum GamepadButton: String, Codable, Sendable, Equatable, CaseIterable {
    case a
    case b
    case x
    case y
    case menu
    case start
    case lb
    case rb
    case lt
    case rt
    case dpadUp = "dpad.up"
    case dpadDown = "dpad.down"
    case dpadLeft = "dpad.left"
    case dpadRight = "dpad.right"
    case leftStickUp = "leftStick.up"
    case leftStickDown = "leftStick.down"
    case leftStickLeft = "leftStick.left"
    case leftStickRight = "leftStick.right"

    /// 配置键里使用的名称。
    ///
    /// - Note: 与 `rawValue` 相同，形如 `dpad.up`、`leftStick.left`。
    public var configName: String { rawValue }
}

/// 映射读取结果。
public struct GamepadMappingLoad: Sendable, Equatable {
    /// 实际生效的映射。
    public let mapping: GamepadMapping
    /// 被逐项回退的中文说明；空数组表示配置合法或缺省。
    public let issues: [String]

    /// 是否发生了回退。
    ///
    /// - Note: 只要有一项非法就为 `true`；此时其余合法项仍然生效。
    public var usedFallback: Bool { !issues.isEmpty }

    /// 创建读取结果。
    ///
    /// - Parameters:
    ///   - mapping: 生效映射。
    ///   - issues: 回退说明数组。
    /// - Note: 一般由 `GamepadMapping.load` 系列方法产生，测试可直接构造。
    public init(mapping: GamepadMapping, issues: [String]) {
        self.mapping = mapping
        self.issues = issues
    }
}

/// 手柄映射：物理键 → 语义动作。持久化为配置键 `m09.input.mapping` 的 JSON 对象，值写动作名。
///
/// - Note: 只在输入源初始化时读取一次；运行中修改配置文件不生效，重启后生效。
public struct GamepadMapping: Codable, Sendable, Equatable {
    /// 配置键。
    public static let configKey = "m09.input.mapping"

    /// 默认映射。
    ///
    /// - 十字键四向与左摇杆四向 → `.move(方向)`；
    /// - A → `.confirm`，B → `.back`，Menu（≡）→ `.menu`，X → `.subtitle`，Y → `.audioTrack`；
    /// - LB → `.seek(-10s)`，RB → `.seek(+10s)`，LT → `.seek(-60s)`，RT → `.seek(+60s)`；
    /// - Start → `.playPause`。
    ///
    /// - Note: 默认值覆盖全部 18 个可映射键，任何键缺项都按默认回退。
    public static let `default` = GamepadMapping(actions: defaultActions())

    /// 生效的按键动作表。
    private var actions: [GamepadButton: M09InputAction]

    /// 以默认映射为基线应用覆盖项。
    ///
    /// - Parameter overrides: 需要覆盖的按键动作；未列出的按键保持默认。
    /// - Note: 用于代码内构造映射；配置文件读取请用 `load(from:)`。
    public init(overrides: [GamepadButton: M09InputAction] = [:]) {
        var merged = Self.defaultActions()
        for (button, action) in overrides { merged[button] = action }
        actions = merged
    }

    private init(actions: [GamepadButton: M09InputAction]) {
        self.actions = actions
    }

    /// 查询某个按键映射到的语义动作。
    ///
    /// - Parameter button: 物理键或摇杆方向虚拟键。
    /// - Returns: 映射动作；未配置该键时为 `nil`（默认映射不会出现）。
    /// - Throws: 无。
    /// - Note: 纯查询，O(1)，线程安全（值类型不可变）。
    public func action(for button: GamepadButton) -> M09InputAction? { actions[button] }

    /// 生效映射的 JSON 对象形式（键为按键名，值为动作名），供探针打印与持久化。
    ///
    /// - Returns: 按按键名排序的字符串字典。
    /// - Throws: 无。
    /// - Note: 动作名编码规则见 `save(to:)` 说明。
    public var jsonObject: [String: String] {
        var result: [String: String] = [:]
        for (button, action) in actions {
            result[button.rawValue] = GamepadActionToken.encode(action)
        }
        return result
    }

    /// 从解码器读取映射。
    ///
    /// - Parameter decoder: 解码器；期望 JSON 对象（按键名 → 动作名）。
    /// - Throws: JSON 结构不是字符串字典时抛 `DecodingError`。
    /// - Note: 未知按键、非法动作名逐项回退默认，不抛错；回退明细请用 `decode(jsonObject:)`。
    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode([String: String].self)
        actions = Self.decodeLenient(raw).mapping.actions
    }

    /// 编码为 JSON 对象。
    ///
    /// - Parameter encoder: 编码器。
    /// - Throws: 无。
    /// - Note: 输出键按字典序（编码器排序由调用方决定），值统一为动作名。
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(jsonObject)
    }

    /// 持久化映射到配置客户端。
    ///
    /// - Parameter config: 配置客户端；写入键 `m09.input.mapping`。
    /// - Throws: 键归属错误或 I/O 失败时抛 `MTError`。
    /// - Note: 动作名格式：`move.up`、`confirm`、`seek:-10000`、`seek:+10000`、`volumeDelta:0.05` 等。
    public func save(to config: any ConfigClient) async throws {
        try await config.set(Self.configKey, self)
    }

    /// 从配置客户端读取映射。
    ///
    /// - Parameter config: 配置客户端；读取键 `m09.input.mapping`。
    /// - Returns: 读取结果；键缺失时用默认映射且无回退说明。
    /// - Throws: 无（I/O/类型错误转为回退说明，不再外抛）。
    /// - Note: 只在输入源初始化时调用一次，运行中改配置不生效。
    public static func load(from config: any ConfigClient) -> GamepadMappingLoad {
        do {
            let raw = try config.value(Self.configKey, as: [String: String].self)
            return decode(jsonObject: raw)
        } catch let error as MTError where error.knownCode == .configKeyMissing {
            return GamepadMappingLoad(mapping: .default, issues: [])
        } catch {
            return GamepadMappingLoad(
                mapping: .default,
                issues: [GamepadStrings.mappingConfigUnreadable])
        }
    }

    /// 解析映射 JSON 对象并逐项回退默认。
    ///
    /// - Parameter jsonObject: 按键名 → 动作名的字符串字典。
    /// - Returns: 读取结果；未知按键与非法动作名写入 `issues` 并回退该键默认动作。
    /// - Throws: 无。
    /// - Note: 合法项照常生效，非法项不影响其他键。
    public static func decode(jsonObject: [String: String]) -> GamepadMappingLoad {
        let decoded = decodeLenient(jsonObject)
        return GamepadMappingLoad(mapping: decoded.mapping, issues: decoded.issues)
    }

    /// 从 JSON 文件读取映射（探针 `--mapping-file` 与隔离测试用）。
    ///
    /// - Parameter fileURL: 映射 JSON 文件；内容为按键名 → 动作名对象。
    /// - Returns: 读取结果。
    /// - Throws: 文件不存在、不可读或 JSON 结构非法时抛 `CocoaError` / `DecodingError`。
    /// - Note: 只用于显式传入的映射夹具，不用于读取生产配置（生产配置走 `ConfigClient`）。
    public static func load(fileURL: URL) throws -> GamepadMappingLoad {
        let data = try Data(contentsOf: fileURL)
        let raw = try JSONDecoder().decode([String: String].self, from: data)
        return decode(jsonObject: raw)
    }

    // MARK: - 内部实现

    private static func decodeLenient(
        _ jsonObject: [String: String]
    ) -> (mapping: GamepadMapping, issues: [String]) {
        var merged = defaultActions()
        var issues: [String] = []
        for key in jsonObject.keys.sorted() {
            let value = jsonObject[key] ?? ""
            guard let button = GamepadButton(rawValue: key) else {
                issues.append(GamepadStrings.mappingUnknownButton(key))
                continue
            }
            guard let action = GamepadActionToken.decode(value) else {
                issues.append(GamepadStrings.mappingUnknownAction(button: key, value: value))
                continue
            }
            merged[button] = action
        }
        return (GamepadMapping(actions: merged), issues)
    }

    private static func defaultActions() -> [GamepadButton: M09InputAction] {
        [
            .dpadUp: .move(.up),
            .dpadDown: .move(.down),
            .dpadLeft: .move(.left),
            .dpadRight: .move(.right),
            .leftStickUp: .move(.up),
            .leftStickDown: .move(.down),
            .leftStickLeft: .move(.left),
            .leftStickRight: .move(.right),
            .a: .confirm,
            .b: .back,
            .menu: .menu,
            .x: .subtitle,
            .y: .audioTrack,
            .lb: .seek(deltaMs: -10_000),
            .rb: .seek(deltaMs: 10_000),
            .lt: .seek(deltaMs: -60_000),
            .rt: .seek(deltaMs: 60_000),
            .start: .playPause,
        ]
    }
}

/// 动作名的字符串编解码（配置值格式）。
private enum GamepadActionToken {
    static func encode(_ action: M09InputAction) -> String {
        switch action {
        case .move(let direction): return "move.\(direction.rawValue)"
        case .confirm: return "confirm"
        case .back: return "back"
        case .menu: return "menu"
        case .playPause: return "playPause"
        case .stop: return "stop"
        case .seek(let deltaMs): return "seek:" + (deltaMs >= 0 ? "+" : "") + String(deltaMs)
        case .subtitle: return "subtitle"
        case .audioTrack: return "audioTrack"
        case .openSettings: return "openSettings"
        case .volumeDelta(let delta): return "volumeDelta:" + String(delta)
        }
    }

    static func decode(_ text: String) -> M09InputAction? {
        switch text {
        case "confirm": return .confirm
        case "back": return .back
        case "menu": return .menu
        case "playPause": return .playPause
        case "stop": return .stop
        case "subtitle": return .subtitle
        case "audioTrack": return .audioTrack
        case "openSettings": return .openSettings
        case "move.up": return .move(.up)
        case "move.down": return .move(.down)
        case "move.left": return .move(.left)
        case "move.right": return .move(.right)
        default:
            if text.hasPrefix("seek:") {
                let raw = String(text.dropFirst("seek:".count)).replacingOccurrences(of: "+", with: "")
                guard let delta = Int64(raw) else { return nil }
                return .seek(deltaMs: delta)
            }
            if text.hasPrefix("volumeDelta:") {
                let raw = String(text.dropFirst("volumeDelta:".count)).replacingOccurrences(of: "+", with: "")
                guard let delta = Double(raw), delta.isFinite else { return nil }
                return .volumeDelta(delta)
            }
            return nil
        }
    }
}
