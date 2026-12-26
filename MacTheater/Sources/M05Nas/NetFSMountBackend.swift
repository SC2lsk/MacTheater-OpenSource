// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation
import NetFS
import CoreKit

/// Only return a volume that this operation created at `root`; do not adopt any
/// other mount. Return ownership even if its post-mount health check failed.
/// Throwing means no mount was created; `unmount` must confirm ownership has
/// ended (absent/replaced is OK) or throw to permit a subsequent retry.
public protocol M05MountBackend: Sendable {
    func mount(_ configuration: M05ShareConfiguration, password: String, at root: URL) async throws -> M05MountedVolume
    func health(of volume: M05MountedVolume) async -> M05MountHealth
    func unmount(_ volume: M05MountedVolume) async throws
}

public enum M05MountHealth: Sendable, Equatable {
    case healthy, unreachable, absent, replaced, unknown
}

public struct M05MountIdentity: Sendable, Equatable {
    public let device: dev_t
    public let inode: ino_t
    public init(device: dev_t, inode: ino_t) { self.device = device; self.inode = inode }
}

public struct M05MountedVolume: Sendable {
    public let root: URL
    public let identity: M05MountIdentity?
    fileprivate var fileSystem: M05FileSystemID?
    var usable: Bool { verificationIssue == nil }
    var verificationIssue: M05MountIssue?
    // A successful NetFS call with incomplete ownership proof is not an empty mountpoint.
    // Retain this exact point as pending, but never unmount it on guessed ownership.
    fileprivate var unverifiedPoint = false

    public init(root: URL, identity: M05MountIdentity? = nil) {
        self.root = root; self.identity = identity
    }
}

private struct M05FileSystemID: Equatable, Sendable {
    let first: Int32
    let second: Int32
    init(_ row: statfs) { (first, second) = row.f_fsid.val }
}

/// Uses NetFS directly on a blocking-I/O queue. Credentials stay in the NetFS
/// call, never in a URL, prefs file, diagnostics, or a shell. `AllowUI` lets
/// macOS present its own connect sheet when the server or a share folder still
/// needs the user; the password is not copied into that sheet by this process.
/// The macOS mount_smbfs(8) command documents a shared per-user nsmb.conf, not a
/// private per-invocation config filename, so this backend deliberately has no CLI fallback.
public struct M05NetFSMountBackend: M05MountBackend {
    public init() {}

