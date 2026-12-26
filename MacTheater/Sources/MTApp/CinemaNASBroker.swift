// SPDX-License-Identifier: GPL-3.0-or-later
// Private, inherited pipes only. No credential-bearing HTTP, argv, env, disk or logging.
import Darwin
import Foundation
import CoreKit

struct CinemaNASReply: Decodable, Sendable {
    let ok, connected, remembered: Bool
    let name, code: String
    let shares: [String]?
    let grants: [[String]]?
    /// Aligned with `grants`; absent on older replies, which are all read-only.
    let grantModes: [String]?
    let verifiedLatencyMs: Double?
}
struct CinemaNASRequest: Encodable, Sendable {
    let op, host, share, user: String
    let password: String?
    let remember: Bool?
    let storage = "localFile"
    var components: [String]? = nil
    var mode: String? = nil
}
struct CinemaNASRoute: Sendable { let name: String; let nas, library: UInt16 }
private enum ChannelFailure: Error { case unavailable }

private func readPacket(_ handle: FileHandle, until deadline: ContinuousClock.Instant) throws -> Data {
    var bytes=Data(), pfd=pollfd(fd:handle.fileDescriptor,events:Int16(POLLIN),revents:0)
    var buffer = [UInt8](repeating: 0, count: 8192)
    // A single request is outstanding. Catalog replies may exceed the credential input limit.
    while bytes.count < 1024 * 1024 {
        let d=ContinuousClock.now.duration(to:deadline).components
        let ms=min(Int64(60_000),d.seconds*1000+d.attoseconds/1_000_000_000_000_000)
        guard ms>0 else {throw ChannelFailure.unavailable}
        let n=poll(&pfd,1,Int32(ms));if n<0 && errno==EINTR {continue};guard n>0 else {throw ChannelFailure.unavailable}
        let count=Darwin.read(handle.fileDescriptor,&buffer,min(buffer.count,1024 * 1024-bytes.count));if count<0 && errno==EINTR {continue};guard count>0 else {throw ChannelFailure.unavailable}
        if let lf=buffer[..<count].firstIndex(of:10) {guard lf==count-1 else{throw ChannelFailure.unavailable};bytes.append(contentsOf:buffer[..<lf]);return bytes};bytes.append(contentsOf:buffer[..<count])
    };throw ChannelFailure.unavailable
}

private func availablePort() throws -> UInt16 {
    let fd=socket(AF_INET,SOCK_STREAM,0);guard fd>=0 else {throw ChannelFailure.unavailable};defer{close(fd)}
    var a=sockaddr_in();a.sin_len=UInt8(MemoryLayout<sockaddr_in>.size);a.sin_family=sa_family_t(AF_INET);a.sin_addr.s_addr=inet_addr("127.0.0.1");var n=socklen_t(a.sin_len)
    let success=withUnsafeMutablePointer(to:&a){$0.withMemoryRebound(to:sockaddr.self,capacity:1){ Darwin.bind(fd,$0,n)==0 && getsockname(fd,$0,&n)==0 }}
    guard success else{throw ChannelFailure.unavailable};return UInt16(bigEndian:a.sin_port)
}

