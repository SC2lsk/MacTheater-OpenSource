// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation
import Testing
@testable import M11AI

/// In-memory secret store used to inspect which account a saved API key is bound to.
private final class BindingSecrets: AISecrets, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: String] = [:]
    var accounts: [String] { lock.withLock { Array(items.keys) } }
    func read(_ account: String) throws -> String {
        guard let value = lock.withLock({ items[account] }) else { throw AIError.configuration }
        return value
    }
    func write(_ key: String?, account: String) throws { lock.withLock { items[account] = key } }
}

/// SHA-256 (base64) the pre-resolution build computed for an OpenAI Compatible key.
private func legacyOpenAIAccount(_ url: String) -> String {
    Data(SHA256.hash(data: Data(url.utf8))).base64EncodedString()
}

@Test func openAIEndpointResolvesRootAndFullRequestURLs() throws {
    let cases: [(input: String, expected: String)] = [
        ("https://api.deepseek.com", "https://api.deepseek.com/chat/completions"),
        ("https://api.deepseek.com/", "https://api.deepseek.com/chat/completions"),
        ("https://api.deepseek.com/v1", "https://api.deepseek.com/v1/chat/completions"),
        ("https://api.deepseek.com/v1/", "https://api.deepseek.com/v1/chat/completions"),
        ("https://api.deepseek.com/chat/completions", "https://api.deepseek.com/chat/completions"),
        ("https://api.deepseek.com/v1/chat/completions", "https://api.deepseek.com/v1/chat/completions"),
        ("https://api.deepseek.com/v1/chat/completions/", "https://api.deepseek.com/v1/chat/completions"),
        ("https://gateway.example/openai/v1", "https://gateway.example/openai/v1/chat/completions"),
        ("https://generativelanguage.googleapis.com/v1beta/openai", "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"),
    ]
    for item in cases {
        let endpoint = try AIEndpoint(url: URL(string: item.input)!, model: "deepseek-flash")
        // The configured URL is never rewritten: it stays the API-key account identity.
        #expect(endpoint.url.absoluteString == item.input)
        #expect(endpoint.requestURL.absoluteString == item.expected)
        // The URLRequest actually handed to URLSession uses the resolved endpoint.
        let request = try OpenAIProvider.request(endpoint: endpoint, key: "fixture-secret", messages: [.user("查询")], allowed: [])
        #expect(request.url?.absoluteString == item.expected)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-secret")
    }
}

@Test func claudeEndpointResolvesRootAndFullRequestURLs() throws {
    let cases: [(input: String, expected: String)] = [
        ("https://api.anthropic.com", "https://api.anthropic.com/v1/messages"),
        ("https://api.anthropic.com/", "https://api.anthropic.com/v1/messages"),
        ("https://api.anthropic.com/v1", "https://api.anthropic.com/v1/messages"),
        ("https://api.anthropic.com/v1/", "https://api.anthropic.com/v1/messages"),
        ("https://api.anthropic.com/v1/messages", "https://api.anthropic.com/v1/messages"),
        ("https://api.anthropic.com/v1/messages/", "https://api.anthropic.com/v1/messages"),
        ("https://gateway.example/anthropic", "https://gateway.example/anthropic/v1/messages"),
        ("https://gateway.example/anthropic/v1", "https://gateway.example/anthropic/v1/messages"),
    ]
    for item in cases {
        let endpoint = try AIEndpoint(url: URL(string: item.input)!, model: "claude-test", kind: .claude)
        #expect(endpoint.url.absoluteString == item.input)
        #expect(endpoint.requestURL.absoluteString == item.expected)
        let request = try OpenAIProvider.request(endpoint: endpoint, key: "fixture-secret", messages: [.user("暂停")], allowed: [])
        #expect(request.url?.absoluteString == item.expected)
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "fixture-secret")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
    }
}

@Test func geminiRequestURLStaysUnchanged() throws {
    let endpoint = try AIEndpoint(url: URL(string: "https://generativelanguage.googleapis.com/v1beta")!, model: "gemini-test", kind: .gemini)
    #expect(endpoint.url.absoluteString == "https://generativelanguage.googleapis.com/v1beta")
    #expect(endpoint.requestURL.absoluteString
        == "https://generativelanguage.googleapis.com/v1beta/models/gemini-test:streamGenerateContent?alt=sse")
    let request = try OpenAIProvider.request(endpoint: endpoint, key: "fixture-secret", messages: [.user("暂停")], allowed: [])
    #expect(request.url?.absoluteString == endpoint.requestURL.absoluteString)
    let trailingSlash = try AIEndpoint(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/")!, model: "gemini-test", kind: .gemini)
    #expect(trailingSlash.requestURL.absoluteString == endpoint.requestURL.absoluteString)
}

