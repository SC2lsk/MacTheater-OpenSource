// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M04 · 文件: ExternalVolumeAccess.swift · 责任: 外置卷的自动只读授权与清理（独立 registry，不改 grants.json schema）
import Foundation

/// 自动只读授权协调器。在本地文件页打开前调用 `refresh()`：
/// - 当前挂载的每个外置卷，若没有任何本地授权覆盖它，就以 `.readOnly` 加入 `M04LocalFileAccess`；
/// - 用户已有的授权（任何 mode，包括更宽的父/根授权）绝不覆盖、绝不下调为只读；
/// - 自动添加的授权单独登记在 `auto-volumes.json`，用于卷拔掉后撤销；
/// - 用户把自动授权改成读写（或重新手动授权）时，只从登记表移除，不撤销用户授权；
/// - 登记表损坏/不可写只降级报告，不阻断页面打开。
///
/// 线程模型：同一实例内的 `refresh()` 串行执行；`M04LocalFileAccess` 自身有锁，调用它不会反向回调本类。
public final class M04ExternalVolumeAccess: @unchecked Sendable {
    /// 一次 refresh 的结果，用于页面决定起始目录，也用于把降级错误报告给调用方（不含敏感路径）。
    public struct RefreshResult: Sendable, Equatable {
        /// 本次枚举到的所有合格外置卷（规范化、去重、排序）。
        public let volumes: [M04MountedVolume]
        /// 其中当前由「自动只读授权」覆盖的卷。页面据此从卷列表进入。
        public let autoVolumes: [M04MountedVolume]
        /// 本次新自动添加的只读授权。
        public let added: [M04LocalGrant]
        /// 本次因卷已拔掉而撤销的自动只读授权。
        public let revoked: [M04LocalGrant]
        /// 本次从登记表移除、但保留用户授权的条目（用户改成读写或重新授权）。
        public let released: [M04LocalGrant]
        /// 非致命降级说明；页面仍应正常打开。绝不包含用户目录路径。
        public let error: String?

        public var hasAutoVolumes: Bool { !autoVolumes.isEmpty }
        /// 当前是否存在合格外置卷（无论是否新增了自动授权）。页面据此从卷列表进入。
        public var hasVolumes: Bool { !volumes.isEmpty }
    }

    /// 本地文件页根列表中的一条外置卷展示项。合并规则统一放在 M04，UI 只负责映射（含「只读」标注），
    /// 这样「已有授权以授权 mode 为准，否则只读」不依赖 UI 层的路径拼写。
    public struct RootVolumeRow: Sendable, Equatable {
        /// 规范化挂载点；UI 用 `URL(fileURLWithPath:).absoluteString` 作为浏览 URI。
        public let path: String
        /// 卷名（无卷名时退回最后一段路径）。
        public let displayName: String
        /// 是否可写：被精确或更宽的读写授权覆盖时为 true，否则按自动只读。
        public let isWritable: Bool
        /// 是否已被任何保存的授权覆盖（可读）。
        public let isAuthorized: Bool
        /// 与该卷挂载点完全相同的授权路径（canonical，与 `grants()` 的 path 一致）；UI 用它去重。
        public let matchingGrantPath: String?
    }

