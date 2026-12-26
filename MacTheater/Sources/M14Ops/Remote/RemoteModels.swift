// SPDX-License-Identifier: GPL-3.0-or-later
import CryptoKit
import Foundation

/// Semantic commands cross the UI boundary. The phone never supplies a path, script, selector,
/// URL, or arbitrary method name.
public enum CinemaRemoteCommand: Codable, Sendable, Equatable {
    case action(String)
    case pointer(x: Double, y: Double, phase: String)
    /// 手机点按画面内容（1.3.1）：x/y 为影院内容区归一化坐标（左上原点，0...1）。
    /// 网页/光标界面=虚拟光标移到该点再按 A；原生界面=该点直接点击；黑边由页面忽略。
    case tap(x: Double, y: Double)
    case text(String, backspaces: Int)
    case seek(Int64)
    case volumeDelta(Double)
    /// 手机垂直滑动。`dy` 是手指位移（点），向下为正。Mac 按自然滚动把内容跟着手指走。
    case scroll(dy: Double)
    /// 触摸板单指拖动（1.3.6）：`dx`/`dy` 为触控板自身宽/高归一化的相对位移（右/下为正）。
    /// Mac 按浏览器视口比例 × 灵敏度换算成虚拟光标位移；不移动系统鼠标。
    case cursorMove(dx: Double, dy: Double)
    case setPhoneMuted(Bool)
    case setMacMuted(Bool)

    /// Keep in sync with the phone page's `action()` whitelist. `"submit"` was never sent by
    /// the page (text submission uses `type:"text"`; the enter key uses `"pressEnter"`), and
    /// `setMode` was removed with the page's local snapshot/video toggle (R2-P3-01).
    /// 1.3.7 adds the horizontal-swipe actions: `pageNext`/`pagePrev` (files/home paging) and
    /// `browserBack`/`browserForward` (browser history); wired in main.swift → RemotePageBridge.
    private static let actions: Set<String> = [
        "up", "down", "left", "right", "confirm", "back", "menu",
        "playPause", "stop", "subtitle", "audioTrack", "openSettings", "settings", "pressEnter",
        "nextImage", "previousImage",
        "pageNext", "pagePrev", "browserBack", "browserForward"
    ]

