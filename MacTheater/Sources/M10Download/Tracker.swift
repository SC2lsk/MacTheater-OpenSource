// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M10 · 文件: Tracker.swift · 责任: HTTP(S) tracker announce（compact / dict peers、announce-list 分层）
//
// 本版本不实现 UDP tracker（P2）与 DHT；遇到 udp:// 时会以明确的错误返回，不伪造能力。
// 所有解析都有长度/数量上限；announce 响应上限 8 MiB。

import Foundation

public enum TrackerEvent: String, Sendable {
    case started, stopped, completed
}

public struct TrackerAnnounceResponse: Sendable, Equatable {
    public let interval: Int
    public let minInterval: Int?
    public let trackerID: String?
    public let complete: Int
    public let incomplete: Int
    public let peers: [PeerAddress]
    public let warningMessage: String?

    public init(interval: Int, minInterval: Int? = nil, trackerID: String? = nil,
                complete: Int = 0, incomplete: Int = 0, peers: [PeerAddress],
                warningMessage: String? = nil) {
        self.interval = interval
        self.minInterval = minInterval
        self.trackerID = trackerID
        self.complete = complete
        self.incomplete = incomplete
        self.peers = peers
        self.warningMessage = warningMessage
    }
}

/// 阻止 tracker 把请求重定向到回环之外（所有跟踪器语义都只在原 URL 上解释）。
private final class M10NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public enum TrackerClient {
    /// tracker 响应体上限。
    public static let maxResponseBytes = 8 * 1024 * 1024
    /// tracker 声明的 peer 数量上限（numwant 也按此截断）。
    public static let maxPeers = 200

    // MARK: Announce URL

