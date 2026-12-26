// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: CoreKit · 文件: HTTPClient.swift · 责任: 访问本机其它服务（超时/重试/trace）

import Foundation
import ContractKit

public struct MTServiceEndpoint: Sendable, Hashable {
    public let name: String
    public let port: UInt16

    public init(_ name: String, _ port: UInt16) {
        self.name = name
        self.port = port
    }

    public static let storage = MTServiceEndpoint("storage", 47_801)
    public static let nas = MTServiceEndpoint("nas", 47_802)
    public static let library = MTServiceEndpoint("library", 47_803)
    public static let download = MTServiceEndpoint("download", 47_804)
    public static let ai = MTServiceEndpoint("ai", 47_805)
    public static let discovery = MTServiceEndpoint("discovery", 47_806)
    public static let ops = MTServiceEndpoint("ops", 47_807)

    public var baseURL: URL {
        var parts = URLComponents()
        parts.scheme = "http"
        parts.host = "127.0.0.1"
        parts.port = Int(port)
        parts.path = "/v1"
        return parts.url ?? URL(fileURLWithPath: "/dev/null")
    }
}

/// 禁止跟随重定向，防止服务将携带 trace/写入载荷的请求转发至回环之外。
private final class LoopbackDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

/// 客户端只需 Decodable，不能把 public get/post 的泛型约束收紧到 Codable。
private struct Received<T: Decodable>: Decodable {
    let ok: Bool
    let traceId: String
    let error: MTError?
    let data: T?
}
private struct Ignored: Decodable { init(from: Decoder) {} }

/// 无代理、无缓存的本机客户端，逻辑请求的 trace 和写入幂等键跨尝试保持不变。
public final class MTServiceClient: @unchecked Sendable {
    private let endpoint: MTServiceEndpoint
    private let timeout: TimeInterval
    private let attempts: Int
    private let session: URLSession

    /// timeout 是每次尝试的总时限；maxRetries 不含首次，范围 0…3。
    public convenience init(endpoint: MTServiceEndpoint, timeout: TimeInterval = 5, maxRetries: Int = 3) {
        self.init(endpoint: endpoint, timeout: timeout, maxRetries: maxRetries, configuration: .ephemeral)
    }

    init(endpoint: MTServiceEndpoint, timeout: TimeInterval, maxRetries: Int, configuration config: URLSessionConfiguration) {
        self.endpoint = endpoint
        self.timeout = timeout.isFinite ? max(0.001, timeout) : 5
        attempts = min(3, max(0, maxRetries)) + 1
        config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
                                             "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0]
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config, delegate: LoopbackDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// 查询并解开成功包络；失败保留服务返回的 MTError。
    public func get<T: Decodable & Sendable>(_ path: String, as: T.Type) async throws -> T {
        try await read(make("GET", path), as: T.self)
    }

    /// 写操作创建唯一幂等键，仅同一次逻辑调用的所有重试共享该键。
    public func post<Req: Encodable & Sendable, Res: Decodable & Sendable>(
        _ path: String, _ body: Req, as: Res.Type
    ) async throws -> Res {
        try await read(make("POST", path, data: MTJSONCoding.encoder().encode(body)), as: Res.self)
    }

    /// 发送 PUT；接受成功包络或 204。
    public func put<Req: Encodable & Sendable>(_ path: String, _ body: Req) async throws {
        try await write(make("PUT", path, data: MTJSONCoding.encoder().encode(body)))
    }

    /// 发送 DELETE；接受成功包络或 204。
    public func delete(_ path: String) async throws { try await write(make("DELETE", path)) }

    private func make(_ method: String, _ path: String, data: Data? = nil) throws -> URLRequest {
        guard let relative = URLComponents(string: path), relative.host == nil, relative.scheme == nil,
              relative.fragment == nil, !path.hasPrefix("//"),
              !relative.path.split(separator: "/").contains(".."),
              var parts = URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false) else {
            throw MTError(code: .badRequest, message: "服务路径无效")
        }
        let suffix = relative.percentEncodedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        parts.percentEncodedPath = suffix == "v1" || suffix.hasPrefix("v1/") ? "/" + suffix : "/v1/" + suffix
        parts.percentEncodedQuery = relative.percentEncodedQuery
        guard let url = parts.url else { throw MTError(code: .badRequest, message: "无法构造服务地址") }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = data
        request.setValue(MTLog.traceId, forHTTPHeaderField: "X-Trace-Id")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if data != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if method != "GET" { request.setValue(UUID().uuidString, forHTTPHeaderField: "Idempotency-Key") }
        return request
    }

