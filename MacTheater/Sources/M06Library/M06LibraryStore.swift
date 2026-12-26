// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M06 · 文件: M06LibraryStore.swift · 责任: 条目与目录偏好的独占 SQLite 持久化

import ContractKit
import CoreKit
import Foundation

/// 条目持久化记录；字段与 schema 一一对应，服务层按值复制修改。
///
/// 存储层只做持久化：98% 归零、标题回退等业务规则由服务层决定后写入。
/// - Note: 纯值类型，`Equatable` 便于服务层比较；可跨任务安全传递。
struct M06StoredItem: Sendable, Equatable {
    /// 入库时分配的稳定 ID（`cnt_<ULID>`），永不随路径或内容变化。
    var id: String
    /// 身份键；T11 等于规范化 URI，唯一约束保证同一资源只有一个 ID。
    var identityKey: String
    /// 规范化展示 URI。
    var uri: String
    /// 展示标题。
    var title: String
    /// 媒体类型；T11 恒为 `.other`。
    var kind: MTMediaKind
    /// 内容提供方；与 URI scheme 对应。
    var provider: MTProvider
    /// 已知播放时长（毫秒），未知为 0。
    var durationMs: Int64
    /// 契约展示大小（字节）。
    var sizeBytes: Int64
    /// 续播位置（毫秒），0 表示未看或已看完归零。
    var positionMs: Int64
    /// 最近一次写入续播位置的时刻。
    var lastPlayedAt: Date?
    /// 创建时刻。
    var addedAt: Date
    /// 指纹覆盖的字节数（最近一次成功采样）。
    var fingerprintSize: Int64
    /// 头窗口 SHA-256（小写十六进制）。
    var headSha256: String
    /// 尾窗口 SHA-256（小写十六进制）。
    var tailSha256: String
    /// 最近一次 resolve 观察到的 sizeBytes，用于判断内容是否变化。
    var observedSize: Int64
    /// 最近一次 resolve 观察到的 mtime（毫秒整数）。
    var observedMTimeMs: Int64
    /// 内容可能已变化或不可读的标记；保留条目与旧指纹，绝不删除。
    var stale: Bool
    /// stale 原因（`mtime-changed` / `content-unreadable`）。
    var staleReason: String?
    /// 最近一次写入时刻。
    var updatedAt: Date

    /// 转冻结契约类型；不包含 stale 等内部状态。
    ///
    /// - Returns: 供 resolve 与 `GET /v1/items/{id}` 响应使用的 `MTMediaItem`
    /// - Throws: 无
    /// - Note: 纯值复制；`seriesKey`/`episode`/`video` 为空，音轨/字幕为空数组。
    func mediaItem() -> MTMediaItem {
        MTMediaItem(
            id: id, title: title, kind: kind, seriesKey: nil, episode: nil,
            durationMs: durationMs, sizeBytes: sizeBytes, provider: provider, uri: uri,
            fingerprint: MTFingerprint(size: fingerprintSize, headSha256: headSha256, tailSha256: tailSha256),
            video: nil, audio: [], subtitle: [],
            positionMs: positionMs, lastPlayedAt: lastPlayedAt, addedAt: addedAt)
    }
}

/// 目录音轨/字幕偏好的持久化记录；`nil` 表示该项未设置（PUT 全量替换语义）。
struct M06StoredPreferences: Sendable, Equatable {
    /// 目录偏好键；T11 等于规范化目录 URI。
    var directoryKey: String
    /// 规范化目录 URI（响应展示用）。
    var directory: String
    /// 首选音轨语言。
    var audioLang: String?
    /// 首选音轨序号。
    var audioIndex: Int?
    /// 首选字幕语言。
    var subtitleLang: String?
    /// 首选字幕序号。
    var subtitleIndex: Int?
    /// 字幕开关。
    var subtitleEnabled: Bool?
    /// 本次写入时刻。
    var updatedAt: Date

