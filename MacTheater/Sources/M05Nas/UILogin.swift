// SPDX-License-Identifier: GPL-3.0-or-later
import ContractKit
import CoreKit
import CryptoKit
import Foundation

/// The host/share/account are never selected by a password reference supplied over HTTP.
public enum M05LoginIdentity {
    public static func name(host: String, share: String, user: String) throws -> String {
        try configuration(host: host, share: share, user: user).name
    }
    static func configuration(host: String, share: String, user: String) throws -> M05ShareConfiguration {
        #if MT_PORTABLE_RELEASE
        // Distribution builds use the authenticated server catalog exclusively.
        throw M05Failure.invalid
        #else
        // Development builds may exercise the UI login path with a synthetic server.
        // Distribution builds use the authenticated server catalog exclusively.
        guard M05ShareConfiguration.validHost(host), !share.isEmpty, !user.isEmpty else { throw M05Failure.invalid }
        return try selected(host:host,share:share,user:user)
        #endif
    }
    public static func canonicalHost(_ host:String) throws -> String {
        guard M05ShareConfiguration.validHost(host) else {throw M05Failure.invalid}
        if host.hasPrefix("[") {
            var address=in6_addr(), text=[CChar](repeating:0,count:Int(INET6_ADDRSTRLEN))
            guard String(host.dropFirst().dropLast()).withCString({inet_pton(AF_INET6,$0,&address)})==1,
                  inet_ntop(AF_INET6,&address,&text,socklen_t(text.count)) != nil,
                  let ipv6=String(validatingCString:text) else {throw M05Failure.invalid};return "["+ipv6+"]"
        }
        return (host.hasSuffix(".") ? String(host.dropLast()):host).lowercased()
    }
    static func serverRef(host:String,user:String) throws -> String {
        let host = try canonicalHost(host)
        guard !user.isEmpty, user.utf8.count <= 255,
              !user.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains) else { throw M05Failure.invalid }
        return "m05.ui." + digest("server-login.v1\0" + host + "\0" + user)
    }
    private static func digest(_ wire:String) -> String {
        SHA256.hash(data:Data(wire.utf8)).map { String(format:"%02x",$0) }.joined()
    }
    /// Called only after an exact byte match in this client's authenticated catalog (or the pinned legacy entry).
    static func selected(host:String,share:String,user:String) throws -> M05ShareConfiguration {
        let host=try canonicalHost(host)
        _ = try serverRef(host:host,user:user)
        let digest = digest(host + "\0" + share + "\0" + user)
        let cfg = M05ShareConfiguration(name: "ui-" + String(digest.prefix(32)), host: host,
            share: share, user: user, secretRef: "m05.ui." + digest)
        try cfg.validate(); return cfg
    }
}

enum M05LoginStorage: String, Codable, Sendable { case protected, login, localFile }
enum M05SavedAccess: String, Error {
    case missing = "savedMissing", blocked = "savedBlocked", cancelled = "savedCancelled"
    static func category(_ error: any Error) -> Self { error as? Self ?? .blocked }
}
protocol M05LoginPersisting: Sendable {
    /// Only invoked explicitly from the user's “authorize saved login” gesture. No automatic prompts.
    func inspect(_ ref: String) throws
    func read(_ ref: String, _ storage: M05LoginStorage) throws -> String
    func save(_ value: String, _ ref: String, _ storage: M05LoginStorage) throws
    func remove(_ ref: String, _ storage: M05LoginStorage) throws
}

extension M05LoginPersisting {
    func inspect(_ ref: String) throws { throw M05SavedAccess.blocked }
}

// Strongly typed internal types: no CustomStringConvertible or logging of requests.
struct M05LoginRequest: Decodable, Sendable {
    let op, host, share, user: String
    let password: String?
    let remember: Bool?
    let storage: M05LoginStorage?
    var components: [String]? = nil
    /// Only meaningful for `grant`: `readOnly` (default) or the `readWrite` authorization marker.
    var mode: String? = nil
}
struct M05LoginReply: Encodable, Sendable {
    let ok, connected, remembered: Bool
    let name, code: String
    var grants: [[String]]? = nil
    /// Aligned with `grants`; `readOnly` when a legacy client sends no mode.
    var grantModes: [String]? = nil
    var verifiedLatencyMs: Double? = nil
    let shares: [String]? // present only after a verified host-level login, never synthetic names
    init(_ code: String, name: String = "", connected: Bool = false, remembered: Bool = false, shares: [String]? = nil) {
        self.shares = shares; self.code = code; self.name = name; self.connected = connected; self.remembered = remembered
        ok = ["ok", "ready", "notSaved", "savedPresent"].contains(code)
    }
}
actor M05LiveSecret: M05CredentialStore {
    private var entry: (String, String)?
    func stage(_ password: String, for ref: String) { entry = (ref,password) }
    func clear() { entry = nil }
    func password(for secretRef: String) async throws -> String {
        guard let entry, entry.0 == secretRef else { throw M05Failure.credentials }; return entry.1
    }
}

