// SPDX-License-Identifier: GPL-3.0-or-later
import CoreKit
import Foundation

/// Resolve a configured password reference; never return it through the NAS service API.
public protocol M05CredentialStore: Sendable {
    func password(for secretRef: String) async throws -> String
}

/// Read-only adapter to the platform's local, non-interactive file vault.
/// The host must bind its process to MT_MODULE_ID=M05 before launching the service.
public struct M05LocalVaultCredentialStore: M05CredentialStore {
    public init() {}

    public func password(for secretRef: String) async throws -> String {
        return try M05LoginVault().read(secretRef, .localFile)
    }
}
