// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

/// At grant time, SMB may resolve case or normalization aliases silently. Require
/// the exact bytes advertised by each parent, not just an openat success.
enum M05GrantDirectory {
    static func inode(_ lease: M05MountLease, names:[String]) async throws -> ino_t {
        try await M05ReaderIO.run(.metadata) { token in
            try M05PathResolver.withDirectory(lease,[],token) { root in
                var fd=fcntl(root.fd,F_DUPFD_CLOEXEC,0);guard fd>=0 else {throw M05Failure.invalid};defer {close(fd)}
                var budget=250_000
                for name in names {
                    try token.check()
                    let scan=openat(fd,".",O_RDONLY|O_DIRECTORY|O_CLOEXEC|O_NOFOLLOW)
                    guard scan>=0 else {throw M05Failure.invalid}; guard let dir=fdopendir(scan) else {close(scan);throw M05Failure.invalid}
                    let expected=Array(name.utf8)
                    let match:ino_t? = try { defer {closedir(dir)}
                        while budget>0 { budget-=1
                            try token.check();guard let e=readdir(dir) else {return nil}
                            let n=Int(e.pointee.d_namlen)
                            guard n==expected.count else {continue}
                            if withUnsafeBytes(of:&e.pointee.d_name, { $0.prefix(n).elementsEqual(expected) }) {return e.pointee.d_ino}
                        };throw M05Failure.invalid
                    }()
                    guard let match else {throw M05Failure.invalid}
                    let next=openat(fd,name,O_RDONLY|O_DIRECTORY|O_CLOEXEC|O_NOFOLLOW)
                    guard next>=0 else {throw M05Failure.invalid};close(fd);fd=next
                    let info=try M05PathResolver.descriptorInfo(fd)
                    guard info.st_dev==root.device, match==0 || match==info.st_ino else {throw M05Failure.invalid}
                }
                return try M05PathResolver.descriptorInfo(fd).st_ino
            }
        }
    }
}
