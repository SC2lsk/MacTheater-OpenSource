// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import Network
import Security

struct RemoteOrigin: Sendable {
    let host: String
    let authority: String
    let pairURL: URL
    init(host: String, port: UInt16) throws {
        let host = host.lowercased()
        guard port != 0, !host.isEmpty, host.utf8.count <= 253,
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
                  label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { throw CinemaRemoteError.invalidRequest }
        self.host = host
        authority = port == 443 ? host : "\(host):\(port)"
        guard let url = URL(string: "https://\(authority)/pair"), url.host == host else { throw CinemaRemoteError.invalidRequest }
        pairURL = url
    }
    func accepts(host: String, origin: String?) -> Bool {
        host.lowercased() == authority && origin?.lowercased() == "https://" + authority
    }
    func cookie(_ token: String) -> String {
        "__Host-mt_remote=\(token); Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=2592000"
    }
}

/// A TLS server identity. Only the app-private self-signed store (`SelfSignedIdentityStore`)
/// creates one: its PKCS#12 lives in the app support directory and is imported into process
/// memory only (`kSecImportToMemoryOnly`). No Keychain is read, enumerated or written.
public struct RemoteIdentity: Identifiable {
    public let id: String
    public let title: String
    let identity: SecIdentity
    let certificate: SecCertificate

    /// SHA-256 of the DER-encoded leaf certificate (`id` carries the same digest).
    public var certificateSHA256: String { id }

    /// A self-issued leaf (subject == issuer) may be trusted as its own anchor by
    /// `SecureRemoteEndpoint`. This only changes the chain-trust step for that one leaf;
    /// hostname and validity checks are still performed by the SSL policy.
    public var isSelfSigned: Bool {
        guard let subject = SecCertificateCopyNormalizedSubjectSequence(certificate) as Data?,
              let issuer = SecCertificateCopyNormalizedIssuerSequence(certificate) as Data? else { return false }
        return !subject.isEmpty && subject == issuer
    }
}

struct SecureRemoteEndpoint {
    let origin: RemoteOrigin
    let identity: RemoteIdentity
    func parameters() throws -> NWParameters {
        let policy = SecPolicyCreateSSL(true, origin.host as CFString)
        var ref: SecTrust?
        guard SecTrustCreateWithCertificates(identity.certificate, policy, &ref) == errSecSuccess, let ref,
              SecTrustSetNetworkFetchAllowed(ref, false) == errSecSuccess else {
            throw CinemaRemoteError.certificateRequired
        }
        if identity.isSelfSigned {
            // Pin exactly this locally generated leaf as the anchor. The SSL policy is still
            // evaluated: a wrong hostname or an expired certificate fails the trust evaluation
            // (verified by tests / probes), so this is not a "skip certificate checks" path.
            // CA-issued identities keep the original system-trust path untouched.
            guard SecTrustSetAnchorCertificates(ref, [identity.certificate] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(ref, true) == errSecSuccess else {
                throw CinemaRemoteError.certificateRequired
            }
        }
        guard SecTrustEvaluateWithError(ref, nil), let local = sec_identity_create(identity.identity) else {
            throw CinemaRemoteError.certificateRequired
        }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, local)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.prohibitedInterfaceTypes = [.cellular, .other]
        parameters.includePeerToPeer = false
        return parameters
    }
}