    public func validated() throws -> CinemaRemoteCommand {
        switch self {
        case .action(let name):
            guard Self.actions.contains(name) else { throw CinemaRemoteError.invalidRequest }
        case .pointer(let x, let y, let phase):
            guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y),
                  ["began", "moved", "ended"].contains(phase) else { throw CinemaRemoteError.invalidRequest }
        case .tap(let x, let y):
            guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else {
                throw CinemaRemoteError.invalidRequest
            }
        case .text(let text, let backspaces):
            guard text.utf8.count <= 4096, (0...4096).contains(backspaces),
                  !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw CinemaRemoteError.invalidRequest
            }
        case .seek(let milliseconds):
            guard (-3_600_000...3_600_000).contains(milliseconds) else { throw CinemaRemoteError.invalidRequest }
        case .volumeDelta(let delta):
            guard delta.isFinite, (-1...1).contains(abs(delta)) else { throw CinemaRemoteError.invalidRequest }
        case .scroll(let dy):
            guard dy.isFinite, abs(dy) <= 4_000 else { throw CinemaRemoteError.invalidRequest }
        case .cursorMove(let dx, let dy):
            // 归一化比例：右/下为正；有限且单轴绝对值不超过 4（触控板一次拖动最多 4 个板宽/高）。
            guard dx.isFinite, dy.isFinite, abs(dx) <= 4, abs(dy) <= 4 else {
                throw CinemaRemoteError.invalidRequest
            }
        case .setPhoneMuted, .setMacMuted:
            break
        }
        return self
    }

    /// 是否属于连续输入档（3600 次/分钟，与 `pointer moved`、`scroll` 同档）。
    /// 1.3.6 起触控板单指拖动的 `cursorMove` 也走这一档；WS 路径不逐条回 ack。
    public var isContinuous: Bool {
        switch self {
        case .pointer(_, _, "moved"), .scroll, .cursorMove: return true
        default: return false
        }
    }

    enum CodingKeys: String, CodingKey {
        case type, action, x, y, phase, text, backspaces, milliseconds, delta, dy, dx, muted
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "action": self = .action(try c.decode(String.self, forKey: .action))
        case "pointer":
            self = .pointer(x: try c.decode(Double.self, forKey: .x), y: try c.decode(Double.self, forKey: .y),
                            phase: try c.decode(String.self, forKey: .phase))
        case "tap":
            self = .tap(x: try c.decode(Double.self, forKey: .x), y: try c.decode(Double.self, forKey: .y))
        case "text":
            self = .text(try c.decode(String.self, forKey: .text), backspaces: (try? c.decode(Int.self, forKey: .backspaces)) ?? 0)
        case "seek": self = .seek(try c.decode(Int64.self, forKey: .milliseconds))
        case "volumeDelta": self = .volumeDelta(try c.decode(Double.self, forKey: .delta))
        case "scroll": self = .scroll(dy: try c.decode(Double.self, forKey: .dy))
        case "cursorMove":
            self = .cursorMove(dx: try c.decode(Double.self, forKey: .dx), dy: try c.decode(Double.self, forKey: .dy))
        case "setPhoneMuted": self = .setPhoneMuted(try c.decode(Bool.self, forKey: .muted))
        case "setMacMuted": self = .setMacMuted(try c.decode(Bool.self, forKey: .muted))
        default: throw CinemaRemoteError.invalidRequest
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .action(let name):
            try c.encode("action", forKey: .type); try c.encode(name, forKey: .action)
        case .pointer(let x, let y, let phase):
            try c.encode("pointer", forKey: .type); try c.encode(x, forKey: .x)
            try c.encode(y, forKey: .y); try c.encode(phase, forKey: .phase)
        case .tap(let x, let y):
            try c.encode("tap", forKey: .type); try c.encode(x, forKey: .x); try c.encode(y, forKey: .y)
        case .text(let text, let backspaces):
            try c.encode("text", forKey: .type); try c.encode(text, forKey: .text)
            try c.encode(backspaces, forKey: .backspaces)
        case .seek(let milliseconds):
            try c.encode("seek", forKey: .type); try c.encode(milliseconds, forKey: .milliseconds)
        case .volumeDelta(let delta):
            try c.encode("volumeDelta", forKey: .type); try c.encode(delta, forKey: .delta)
        case .scroll(let dy):
            try c.encode("scroll", forKey: .type); try c.encode(dy, forKey: .dy)
        case .cursorMove(let dx, let dy):
            try c.encode("cursorMove", forKey: .type); try c.encode(dx, forKey: .dx); try c.encode(dy, forKey: .dy)
        case .setPhoneMuted(let muted):
            try c.encode("setPhoneMuted", forKey: .type); try c.encode(muted, forKey: .muted)
        case .setMacMuted(let muted):
            try c.encode("setMacMuted", forKey: .type); try c.encode(muted, forKey: .muted)
        }
    }
}

public enum CinemaRemoteMediaKind: Int, Codable, Sendable {
    case jpeg = 1
    case fmp4Init = 2
    case fmp4Media = 3
}

public enum RemoteWebSocketOpcode: UInt8, Sendable, Equatable {
    case continuation = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10
    var raw: UInt8 { rawValue }
}

public enum RemoteWebSocketCodec {
    /// RFC 6455 §1.3: base64(SHA1(Sec-WebSocket-Key + GUID)).
    public static func webSocketAccept(key: String) -> String {
        Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
    }

    public static func acceptance(key: String) -> String { webSocketAccept(key: key) }

