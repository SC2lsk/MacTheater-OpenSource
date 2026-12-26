// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Darwin
import Foundation

extension M05ServiceRole {
    /// Opt-in local capability probe. Two independently launched copies of this exact image,
    /// one freshly generated disposable key, no user profile lookup, no mount and no network.
    public static func runSyntheticVaultProbe() async throws {
        throw M05Failure.disabled // obsolete keychain probe: intentionally no access or fallback
    }
    public static func runSyntheticFileVaultProbe() async throws {
        try await runSyntheticProbe(.localFile)
    }
    private static func runSyntheticProbe(_ storage:M05LoginStorage) async throws {
        struct Payload: Codable { let id: UUID; let value: String }
        let env = ProcessInfo.processInfo.environment
        if let mode = env["MT_M05_SYNTHETIC"] {
            guard M05PrivatePipe.admitted(), ["write","check-delete","delete"].contains(mode),
                  let data = try FileHandle.standardInput.read(upToCount:512), data.count < 512 else { throw M05Failure.invalid }
            let p = try JSONDecoder().decode(Payload.self,from:data)
            guard UUID(uuidString:p.value) != nil else { throw M05Failure.invalid }
            let ref = "m05.ui." + SHA256.hash(data:Data(("synthetic.login.v1\0" + p.id.uuidString).utf8)).map {String(format:"%02x",$0)}.joined()
            let v=M05LoginVault()
            switch mode {
            case "write": try v.save(p.value,ref,storage)
            case "check-delete":
                let valid=(try? v.read(ref,storage)) == p.value
                try v.remove(ref,storage); guard valid else {throw M05Failure.credentials}
            default: try v.remove(ref,storage)
            }
            return
        }
        guard let binary = Bundle.main.executableURL, getuid() != 0 else {throw M05Failure.invalid}
        let data = try JSONEncoder().encode(Payload(id:UUID(),value:UUID().uuidString))
        func invoke(_ mode:String) throws -> Bool {
            let child=Process(), input=Pipe(), output=Pipe()
            child.executableURL=binary;child.arguments=["--role","probe","--nas-file-vault"]
            child.environment=env.merging(["MT_MODULE_ID":"M05","MT_M05_SYNTHETIC":mode]) {_,v in v}
            child.standardInput=input;child.standardOutput=output;child.standardError=FileHandle.nullDevice
            try child.run();try input.fileHandleForWriting.write(contentsOf:data);try input.fileHandleForWriting.close()
            child.waitUntilExit(); return child.terminationStatus==0
        }
        let stored = try invoke("write"); let fetchedAndRemoved = stored && ((try? invoke("check-delete")) == true)
        let cleaned = fetchedAndRemoved || ((try? invoke("delete")) == true)
        let report=try JSONSerialization.data(withJSONObject:["stored":stored,"crossProcessReadAndDelete":fetchedAndRemoved,"cleanupConfirmed":cleaned],options:.sortedKeys)
        try FileHandle.standardOutput.write(contentsOf:report+Data([10]));guard stored && fetchedAndRemoved && cleaned else {throw M05Failure.credentials}
    }
}