    /// 转 HTTP 响应类型。
    ///
    /// - Returns: 与存储值一一对应的 `M06DirectoryPreferences`
    /// - Throws: 无
    /// - Note: 纯值复制，不做语言/序号校验（写入前已由服务层校验）。
    func response() -> M06DirectoryPreferences {
        M06DirectoryPreferences(
            directory: directory, audioLang: audioLang, audioIndex: audioIndex,
            subtitleLang: subtitleLang, subtitleIndex: subtitleIndex,
            subtitleEnabled: subtitleEnabled, updatedAt: updatedAt)
    }
}

/// M06 独占的本地 SQLite 存储：条目表与目录偏好表。
///
/// 打开时以一次 `migrate` 建表；所有 SQL 均参数化，禁止字符串拼接用户数据。
/// SQLite 的独占文件锁与 WAL 由 `CoreKit.SQLiteStore` 负责，本类不再单独打开连接。
/// - Note: `SQLiteStore` 自身线程安全，本类只持有它，故标注 `@unchecked Sendable`。
final class M06LibraryStore: @unchecked Sendable {
    private let db: SQLiteStore

    /// schema 迁移脚本（只执行一次，版本记录在 `PRAGMA user_version`）。
    private static let schema = """
        CREATE TABLE IF NOT EXISTS m06_items (
            id TEXT PRIMARY KEY,
            identity_key TEXT NOT NULL UNIQUE,
            uri TEXT NOT NULL,
            title TEXT NOT NULL,
            kind TEXT NOT NULL,
            provider TEXT NOT NULL,
            duration_ms INTEGER NOT NULL DEFAULT 0,
            size_bytes INTEGER NOT NULL,
            position_ms INTEGER NOT NULL DEFAULT 0,
            last_played_at REAL,
            added_at REAL NOT NULL,
            fp_size INTEGER NOT NULL,
            fp_head TEXT NOT NULL,
            fp_tail TEXT NOT NULL,
            observed_size INTEGER NOT NULL,
            observed_mtime_ms INTEGER NOT NULL,
            stale INTEGER NOT NULL DEFAULT 0,
            stale_reason TEXT,
            updated_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS m06_directory_preferences (
            directory_key TEXT PRIMARY KEY,
            directory TEXT NOT NULL,
            audio_lang TEXT,
            audio_index INTEGER,
            subtitle_lang TEXT,
            subtitle_index INTEGER,
            subtitle_enabled INTEGER,
            updated_at REAL NOT NULL
        );
        """

    // MARK: - 生命周期

    /// 打开数据库并应用 schema。
    ///
    /// - Parameter url: 本模块独占的本地数据库文件路径。
    /// - Throws: 打开、被占用或迁移失败时透传 `SQLiteStore` 抛出的 `MTError`
    /// - Note: 不会降级旧库；并发打开同一路径由 `SQLiteStore` 的独占锁拒绝。
    init(url: URL) throws {
        db = try SQLiteStore(url: url)
        try db.migrate([Self.schema])
    }

    /// 幂等关闭数据库并释放进程内独占锁；由服务层 `shutdown()` 调用。
    ///
    /// - Throws: 无；关闭后其它方法抛 `MTError`
    /// - Note: 重复调用安全；真实关闭动作推迟到当前操作退出后由 `SQLiteStore` 执行。
    func close() {
        db.close()
    }

    // MARK: - 条目

    /// 按身份键读取条目。
    ///
    /// - Parameter identityKey: 规范化 URI 身份键。
    /// - Returns: 命中记录；不存在返回 `nil`
    /// - Throws: 查询失败或库内记录损坏时抛 `MTError`
    /// - Note: 单条参数化查询，不修改数据。
    func item(identityKey: String) throws -> M06StoredItem? {
        var result: M06StoredItem?
        try db.query(
            """
            SELECT id, identity_key, uri, title, kind, provider, duration_ms, size_bytes, position_ms,
                   last_played_at, added_at, fp_size, fp_head, fp_tail, observed_size, observed_mtime_ms,
                   stale, stale_reason, updated_at
            FROM m06_items WHERE identity_key = ? LIMIT 1
            """,
            [.text(identityKey)]
        ) { row in
            if result == nil { result = try Self.decodeItem(row) }
        }
        return result
    }

