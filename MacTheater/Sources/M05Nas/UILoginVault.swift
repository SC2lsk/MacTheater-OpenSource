// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

/// The only production persistent NAS password source. No system keychain access,
/// implicit migration, alternate-store lookup, or authorization dialog.
struct M05LoginVault: M05LoginPersisting {
    private func local(_ storage:M05LoginStorage) throws -> M05LocalFileVault {
        guard storage == .localFile, getuid() == geteuid(), getuid() != 0,
              ProcessInfo.processInfo.environment["MT_MODULE_ID"] == "M05" else {throw M05SavedAccess.blocked}
        return try M05LocalFileVault()
    }
    func inspect(_ ref:String) throws {try local(.localFile).inspect(ref)}
    func read(_ ref:String,_ storage:M05LoginStorage) throws -> String {try local(storage).read(ref)}
    func save(_ value:String,_ ref:String,_ storage:M05LoginStorage) throws {try local(storage).save(value,ref)}
    func remove(_ ref:String,_ storage:M05LoginStorage) throws {try local(storage).remove(ref)}
}