/// Confined to CinemaNASBroker's serial queue. A child must acknowledge its own bind over stdout.
private final class OwnedCinemaChild {
    let process=Process(), port:UInt16
    let sendPipe=Pipe(), replyPipe=Pipe()
    init(executable:URL, directory:URL, module:String, nasPort:UInt16? = nil) throws {
        port=try availablePort();process.executableURL=executable
        if let nasPort {process.arguments=["--role","svc-library","--ui-pipe","--port",String(port),"--nas-port",String(nasPort)]}
        else {process.arguments=["--role","svc-nas","--ui-pipe","--port",String(port)]}
        process.environment=ProcessInfo.processInfo.environment.merging(["MT_MODULE_ID":module,"MT_CONFIG_FILE":directory.appendingPathComponent("config.json").path,"MT_LOG_DIR":directory.appendingPathComponent("logs").path]){_,v in v}
        process.standardInput=sendPipe;process.standardOutput=replyPipe;process.standardError=FileHandle.nullDevice
        _ = fcntl(sendPipe.fileHandleForWriting.fileDescriptor,F_SETNOSIGPIPE,1)
        try process.run();try? sendPipe.fileHandleForReading.close();try? replyPipe.fileHandleForWriting.close()
        do {let packet=try readPacket(replyPipe.fileHandleForReading,until:.now.advanced(by:.seconds(8)));guard let obj=try JSONSerialization.jsonObject(with:packet) as? [String:Any],obj["code"] as? String=="ready",obj["ok"] as? Bool==true,process.isRunning else{throw ChannelFailure.unavailable}}
        catch {closeInput();throw error}
    }
    func closeInput(){try? sendPipe.fileHandleForWriting.close()}
    func request(_ value:CinemaNASRequest) throws -> CinemaNASReply {
        guard process.isRunning else{throw ChannelFailure.unavailable}
        var data=try JSONEncoder().encode(value);defer{data.resetBytes(in:0..<data.count)}
        guard data.count<16384 else{throw ChannelFailure.unavailable};data.append(10)
        try sendPipe.fileHandleForWriting.write(contentsOf:data)
        return try JSONDecoder().decode(CinemaNASReply.self,from:readPacket(replyPipe.fileHandleForReading,until:.now.advanced(by:.seconds(45))))
    }
    deinit {closeInput();try? replyPipe.fileHandleForReading.close()}
}
final class CinemaNASBroker: @unchecked Sendable {
    let directory:URL
    private let image:URL, queue=DispatchQueue(label:"mt.cinema.private-nas")
    private var nas:OwnedCinemaChild?,library:OwnedCinemaChild?
    init(directory override:URL? = nil) {
        image=Bundle.main.executableURL ?? URL(fileURLWithPath:CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
        directory=override ?? MTConfigPath.fileURL.deletingLastPathComponent().appendingPathComponent("NASLogin",isDirectory:true)
    }
    func closeForProbe() async -> Bool {
        await withCheckedContinuation { continuation in queue.async { [self] in
            let children=[library,nas].compactMap{$0};for child in children {child.closeInput()}
            let until=Date().addingTimeInterval(8);while children.contains(where:{$0.process.isRunning}) && Date()<until {Thread.sleep(forTimeInterval:0.05)}
            let stopped=children.allSatisfy{!$0.process.isRunning && $0.process.terminationStatus==0};library=nil;nas=nil;continuation.resume(returning:stopped)
        } }
    }
    func perform(_ value:CinemaNASRequest) async throws -> (CinemaNASReply,CinemaNASRoute) {
        try await withCheckedThrowingContinuation { cont in queue.async { [self] in
            do {
                if nas?.process.isRunning != true || library?.process.isRunning != true {
                    library?.closeInput();nas?.closeInput();nas=nil;library=nil
                    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700]);let values=try directory.resourceValues(forKeys:[.isSymbolicLinkKey,.isDirectoryKey]);guard values.isSymbolicLink != true && values.isDirectory==true else{throw ChannelFailure.unavailable}
                    let n=try OwnedCinemaChild(executable:image,directory:directory,module:"M05");let l=try OwnedCinemaChild(executable:image,directory:directory,module:"M06",nasPort:n.port);nas=n;library=l
                }
                guard let n=nas,let l=library else{throw ChannelFailure.unavailable};let reply=try n.request(value)
                cont.resume(returning:(reply,CinemaNASRoute(name:reply.name,nas:n.port,library:l.port)))
            } catch {library?.closeInput();nas?.closeInput();library=nil;nas=nil;cont.resume(throwing:ChannelFailure.unavailable)}
        } }
    }
}
