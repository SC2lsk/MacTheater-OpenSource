import Compression
import CryptoKit
// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

public struct MTModulePackage: Sendable, Identifiable {
  public var id: URL { sourceURL }
  public let sourceURL: URL
  public let fileSizeBytes: Int64
  public let sha256: String
}
public struct MTModuleSitePattern: Codable, Sendable, Equatable {
  public let hosts: [String]
  public let pathPrefix: String?
}
public struct MTModuleEntry: Codable, Sendable {
  public let styles, scripts, profiles, hints: [String]?
}
public struct MTModuleManifest: Codable, Sendable {
  public let format, id, name, version, kind, minHostVersion: String
  public let formatVersion: Int
  public let capabilities: [String]
  public let sitePatterns: [MTModuleSitePattern]
  public let entry: MTModuleEntry
}
public struct MTModuleInstallPreview: Sendable {
  public let manifest: MTModuleManifest
  public let signatureStatus: String
  public let requestedPermissions, warnings: [String]
}
public struct MTModuleApproval: Sendable {
  public let sha256: String
  public let enable: Bool
  public init(sha256: String, enable: Bool = false) {
    self.sha256 = sha256
    self.enable = enable
  }
}
public struct MTModuleRecord: Codable, Sendable, Identifiable {
  public var id: String { manifest.id }
  public var installedVersion: String { manifest.version }
  public let manifest: MTModuleManifest
  public let sha256, source: String
  public internal(set) var enabled: Bool
  public internal(set) var lastError: String? = nil
}
public struct MTModuleContribution: Sendable {
  public let sha256: String
  public let manifest: MTModuleManifest
  public let styles, scripts: [String]
  public let profiles: [Data]
  public let hints: [String]
}
public struct MTModuleEvent: Sendable { public let kind, id: String }
public struct MTModuleError: LocalizedError, Sendable {
  public let code: String
  public let reason: String
  public var errorDescription: String? { "\(code) · \(reason)" }
  init(_ n: Int, _ reason: String) {
    self.code = "MT-14-\(n)"
    self.reason = reason
  }
}
func mtSHA(_ data: Data) -> String {
  SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
func mtMatch(_ s: String, _ pattern: String) -> Bool {
  s.range(of: pattern, options: .regularExpression).map { $0 == s.startIndex..<s.endIndex } ?? false
}
func mtVersion(_ s: String) -> [Int]? {
  let p = s.split(separator: ".", omittingEmptySubsequences: false)
  guard p.count == 3, p.allSatisfy({ mtMatch(String($0), "0|[1-9][0-9]{0,8}") }) else { return nil }
  return p.compactMap { Int($0) }
}

// Strict ZIP32 reader. Never materialize archive paths on disk. Both directories agree,
// and continuous local records leave no unindexed entries or trailing payload.
private struct ModuleZIP {
  let bytes: Data
  func u16(_ p: Int) -> Int { Int(bytes[p]) | Int(bytes[p + 1]) << 8 }
  func u32(_ p: Int) -> Int { u16(p) | u16(p + 2) << 16 }
  static let crcTable: [UInt32] = (0..<256).map { i in
    var c = UInt32(i)
    for _ in 0..<8 { c = (c >> 1) ^ (c & 1 == 0 ? 0 : 0xedb8_8320) }
    return c
  }
  func files() throws -> [String: Data] {
    let bad = MTModuleError(201, "ZIP 损坏或不在支持子集中")
    let path = MTModuleError(203, "资源路径或类型不安全")
    let end = bytes.count - 22
    guard end >= 0, bytes.count <= 50 * 1024 * 1024, u32(end) == 0x0605_4b50, u16(end + 4) == 0,
      u16(end + 6) == 0, u16(end + 20) == 0
    else { throw bad }
    let count = u16(end + 10)
    let start = u32(end + 16)
    guard count > 0, count <= 1000, count == u16(end + 8), start + u32(end + 12) == end else {
      throw bad
    }
    var cur = start
    var result = [String: Data]()
    var seen = Set<String>()
    var spans = [Range<Int>]()
    var total = 0
    for _ in 0..<count {
      try Task.checkCancellation()
      guard cur + 46 <= end, u32(cur) == 0x0201_4b50 else { throw bad }
      let flags = u16(cur + 8)
      let method = u16(cur + 10)
      let crc = u32(cur + 16)
      let packed = u32(cur + 20)
      let size = u32(cur + 24)
      let n = u16(cur + 28)
      let local = u32(cur + 42)
      let mode = (u32(cur + 38) >> 16)
      let next = cur + 46 + n + u16(cur + 30) + u16(cur + 32)
      guard next <= end, u16(cur + 34) == 0, flags & ~0x800 == 0, [0, 8].contains(method),
        size <= 262144, local + 30 <= start, u32(local) == 0x0403_4b50,
        u16(local + 6) == flags, u16(local + 8) == method, u32(local + 14) == crc,
        u32(local + 18) == packed, u32(local + 22) == size, u16(local + 26) == n
      else { throw bad }
      let nameBytes = bytes[(cur + 46)..<(cur + 46 + n)]
      let body = local + 30 + n + u16(local + 28)
      guard body + packed <= start, bytes[(local + 30)..<(local + 30 + n)].elementsEqual(nameBytes),
        let name = String(bytes: nameBytes, encoding: .ascii), name.count <= 160,
        seen.insert(name.lowercased()).inserted,
        mtMatch(name, "[A-Za-z0-9_-][A-Za-z0-9_.-]*(/[A-Za-z0-9_-][A-Za-z0-9_.-]*)*/?"),
        mode & 0o111 == 0 || name.hasSuffix("/")
      else { throw path }
      let type = mode & 0o170000
      spans.append(local..<(body + packed))
      cur = next
      if name.hasSuffix("/") {
        guard size == 0, packed == 0, type == 0 || type == 0o040000 else { throw path }
        continue
      }
      guard type == 0 || type == 0o100000 else { throw path }
      total += size
      guard total <= 1_048_576 + 65536 else { throw MTModuleError(205, "解包预算超限") }
      let content: Data
      if method == 0 {
        guard packed == size else { throw bad }
        content = bytes.subdata(in: body..<(body + packed))
      } else {
        guard packed > 0 else { throw bad }
        var out = Data(count: size + 1)
        let decoded = out.withUnsafeMutableBytes { dest in
          bytes.withUnsafeBytes { src in
            compression_decode_buffer(
              dest.bindMemory(to: UInt8.self).baseAddress!, size + 1,
              src.bindMemory(to: UInt8.self).baseAddress! + body, packed, nil, COMPRESSION_ZLIB)
          }
        }
        guard decoded == size, size > 0 else { throw bad }
        content = out.prefix(size)
      }
      let check =
        content.reduce(UInt32.max) { ($0 >> 8) ^ Self.crcTable[Int(($0 ^ UInt32($1)) & 255)] }
        ^ UInt32.max
      guard Int(check) == crc else { throw bad }
      result[name] = content
    }
    var pos = 0
    for span in spans.sorted(by: { $0.lowerBound < $1.lowerBound }) {
      guard span.lowerBound == pos else { throw bad }
      pos = span.upperBound
    }
    guard pos == start, cur == end else { throw bad }
    return result
  }
}

struct MTValidatedModule {
  let contribution: MTModuleContribution
  var manifest: MTModuleManifest { contribution.manifest }
  init(_ data: Data) throws {
    let files = try ModuleZIP(bytes: data).files()
    let bad = MTModuleError(201, "清单或资源不符合格式")
    let perm = MTModuleError(205, "能力、站点或资源预算不合法")
    guard let raw = files["manifest.json"], raw.count <= 65536,
      let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
    else { throw bad }
    if json["signature"] != nil { throw MTModuleError(204, "此版本不支持签名验证") }
    if json["dependencies"] != nil { throw MTModuleError(206, "不支持外部依赖") }
    guard let m = try? JSONDecoder().decode(MTModuleManifest.self, from: raw),
      let min = mtVersion(m.minHostVersion), mtVersion(m.version) != nil
    else { throw bad }
    guard m.format == "mactheater.module", m.formatVersion == 1, m.kind == "web-extension",
      ![1, 0, 0].lexicographicallyPrecedes(min)
    else { throw MTModuleError(202, "不兼容的宿主或格式版本") }
    guard mtMatch(m.id, "[a-z0-9][a-z0-9.-]{0,79}"), !m.id.hasSuffix("."),
      !m.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, m.name.count <= 80
    else { throw bad }
    let caps = Set(m.capabilities)
    let all = Set(["siteStyles", "siteScripts", "siteProfile", "pageHints"])
    guard !caps.isEmpty, caps.isSubset(of: all), caps.count == m.capabilities.count,
      !m.sitePatterns.isEmpty, m.sitePatterns.count <= 32
    else { throw perm }
    for p in m.sitePatterns {
      guard !p.hosts.isEmpty, p.hosts.count <= 32,
        p.hosts.allSatisfy({ h in
          h.count <= 253
            && h.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
              mtMatch(String($0), "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?")
            }
        }),
        p.pathPrefix.map({ $0.hasPrefix("/") && $0.utf8.count <= 512 && !$0.contains("\\") })
          ?? true
      else { throw perm }
    }
    var used: Set<String> = ["manifest.json"]
    var total = 0
    func read(_ paths: [String]?, _ cap: String, _ folder: String, _ suffix: String) throws
      -> [Data]
    {
      let names = paths ?? []
      guard !names.isEmpty == caps.contains(cap) else { throw perm }
      return try names.map { path in
        guard path.hasPrefix(folder + "/"), path.hasSuffix(suffix),
          used.insert(path.lowercased()).inserted, let d = files[path],
          String(data: d, encoding: .utf8) != nil
        else { throw bad }
        total += d.count
        guard total <= 1_048_576 else { throw perm }
        return d
      }
    }
    let styles = try read(m.entry.styles, "siteStyles", "styles", ".css")
    let scripts = try read(m.entry.scripts, "siteScripts", "scripts", ".js")
    let profiles = try read(m.entry.profiles, "siteProfile", "profiles", ".json")
    let hints = try read(m.entry.hints, "pageHints", "hints", ".txt")
    guard used.count == files.count else { throw bad }
    struct Profile: Decodable {
      struct Actions: Decodable {
        let zoomPercent: Int?
        let readingMode, focusNavigation: Bool?
      }
      let patterns: [MTModuleSitePattern]
      let id, name: String
      let enabled: Bool
      let actions: Actions
    }
    for d in profiles {
      guard let p = try? JSONDecoder().decode(Profile.self, from: d), p.patterns == m.sitePatterns,
        !p.id.isEmpty, p.id.count <= 80, !p.name.isEmpty,
        p.actions.zoomPercent.map({ (25...500).contains($0) }) ?? true,
        let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
        let actions = obj["actions"] as? [String: Any],
        Set(actions.keys).isSubset(of: ["zoomPercent", "readingMode", "focusNavigation"])
      else { throw perm }
    }
    func strings(_ d: [Data]) -> [String] { d.map { String(decoding: $0, as: UTF8.self) } }
    contribution = MTModuleContribution(
      sha256: mtSHA(data), manifest: m, styles: strings(styles), scripts: strings(scripts),
      profiles: profiles, hints: strings(hints))
  }
}
