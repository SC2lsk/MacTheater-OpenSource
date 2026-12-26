// SPDX-License-Identifier: GPL-3.0-or-later
import ContractKit
import Darwin
import Foundation

/// Read-only capability observation. Unknown write access is never reported as writable;
/// seeing a recycle directory alone does not establish that moving files into it works.
public protocol M05CapabilityProbing: Sendable {
    func probe(at root: URL) async -> MTShareCapabilities
}

public struct CapabilityProbe: M05CapabilityProbing {
    public static let unknown = MTShareCapabilities(dialect: "", caseSensitive: true,
                                                   recycleStrategy: .confirmPermanent, writableRoot: false)

    public init() {}

    public func probe(at root: URL) async -> MTShareCapabilities {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { continuation.resume(returning: Self.unknown); return }
                defer { Darwin.close(fd) }
                let caseSensitive = fpathconf(fd, _PC_CASE_SENSITIVE) != 0
                let recyclePath = ["#recycle", "@Recycle", ".recycle", "Recycle Bin", "$RECYCLE.BIN"].first { name in
                    var st = stat()
                    return fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0
                        && (st.st_mode & S_IFMT) == S_IFDIR
                }
                var fs = statfs(), dialect = ""
                if fstatfs(fd, &fs) == 0, M05NetFSMountBackend.isSMB(fs) { dialect = Self.dialect(at: root) }
                // Neither a local access check nor a directory name attests the server ACL.
                continuation.resume(returning: MTShareCapabilities(
                    dialect: dialect, caseSensitive: caseSensitive, recycleStrategy: .confirmPermanent,
                    recyclePath: recyclePath, writableRoot: false, nameNormalization: Self.normalization(at: fd)))
            }
        }
    }

    private static func normalization(at fd: Int32) -> String {
        let copy = dup(fd)
        guard copy >= 0 else { return "unknown" }
        guard let directory = fdopendir(copy) else { Darwin.close(copy); return "unknown" }
        defer { closedir(directory) }
        var forms = Set<String>()
        for _ in 0..<128 {
            guard let entry = readdir(directory) else { break }
            let length = Int(entry.pointee.d_namlen)
            let raw = withUnsafeBytes(of: &entry.pointee.d_name) { Array($0.prefix(length)) }
            guard let name = String(bytes: raw, encoding: .utf8) else { continue }
            let nfc = raw.elementsEqual(name.precomposedStringWithCanonicalMapping.utf8)
            let nfd = raw.elementsEqual(name.decomposedStringWithCanonicalMapping.utf8)
            if nfc != nfd { forms.insert(nfc ? "nfc" : "nfd") }
            if forms.count > 1 { return "unknown" }
        }
        return forms.first ?? "unknown"
    }

    /// Scoped to a single existing mount. The only dynamic argument is a local path;
    /// don't pass or inherit any credential environment, and never log command output.
    static func dialect(at root: URL) -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/smbutil")
        process.arguments = ["statshares", "-m", root.path, "-f", "Json"]
        process.environment = ["LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return "" }
        do { try process.run() } catch { return "" }
        defer { if process.isRunning { process.terminate() } }
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: .milliseconds(600))
        var bytes = Data(), scratch = [UInt8](repeating: 0, count: 4096)
        while clock.now < deadline {
            let count = scratch.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                guard bytes.count + count <= 65536 else { return "" }
                bytes.append(contentsOf: scratch.prefix(count))
            } else if count == 0 && !process.isRunning {
                guard process.terminationStatus == 0, let json = try? JSONSerialization.jsonObject(with: bytes) else { return "" }
                return parsedDialect(json)
            } else if count == 0 || errno == EAGAIN || errno == EINTR {
                usleep(5_000)
            } else { return "" }
        }
        return ""
    }

    private static func parsedDialect(_ node: Any) -> String {
        func versions(_ node: Any, depth: Int = 0) -> Set<String> {
            guard depth < 12 else { return [] }
            if let object = node as? [String: Any] {
                var out: Set<String> = []
                if let value = object["SMB_VERSION"] as? String { out.insert(value) }
                for value in object.values { out.formUnion(versions(value, depth: depth + 1)) }
                return out
            }
            return (node as? [Any])?.reduce(into: []) { $0.formUnion(versions($1, depth: depth + 1)) } ?? []
        }
        let found = versions(node)
        guard found.count == 1 else { return "" }
        switch found.first {
        case "SMB_1": return "SMB 1"
        case "SMB_2.0", "SMB_2.002": return "SMB 2.0.2"
        case "SMB_2.1", "SMB_2.1.0": return "SMB 2.1"
        case "SMB_3.0": return "SMB 3.0"
        case "SMB_3.02", "SMB_3.0.2": return "SMB 3.0.2"
        case "SMB_3.1.1": return "SMB 3.1.1"
        default: return ""
        }
    }
}