@Test func endpointResolutionPreservesLegacyCredentialBinding() throws {
    let original = "https://api.deepseek.com"
    let root = try AIEndpoint(url: URL(string: original)!, model: "deepseek-flash")
    let secrets = BindingSecrets()
    let vault = AIVault(store: secrets)
    try vault.save("sk-legacy-fixture", for: root)
    // Same SHA-256 account as the previous build computed from the configured URL string.
    #expect(secrets.accounts == ["o04qRwjtHGEAihUWiIONzxxE1OfwgFRjPnK6fAsWz8E="])
    #expect(secrets.accounts == [legacyOpenAIAccount(original)])
    #expect(try AIVault(store: secrets).key(for: root) == "sk-legacy-fixture")
    // Reading through the resolved URL (or the /v1 form) must not find the legacy key.
    let resolved = try AIEndpoint(url: root.requestURL, model: root.model)
    #expect(resolved.url.absoluteString == "https://api.deepseek.com/chat/completions")
    #expect(throws: AIError.configuration) { try AIVault(store: secrets).key(for: resolved) }
    let v1 = try AIEndpoint(url: URL(string: "https://api.deepseek.com/v1")!, model: root.model)
    #expect(throws: AIError.configuration) { try AIVault(store: secrets).key(for: v1) }
    #expect(root != resolved && root != v1)
}

@Test func legacyKeyFileStillMatchesConfiguredRootURL() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ai-legacy-keys-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    // Simulate the keys.json a pre-fix build wrote for ai.dev.url=https://api.deepseek.com.
    let legacyAccount = "o04qRwjtHGEAihUWiIONzxxE1OfwgFRjPnK6fAsWz8E="
    let payload = try JSONSerialization.data(withJSONObject: ["keys": [legacyAccount: "sk-legacy-file-fixture"]])
    let file = directory.appendingPathComponent("keys.json")
    try payload.write(to: file, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)

    let endpoint = try AIEndpoint(url: URL(string: "https://api.deepseek.com")!, model: "deepseek-flash")
    #expect(try AIVault(directory: directory).key(for: endpoint) == "sk-legacy-file-fixture")
    let resolved = try AIEndpoint(url: endpoint.requestURL, model: endpoint.model)
    #expect(throws: AIError.configuration) { try AIVault(directory: directory).key(for: resolved) }
}

@Test func httpStatusFailuresMapToReadableErrors() throws {
    #expect(OpenAIProvider.error(forStatus: 200) == nil)
    #expect(OpenAIProvider.error(forStatus: 400) == .requestRejected)
    #expect(OpenAIProvider.error(forStatus: 401) == .unauthorized)
    #expect(OpenAIProvider.error(forStatus: 403) == .unauthorized)
    #expect(OpenAIProvider.error(forStatus: 404) == .endpointNotFound)
    #expect(OpenAIProvider.error(forStatus: 405) == .endpointNotFound)
    #expect(OpenAIProvider.error(forStatus: 408) == .timedOut)
    #expect(OpenAIProvider.error(forStatus: 422) == .requestRejected)
    #expect(OpenAIProvider.error(forStatus: 429) == .rateLimited)
    #expect(OpenAIProvider.error(forStatus: 500) == .unavailable)
    #expect(OpenAIProvider.error(forStatus: 503) == .unavailable)
    #expect(OpenAIProvider.error(forStatus: 301) == .redirected)
    #expect(OpenAIProvider.error(forStatus: 307) == .redirected)

    let notFound = try #require(OpenAIProvider.error(forStatus: 404)).localizedDescription
    #expect(notFound.contains("404"))
    #expect(notFound.contains("API 根地址"))
    #expect(notFound.contains("chat/completions"))
    #expect(notFound != AIError.unavailable.localizedDescription)
    #expect(AIError.configuration.localizedDescription.contains("API 根地址"))
    #expect(AIError.configuration.localizedDescription.contains("chat/completions"))
    #expect(AIError.configuration.localizedDescription.contains("v1/messages"))
    #expect(AIError.redirected.localizedDescription.contains("重定向"))
    #expect(AIError.network.localizedDescription.contains("网络"))
}