    public func mount(_ configuration: M05ShareConfiguration, password: String, at root: URL) async throws -> M05MountedVolume {
        try await Self.io {
            try configuration.validate()
            guard root.isFileURL, root.path.hasPrefix("/"), !password.utf8.contains(0),
                  case .success(nil) = Self.mounted(at: root) else { throw M05MountIssue.mountPath.error }
            var components = URLComponents()
            components.scheme = "smb"
            components.host = configuration.host
            components.path = "/" + configuration.share
            guard let smb = components.url else { throw M05Failure.invalid }
            let openOptions = NSMutableDictionary(dictionary: [kNAUIOptionKey as String: kNAUIOptionAllowUI as String,
                kNetFSUseGuestKey as String: false, kNetFSNoUserPreferencesKey as String: true, kNetFSForceNewSessionKey as String: true])
            let mountOptions = NSMutableDictionary(dictionary: [kNetFSMountAtMountDirKey as String: true,
                kNetFSForceNewSessionKey as String: true, kNetFSSoftMountKey as String: true,
                kNetFSMountFlagsKey as String: NSNumber(value: MNT_RDONLY | MNT_DONTBROWSE | MNT_NOSUID | MNT_NODEV | MNT_NOEXEC)])
            var points: Unmanaged<CFArray>?
            let status = NetFSMountURLSync(smb as CFURL, root as CFURL, configuration.user as CFString, password as CFString,
                                           openOptions as CFMutableDictionary, mountOptions as CFMutableDictionary, &points)
            let returned = points?.takeRetainedValue() as? [Any] ?? []
            // The path was exclusively allocated by this process and verified empty of mounts before NetFS.
            // Never follow an alternate NetFS result or adopt an unrelated filesystem.
            guard status == 0 else { throw M05MountIssue.netfs(status).error }
            // NetFS may hand back a file URL or /var alias even though the kernel mounted
            // at /private/var. Never use its returned value to choose what to open.
            // An omitted reply is not proof on its own: NetFS succeeded, the fresh private
            // point was empty before the call, and the exact kernel mount and descriptor must agree.
            let pointReported = returned.isEmpty || Self.confirmsMountPoint(returned, expected: root.path)
            if pointReported,
               case let .success(row?) = Self.mounted(at: root), Self.isSMB(row), row.f_owner == geteuid() {
                let id = M05FileSystemID(row)
                var identity: M05MountIdentity?
                var denied = false
                if (row.f_flags & UInt32(MNT_RDONLY)) != 0 {
                    let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    if fd >= 0 {
                        defer { Darwin.close(fd) }
                        var st = stat(), fs = statfs()
                        if fstat(fd, &st) == 0, fstatfs(fd, &fs) == 0, M05FileSystemID(fs) == id {
                            identity = M05MountIdentity(device: st.st_dev, inode: st.st_ino)
                        }
                    } else { denied = errno == EPERM || errno == EACCES }
                }
                var volume = M05MountedVolume(root: root, identity: identity)
                volume.fileSystem = id
                if (row.f_flags & UInt32(MNT_RDONLY)) == 0 { volume.verificationIssue = .readOnlyVerification }
                else if identity == nil {
                    MTLog.warn("nas.mount.verify", ["reason":denied ? "networkVolumeAccessDenied" : "descriptorMismatch"])
                    volume.verificationIssue = denied ? .mountPermission : .mountIdentity
                }
                return volume
            }
            MTLog.warn("nas.mount.verify", ["reason":pointReported ? "kernelMountMismatch" : "netfsReplyMismatch"])
            var unresolved = M05MountedVolume(root: root)
            unresolved.verificationIssue = .mountIdentity
            unresolved.unverifiedPoint = true
            return unresolved
        }
    }

    /// NetFS can return a POSIX string, a serialized file URL, or a bridged CFURL.
    /// Accept only the exact generated point or Apple's fixed system /var alias.
    /// Kernel row and descriptor checks still use the original canonical path.
    static func confirmsMountPoint(_ returned: [Any], expected: String) -> Bool {
        guard returned.count == 1 else { return false }
        let raw: String
        if let value = returned[0] as? String { raw = value }
        else if let url = returned[0] as? URL { raw = url.absoluteString }
        else { return false }
        let path: String
        if raw.hasPrefix("file:") {
            guard let parts = URLComponents(string: raw), parts.scheme == "file",
                  parts.host == nil || parts.host == "" || parts.host == "localhost",
                  parts.user == nil, parts.password == nil, parts.port == nil,
                  parts.query == nil, parts.fragment == nil,
                  !parts.percentEncodedPath.lowercased().contains("%2f") else { return false }
            path = parts.path
        } else { path = raw }
        if exactMountPath(path, expected) { return true }
        guard expected.hasPrefix("/private/var/folders/"), path.hasPrefix("/var/folders/") else { return false }
        return exactMountPath("/private" + path, expected)
    }

    /// Accept a trailing slash only; never normalize `..` or follow symlinks.
    static func exactMountPath(_ reported:String, _ expected:String) -> Bool {
        let bytes = reported.utf8
        return bytes.elementsEqual(expected.utf8) || (bytes.last == 47 && bytes.dropLast().elementsEqual(expected.utf8))
    }

