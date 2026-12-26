// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 文件: Registry.swift · 责任: 受管键注册表 v1（编译期枚举）
//
// 安全边界：键的实现编译进二进制，快照文件里只有类型化值。
// 快照或配置若能携带命令/脚本/路径，M01 的 root daemon 就会变成任意提权通道。

import Foundation

/// 受管键的还原分类。
public enum MTStateClass: String, Codable, Sendable, CaseIterable {
    /// 有稳定读写接口，写后能回读校验；退户后 diff 必须为 0。
    case a = "A"
    /// 接口脆弱，尽力还原；不允许声称"已还原"。
    case b = "B"
    /// 受 SIP/TCC/系统版本约束，只登记、不采集内容。
    case c = "C"
    /// 我方足迹，卸载时清理。
    case d = "D"
}

/// 快照中值的类型。C 类统一为 `unsupported`。
public enum MTStateValueType: String, Codable, Sendable {
    case bool
    case int
    case string
    case object
    case array
    /// 只存摘要（如二进制 plist 的 sha256），不存原始内容。
    case blob
    case unsupported
}

/// 一个受管键的静态定义。
///
/// - Note: 该类型只描述"怎么读/能不能还"，不包含任何可执行命令。
public struct MTStateKey: Codable, Sendable, Equatable, Identifiable {
    /// 稳定键名，例如 `power.disablesleep`。
    public let name: String
    /// 域，例如 power/login/dock/display/audio。
    public let domain: String
    /// 值类型。
    public let type: MTStateValueType
    /// 还原分类。
    public let `class`: MTStateClass
    /// 写入是否需要 root；读取由 M14 只读完成，不需要 root。
    public let requiresRoot: Bool
    /// 是否可跨机型搬运。
    public let portable: Bool
    /// 引入阶段，便于后续按阶段冻结。
    public let phase: String
    /// 读法来源，仅用于审计展示，不参与执行。
    public let source: String
    /// C 类键或已知限制的说明。
    public let reason: String?
    /// 动态键前缀；非 nil 时表示 `name` 是模板，实际键为 `<prefix><id>`。
    public let dynamicPrefix: String?
    /// 复合键的子项；供 T06 逐子项恢复，禁止整对象回写。
    public let subkeys: [String]?

    public var id: String { name }

    public init(
        name: String,
        domain: String,
        type: MTStateValueType,
        stateClass: MTStateClass,
        requiresRoot: Bool,
        portable: Bool,
        phase: String = "P1",
        source: String,
        reason: String? = nil,
        dynamicPrefix: String? = nil,
        subkeys: [String]? = nil
    ) {
        self.name = name
        self.domain = domain
        self.type = type
        self.`class` = stateClass
        self.requiresRoot = requiresRoot
        self.portable = portable
        self.phase = phase
        self.source = source
        self.reason = reason
        self.dynamicPrefix = dynamicPrefix
        self.subkeys = subkeys
    }

    private enum CodingKeys: String, CodingKey {
        case name, domain, type, `class`, requiresRoot, portable, phase, source, reason, dynamicPrefix, subkeys
    }
}

/// 受管键注册表 v1。
///
/// 34 个键 = A 24 + B 2 + C 7 + D 1。键名与 `docs/02-工程/01-接口契约_v0.3.md`
/// 及 T00 的键可行性表对齐；C 类只登记，不采集内容。
public enum MTStateRegistry {
    /// 注册表版本；写入快照的 `profile.manifestVersion`。
    public static let manifestVersion = 1

    /// 快照 profile 名。
    public static let profileName = "state-v1"

