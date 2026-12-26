// Non-secret smoke: real child role admission, private M06 requests, invalid command rejected before any credentials or networking to NAS.
import Foundation
extension CinemaNASBroker {
    /// Explicit diagnostic: reuse the configured account, open only the requested share,
    /// check the production read route, then drain our own mount. Do not print identities.
    static func checkSavedShare(_ share: String) async throws {
        let broker = CinemaNASBroker()
        let profileURL = broker.directory.appendingPathComponent("auto-account.json")
        let data = try Data(contentsOf: profileURL)
        guard data.count <= 4096 else { throw CocoaError(.coderInvalidValue) }
        let profile = try JSONDecoder().decode(CinemaNASHome.Profile.self, from: data)
        guard profile.format == "local-file-v1" else { throw CocoaError(.coderInvalidValue) }
        do {
            let (catalog, _) = try await broker.perform(.init(op:"resume", host:profile.host, share:"", user:profile.user, password:nil, remember:nil))
            guard catalog.ok, catalog.shares?.contains(share) == true else {
                print("NAS catalog did not confirm requested share: \(catalog.code)"); throw CocoaError(.fileReadUnknown)
            }
            let (mount, route) = try await broker.perform(.init(op:"select", host:profile.host, share:share, user:profile.user, password:nil, remember:nil))
            guard mount.ok && mount.connected else { print("NAS mount: \(mount.code)"); throw CocoaError(.fileReadUnknown) }
            let session = URLSession(configuration:.ephemeral)
            defer { session.invalidateAndCancel() }
            var listing = URLComponents(string:"http://127.0.0.1:\(route.nas)/v1/browse")!
            listing.queryItems = [.init(name:"share",value:mount.name), .init(name:"path",value:"/")]
            let (bytes, response) = try await session.data(from:listing.url!)
            guard (response as? HTTPURLResponse)?.statusCode == 403, !bytes.isEmpty else {throw CocoaError(.fileReadUnknown)}
            print("PASS ungranted mount denied a directory listing")
        } catch {
            _ = await broker.closeForProbe(); throw error
        }
        guard await broker.closeForProbe() else { throw CocoaError(.fileWriteUnknown) }
        print("PASS owned-mount cleanup")
    }
    static func checkPrivateRoles() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("mt-login-probe-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700]);defer{try? FileManager.default.removeItem(at:dir)}
        let broker=CinemaNASBroker(directory:dir)
        let (r,route)=try await broker.perform(.init(op:"invalid-probe",host:"localhost",share:"",user:"",password:nil,remember:nil));guard !r.ok && r.code=="invalid" else{throw CocoaError(.coderInvalidValue)}
        let prefix="http://127.0.0.1:"
        let config=URLSessionConfiguration.ephemeral;config.urlCache=nil;config.urlCredentialStorage=nil;config.connectionProxyDictionary=["HTTPEnable":0,"HTTPSEnable":0,"SOCKSEnable":0];let session=URLSession(configuration:config);defer{session.invalidateAndCancel()}
        guard let shares=URL(string:prefix+String(route.nas)+"/v1/shares"),let missing=URL(string:prefix+String(route.library)+"/v1/items/nonexistent") else {throw CocoaError(.coderInvalidValue)}
        let (bytes,res)=try await session.data(from:shares);guard (res as? HTTPURLResponse)?.statusCode==200,let envelope=try JSONSerialization.jsonObject(with:bytes) as? [String:Any],(envelope["data"] as? [Any])?.isEmpty==true else{throw CocoaError(.coderInvalidValue)}
        let (_,notFound)=try await session.data(from:missing);guard (notFound as? HTTPURLResponse)?.statusCode==404 else{throw CocoaError(.coderInvalidValue)}
        guard await broker.closeForProbe() else {throw CocoaError(.fileWriteUnknown)}
        try FileHandle.standardOutput.write(contentsOf:Data("{\"sameImagePipe\":true,\"emptyShares\":true,\"library404\":true,\"eofClean\":true}\n".utf8))
    }
}
