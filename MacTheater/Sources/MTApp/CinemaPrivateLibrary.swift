// SPDX-License-Identifier: GPL-3.0-or-later
import CoreKit
import Darwin
import Foundation
import M06Library

enum CinemaPrivateLibrary {
    /// Library helper lives exactly as long as the parent's inherited stdin. No secret passes here.
    static func run(port:UInt16,nasPort:UInt16) async throws {
        var a=stat(),b=stat();guard fstat(STDIN_FILENO,&a)==0,fstat(STDOUT_FILENO,&b)==0,
            a.st_mode & S_IFMT == S_IFIFO,b.st_mode & S_IFMT == S_IFIFO,
            ProcessInfo.processInfo.environment["MT_MODULE_ID"]=="M06" else {throw CocoaError(.fileReadNoPermission)}
        let directory=MTConfigPath.fileURL.deletingLastPathComponent().appendingPathComponent("db",isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let service=try M06LibraryService(database:directory.appendingPathComponent("library.sqlite"),content:M06DefaultContentLocator(client:MTServiceClient(endpoint:MTServiceEndpoint("nas",nasPort))))
        let server=HTTPServer(port:port,binding:.loopback)
        service.registerRoutes(on:server);server.stream{service.subscribe($0)};await service.start()
        do {
            try await server.start()
            try FileHandle.standardOutput.write(contentsOf:Data("{\"ok\":true,\"code\":\"ready\"}\n".utf8))
            await withCheckedContinuation { (done:CheckedContinuation<Void,Never>) in DispatchQueue.global().async {
                var byte:UInt8=0; while read(STDIN_FILENO,&byte,1)<0 && errno==EINTR {} ;done.resume()
            } }
        }catch{await server.stop();try? await service.shutdown();throw error}
        await server.stop();try await service.shutdown()
    }
}
