// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

extension CinemaNASBroker {
    /// An explicit, non-interactive catalog diagnostic. Password bytes stay in the admitted M05 child;
    /// Temporary verified read-only mount only; no ACL/profile changes or names in diagnostic output.
    static func probeCurrentCatalog() async throws {
        let url = CinemaNASBroker().directory.appendingPathComponent("auto-account.json")
        let bytes = try Data(contentsOf: url)
        guard bytes.count <= 4096 else { throw CocoaError(.coderInvalidValue) }
        let profile = try JSONDecoder().decode(CinemaNASHome.Profile.self, from: bytes)
        // Old profiles contain only a host/account hint. The broker always binds localFile;
        // a keychain-only account fails as missing without reading or migrating its password.
        guard ["local-file-v1", "login-keychain-v1"].contains(profile.format ?? "") else { throw CocoaError(.coderInvalidValue) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mt-catalog-check-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700]); defer { try? FileManager.default.removeItem(at:dir) }
        let broker = CinemaNASBroker(directory:dir)
        do {
            let (reply,_) = try await broker.perform(.init(op:"resume",host:profile.host,share:"",user:profile.user,password:nil,remember:nil))
            guard reply.ok, reply.connected else { print("catalog: \(reply.code)"); throw CocoaError(.fileReadUnknown) }
            var verified = false, count = 0, code = "noVisibleShare"
            for share in (reply.shares ?? []).filter({ !$0.hasSuffix("$") }).prefix(5) {
                let (mount,route) = try await broker.perform(.init(op:"select",host:profile.host,share:share,user:profile.user,password:nil,remember:nil)); code=mount.code
                guard mount.ok && mount.connected else { continue }
                let (grant,_) = try await broker.perform(.init(op:"grant",host:profile.host,share:share,user:profile.user,password:nil,remember:nil,components:[]));code=grant.code;guard grant.ok else {continue}
                var u=URLComponents(string:"http://127.0.0.1:\(route.nas)/v1/browse")!;u.queryItems=[.init(name:"share",value:mount.name),.init(name:"path",value:"/"),.init(name:"page",value:"1")];let session=URLSession(configuration:.ephemeral);defer{session.invalidateAndCancel()};let (data,r)=try await session.data(from:u.url!);guard (r as? HTTPURLResponse)?.statusCode == 200, let obj=try JSONSerialization.jsonObject(with:data) as? [String:Any], let rows=obj["data"] as? [[String:Any]] else {code="browseFailed";break};count=rows.count;verified=true;break
            }
            let clean = await broker.closeForProbe()
            let result: [String:Any] = ["stage":"readonlyBrowse", "code":code,"connected":reply.connected,"shares":reply.shares?.count ?? 0,"browseOK":verified,"returnedRows":count,"eofClean":clean]
            let out = try JSONSerialization.data(withJSONObject:result,options:.sortedKeys);FileHandle.standardOutput.write(out);print()
            guard verified && clean else { throw CocoaError(.fileReadUnknown) }
        } catch { _ = await broker.closeForProbe(); throw error }
    }
}