    /// 按稳定 ID 读取条目。
    ///
    /// - Parameter id: `cnt_<ULID>` 形式的条目 ID。
    /// - Returns: 命中记录；不存在返回 `nil`
    /// - Throws: 查询失败或库内记录损坏时抛 `MTError`
    /// - Note: 单条参数化查询，不修改数据。
    func item(id: String) throws -> M06StoredItem? {
        var result: M06StoredItem?
        try db.query(
            """
            SELECT id, identity_key, uri, title, kind, provider, duration_ms, size_bytes, position_ms,
                   last_played_at, added_at, fp_size, fp_head, fp_tail, observed_size, observed_mtime_ms,
                   stale, stale_reason, updated_at
            FROM m06_items WHERE id = ? LIMIT 1
            """,
            [.text(id)]
        ) { row in
            if result == nil { result = try Self.decodeItem(row) }
        }
        return result
    }

    /// 插入新条目。
    ///
    /// - Parameter item: 待持久化的完整记录。
    /// - Throws: 主键/唯一键冲突或写入失败时原样抛 `MTError`，由服务层回读已有条目
    /// - Note: 单条参数化 INSERT，原子生效；不吞错、不重试。
    func insert(_ item: M06StoredItem) throws {
        try db.execute(
            """
            INSERT INTO m06_items (
                id, identity_key, uri, title, kind, provider, duration_ms, size_bytes, position_ms,
                last_played_at, added_at, fp_size, fp_head, fp_tail, observed_size, observed_mtime_ms,
                stale, stale_reason, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            Self.values(for: item))
    }

    /// 用给定字段完整替换同 ID 条目。
    ///
    /// - Parameter item: 覆盖后的完整记录；以 `item.id` 定位行，ID 本身不更新。
    /// - Throws: 目标不存在、唯一键冲突或写入失败时抛 `MTError`
    /// - Note: 同一事务内更新并校验影响行数，避免静默丢失更新。
    func replace(_ item: M06StoredItem) throws {
        let values = Self.values(for: item)
        // UPDATE 的 SET 顺序与 values 一致，主键 id 放在参数末尾。
        let params = Array(values.dropFirst()) + [values[0]]
        try db.transaction {
            try db.execute(
                """
                UPDATE m06_items SET
                    identity_key = ?, uri = ?, title = ?, kind = ?, provider = ?, duration_ms = ?,
                    size_bytes = ?, position_ms = ?, last_played_at = ?, added_at = ?, fp_size = ?,
                    fp_head = ?, fp_tail = ?, observed_size = ?, observed_mtime_ms = ?, stale = ?,
                    stale_reason = ?, updated_at = ?
                WHERE id = ?
                """,
                params)
            var changed: Int64 = 0
            try db.query("SELECT changes() AS changed") { row in changed = row.int("changed") ?? 0 }
            guard changed == 1 else { throw Self.failure("媒体库条目更新未命中") }
        }
    }

    /// 标记条目 stale 并更新观察到的 mtime；保留旧内容、旧指纹与位置。
    ///
    /// - Parameters:
    ///   - id: 条目 ID
    ///   - reason: stale 原因（`mtime-changed` / `content-unreadable`）
    ///   - observedMTimeMs: 本次观察到的 mtime（毫秒整数）
    ///   - updatedAt: 本次写入时刻
    /// - Throws: 写入失败时抛 `MTError`；不删除条目
    /// - Note: 单条参数化 UPDATE；目标不存在时为无操作（服务层已先读到条目）。
    func markStale(id: String, reason: String, observedMTimeMs: Int64, updatedAt: Date) throws {
        try db.execute(
            """
            UPDATE m06_items
            SET stale = 1, stale_reason = ?, observed_mtime_ms = ?, updated_at = ?
            WHERE id = ?
            """,
            [.text(reason), .int(observedMTimeMs), .real(updatedAt.timeIntervalSince1970), .text(id)])
    }

    /// 只刷新内容观察与指纹字段；**绝不写续播位置、时长、最后播放时间或标题**。
    ///
    /// 采样是挂起操作，期间可能有独立的续播写入；指纹刷新必须只覆盖观测字段，避免整行替换回退已确认的进度。
    /// - Parameters:
    ///   - id: 条目 ID
    ///   - fingerprintSize: 新指纹覆盖字节数
    ///   - headSha256: 新头窗口哈希
    ///   - tailSha256: 新尾窗口哈希
    ///   - sizeBytes: 本次观察到的展示大小
    ///   - observedSize: 本次观察到的内容大小（变化判定基准）
    ///   - observedMTimeMs: 本次观察到的 mtime（毫秒整数）
    ///   - stale: 刷新后是否仍为 stale（成功刷新为 false）
    ///   - staleReason: stale 原因；无则 nil
    ///   - updatedAt: 本次写入时刻
    /// - Throws: 写入失败时抛 `MTError`
    /// - Note: 单条参数化 UPDATE，列清单固定；调用方应在采样 `await` 之后调用。
    func refreshObservation(
        id: String, fingerprintSize: Int64, headSha256: String, tailSha256: String,
        sizeBytes: Int64, observedSize: Int64, observedMTimeMs: Int64,
        stale: Bool, staleReason: String?, updatedAt: Date
    ) throws {
        try db.execute(
            """
            UPDATE m06_items
            SET fp_size = ?, fp_head = ?, fp_tail = ?, size_bytes = ?,
                observed_size = ?, observed_mtime_ms = ?, stale = ?, stale_reason = ?, updated_at = ?
            WHERE id = ?
            """,
            [
                .int(fingerprintSize), .text(headSha256), .text(tailSha256), .int(sizeBytes),
                .int(observedSize), .int(observedMTimeMs), .int(stale ? 1 : 0),
                Self.optionalText(staleReason), .real(updatedAt.timeIntervalSince1970), .text(id)
            ])
    }

    /// 只更新展示标题；不写续播字段。
    ///
    /// - Parameters:
    ///   - id: 条目 ID
    ///   - title: 新标题
    ///   - updatedAt: 本次写入时刻
    /// - Throws: 写入失败时抛 `MTError`
    /// - Note: 单条参数化 UPDATE；标题仅由 resolve 写入。
    func setTitle(id: String, title: String, updatedAt: Date) throws {
        try db.execute(
            "UPDATE m06_items SET title = ?, updated_at = ? WHERE id = ?",
            [.text(title), .real(updatedAt.timeIntervalSince1970), .text(id)])
    }

    /// 写入续播位置；`durationMs` 由服务层算好有效时长后传入。
    ///
    /// - Parameters:
    ///   - id: 条目 ID
    ///   - positionMs: 已按 98% 归零规则处理后的位置（毫秒）
    ///   - durationMs: 本次应写入条目的播放时长（毫秒，未知为 0）
    ///   - lastPlayedAt: 本次播放记录时刻
    ///   - updatedAt: 本次写入时刻
    /// - Throws: 写入失败时抛 `MTError`
    /// - Note: 单条参数化 UPDATE；不重复做归零判断，业务规则只由服务层负责。
    func setPosition(
        id: String, positionMs: Int64, durationMs: Int64, lastPlayedAt: Date, updatedAt: Date
    ) throws {
        try db.execute(
            """
            UPDATE m06_items
            SET position_ms = ?, duration_ms = ?, last_played_at = ?, updated_at = ?
            WHERE id = ?
            """,
            [
                .int(positionMs), .int(durationMs),
                .real(lastPlayedAt.timeIntervalSince1970), .real(updatedAt.timeIntervalSince1970),
                .text(id)
            ])
    }

    // MARK: - 目录偏好

    /// 按目录键读取音轨/字幕偏好。
    ///
    /// - Parameter directoryKey: 目录偏好键（规范化目录 URI）。
    /// - Returns: 命中记录；未知目录返回 `nil`
    /// - Throws: 查询失败或库内记录损坏时抛 `MTError`
    /// - Note: 单条参数化查询，不修改数据。
    func preferences(directoryKey: String) throws -> M06StoredPreferences? {
        var result: M06StoredPreferences?
        try db.query(
            """
            SELECT directory_key, directory, audio_lang, audio_index,
                   subtitle_lang, subtitle_index, subtitle_enabled, updated_at
            FROM m06_directory_preferences WHERE directory_key = ? LIMIT 1
            """,
            [.text(directoryKey)]
        ) { row in
            if result == nil { result = try Self.decodePreferences(row) }
        }
        return result
    }

    /// 全量写入或覆盖目录偏好（`directory_key` 为唯一键）。
    ///
    /// - Parameter value: 完整偏好记录；`nil` 字段表示清除该项偏好。
    /// - Throws: 写入失败时抛 `MTError`
    /// - Note: 单条参数化 UPSERT；不同目录互不覆盖。
    func upsertPreferences(_ value: M06StoredPreferences) throws {
        try db.execute(
            """
            INSERT INTO m06_directory_preferences (
                directory_key, directory, audio_lang, audio_index,
                subtitle_lang, subtitle_index, subtitle_enabled, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(directory_key) DO UPDATE SET
                directory = excluded.directory,
                audio_lang = excluded.audio_lang,
                audio_index = excluded.audio_index,
                subtitle_lang = excluded.subtitle_lang,
                subtitle_index = excluded.subtitle_index,
                subtitle_enabled = excluded.subtitle_enabled,
                updated_at = excluded.updated_at
            """,
            [
                .text(value.directoryKey),
                .text(value.directory),
                Self.optionalText(value.audioLang),
                Self.optionalIndex(value.audioIndex),
                Self.optionalText(value.subtitleLang),
                Self.optionalIndex(value.subtitleIndex),
                Self.optionalFlag(value.subtitleEnabled),
                .real(value.updatedAt.timeIntervalSince1970)
            ])
    }

    // MARK: - 统计

    /// 当前条目总数。
    ///
    /// - Returns: `m06_items` 的行数
    /// - Throws: 查询失败时抛 `MTError`
    /// - Note: 只读聚合查询；健康检查用于填充 `detail`。
    func count() throws -> Int {
        var total: Int64 = 0
        try db.query("SELECT COUNT(*) AS total FROM m06_items") { row in total = row.int("total") ?? 0 }
        return Int(clamping: total)
    }

    // MARK: - 行编解码与参数绑定

    /// 按表列顺序绑定条目值；`insert` 与 `replace` 共用，避免两处参数漂移。
    private static func values(for item: M06StoredItem) -> [SQLValue] {
        [
            .text(item.id),
            .text(item.identityKey),
            .text(item.uri),
            .text(item.title),
            .text(item.kind.rawValue),
            .text(item.provider.rawValue),
            .int(item.durationMs),
            .int(item.sizeBytes),
            .int(item.positionMs),
            item.lastPlayedAt.map { SQLValue.real($0.timeIntervalSince1970) } ?? .null,
            .real(item.addedAt.timeIntervalSince1970),
            .int(item.fingerprintSize),
            .text(item.headSha256),
            .text(item.tailSha256),
            .int(item.observedSize),
            .int(item.observedMTimeMs),
            .int(item.stale ? 1 : 0),
            item.staleReason.map { SQLValue.text($0) } ?? .null,
            .real(item.updatedAt.timeIntervalSince1970)
        ]
    }

    /// 解码一行条目；必需列缺失或枚举越界视为库损坏。
    private static func decodeItem(_ row: SQLRow) throws -> M06StoredItem {
        guard let id = row.text("id"),
              let identityKey = row.text("identity_key"),
              let uri = row.text("uri"),
              let title = row.text("title"),
              let kindText = row.text("kind"),
              let kind = MTMediaKind(rawValue: kindText),
              let providerText = row.text("provider"),
              let provider = MTProvider(rawValue: providerText),
              let durationMs = row.int("duration_ms"),
              let sizeBytes = row.int("size_bytes"),
              let positionMs = row.int("position_ms"),
              let addedAt = date(row, "added_at"),
              let fingerprintSize = row.int("fp_size"),
              let headSha256 = row.text("fp_head"),
              let tailSha256 = row.text("fp_tail"),
              let observedSize = row.int("observed_size"),
              let observedMTimeMs = row.int("observed_mtime_ms"),
              let staleFlag = row.int("stale"),
              let updatedAt = date(row, "updated_at")
        else { throw failure("媒体库条目记录损坏") }
        return M06StoredItem(
            id: id, identityKey: identityKey, uri: uri, title: title, kind: kind, provider: provider,
            durationMs: durationMs, sizeBytes: sizeBytes, positionMs: positionMs,
            lastPlayedAt: date(row, "last_played_at"), addedAt: addedAt,
            fingerprintSize: fingerprintSize, headSha256: headSha256, tailSha256: tailSha256,
            observedSize: observedSize, observedMTimeMs: observedMTimeMs,
            stale: staleFlag != 0, staleReason: row.text("stale_reason"), updatedAt: updatedAt)
    }

    /// 解码一行目录偏好；必需列缺失视为库损坏，越界序号按未设置处理。
    private static func decodePreferences(_ row: SQLRow) throws -> M06StoredPreferences {
        guard let directoryKey = row.text("directory_key"),
              let directory = row.text("directory"),
              let updatedAt = date(row, "updated_at")
        else { throw failure("媒体库目录偏好记录损坏") }
        return M06StoredPreferences(
            directoryKey: directoryKey, directory: directory,
            audioLang: row.text("audio_lang"), audioIndex: decodedIndex(row.int("audio_index")),
            subtitleLang: row.text("subtitle_lang"), subtitleIndex: decodedIndex(row.int("subtitle_index")),
            subtitleEnabled: row.int("subtitle_enabled").map { $0 != 0 }, updatedAt: updatedAt)
    }

    /// 读取 REAL 日期列；兼容历史数据以 INTEGER 存储的情况。
    private static func date(_ row: SQLRow, _ column: String) -> Date? {
        if let seconds = row.real(column) { return Date(timeIntervalSince1970: seconds) }
        if let seconds = row.int(column) { return Date(timeIntervalSince1970: TimeInterval(seconds)) }
        return nil
    }

    /// 可空文本的绑定参数。
    private static func optionalText(_ value: String?) -> SQLValue {
        value.map { SQLValue.text($0) } ?? .null
    }

    /// 可空序号的绑定参数；只做存储映射，范围校验由服务层负责。
    private static func optionalIndex(_ value: Int?) -> SQLValue {
        value.map { SQLValue.int(Int64($0)) } ?? .null
    }

    /// 可空布尔的绑定参数（存 0/1）。
    private static func optionalFlag(_ value: Bool?) -> SQLValue {
        value.map { SQLValue.int($0 ? 1 : 0) } ?? .null
    }

    /// INTEGER 列序号 → `Int?`；越界视为未设置，避免转换陷阱。
    private static func decodedIndex(_ value: Int64?) -> Int? {
        value.flatMap { Int(exactly: $0) }
    }

    /// 存储层内部失败：统一 `MT-00-008`，message 为中文且不含任何路径。
    private static func failure(_ message: String) -> MTError {
        MTError(code: .internalError, message: message)
    }
}