    /// 纯函数：把「当前外置卷」和「已保存授权」合并成根列表展示项。无论 refresh 是否新增了自动授权，
    /// 每个合格外置卷都会显式出现；已有授权覆盖时以授权 mode 为准，没有任何授权时按只读展示。
    /// 授权匹配与访问判定使用同一套规范化/最长前缀规则，避免 UI 用另一套路径拼写判重。
    public static func rootVolumeRows(volumes: [M04MountedVolume],
                                      grants: [M04LocalGrant]) -> [RootVolumeRow] {
        let sorted = grants.sorted { lhs, rhs in
            if lhs.path.count != rhs.path.count { return lhs.path.count > rhs.path.count }
            return lhs.path < rhs.path
        }
        var rows: [RootVolumeRow] = []
        var seen = Set<String>()
        for volume in volumes {
            let canonical = M04LocalFileAccess.canonical(volume.path) ?? volume.path
            let key = M04LocalFileAccess.aliasNormalized(canonical)
            guard seen.insert(key).inserted else { continue }
            let exact = sorted.first { M04LocalFileAccess.aliasNormalized($0.path) == key }
            let effective = exact ?? sorted.first {
                M04LocalFileAccess.contains(M04LocalFileAccess.aliasNormalized($0.path), key)
            }
            rows.append(RootVolumeRow(path: canonical,
                                      displayName: volume.displayName,
                                      isWritable: effective?.mode.isWritable == true,
                                      isAuthorized: effective != nil,
                                      matchingGrantPath: exact?.path))
        }
        return rows.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    private struct Entry: Codable, Sendable, Equatable {
        var path: String
        var grantedAt: Date
    }

    private struct RegistryRecord: Codable, Sendable {
        var version: Int
        var entries: [Entry]

        init(version: Int = 1, entries: [Entry]) {
            self.version = version
            self.entries = entries
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
            entries = try container.decode([Entry].self, forKey: .entries)
        }
    }

    /// 身份比较容差：Date 经 JSON 往返后可能有亚微秒误差；真正「重新授权」的时间差远大于它。
    private static let grantIdentityTolerance: TimeInterval = 0.000_001
    private static let maxRegistryEntries = 64
    private static let maxRegistryBytes = 64 * 1024

    private let store: M04LocalFileAccess
    private let detector: any M04MountedVolumeDetecting
    /// 自动授权登记表；默认与 grants.json 同目录（`LocalFileAccess/auto-volumes.json`）。
    public let registryFileURL: URL

    private let lock = NSLock()
    private var registry: [Entry] = []
    /// 登记表加载问题：在下一次 refresh 中报告一次，成功重写登记表后清除。
    private var registryLoadError: String?
    /// 上一次写盘失败：下次 refresh 继续重试，避免「登记只在内存里」永久失去清理能力。
    private var registryNeedsPersist = false
    private var lastErrorText: String?

    public init(store: M04LocalFileAccess,
                detector: any M04MountedVolumeDetecting = M04MountedVolumeDetector(),
                registryURL: URL? = nil) {
        self.store = store
        self.detector = detector
        self.registryFileURL = (registryURL ?? store.recordFileURL.deletingLastPathComponent()
            .appendingPathComponent("auto-volumes.json")).standardizedFileURL
        loadRegistry()
    }

    /// 最近一次 refresh 的降级说明；成功且无降级时为 nil。
    public func lastError() -> String? {
        lock.lock(); defer { lock.unlock() }
        return lastErrorText
    }

    /// 登记表中的自动授权路径（排序后）。供设置界面/测试观察，不用于访问判定。
    public func autoGrantedPaths() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return registry.map(\.path).sorted()
    }

    /// 枚举当前外置卷、维护自动只读授权并清理已拔掉卷的自动授权。永不抛出：所有失败都通过
    /// `RefreshResult.error`/`lastError()` 降级报告，保证本地文件页仍能打开。
    public func refresh() -> RefreshResult {
        lock.lock(); defer { lock.unlock() }
        var errors: [String] = []
        if let loadError = registryLoadError {
            errors.append(loadError)
        }

        let volumes: [M04MountedVolume]
        do {
            volumes = M04MountedVolumeRules.normalized(try detector.mountedVolumes())
        } catch {
            // 枚举失败不等于「所有卷都拔掉了」：保留现有授权，绝不因此做清理。
            errors.append("无法读取当前挂载的外置卷，已保留现有本地文件授权。")
            return finish(RefreshResult(volumes: [], autoVolumes: [], added: [], revoked: [],
                                        released: [], error: nil), errors: errors)
        }

        // 把卷路径先解析成 store 保存的规范拼写（例如 /var -> /private/var），
        // 否则拔盘清理时找不到当年写入的授权条目。
        var resolved: [(volume: M04MountedVolume, canonical: String)] = []
        var currentKeys = Set<String>()
        for volume in volumes {
            let canonical = M04LocalFileAccess.canonical(volume.path) ?? volume.path
            let key = M04LocalFileAccess.aliasNormalized(canonical)
            guard currentKeys.insert(key).inserted else { continue }
            resolved.append((volume, canonical))
        }

        let grantsSnapshot = store.grants()
        func exactGrant(for path: String) -> M04LocalGrant? {
            let key = M04LocalFileAccess.aliasNormalized(path)
            return grantsSnapshot.first { M04LocalFileAccess.aliasNormalized($0.path) == key }
        }

        var kept: [Entry] = []
        var revoked: [M04LocalGrant] = []
        var released: [M04LocalGrant] = []
        var changed = false

        // 1) 清理登记表：只有「仍是当初那条只读授权」并且卷已不在时才撤销。
        //    用户改成读写/重新授权/自行撤销的条目一律只移出登记表，绝不撤销用户授权。
        for entry in registry {
            guard let grant = exactGrant(for: entry.path) else {
                // 用户已经自己撤销（或整体授权被替换）：无需撤销，仅丢失登记。
                changed = true
                continue
            }
            let sameGrant = abs(grant.grantedAt.timeIntervalSince(entry.grantedAt))
                < Self.grantIdentityTolerance
            let stillAutoReadOnly = grant.mode == .readOnly && sameGrant
            let volumePresent = currentKeys.contains(M04LocalFileAccess.aliasNormalized(entry.path))
            if stillAutoReadOnly {
                if volumePresent {
                    kept.append(entry)
                } else {
                    do {
                        _ = try store.revoke(path: grant.path)
                        revoked.append(grant)
                        changed = true
                    } catch {
                        // 撤销失败：保留登记，下次 refresh 重试；不能假装已经清理。
                        errors.append("外置卷已移除，但自动只读授权无法撤销；将在下次重试。")
                        kept.append(entry)
                    }
                }
            } else {
                // 用户现在拥有这条授权（改为读写或重新授权），保留授权本身。
                released.append(grant)
                changed = true
            }
        }

        // 2) 为尚未被任何授权覆盖的当前外置卷补上自动只读授权。
        var autoVolumes: [M04MountedVolume] = []
        var added: [M04LocalGrant] = []
        var keptKeys = Set(kept.map { M04LocalFileAccess.aliasNormalized($0.path) })
        for (volume, canonical) in resolved {
            let key = M04LocalFileAccess.aliasNormalized(canonical)
            if keptKeys.contains(key) {
                autoVolumes.append(volume)
                continue
            }
            // 任何已有授权（精确路径或更宽的父/根授权，任何 mode）都优先：绝不下调为只读。
            if store.effectiveMode(for: canonical) != nil { continue }
            do {
                _ = try store.grant(path: canonical, mode: .readOnly)
                guard let grant = store.grants().first(where: {
                    M04LocalFileAccess.aliasNormalized($0.path) == key
                }) else { continue }
                kept.append(Entry(path: grant.path, grantedAt: grant.grantedAt))
                keptKeys.insert(key)
                added.append(grant)
                autoVolumes.append(volume)
                changed = true
            } catch {
                errors.append("有外置卷无法自动添加只读授权（授权条目过多或授权记录不可写）。")
            }
        }

        // 3) 登记表写盘失败时保留内存状态：本次打开仍可用，只是重启后无法再清理这些自动授权；
        //    下次 refresh 会重试写盘（卷插拔后登记表需要恢复可清理能力）。
        registry = kept
        if changed || registryNeedsPersist {
            do {
                try persistRegistry(kept)
                registryLoadError = nil
                registryNeedsPersist = false
            } catch {
                registryNeedsPersist = true
                errors.append("自动外置卷登记表无法保存；自动授权仅在本次运行有效。")
            }
        }

        return finish(RefreshResult(volumes: volumes, autoVolumes: autoVolumes, added: added,
                                    revoked: revoked, released: released, error: nil),
                      errors: errors)
    }