    /// RFC 6455 §5.1: server-to-client frames are never masked.
    public static func serverFrame(payload: Data, opcode: RemoteWebSocketOpcode) -> Data {
        var out = Data([0x80 | opcode.raw])
        let count = payload.count
        if count < 126 { out.append(UInt8(count)) }
        else if count <= 65_535 {
            out.append(126); out.append(UInt8((count >> 8) & 0xff)); out.append(UInt8(count & 0xff))
        } else {
            out.append(127)
            for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((UInt64(count) >> shift) & 0xff)) }
        }
        out.append(payload)
        return out
    }

    /// Test/client helper. Browsers use their own implementation; this keeps byte-level tests able
    /// to produce a legal masked client frame.
    public static func clientFrame(payload: Data, opcode: RemoteWebSocketOpcode) -> Data {
        var out = Data([0x80 | opcode.raw])
        let count = payload.count
        if count < 126 { out.append(0x80 | UInt8(count)) }
        else if count <= 65_535 {
            out.append(0x80 | 126); out.append(UInt8((count >> 8) & 0xff)); out.append(UInt8(count & 0xff))
        } else {
            out.append(0x80 | 127)
            for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((UInt64(count) >> shift) & 0xff)) }
        }
        var rng = SystemRandomNumberGenerator()
        let mask: [UInt8] = (0..<4).map { _ in UInt8.random(in: .min ... .max, using: &rng) }
        out.append(contentsOf: mask)
        for (index, byte) in payload.enumerated() { out.append(byte ^ mask[index & 3]) }
        return out
    }

    /// Returns nil for an incomplete frame. Client frames must be masked and control frames must be
    /// final, no larger than 125 bytes, and use a canonical length encoding.
    public static func consume(from input: inout Data, limit: Int = 1_048_576) throws -> (opcode: RemoteWebSocketOpcode, payload: Data, fin: Bool)? {
        guard input.count >= 2 else { return nil }
        let start = input.startIndex
        let first = input[start], second = input[start + 1]
        let fin = first & 0x80 != 0
        guard first & 0x70 == 0, let kind = RemoteWebSocketOpcode(rawValue: first & 0x0f),
              second & 0x80 != 0 else { throw CinemaRemoteError.invalidRequest }
        var length = UInt64(second & 0x7f), offset = 2
        if length == 126 {
            guard input.count >= 4 else { return nil }
            length = UInt64(input[start + 2]) << 8 | UInt64(input[start + 3]); offset = 4
            guard length >= 126 else { throw CinemaRemoteError.invalidRequest }
        } else if length == 127 {
            guard input.count >= 10 else { return nil }
            guard input[start + 2] & 0x80 == 0 else { throw CinemaRemoteError.invalidRequest }
            length = 0
            for byte in input[(start + 2)..<(start + 10)] { length = length << 8 | UInt64(byte) }
            offset = 10
            guard length > 65_535 else { throw CinemaRemoteError.invalidRequest }
        }
        let control = kind == .close || kind == .ping || kind == .pong
        guard !control || (fin && length <= 125) else { throw CinemaRemoteError.invalidRequest }
        guard length <= UInt64(limit), length <= UInt64(Int.max - offset - 4) else {
            throw CinemaRemoteError.invalidRequest
        }
        let total = offset + 4 + Int(length)
        guard input.count >= total else { return nil }
        let mask = Array(input[(start + offset)..<(start + offset + 4)])
        var payload = Data(count: Int(length))
        for index in 0..<Int(length) { payload[index] = input[start + offset + 4 + index] ^ mask[index & 3] }
        input.removeFirst(total)
        if kind == .close {
            guard payload.count != 1 else { throw CinemaRemoteError.invalidRequest }
            if payload.count >= 2 {
                let code = UInt16(payload[0]) << 8 | UInt16(payload[1])
                let registered = [1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011, 1012, 1013, 1014].contains(code)
                guard registered || (3000...4999).contains(code),
                      String(bytes: payload.dropFirst(2), encoding: .utf8) != nil else {
                    throw CinemaRemoteError.invalidRequest
                }
            }
        }
        return (kind, payload, fin)
    }
}