    /// 全部 34 个键，顺序稳定。
    public static let all: [MTStateKey] = [
        // MARK: 电源（8）
        MTStateKey(
            name: "power.disablesleep", domain: "power", type: .bool, stateClass: .a,
            requiresRoot: true, portable: true, source: "pmset"),
        MTStateKey(
            name: "power.sleep", domain: "power", type: .int, stateClass: .a,
            requiresRoot: true, portable: true, source: "pmset"),
        MTStateKey(
            name: "power.displaysleep", domain: "power", type: .int, stateClass: .a,
            requiresRoot: true, portable: true, source: "pmset"),
        MTStateKey(
            name: "power.disksleep", domain: "power", type: .int, stateClass: .a,
            requiresRoot: true, portable: true, source: "pmset"),
        MTStateKey(
            name: "power.autorestart", domain: "power", type: .bool, stateClass: .a,
            requiresRoot: true, portable: true, source: "pmset"),
        MTStateKey(
            name: "power.powernap", domain: "power", type: .bool, stateClass: .a,
            requiresRoot: true, portable: true, source: "pmset"),
        MTStateKey(
            name: "power.lidwake", domain: "power", type: .bool, stateClass: .a,
            requiresRoot: true, portable: true, source: "pmset"),

        // MARK: 登录与锁屏（5）
        MTStateKey(
            name: "login.autoLoginUser", domain: "login", type: .string, stateClass: .a,
            requiresRoot: true, portable: true, source: "plist:loginwindow"),
        MTStateKey(
            name: "login.kcpasswordPresent", domain: "login", type: .bool, stateClass: .a,
            requiresRoot: false, portable: true, source: "filesystem:kcpassword",
            reason: "只记录文件是否存在，不读取内容"),
        MTStateKey(
            name: "login.askForPassword", domain: "login", type: .bool, stateClass: .a,
            requiresRoot: false, portable: true, source: "sysadminctl"),
        MTStateKey(
            name: "login.askForPasswordDelay", domain: "login", type: .int, stateClass: .a,
            requiresRoot: false, portable: true, source: "sysadminctl"),
        MTStateKey(
            name: "login.screensaverIdleTime", domain: "login", type: .int, stateClass: .a,
            requiresRoot: false, portable: true, source: "plist:com.apple.screensaver"),

        // MARK: Dock（4）
        MTStateKey(
            name: "dock.autohide", domain: "dock", type: .bool, stateClass: .a,
            requiresRoot: false, portable: true, source: "plist:com.apple.dock"),
        MTStateKey(
            name: "dock.tilesize", domain: "dock", type: .int, stateClass: .a,
            requiresRoot: false, portable: true, source: "plist:com.apple.dock"),
        MTStateKey(
            name: "dock.showRecents", domain: "dock", type: .bool, stateClass: .a,
            requiresRoot: false, portable: true, source: "plist:com.apple.dock"),
        MTStateKey(
            name: "dock.hotCorners", domain: "dock", type: .object, stateClass: .a,
            requiresRoot: false, portable: true, source: "plist:com.apple.dock",
            reason: "四角动作合并为一个对象；修饰键不在 v1 采集范围",
            subkeys: ["tl", "tr", "bl", "br"]),

        // MARK: 窗口管理 / Spotlight（2）
        MTStateKey(
            name: "wm.stageManager", domain: "wm", type: .bool, stateClass: .a,
            requiresRoot: false, portable: true, source: "plist:com.apple.WindowManager"),
        MTStateKey(
            name: "spotlight.indexing", domain: "spotlight", type: .bool, stateClass: .a,
            requiresRoot: true, portable: true, source: "mdutil"),

        // MARK: 系统更新（1 个对象，含 3 个子项）
        MTStateKey(
            name: "swupdate", domain: "swupdate", type: .object, stateClass: .a,
            requiresRoot: true, portable: true, source: "plist:swupdate",
            reason: "只含 autoCheck/autoDownload/criticalInstall/autoInstallMacOS；其他 SoftwareUpdate 键未覆盖",
            subkeys: ["autoCheck", "autoDownload", "criticalInstall", "autoInstallMacOS"]),

        // MARK: 显示（2，其中一个动态）
        MTStateKey(
            name: "display.mirror", domain: "display", type: .bool, stateClass: .a,
            requiresRoot: false, portable: true, source: "cg"),
        MTStateKey(
            name: "display.mode.<displayId>", domain: "display", type: .int, stateClass: .a,
            requiresRoot: false, portable: false, source: "cg",
            reason: "模式 id 绑定具体显示器，跨机型不可移植",
            dynamicPrefix: "display.mode."),

        // MARK: 音频（3）
        MTStateKey(
            name: "audio.defaultDevice", domain: "audio", type: .string, stateClass: .a,
            requiresRoot: false, portable: false, source: "coreaudio",
            reason: "设备 UID 绑定具体硬件，跨机型不可移植"),
        MTStateKey(
            name: "audio.volume", domain: "audio", type: .int, stateClass: .a,
            requiresRoot: false, portable: true, source: "coreaudio"),
        MTStateKey(
            name: "audio.mute", domain: "audio", type: .bool, stateClass: .a,
            requiresRoot: false, portable: true, source: "coreaudio"),

        // MARK: 尽力还原（2）
        MTStateKey(
            name: "notify.banners", domain: "notify", type: .blob, stateClass: .b,
            requiresRoot: false, portable: false, source: "blob:com.apple.ncprefs",
            reason: "二进制 plist 易被系统更新重置，只存摘要"),
        MTStateKey(
            name: "focus.dnd", domain: "focus", type: .blob, stateClass: .b,
            requiresRoot: false, portable: false, source: "blob:DoNotDisturb",
            reason: "专注数据库为私有格式，只存摘要"),

        // MARK: 不可还原（7，只登记）
        MTStateKey(
            name: "security.filevault", domain: "security", type: .unsupported, stateClass: .c,
            requiresRoot: false, portable: false, source: "unsupported",
            reason: "FileVault 状态不可由应用还原，只登记不采集"),
        MTStateKey(
            name: "security.sip", domain: "security", type: .unsupported, stateClass: .c,
            requiresRoot: false, portable: false, source: "unsupported",
            reason: "SIP 状态不可由应用还原，只登记不采集"),
        MTStateKey(
            name: "security.gatekeeper", domain: "security", type: .unsupported, stateClass: .c,
            requiresRoot: false, portable: false, source: "unsupported",
            reason: "Gatekeeper 状态不可由应用还原，只登记不采集"),
        MTStateKey(
            name: "tcc.accessibility", domain: "tcc", type: .unsupported, stateClass: .c,
            requiresRoot: false, portable: false, source: "unsupported",
            reason: "TCC 数据库受 SIP 保护，只登记不采集"),
        MTStateKey(
            name: "account.appleid", domain: "account", type: .unsupported, stateClass: .c,
            requiresRoot: false, portable: false, source: "unsupported",
            reason: "Apple ID/iCloud 账户不可由应用还原，只登记不采集"),
        MTStateKey(
            name: "bluetooth.paired", domain: "bluetooth", type: .unsupported, stateClass: .c,
            requiresRoot: false, portable: false, source: "unsupported",
            reason: "蓝牙配对不可由应用可靠还原，只登记不采集"),
        MTStateKey(
            name: "os.version", domain: "os", type: .unsupported, stateClass: .c,
            requiresRoot: false, portable: false, source: "unsupported",
            reason: "系统版本不可逆，只登记不采集"),

        // MARK: 我方足迹（1 个对象）
        MTStateKey(
            name: "our.footprint", domain: "our", type: .object, stateClass: .d,
            requiresRoot: false, portable: false, source: "filesystem",
            reason: "只记录计数与存在性，不记录绝对路径",
            subkeys: ["launchAgents", "launchDaemons", "stateDir"]),
    ]

