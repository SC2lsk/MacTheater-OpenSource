// SPDX-License-Identifier: GPL-3.0-or-later
import ContractKit
import Darwin
import Foundation

/// Allowlisted, non-secret categories for the private M05/UI control channel. Never carry raw NetFS messages.
enum M05MountIssue: String, Sendable {
    case mountPermission, network, shareUnavailable, readOnlyVerification, mountIdentity, mountPath, timeout, accountPolicy
    case incompatible = "protocol"
    case mount, credentials, catalogTooLarge
    case catalogAccessDenied, catalogNoPasswordPrompt, catalogRepeatedPrompt, catalogTTY, catalogTool, catalogAuthRejected, catalogUnverified

    var error: MTError {
        MTError(code: self == .credentials ? .nasCredentialInvalid : .nasNotMounted,
                message: self == .credentials ? "NAS 身份验证失败" : "未能建立经验证的只读挂载", detail: rawValue)
    }
    static func from(_ e: any Error) -> Self {
        guard let e = e as? MTError else { return .mount }
        if let value = e.detail.flatMap(Self.init(rawValue:)) { return value }
        return e.knownCode == .nasCredentialInvalid ? .credentials : .mount
    }
    /// NetFS returns positive errno or negative OSStatus. Permission denial can be local TCC/ACL, not necessarily bad credentials.
    static func netfs(_ code: Int32) -> Self {
        switch code {
        case ELOOP,ENOTDIR: return .mountPath
        case EAUTH: return .credentials
        case EPERM,EACCES: return .mountPermission
        case -5045,-5046,-5999: return .accountPolicy
        case -5998,-6003: return .shareUnavailable
        case -5997,-5996,EPROTONOSUPPORT,EPROTOTYPE: return .incompatible
        case ETIMEDOUT: return .timeout
        case ENETDOWN,ENETUNREACH,ECONNREFUSED,ECONNRESET,EHOSTDOWN,EHOSTUNREACH,ENOTCONN: return .network
        default: return .mount
        }
    }
}

/// Per-UI-run base outside TCC-protected AppData. Never inherit TMPDIR, enumerate older bases, or delete recursively.
struct M05PrivateMountRoot: Sendable {
    let url: URL
    private let device: dev_t, inode: ino_t

    static func make() throws -> Self {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let size = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        guard size > 1, size <= buffer.count, let raw = String(validatingCString: buffer), raw.hasPrefix("/"),
              let real = realpath(raw,nil) else { throw M05MountIssue.mountPath.error }
        defer { free(real) }
        guard let path = String(validatingCString:real) else { throw M05MountIssue.mountPath.error }
        let parent = open(path,O_RDONLY|O_CLOEXEC|O_DIRECTORY|O_NOFOLLOW)
        guard parent >= 0 else { throw M05MountIssue.mountPath.error }; defer { close(parent) }
        var st=stat(), fs=statfs()
        guard fstat(parent,&st)==0, st.st_uid==geteuid(), st.st_mode & 0o022 == 0,
              fstatfs(parent,&fs)==0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { throw M05MountIssue.mountPath.error }
        // mkdirat anchors creation in the checked directory; UUID is never reused or reclaimed by prefix.
        let name = "mactheater-nas-" + UUID().uuidString
        guard mkdirat(parent,name,0o700)==0 else { throw M05MountIssue.mountPath.error }
        let url = URL(fileURLWithPath:path,isDirectory:true).appendingPathComponent(name,isDirectory:true)
        var entry=stat(), viaPath=stat()
        guard fstatat(parent,name,&entry,AT_SYMLINK_NOFOLLOW)==0, lstat(url.path,&viaPath)==0,
              entry.st_dev==viaPath.st_dev,entry.st_ino==viaPath.st_ino,entry.st_dev==st.st_dev,
              entry.st_mode & S_IFMT == S_IFDIR, entry.st_mode & 0o777 == 0o700,entry.st_uid==geteuid() else {throw M05MountIssue.mountPath.error}
        return Self(url:url,device:entry.st_dev,inode:entry.st_ino)
    }
    func removeEmpty() throws {
        var st=stat()
        guard lstat(url.path,&st)==0 else { if errno==ENOENT {return};throw M05MountIssue.mountPath.error }
        guard st.st_dev==device, st.st_ino==inode, st.st_mode & S_IFMT == S_IFDIR, st.st_uid==geteuid(), rmdir(url.path)==0 else {throw M05MountIssue.mountPath.error}
    }
}
