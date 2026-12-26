// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

/// Server-root catalog only. Production uses one pinned Samba helper and never falls back to another login attempt.
/// The Darwin PTY exchange below is retained only for legacy diagnostics and offline fixture comparisons.
public enum M05ServerCatalog {
    public static func list(host: String, user: String, password: String) async throws -> [String] {
        let host = try M05LoginIdentity.canonicalHost(host)
        guard !user.isEmpty, user.utf8.count <= 255, user.caseInsensitiveCompare("guest") != .orderedSame,
              !user.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !password.isEmpty, password.utf8.count <= 128, // SMBClient's SMB_MAXPASSWORDLEN; never authenticate a silently truncated prefix.
              !password.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !user.contains(where: { "%/@\\;:".contains($0) }), !["anonymous", "anonymous logon"].contains(user.lowercased())
        else { throw M05Failure.invalid }
        let worker = Task.detached(priority: .userInitiated) {
            try M05SambaCatalog.list(host:host,user:user,password:password)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    /// Format from Apple's smbutil/view.c: %-48s%-8s%s (byte widths, not characters).
    /// Require the complete table and its count. Ambiguous/non-roundtrippable rows fail rather than open a guessed share.
    static func disks(in bytes: Data) throws -> [String] {
        guard bytes.count <= 1_048_576, let text = String(data: bytes, encoding: .utf8) else { throw M05MountIssue.incompatible.error }
        var lines = text.components(separatedBy: "\n"); while lines.last == "" { lines.removeLast() }
        if lines == ["0 shares listed"] { return [] }
        guard lines.count >= 3, lines[0].split(separator: " ") == ["Share", "Type", "Comments"],
              lines[1].count >= 3, lines[1].allSatisfy({ $0 == "-" }), let last = lines.last else { throw M05MountIssue.incompatible.error }
        let summary = last.split(separator: " ")
        guard summary.count == 3, summary[1] == "shares", summary[2] == "listed", let total = Int(summary[0]), total >= 0 else { throw M05MountIssue.incompatible.error }
        guard total <= 2048 else { throw M05MountIssue.catalogTooLarge.error }
        var rows = Array(lines.dropFirst(2).dropLast()); if rows.last == "" { rows.removeLast() }
        guard rows.count == total else { throw M05MountIssue.incompatible.error }
        let types = ["Disk    ","Printer ","Pipe    ","Comm    ","Unknown "].map { Array($0.utf8) }
        var names = [String](), seen = Set<Data>()
        for row in rows {
            let b = Array(row.utf8); guard b.count >= 56 else { throw M05MountIssue.incompatible.error }
            // Type starts at 48 for padded names, or immediately after a long share name.
            var match: (Int,Int)?
            for offset in 48...min(255, b.count-8) {
                for (index,type) in types.enumerated() where b[offset..<offset+8].elementsEqual(type) {
                    // A second apparent type in a long name/comment is not a safe delimiter.
                    guard match == nil else { throw M05MountIssue.incompatible.error }; match = (offset,index)
                }
            }
            guard let (offset,type) = match else { throw M05MountIssue.incompatible.error }
            guard type == 0 else { continue }
            var raw = b[..<offset]; if offset == 48 { while raw.last == 32 { raw = raw.dropLast() } }
            guard let name = String(bytes:raw, encoding:.utf8), M05ShareConfiguration.validComponent(name),
                  name.caseInsensitiveCompare("IPC$") != .orderedSame, seen.insert(Data(raw)).inserted else { throw M05MountIssue.incompatible.error }
            names.append(name)
        }
        guard names.count <= 256, names.reduce(0,{$0+$1.utf8.count}) <= 8192 else { throw M05MountIssue.catalogTooLarge.error }
        return names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    /// POSIX_SPAWN_SETSID does not imply that an addopen file action becomes the child's controlling terminal.
    /// This fresh executable has no server secrets and can exec *only* the system catalog command.
    public static func execTTY(arguments: [String]) -> Never {
        guard arguments.count == 3, arguments[0] == "view", arguments[1] == "-f", arguments[2].hasPrefix("//") else { _exit(64) }
        let address = arguments[2].dropFirst(2).split(separator: "@", omittingEmptySubsequences: false)
        guard address.count == 2, let name = address[0].removingPercentEncoding, !name.isEmpty, name.utf8.count <= 255,
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains), name.caseInsensitiveCompare("guest") != .orderedSame,
              name.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.~-")) == String(address[0]),
              (try? M05LoginIdentity.canonicalHost(String(address[1]))) == String(address[1]) else { _exit(64) }
        execAttached("/usr/bin/smbutil", arguments)
    }
    // Tests use this same setup with a local fixture instead of touching the network.
    static func execAttached(_ target: String, _ args: [String]) -> Never {
        guard getuid() != 0, getuid() == geteuid(), getpid() == getsid(0), isatty(0) == 1,
              isatty(1) == 0, isatty(2) == 0 else { _exit(125) }
        // Never take over a terminal of another session. No privileged force flag.
        if tcgetpgrp(0) != getpgrp() { guard ioctl(0,TIOCSCTTY,0)==0 else { _exit(125) } }
        guard tcgetpgrp(0) == getpgrp() else { _exit(125) }
        let tty=open("/dev/tty",O_RDWR|O_CLOEXEC|O_NOCTTY); guard tty >= 0 else { _exit(125) }; close(tty)
        let argv=([target]+args).map{strdup($0)}+[nil];guard !argv.dropLast().contains(where:{$0==nil}) else { _exit(125) }
        _=execv(target,argv); _exit(125)
    }

    // Internal injectable executable is for an offline fixture; production always mediates system smbutil via execTTY.
    static func exchange(program: String, args: [String], secret: String, seconds: Double) throws -> Data {
        var master: Int32 = -1, slave: Int32 = -1, path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard openpty(&master, &slave, &path, nil, nil) == 0 else { throw M05MountIssue.catalogTTY.error }
        defer { close(master); close(slave) }
        var fds = [Int32](repeating: -1,count: 2); guard pipe(&fds) == 0 else { throw M05MountIssue.incompatible.error }
        let reader = fds[0], writer = fds[1]; defer { close(reader) }
        var errors = [Int32](repeating:-1,count:2); guard pipe(&errors) == 0 else { close(writer); throw M05MountIssue.catalogTool.error }
        let errorReader = errors[0], errorWriter = errors[1]; defer { close(errorReader); close(errorWriter) }
        var actions: posix_spawn_file_actions_t?, attrs: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { close(writer); throw M05MountIssue.incompatible.error }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attrs) == 0 else { close(writer); throw M05MountIssue.incompatible.error }
        defer { posix_spawnattr_destroy(&attrs) }
        guard posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_adddup2(&actions,slave,0) == 0,
              posix_spawn_file_actions_adddup2(&actions,writer,1) == 0,
              posix_spawn_file_actions_adddup2(&actions,errorWriter,2) == 0 else { close(writer); throw M05MountIssue.incompatible.error }
        let argv = ([program]+args).map {strdup($0)}+[nil];let env = [strdup("PATH=/usr/bin:/bin"),strdup("LC_ALL=C"),nil]
        defer {argv.forEach {free($0)};env.forEach {free($0)}}
        guard !argv.dropLast().contains(where:{$0==nil}), !env.dropLast().contains(where:{$0==nil}) else {close(writer);throw M05MountIssue.incompatible.error}
        var pid:pid_t=0;let rc=posix_spawn(&pid,program,&actions,&attrs,argv,env);close(writer)
        guard rc == 0 else {throw M05MountIssue.catalogTool.error}
        var reaped=false
        defer {if !reaped {kill(pid,SIGKILL);var st:Int32=0;while waitpid(pid,&st,0)<0 && errno==EINTR {}}}
        guard fcntl(errorReader,F_SETFL,O_NONBLOCK) == 0, fcntl(reader,F_SETFL,O_NONBLOCK) == 0, fcntl(master,F_SETFL,O_NONBLOCK) == 0 else { throw M05MountIssue.catalogTTY.error }
        var diagnostics = Data()
        var output=Data(), prompt=Data(), sent=false, bytes=[UInt8](repeating:0,count:4096), status:Int32=0
        let deadline=ContinuousClock.now.advanced(by:.milliseconds(Int(seconds*1000)))
        while true {
            try Task.checkCancellation(); guard ContinuousClock.now < deadline else {
                if !prompt.isEmpty { throw M05MountIssue.catalogTTY.error }
                throw M05MountIssue.timeout.error
            }
            var pf=[pollfd(fd:master,events:Int16(POLLIN),revents:0),pollfd(fd:reader,events:Int16(POLLIN),revents:0),pollfd(fd:errorReader,events:Int16(POLLIN),revents:0)]
            let n=poll(&pf,3,100);if n<0 && errno==EINTR {continue};guard n>=0 else {throw M05MountIssue.incompatible.error}
            for (index,fd) in [master,reader,errorReader].enumerated() where pf[index].revents != 0 || (index == 2 && pf[1].revents & Int16(POLLHUP) != 0) {
                while true {
                    let count=Darwin.read(fd,&bytes,bytes.count);if count<0 && errno==EINTR {continue};guard count>0 else {break}
                    if index == 2 { guard diagnostics.count + count <= 8192 else { throw M05MountIssue.catalogTool.error }; diagnostics.append(contentsOf:bytes.prefix(count)); continue }
                    if index==1 {guard output.count+count<=1_048_576 else {throw M05MountIssue.catalogTooLarge.error};output.append(contentsOf:bytes.prefix(count));continue}
                    prompt.append(contentsOf:bytes.prefix(count));guard prompt.count<=256 else {throw M05MountIssue.catalogTTY.error}
                    if sent {
                        let rest = prompt.drop(while: { $0 == 10 || $0 == 13 })
                        if rest.isEmpty { prompt.removeAll(); continue }
                        let prefix = Array("Password for ".utf8)
                        if rest.starts(with:prefix) { throw M05MountIssue.catalogRepeatedPrompt.error }
                        if prefix.starts(with:rest) { continue }
                        throw M05MountIssue.catalogTTY.error // never decode/emit unexpected post-submit TTY bytes
                    }
                    guard let msg=String(data:prompt,encoding:.utf8),msg.hasPrefix("Password for "),msg.hasSuffix(": ") else {continue}
                    var term=termios();guard tcgetattr(slave,&term)==0, term.c_lflag & tcflag_t(ECHO|ECHONL)==0,
                          !msg.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {throw M05MountIssue.catalogTTY.error}
                    var data=Array(secret.utf8)+[10];defer {_=data.withUnsafeMutableBytes{$0.initializeMemory(as:UInt8.self,repeating:0)}}
                    guard data.withUnsafeBytes({Darwin.write(master,$0.baseAddress,$0.count)})==data.count else {throw M05MountIssue.incompatible.error}
                    sent=true;prompt.removeAll()
                }
            }
            if !reaped {let w=waitpid(pid,&status,WNOHANG);if w<0 && errno != EINTR {throw M05MountIssue.incompatible.error};reaped=w==pid}
            if reaped && (pf[1].revents & Int16(POLLHUP)) != 0 {break}
        }
        if status != 0 {
            if status == 125 << 8 { throw M05MountIssue.catalogTTY.error }
            if status & 0x7f != 0 || status == 64 << 8 { throw M05MountIssue.catalogTool.error }
            throw failure(diagnostics, submitted:sent).error
        }
        // A fresh process that silently authenticated without reading this password is not proof of these credentials.
        guard sent else {throw M05MountIssue.catalogNoPasswordPrompt.error}
        guard prompt.isEmpty else {throw M05MountIssue.catalogTTY.error};return output
    }
    static func failure(_ output:Data, submitted:Bool) -> M05MountIssue {
        // stdout includes server-controlled share names/comments. Never classify a table entry as an OS diagnostic.
        let lines = String(decoding:output.suffix(4096),as:UTF8.self).lowercased().split(separator:"\n")
        let s = lines.filter { $0.hasPrefix("smbutil: ") }.joined(separator:"\n")
        if s.contains("timed out") {return .timeout}
        if ["no route", "unreachable", "connection refused", "connection reset", "not responding", "can't get server address", "could not resolve", "host is down", "network is down"].contains(where:s.contains) {return .network}
        if s.contains("not supported") {return .incompatible}
        if s.contains("permission denied") || s.contains("access denied") {return .mountPermission}
        guard submitted else {return .catalogNoPasswordPrompt}
        // A rejection of the offered identity is not proof the user typed a bad password.
        if lines.contains(where:{ line in
            ["smbutil: server rejected the authentication: ", "smbutil: server rejected the connection: "].contains { prefix in
                line.hasPrefix(prefix) && ["authentication error","logon failure","nt_status_logon_failure"].contains(String(line.dropFirst(prefix.count)).trimmingCharacters(in:.whitespacesAndNewlines))
            }
        }) { return .catalogAuthRejected }
        return .catalogUnverified
    }
}
