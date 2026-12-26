// SPDX-License-Identifier: GPL-3.0-or-later
// M00 · Read-only, startup-time mapping of Home cards to M05 directories.
import CoreKit
import Foundation

struct FilePageRoot: Decodable, Sendable {
    let index: Int
    let uri: String
    let shareName: String // M05 configuration name, not the remote share component.

    enum Invalid: Error { case configuration }
    static let key = "m00.filePageRoots"

    static func load(from config: any ConfigClient) throws -> [Int: Self] {
        let rows = try config.value(key, as: [Self].self)
        guard (1...6).contains(rows.count) else { throw Invalid.configuration }
        var result: [Int: Self] = [:]
        let identifiers = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        for row in rows {
            guard (0..<6).contains(row.index), result[row.index] == nil,
                  (1...64).contains(row.shareName.utf8.count),
                  row.shareName.unicodeScalars.allSatisfy(identifiers.contains),
                  FilePageNas.Address(row.uri) != nil else { throw Invalid.configuration }
            result[row.index] = Self(index: row.index, uri: row.uri.hasSuffix("/") ? String(row.uri.dropLast()) : row.uri,
                                     shareName: row.shareName)
        }
        return result
    }
}
