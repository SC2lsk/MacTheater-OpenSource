// SPDX-License-Identifier: GPL-3.0-or-later
import CoreKit
import Darwin
import Foundation

extension M05ServiceRole {
    /// Private child role. Never mirror stdin, URLs or raw errors to logs/stdout.
    /// Only the read data-plane is registered with the loopback server. All control goes over inherited FDs.
    public static func runUIPipe(port: UInt16) async throws {
        guard port > 0, M05PrivatePipe.admitted() else { throw M05Failure.invalid }
        _ = fcntl(STDOUT_FILENO,F_SETNOSIGPIPE,1)
        let configURL = MTConfigPath.fileURL
        let base = try M05PrivateMountRoot.make()
        defer { try? base.removeEmpty() } // startup failures too; never recurse into a mount.
        let memory = M05LiveSecret(), mounts = MountManager(credentials:memory, mountBase:base.url)
        let nas = NasService(uiMounts:mounts), login = M05UILogin(mounts:mounts,nas:nas,memory:memory,vault:M05LoginVault())
        let runtime = ServiceRuntime(spec:.init(module:"M05",name:"svc-nas",port:port,rssBudgetBytes:80_000_000),
                                     config:try ConfigStore(fileURL:configURL),server:HTTPServer(port:port,binding:.loopback))
        attach(nas,to:runtime)
        // Runtime invokes checks only after *its own* HTTP listener starts. A stranger's /health is not proof of ownership.
        let boot = M05PipeBoot()
        runtime.addCheck {
            await boot.start(login)
            return .init(name:"nas.privateControl",ok:true)
        }
        try await runtime.run(onStop:{ try await nas.shutdown(); await memory.clear(); try base.removeEmpty() },
                              pendingCleanup:{ await nas.ownedMountPaths().map { URL(fileURLWithPath:$0).lastPathComponent } }) { server in
            registerRoutes(nas,on:server); await nas.start()
        }
    }
}

private actor M05PipeBoot {
    var started = false
    func start(_ login:M05UILogin) {
        guard !started else { return }; started = true
        Task.detached { await M05PrivatePipe.serve(login) }
    }
}

enum M05PrivatePipe {
    private static func executable(_ pid:pid_t) -> stat? {
        var b = [CChar](repeating:0,count:4096)
        guard proc_pidpath(pid,&b,UInt32(b.count))>0 else {return nil}; var st = stat()
        return stat(b,&st)==0 && st.st_mode & S_IFMT == S_IFREG ? st:nil
    }
    static func admitted() -> Bool {
        let parent = getppid();guard parent>1, getuid()==geteuid(), getuid() != 0,
              ProcessInfo.processInfo.environment["MT_MODULE_ID"] == "M05",
              let a=executable(parent), let b=executable(getpid()), a.st_dev==b.st_dev && a.st_ino==b.st_ino else {return false}
        var info=proc_bsdinfo();guard proc_pidinfo(parent,PROC_PIDTBSDINFO,0,&info,Int32(MemoryLayout.size(ofValue:info)))==MemoryLayout.size(ofValue:info),info.pbi_uid==geteuid(),
              parent==getppid() else {return false}
        return [STDIN_FILENO,STDOUT_FILENO].allSatisfy { fd in
            var st=stat();return fstat(fd,&st)==0 && st.st_mode & S_IFMT == S_IFIFO && st.st_nlink==0 && st.st_uid==geteuid()
        }
    }
    static func send(_ r:M05LoginReply) throws {
        var data = try JSONEncoder().encode(r); data.append(10)
        try FileHandle.standardOutput.write(contentsOf:data)
    }
    private static func readChunk() async throws -> Data? {
        // Keep the blocking read off the cooperative executor. Parent exit closes stdin.
        try await withCheckedThrowingContinuation { wait in
            DispatchQueue.global(qos:.utility).async {
                var buffer = [UInt8](repeating:0,count:4096)
                while true {
                    let n = Darwin.read(STDIN_FILENO,&buffer,buffer.count)
                    if n > 0 { wait.resume(returning:Data(buffer.prefix(n)));return }
                    if n == 0 { wait.resume(returning:nil);return }
                    if errno != EINTR { wait.resume(throwing:M05Failure.invalid);return }
                }
            }
        }
    }
    static func serve(_ login:M05UILogin) async {
        defer { _ = kill(getpid(),SIGTERM) } // runtime owns the orderly unmount/stop hook.
        do {
            try send(.init("ready"));var pending=Data()
            while let bytes=try await readChunk(), !bytes.isEmpty {
                for byte in bytes {
                    if byte == 10 {
                        guard !pending.isEmpty else {try send(.init("invalid"));return}
                        let request = try? JSONDecoder().decode(M05LoginRequest.self,from:pending)
                        pending.resetBytes(in:0..<pending.count);pending.removeAll(keepingCapacity:true)
                        guard let request else { try send(.init("invalid"));continue }
                        let result = await login.execute(request)
                        // Deliberately omit host, account, share names, raw OS messages and input frame.
                        let stage: String = switch request.op { case "select","knownShare","knownShareSaved": "mount"; case "grant","revoke","grants": "directoryAuthorization"; case "inspect": "credentialMetadata"; case "login", "resume": request.share.isEmpty ? "catalog" : "mount"; case "forget": "forget"; default: "invalid" }
                        let source: String = switch request.op { case "login","knownShare": "manual"; case "resume","knownShareSaved": "saved"; case "select": "session"; default: "other" }
                        MTLog.info("nas.ui.result", ["stage":stage,"source":source,"result":result.code,"connected":String(result.connected),"remembered":String(result.remembered)])
                        try send(result)
                    } else {
                        guard pending.count < 16384 else {try send(.init("invalid"));return};pending.append(byte)
                    }
                }
            }
        } catch { /* EOF/write failure is a shutdown request, never log the frame. */ }
    }
}