    public func health(of volume: M05MountedVolume) async -> M05MountHealth {
        (try? await Self.io {
            switch Self.match(volume) {
            case .healthy:
                let fd = Darwin.open(volume.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { return .unreachable }
                guard let directory = fdopendir(fd) else { Darwin.close(fd); return .unreachable }
                defer { closedir(directory) }
                // Ask the filesystem for a directory entry, not just cached statfs metadata.
                // readdir can succeed from a cache; the soft mount and actor timeout bound failures.
                errno = 0
                let reachable = readdir(directory) != nil || errno == 0
                let verified = Self.match(volume)
                return verified == .healthy && !reachable ? .unreachable : verified
            case let outcome: return outcome
            }
        }) ?? .unknown
    }

    public func unmount(_ volume: M05MountedVolume) async throws {
        try await Self.io {
            switch Self.match(volume) {
            case .absent, .replaced: return
            case .healthy: break
            default: throw M05Failure.unmounted
            }
            // SMB can report EBUSY for a short moment after the last browse/read even though
            // nothing holds the private point. Retry the same already-verified instance a few
            // times with a small backoff instead of abandoning a read-only test mount.
            var attempt = 0
            while true {
                if attempt > 0 {
                    Thread.sleep(forTimeInterval: min(0.05 * pow(2, Double(attempt - 1)), 0.4))
                }
                Self.unmountOnce(volume)
                let remaining = Self.match(volume)
                if remaining == .absent || remaining == .replaced { return }
                attempt += 1
                guard attempt < 5 else { throw M05Failure.unmounted }
            }
        }
    }

    /// One unmount attempt. Ownership was verified by the caller; never unmount by path
    /// unless the table still shows this exact same-user SMB filesystem.
    private static func unmountOnce(_ volume: M05MountedVolume) {
        // Prefer a descriptor-bound unmount on systems that provide it. On older
        // systems use a non-following path syscall only after rechecking the
        // same user's private, never-reused point against the mount table.
        // Darwin's fsid sysctl unmount is root-only; do not use or elevate it.
        if #available(macOS 26, *), let identity = volume.identity {
            let fd = Darwin.open(volume.root.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if fd >= 0 {
                defer { Darwin.close(fd) }
                var attributes = stat(), fs = statfs()
                if fstat(fd, &attributes) == 0, attributes.st_dev == identity.device,
                   attributes.st_ino == identity.inode, fstatfs(fd, &fs) == 0,
                   M05FileSystemID(fs) == volume.fileSystem {
                    _ = Darwin.funmount(fd, MNT_NOBLOCK)
                }
            }
        }
        // The descriptor must be closed first. funmount can be rejected on SMB
        // even though the private mount remains exactly the owned instance.
        if Self.match(volume) == .healthy {
            _ = Darwin.unmount(volume.root.path, MNT_NOBLOCK | MNT_NOFOLLOW)
        }
    }

    private static func match(_ volume: M05MountedVolume) -> M05MountHealth {
        guard let expected = volume.fileSystem else {
            if volume.unverifiedPoint, case .success(nil) = mounted(at:volume.root) {return .absent}
            return .unknown
        }
        switch mounted(at: volume.root) {
        case .failure: return .unknown
        case .success(nil): return .absent
        case let .success(row?):
            return isSMB(row) && row.f_owner == geteuid() && M05FileSystemID(row) == expected ? .healthy : .replaced
        }
    }

    static func isSMB(_ row: statfs) -> Bool {
        var type = row.f_fstypename
        return withUnsafeBytes(of: &type) { $0.prefix(while: { $0 != 0 }).elementsEqual("smbfs".utf8) }
    }

    private static func mounted(at root: URL) -> Result<statfs?, any Error> {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count >= 0 else { return .failure(M05Failure.unmounted) }
        let size = Int(count) + 32
        let entry = statfs()
        var rows = Array(repeating: entry, count: size)
        let result = getfsstat(&rows, Int32(size * MemoryLayout.stride(ofValue: entry)), MNT_NOWAIT)
        guard result >= 0, result < size else { return .failure(M05Failure.unmounted) }
        return .success(rows.prefix(Int(result)).first { row in
            var point = row.f_mntonname
            return withUnsafeBytes(of: &point) { $0.prefix(while: { $0 != 0 }).elementsEqual(root.path.utf8) }
        })
    }

    private static func io<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(with: Result(catching: operation)) }
        }
    }
}
