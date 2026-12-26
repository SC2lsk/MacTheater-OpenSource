// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// An immutable copy supplied by a trusted host adapter after verifying source authorization.
/// Not a transferable grant: reacquire bytes from the live grant before every install/update.
public struct MTModuleSnapshot: Sendable {
  let data: Data
  public let sourceName: String
  public let sha256: String
  public var fileSizeBytes: Int64 { Int64(data.count) }
  public init(data: Data, sourceName: String) throws {
    guard !data.isEmpty, data.count <= 50 * 1024 * 1024 else { throw MTModuleError(201, "包大小超限") }
    guard !sourceName.isEmpty, sourceName.count <= 255, !sourceName.contains("/"),
      !sourceName.contains("\\"),
      !sourceName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else { throw MTModuleError(203, "来源名称非法") }
    self.data = data
    self.sourceName = sourceName
    self.sha256 = mtSHA(data)
  }
}