    /// 按键名索引。
    public static let byName: [String: MTStateKey] = Dictionary(
        uniqueKeysWithValues: all.map { ($0.name, $0) })

    /// 动态键前缀，按长度倒序匹配，避免 `display.mode.` 与更短前缀冲突。
    public static let dynamicKeys: [MTStateKey] = all.filter { $0.dynamicPrefix != nil }

    /// 按实际键名查找定义；动态键会回退到模板。
    ///
    /// - Parameter name: 实际键名，例如 `display.mode.2`。
    /// - Returns: 匹配的定义；未知键返回 nil。
    /// - Note: 纯计算，O(动态键数)。
    public static func key(for name: String) -> MTStateKey? {
        if let exact = byName[name] { return exact }
        for template in dynamicKeys {
            guard let prefix = template.dynamicPrefix, name.hasPrefix(prefix) else { continue }
            let suffix = name.dropFirst(prefix.count)
            guard !suffix.isEmpty, suffix.allSatisfy({ $0.isNumber }) else { continue }
            return template
        }
        return nil
    }

    /// 判断键是否为动态模板本身。
    public static func isTemplate(_ key: MTStateKey) -> Bool { key.dynamicPrefix != nil }

    /// 按分类统计。
    public static func count(of stateClass: MTStateClass) -> Int {
        all.count { $0.`class` == stateClass }
    }
}