actor M05UILogin {
    let mounts: MountManager, nas: NasService, memory: M05LiveSecret
    let vault: any M05LoginPersisting
    typealias ListShares = @Sendable (String,String,String) async throws -> [String]
    private let list:ListShares
    private struct ServerSession {
        let ref:String, password:String, allowed:Set<Data>, remembered:Bool
    }
    private var serverSession:ServerSession?
    private var previous: String?, busy = false
    init(mounts: MountManager, nas: NasService, memory: M05LiveSecret, vault: any M05LoginPersisting,
         list: @escaping ListShares = { try await M05ServerCatalog.list(host:$0,user:$1,password:$2) }) {
        self.list = list
        self.mounts = mounts; self.nas = nas; self.memory = memory; self.vault = vault
    }
    private func disconnect() async throws {
        // Keep ownership on failure; never adopt or clean any other process's volume.
        if let previous { await nas.withdrawUISource(previous); try await mounts.disconnect(previous); self.previous = nil }
        await memory.clear()
    }
    func execute(_ req: M05LoginRequest) async -> M05LoginReply {
        guard !busy else { return .init("busy") }; busy = true; defer { busy = false }
        guard req.storage == nil || req.storage == .localFile else { return .init("invalid") }
        if req.op == "knownShare" || req.op == "knownShareSaved" {
            // Explicit operation: never a fallback/retry after catalog failure.
            let reuse=req.op=="knownShareSaved"
            guard req.components==nil,
                  reuse ? (req.password==nil && req.remember==nil) : (req.password != nil && req.remember != nil),
                  !["guest","anonymous","anonymous logon"].contains(req.user.lowercased()),
                  let ref=try? M05LoginIdentity.serverRef(host:req.host,user:req.user),
                  let cfg=try? M05LoginIdentity.selected(host:req.host,share:req.share,user:req.user) else {return .init("invalid")}
            serverSession=nil
            do {try await disconnect()} catch {return .init("cleanup")}
            let secret:String, remember=req.remember==true
            do {secret = reuse ? try vault.read(ref,.localFile) : (req.password ?? "")} catch {return .init(M05SavedAccess.category(error).rawValue)}
            guard !secret.isEmpty, secret.utf8.count<=4096, !secret.utf8.contains(0) else {return .init("invalid")}
            previous=cfg.name; await memory.stage(secret,for:cfg.secretRef)
            do {guard try await mounts.connect(cfg).connected else {throw M05Failure.unmounted};try await nas.publishAuthenticated(cfg)}
            catch {let code=M05MountIssue.from(error).rawValue;do {try await disconnect()} catch {return .init("cleanup")};return .init(code)}
            var saved=reuse
            if remember { do {try vault.save(secret,ref,.localFile);saved=true} catch {} }
            serverSession = .init(ref:ref,password:secret,allowed:[Data(req.share.utf8)],remembered:saved)
            return .init(remember && !saved ? "notSaved":"ok",name:cfg.name,connected:true,remembered:saved,shares:[req.share])
        }
        if req.op == "inspect" {
            guard req.share.isEmpty, req.password == nil, req.remember == nil, req.components == nil,
                  let ref = try? M05LoginIdentity.serverRef(host:req.host,user:req.user) else {return .init("invalid")}
            do { try vault.inspect(ref); return .init("savedPresent",remembered:true) }
            catch { return .init(M05SavedAccess.category(error).rawValue) }
        }
        if ["grant","revoke","grants"].contains(req.op) {
            guard req.password == nil, req.remember == nil, let session=serverSession,
                  (try? M05LoginIdentity.serverRef(host:req.host,user:req.user)) == session.ref,
                  session.allowed.contains(Data(req.share.utf8)),
                  let cfg=try? M05LoginIdentity.selected(host:req.host,share:req.share,user:req.user) else {return .init("invalid")}
            if req.op=="grants", req.components==nil, previous != cfg.name {
                var empty=M05LoginReply("ok",name:cfg.name,remembered:session.remembered);empty.grants=[];return empty
            }
            guard previous==cfg.name else {return .init("invalid")}
            let mode: M05GrantMode
            switch req.mode {
            case nil, "readOnly"?: mode = .readOnly
            case "readWrite"?: mode = .readWrite
            default: return .init("invalid")
            }
            if req.op != "grant", req.mode != nil { return .init("invalid") }
            do {
                let grants=try await nas.authorization(req.op, cfg:cfg, components:req.components, mode:mode)
                var reply=M05LoginReply("ok", name:cfg.name, connected:await mounts.info(cfg).connected, remembered:session.remembered)
                reply.grants=grants
                reply.grantModes=await nas.grantModes()
                return reply
            } catch { return .init(M05MountIssue.from(error).rawValue) }
        }
        guard req.components == nil else {return .init("invalid")}
        if req.share.isEmpty || req.op == "select" {return await serverCommand(req)}
        guard let cfg = try? M05LoginIdentity.configuration(host:req.host,share:req.share,user:req.user),
              ["login","resume","forget"].contains(req.op),
              req.op == "login" || (req.password == nil && req.remember == nil) else { return .init("invalid") }
        let storage = req.storage ?? .localFile
        serverSession = nil
        if req.op == "forget" {
            if previous == cfg.name { do { try await disconnect() } catch { return .init("cleanup",name:cfg.name) } }
            await nas.clearPersistedGrants(host: cfg.host, user: cfg.user)
            do { try vault.remove(cfg.secretRef,storage); return .init("ok",name:cfg.name) }
            catch { return .init("forgetFailed",name:cfg.name) }
        }
        let secret: String
        if req.op == "resume" {
            do { secret = try vault.read(cfg.secretRef,storage) } catch { return .init("credentials",name:cfg.name) }
        } else {
            guard let password = req.password, req.remember != nil else { return .init("invalid") }; secret = password
        }
        guard !secret.isEmpty, !secret.utf8.contains(0), secret.utf8.count<=4096 else { return .init("invalid") }
        // Never treat an already connected slot as proof of a replacement/rotated password.
        do { try await disconnect() } catch { return .init("cleanup",name:cfg.name) }
        previous = cfg.name; await memory.stage(secret,for:cfg.secretRef)
        do {
            guard try await mounts.connect(cfg).connected else { throw M05Failure.unmounted }
            try await nas.publishAuthenticated(cfg)
        } catch {
            let issue = M05MountIssue.from(error)
            do { try await disconnect() } catch { return .init("cleanup",name:cfg.name) }
            return .init(issue.rawValue,name:cfg.name)
        }
        if req.op == "login", req.remember == true {
            do { try vault.save(secret,cfg.secretRef,storage) }
            catch { return .init("notSaved",name:cfg.name,connected:true) }
        }
        return .init("ok",name:cfg.name,connected:true,remembered:req.op == "resume" || req.remember == true)
    }
    private func serverCommand(_ req:M05LoginRequest) async -> M05LoginReply {
        guard let host=try? M05LoginIdentity.canonicalHost(req.host), let ref=try? M05LoginIdentity.serverRef(host:host,user:req.user),
              ["login","resume","forget","select"].contains(req.op),
              req.op == "login" || (req.password == nil && req.remember == nil) else {return .init("invalid")}
        let storage=req.storage ?? .localFile
        if req.op == "select" {
            guard let session=serverSession, session.ref==ref, session.allowed.contains(Data(req.share.utf8)),
                  let cfg=try? M05LoginIdentity.selected(host:req.host,share:req.share,user:req.user) else {return .init("invalid")}
            if previous == cfg.name, await mounts.info(cfg).connected {return .init("ok",name:cfg.name,connected:true,remembered:session.remembered)}
            do {try await disconnect()} catch {return .init("cleanup")}
            previous=cfg.name;await memory.stage(session.password,for:cfg.secretRef)
            do {
                guard try await mounts.connect(cfg).connected else {throw M05MountIssue.mountIdentity.error}
                try await nas.publishAuthenticated(cfg)
                return .init("ok",name:cfg.name,connected:true,remembered:session.remembered)
            }catch {
                let code=M05MountIssue.from(error).rawValue
                do {try await disconnect()}catch{return .init("cleanup")}
                return .init(code)
            }
        }
        guard req.share.isEmpty else{return .init("invalid")}
        if req.op == "forget" {
            if serverSession?.ref==ref {serverSession=nil;do {try await disconnect()}catch{return .init("cleanup")}}
            await nas.clearPersistedGrants(host: host, user: req.user)
            do {try vault.remove(ref,storage);return .init("ok")}catch{return .init("forgetFailed")}
        }
        guard (req.op=="login" && req.remember != nil) || req.op=="resume" else {return .init("invalid")}
        // Re-authentication/switching revokes the old catalog and data route *before* looking up the new user's key.
        serverSession=nil
        do {try await disconnect()} catch {return .init("cleanup")}
        let secret:String
        if req.op=="login" {guard let s=req.password else{return .init("invalid")};secret=s}
        else {
            do { secret = try vault.read(ref,storage) }
            catch {return .init(M05SavedAccess.category(error).rawValue)}
        }
        guard !secret.isEmpty,secret.utf8.count<=4096,!secret.utf8.contains(0) else{return .init("invalid")}
        let names:[String], started=ContinuousClock.now
        do { names=try await list(host,req.user,secret) } catch {return .init(M05MountIssue.from(error).rawValue)}
        let elapsed=started.duration(to:.now).components
        // An authenticated empty catalog is a valid empty server page, not a mounted disk or a failed login.
        guard names.allSatisfy(M05ShareConfiguration.validComponent),Set(names.map{Data($0.utf8)}).count==names.count else{return .init("mountIdentity")}
        guard let n=try? JSONEncoder().encode(names).count, n<=512*1024 else{return .init("catalogTooLarge")}
        var remembered=req.op != "login", code="ok"
        if req.op=="login",req.remember==true {do {try vault.save(secret,ref,storage);remembered=true}catch{code="notSaved"}}
        serverSession = .init(ref:ref,password:secret,allowed:Set(names.map{Data($0.utf8)}),remembered:remembered)
        var reply=M05LoginReply(code,connected:true,remembered:remembered,shares:names)
        reply.verifiedLatencyMs=Double(elapsed.seconds)*1000 + Double(elapsed.attoseconds)/1e15
        return reply
    }

}