    private static func failure(_ status: Int) -> MTError {
        let code: MTErrorCode = switch status {
        case 404: .notFound
        case 408, 504: .timeout
        case 429: .rateLimited
        case 502, 503: .dependencyUnavailable
        case 400..<500: .badRequest
        default: .internalError
        }
        return MTError(code: code, message: "服务返回 HTTP \(status)")
    }
    private static var invalid: MTError { MTError(code: .contractVersionMismatch, message: "服务返回的数据不符合契约") }

    private func receive<T: Decodable & Sendable>(_ request: URLRequest, as: T.Type, allowEmpty: Bool) async throws -> T? {
        try await withRetry(maxAttempts: attempts) {
            let bytes: Data
            let response: URLResponse
            do { (bytes, response) = try await withTimeout(self.timeout) { try await self.session.data(for: request) } }
            catch let error as URLError {
                try Task.checkCancellation()
                throw MTError(code: error.code == .timedOut ? .timeout : .dependencyUnavailable,
                              message: "本机服务请求未完成")
            }
            guard let http = response as? HTTPURLResponse else { throw Self.invalid }
            if !(200..<300).contains(http.statusCode) {
                if let env = try? MTJSONCoding.decoder().decode(Received<Ignored>.self, from: bytes),
                   !env.ok, let error = env.error { throw error }
                throw Self.failure(http.statusCode)
            }
            if http.statusCode == 204, allowEmpty { return nil }
            guard let env = try? MTJSONCoding.decoder().decode(Received<T>.self, from: bytes) else { throw Self.invalid }
            if !env.ok { throw env.error ?? Self.invalid }
            guard env.error == nil, allowEmpty || env.data != nil else { throw Self.invalid }
            return env.data
        }
    }
    private func read<T: Decodable & Sendable>(_ request: URLRequest, as: T.Type) async throws -> T {
        guard let value = try await receive(request, as: T.self, allowEmpty: false) else { throw Self.invalid }
        return value
    }
    private func write(_ request: URLRequest) async throws { _ = try await receive(request, as: Ignored.self, allowEmpty: true) }

    /// 订阅 SSE，断线以 1/3/9/27/30s 重连；有效帧重置退避。取消消费会取消底层连接。
    public func events() -> AsyncThrowingStream<MTEvent, Error> {
        let trace = MTLog.traceId
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            let task = Task {
                do {
                    var request = try make("GET", "/events")
                    request.setValue(trace, forHTTPHeaderField: "X-Trace-Id")
                    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                    // URLSession 超时是字节间空闲时限；大于服务端 15s 保活，不能使用普通请求的 5s。
                    request.timeoutInterval = max(timeout, 45)
                    var attempt = 0
                    while !Task.isCancelled {
                        do {
                            let (bytes, response) = try await session.bytes(for: request)
                            defer { bytes.task.cancel() }
                            guard let http = response as? HTTPURLResponse else { throw Self.invalid }
                            guard (200..<300).contains(http.statusCode) else { throw Self.failure(http.statusCode) }
                            guard response.mimeType == "text/event-stream" else { throw Self.invalid }
                            var line = Data(), frame = Data()
                            for try await byte in bytes {
                                if byte != 10 {
                                    guard line.count < 65_544 else { throw Self.invalid }
                                    line.append(byte); continue
                                }
                                if line.last == 13 { line.removeLast() }
                                if line.isEmpty, !frame.isEmpty {
                                    guard let event = try? MTJSONCoding.decoder().decode(MTEvent.self, from: frame) else { throw Self.invalid }
                                    if case .terminated = continuation.yield(event) { return }
                                    frame.removeAll(keepingCapacity: true); attempt = 0
                                } else if line.starts(with: "data:".utf8) {
                                    var content = line.dropFirst(5)
                                    if content.first == 32 { content = content.dropFirst() }
                                    guard frame.count + content.count + 1 <= 65_537 else { throw Self.invalid }
                                    if !frame.isEmpty { frame.append(10) }
                                    frame.append(contentsOf: content)
                                }
                                line.removeAll(keepingCapacity: true)
                            }
                        } catch let error as MTError where error.retryable { /* 退避重连 */ }
                        catch is URLError { try Task.checkCancellation() }
                        try await Task.sleep(for: .seconds(MTBackoff.exponential(base: 1, max: 30).delay(attempt: attempt)))
                        attempt = min(4, attempt + 1)
                    }
                    continuation.finish()
                } catch is CancellationError { continuation.finish() }
                catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 轻量探活：解码健康快照，失败返回 nil。
    public func health() async -> MTHealth? { try? await get("/health", as: MTHealth.self) }
}