    private func finish(_ result: RefreshResult, errors: [String]) -> RefreshResult {
        lastErrorText = errors.isEmpty ? nil : errors.joined(separator: " ")
        guard let error = lastErrorText else { return result }
        return RefreshResult(volumes: result.volumes, autoVolumes: result.autoVolumes,
                             added: result.added, revoked: result.revoked,
                             released: result.released, error: error)
    }

    // MARK: - Registry persistence

    private func loadRegistry() {
        guard FileManager.default.fileExists(atPath: registryFileURL.path) else { return }
        do {
            let data = try Data(contentsOf: registryFileURL, options: [.mappedIfSafe])
            guard data.count <= Self.maxRegistryBytes else {
                registryLoadError = "自动外置卷登记表过大，已按空记录处理，本次不清理旧自动授权。"
                return
            }
            let record = try JSONDecoder().decode(RegistryRecord.self, from: data)
            guard record.version == 1 else {
                registryLoadError = "自动外置卷登记表版本不受支持，已按空记录处理，本次不清理旧自动授权。"
                return
            }
            var seen = Set<String>()
            var entries: [Entry] = []
            var dropped = record.entries.count > Self.maxRegistryEntries
            for entry in record.entries.prefix(Self.maxRegistryEntries) {
                guard let lexical = M04LocalFileAccess.lexical(entry.path),
                      seen.insert(M04LocalFileAccess.aliasNormalized(lexical)).inserted else {
                    dropped = true
                    continue
                }
                entries.append(Entry(path: lexical, grantedAt: entry.grantedAt))
            }
            if dropped {
                registryLoadError = "自动外置卷登记表中有无法识别的条目，已忽略；本次只清理可识别的条目。"
            }
            registry = entries.sorted { $0.path < $1.path }
        } catch {
            registry = []
            registryLoadError = "自动外置卷登记表无法读取，已降级为本次不清理旧自动授权。"
        }
    }

    private func persistRegistry(_ entries: [Entry]) throws {
        let directory = registryFileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(RegistryRecord(entries: entries.sorted { $0.path < $1.path }))
            try M04LocalFileAccess.atomicWrite(data, to: registryFileURL)
        } catch {
            throw M04LocalFileAccess.AccessError.persistenceFailed
        }
    }
}