    public static func announceURL(base: URL, infoHash: Data, peerID: Data,
                                   port: UInt16, uploaded: Int64, downloaded: Int64,
                                   left: Int64, event: TrackerEvent?,
                                   numWant: Int = 80) throws -> URL {
        guard infoHash.count == 20 else {
            throw M10EngineError.trackerFailure("info_hash 必须是 20 字节")
        }
        guard peerID.count == 20 else {
            throw M10EngineError.trackerFailure("peer_id 必须是 20 字节")
        }
        guard let scheme = base.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            if base.scheme?.lowercased() == "udp" {
                throw M10EngineError.featureNotSupported("未实现 UDP tracker：\(base.absoluteString)")
            }
            throw M10EngineError.trackerFailure("不支持的 tracker 协议：\(base.absoluteString)")
        }
        guard base.host?.isEmpty == false else {
            throw M10EngineError.trackerFailure("tracker URL 缺少主机名")
        }
        var separator = "?"
        if let query = base.query, !query.isEmpty { separator = "&" }
        var text = base.absoluteString
        text += separator
        text += "info_hash=" + M10Hash.percentEncode(infoHash)
        text += "&peer_id=" + M10Hash.percentEncode(peerID)
        text += "&port=\(port)"
        text += "&uploaded=\(max(0, uploaded))"
        text += "&downloaded=\(max(0, downloaded))"
        text += "&left=\(max(0, left))"
        text += "&compact=1&numwant=\(min(max(0, numWant), maxPeers))"
        if let event { text += "&event=" + event.rawValue }
        guard let url = URL(string: text) else {
            throw M10EngineError.trackerFailure("无法构造 announce URL")
        }
        return url
    }

    // MARK: Announce 响应

    public static func parseAnnounceResponse(_ data: Data) throws -> TrackerAnnounceResponse {
        guard data.count <= maxResponseBytes else {
            throw M10EngineError.trackerFailure("tracker 响应过大")
        }
        let document: BencodeDocument
        do {
            document = try Bencode.decodeDictionary(data)
        } catch {
            throw M10EngineError.trackerFailure("tracker 响应不是 bencode 字典：\(error.localizedDescription)")
        }
        if let failure = document.entries["failure reason"]?.stringValue {
            throw M10EngineError.trackerFailure(failure)
        }
        let interval = Int(clamping: document.entries["interval"]?.integerValue ?? 1800)
        let minInterval = document.entries["min interval"]?.integerValue.map { Int(clamping: $0) }
        let trackerID = document.entries["tracker id"]?.stringValue
        let complete = Int(clamping: document.entries["complete"]?.integerValue ?? 0)
        let incomplete = Int(clamping: document.entries["incomplete"]?.integerValue ?? 0)
        let warning = document.entries["warning message"]?.stringValue

        var peers: [PeerAddress] = []
        var seen = Set<PeerAddress>()
        func add(_ address: PeerAddress) {
            guard peers.count < maxPeers else { return }
            guard address.port > 0, !address.host.isEmpty else { return }
            if seen.insert(address).inserted { peers.append(address) }
        }

        if let compact = document.entries["peers"]?.dataValue {
            try parseCompactPeers(compact, ipv6: false, add: add)
        } else if let peerList = document.entries["peers"]?.listValue {
            for peerValue in peerList.prefix(maxPeers * 2) {
                guard let dict = peerValue.dictionaryValue,
                      let ip = dict["ip"]?.stringValue,
                      let portValue = dict["port"]?.integerValue,
                      portValue > 0, portValue <= 65_535, ip.utf8.count <= 255 else { continue }
                guard let address = try? PeerAddress(host: ip, port: UInt16(portValue)) else { continue }
                add(address)
            }
        }
        if let compact6 = document.entries["peers6"]?.dataValue, compact6.count % 18 == 0 {
            try parseCompactPeers(compact6, ipv6: true, add: add)
        }
        return TrackerAnnounceResponse(interval: interval, minInterval: minInterval,
                                       trackerID: trackerID, complete: complete,
                                       incomplete: incomplete, peers: peers,
                                       warningMessage: warning)
    }

    private static func parseCompactPeers(_ data: Data, ipv6: Bool,
                                          add: (PeerAddress) -> Void) throws {
        let stride = ipv6 ? 18 : 6
        guard data.count % stride == 0 else {
            throw M10EngineError.trackerFailure("compact peers 长度不是 \(stride) 的整数倍")
        }
        let bytes = [UInt8](data)
        var index = 0
        while index + stride <= bytes.count {
            let host: String
            if ipv6 {
                var groups: [String] = []
                for group in 0..<8 {
                    let high = UInt16(bytes[index + group * 2]) << 8
                    let low = UInt16(bytes[index + group * 2 + 1])
                    groups.append(String(high | low, radix: 16))
                }
                host = groups.joined(separator: ":")
                index += 16
            } else {
                host = "\(bytes[index]).\(bytes[index + 1]).\(bytes[index + 2]).\(bytes[index + 3])"
                index += 4
            }
            let port = UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1])
            index += 2
            if port > 0, let address = try? PeerAddress(host: host, port: port) { add(address) }
        }
    }

    // MARK: 网络

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        configuration.httpAdditionalHeaders = ["User-Agent": "MacTheater/1.0 (M10Download)"]
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration,
                          delegate: M10NoRedirectDelegate(), delegateQueue: nil)
    }()

    /// 按 announce-list 顺序尝试，第一个成功即返回。全部失败时抛出最后一个错误（带 tracker URL 上下文）。
    public static func announce(trackers: [URL], infoHash: Data, peerID: Data, port: UInt16,
                                uploaded: Int64, downloaded: Int64, left: Int64,
                                event: TrackerEvent?, timeout: TimeInterval = 10) async throws -> TrackerAnnounceResponse {
        guard !trackers.isEmpty else {
            throw M10EngineError.noTrackersForMagnet("没有可用的 HTTP(S) tracker；DHT/UDP tracker 均未启用")
        }
        var lastError: Error = M10EngineError.trackerFailure("没有可用的 tracker")
        for tracker in Array(trackers.prefix(M10Protocol.maxTrackers)) {
            do {
                let url = try announceURL(base: tracker, infoHash: infoHash, peerID: peerID,
                                          port: port, uploaded: uploaded, downloaded: downloaded,
                                          left: left, event: event)
                let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: timeout))
                guard let http = response as? HTTPURLResponse else {
                    throw M10EngineError.trackerFailure("tracker 返回了非 HTTP 响应")
                }
                guard http.statusCode == 200 else {
                    throw M10EngineError.trackerFailure("tracker HTTP \(http.statusCode)")
                }
                guard data.count <= maxResponseBytes else {
                    throw M10EngineError.trackerFailure("tracker 响应过大")
                }
                return try parseAnnounceResponse(data)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = M10EngineError.trackerFailure("\(tracker.absoluteString)：\(shortReason(error))")
            }
        }
        throw lastError
    }

    private static func shortReason(_ error: Error) -> String {
        let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return text.count > 200 ? String(text.prefix(200)) : text
    }
}
