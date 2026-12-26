// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Darwin
import Foundation

/// Only the colocated digest-pinned helper may consume credentials. A failure never attempts a second backend.
enum M05SambaCatalog {
    static func list(host: String, user: String, password: String) throws -> [String] {
        guard let app = Bundle.main.executableURL else { throw M05MountIssue.catalogTool.error }
        let tool = app.deletingLastPathComponent().appendingPathComponent("mt-samba-catalog")
        var st = stat()
        guard lstat(tool.path,&st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o022 == 0,
              st.st_uid == geteuid() || st.st_uid == 0, (1...4_194_304).contains(st.st_size),
              let binary = try? Data(contentsOf:tool), SHA256.hash(data:binary).map({String(format:"%02x",$0)}).joined() == SambaCatalogPin.digest else { throw M05MountIssue.catalogTool.error }
        let h = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        var packet = Data(); defer {packet.resetBytes(in:0..<packet.count)}
        for field in [h,user,password] { packet.append(contentsOf:field.utf8); packet.append(0) }
        guard packet.count <= 700 else { throw M05MountIssue.catalogUnverified.error }
        let input = Pipe(), output = Pipe(), process = Process()
        process.executableURL = tool; process.currentDirectoryURL = URL(fileURLWithPath:"/",isDirectory:true); process.arguments = []; process.environment = ["LC_ALL":"C","PATH":"/usr/bin:/bin"]
        process.standardInput=input; process.standardOutput=output; process.standardError=FileHandle.nullDevice
        // Fits a fresh pipe. Transfer before starting: no parent SIGPIPE if a child rejects its policy.
        try input.fileHandleForWriting.write(contentsOf:packet); try input.fileHandleForWriting.close();packet.resetBytes(in:0..<packet.count)
        try Task.checkCancellation()
        do { try process.run() } catch { throw M05MountIssue.catalogTool.error }
        defer { if process.isRunning { kill(process.processIdentifier,SIGKILL) }; process.waitUntilExit() }
        let fd=output.fileHandleForReading.fileDescriptor
        guard fcntl(fd,F_SETFL,O_NONBLOCK) == 0 else {throw M05MountIssue.catalogTool.error}
        let deadline=ContinuousClock.now + .seconds(22); var data=Data(), buf=[UInt8](repeating:0,count:4096)
        while true {
            try Task.checkCancellation();guard ContinuousClock.now < deadline else {throw M05MountIssue.timeout.error}
            var p = pollfd(fd:fd,events:Int16(POLLIN),revents:0);let n=poll(&p,1,50)
            if n<0 && errno==EINTR {continue};guard n>=0 else {throw M05MountIssue.catalogTool.error};if n==0 {continue}
            let count=Darwin.read(fd,&buf,buf.count);if count==0 {break};if count<0 && [EAGAIN,EINTR].contains(errno) {continue}
            guard count>0, data.count+count<=9000 else {throw M05MountIssue.catalogTooLarge.error};data.append(contentsOf:buf.prefix(count))
        }
        while process.isRunning { try Task.checkCancellation(); guard ContinuousClock.now < deadline else {throw M05MountIssue.timeout.error};usleep(10000) }
        guard process.terminationReason == .exit else {throw (process.terminationStatus == SIGALRM ? M05MountIssue.timeout : .catalogTool).error}
        switch process.terminationStatus {
        case 0: return try disks(data)
        case 72: throw M05MountIssue.timeout.error
        case 73: throw M05MountIssue.network.error
        case 74: throw M05MountIssue.catalogAccessDenied.error // errno alone cannot distinguish password failure and server ACL
        case 75: throw M05MountIssue.catalogTooLarge.error
        case 64,70: throw M05MountIssue.catalogUnverified.error
        default: throw M05MountIssue.catalogTool.error
        }
    }
    static func disks(_ bytes:Data)throws->[String] {
        guard bytes.count<=9000, bytes.starts(with:[77,84,67,49,0]), bytes.last==0 else {throw M05MountIssue.catalogUnverified.error}
        let rows=bytes.dropFirst(5);if rows.isEmpty {return []}
        var seen=Set<Data>(), list=[String](), sum=0
        for b in rows.dropLast().split(separator:0,omittingEmptySubsequences:false) {
            guard let name=String(bytes:b,encoding:.utf8),M05ShareConfiguration.validComponent(name),name.caseInsensitiveCompare("IPC$") != .orderedSame,
                  seen.insert(Data(b)).inserted else {throw M05MountIssue.catalogUnverified.error}
            sum += b.count;guard list.count<256,sum<=8192 else {throw M05MountIssue.catalogTooLarge.error};list.append(name)
        }
        return list.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }
}
