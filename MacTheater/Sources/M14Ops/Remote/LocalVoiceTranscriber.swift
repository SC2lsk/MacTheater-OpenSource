// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M14 · 本地语音指令转写（whisper.cpp CLI + 量化模型，子进程内存预算 <820MB）
import Foundation

public enum LocalVoiceError: Error, LocalizedError, Equatable, Sendable {
    case runtimeUnavailable
    case invalidAudio
    case audioTooLong
    case noSpeech
    case busy
    case cancelled
    case timedOut
    case failed(Int32)

    public var errorDescription: String? {
        switch self {
        case .runtimeUnavailable: "内置语音模型未安装或不完整。"
        case .invalidAudio: "语音音频格式无效；需要 16kHz 单声道 16 位 WAV。"
        case .audioTooLong: "这段语音太长了，请控制在 20 秒以内。"
        case .noSpeech: "没有听清语音指令，请再说一次。"
        case .busy: "上一条语音还在转写，请稍候。"
        case .cancelled: "语音转写已取消。"
        case .timedOut: "语音转写超时，请重试。"
        case .failed: "本地语音模型无法完成转写。"
        }
    }
}

/// 配置只接受本机现有的可执行文件与模型；模型路径不会来自网络或 AI 输入。
public struct LocalVoiceConfiguration: Sendable, Equatable {
    public var executableURL: URL
    public var modelURL: URL
    public var language: String
    public var timeoutSeconds: TimeInterval
    public var maxAudioSeconds: Double
    public var threadCount: Int

    public init(executableURL: URL, modelURL: URL, language: String = "zh",
                timeoutSeconds: TimeInterval = 45, maxAudioSeconds: Double = 20,
                threadCount: Int = 4) {
        self.executableURL = executableURL
        self.modelURL = modelURL
        self.language = language
        self.timeoutSeconds = timeoutSeconds
        self.maxAudioSeconds = maxAudioSeconds
        self.threadCount = threadCount
    }
}

/// 从 app bundle 的 `Contents/Resources/Speech` 定位随包分发的 whisper-cli 与量化模型。
/// 环境变量 `MT_VOICE_ASSETS` 与开发树 cwd 只用于本地验收；正式运行走 bundle 路径。
public enum LocalVoiceAssets {
    public static let directoryName = "Speech"
    public static let executableName = "whisper-cli"
    public static let modelName = "ggml-large-v3-turbo-q5_0.bin"

    /// whisper 的 audio context 是 50 帧/秒（默认 1500 帧 = 30 秒）。large-v3-turbo 按默认 30 秒
    /// 窗口编码时峰值 footprint 约 886–896MB，会越过 820MB 预算；按配置允许的最长音频
    /// （默认 20 秒 = 1000 帧）加 24 帧余量收紧编码窗口（20 秒 → 1024 帧 = 20.48 秒），
    /// 配合 greedy（`-bs 1 -bo 1`）可把 21 条基准的峰值压到 RSS 784.9MB / footprint 789.8MB。
    public static func audioContextFrameCount(maxAudioSeconds: Double) -> Int {
        let needed = Int((max(0, maxAudioSeconds) * 50).rounded(.up)) + 24
        return min(1500, max(64, needed))
    }

    public static func configuration(bundle: Bundle = .main,
                                     environment: [String: String] = ProcessInfo.processInfo.environment)
        -> LocalVoiceConfiguration? {
        var candidates: [URL] = []
        if let resource = bundle.resourceURL {
            candidates.append(resource.appendingPathComponent(directoryName, isDirectory: true))
        }
        if let override = environment["MT_VOICE_ASSETS"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override, isDirectory: true))
        }
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true))
        for directory in candidates {
            let executable = directory.appendingPathComponent(executableName)
            let model = directory.appendingPathComponent(modelName)
            if FileManager.default.isExecutableFile(atPath: executable.path),
               FileManager.default.fileExists(atPath: model.path) {
                return LocalVoiceConfiguration(executableURL: executable, modelURL: model)
            }
        }
        return nil
    }
}

/// Parsed subset of a PCM WAV header. Deliberately strict: the capture code and the phone page
/// both emit 16 kHz mono 16-bit PCM, so no decoder/format guesswork is needed in the model path.
struct LocalVoiceWAVInfo: Equatable, Sendable {
    let sampleRate: Int
    let channels: Int
    let bitsPerSample: Int
    let dataBytes: Int
    let duration: Double
}

enum LocalVoiceWAV {
    static func inspect(_ data: Data, maxSeconds: Double) throws -> LocalVoiceWAVInfo {
        let bytes = [UInt8](data)
        guard bytes.count >= 44, bytes.count <= 1_024_000 else { throw LocalVoiceError.invalidAudio }
        func ascii(_ offset: Int) -> String? {
            guard offset >= 0, offset + 4 <= bytes.count else { return nil }
            return String(bytes: bytes[offset..<(offset + 4)], encoding: .ascii)
        }
        func u16(_ offset: Int) -> Int {
            Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
        }
        func u32(_ offset: Int) -> Int {
            Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
                | (Int(bytes[offset + 2]) << 16) | (Int(bytes[offset + 3]) << 24)
        }
        guard ascii(0) == "RIFF", ascii(8) == "WAVE" else { throw LocalVoiceError.invalidAudio }
        var position = 12
        var format: Int?
        var channels: Int?
        var sampleRate: Int?
        var bits: Int?
        var dataBytes: Int?
        while position + 8 <= bytes.count {
            guard let id = ascii(position) else { throw LocalVoiceError.invalidAudio }
            let size = u32(position + 4)
            let body = position + 8
            guard size >= 0, body <= bytes.count, size <= bytes.count - body else {
                throw LocalVoiceError.invalidAudio
            }
            if id == "fmt " {
                guard size >= 16 else { throw LocalVoiceError.invalidAudio }
                format = u16(body)
                channels = u16(body + 2)
                sampleRate = u32(body + 4)
                bits = u16(body + 14)
            } else if id == "data" {
                dataBytes = size
                if format != nil { break }
            }
            let step = size + (size & 1)
            guard step >= 0, body <= bytes.count - step else { break }
            position = body + step
        }
        guard format == 1, channels == 1, sampleRate == 16_000, bits == 16,
              let dataBytes, dataBytes > 0 else { throw LocalVoiceError.invalidAudio }
        let duration = Double(dataBytes) / Double(16_000 * 2)
        guard duration > 0.15 else { throw LocalVoiceError.noSpeech }
        guard duration <= maxSeconds else { throw LocalVoiceError.audioTooLong }
        return LocalVoiceWAVInfo(sampleRate: 16_000, channels: 1, bitsPerSample: 16,
                                 dataBytes: dataBytes, duration: duration)
    }
}

/// Thread-safe wrappers for values passed to detached process-wait work.
private final class LocalVoiceProcess: @unchecked Sendable {
    let process = Process()
}
private final class LocalVoiceProcessFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var timedOut = false
    func timeout() -> Bool { lock.withLock { timedOut = true; return true } }
    var didTimeOut: Bool { lock.withLock { timedOut } }
}

public protocol VoiceTranscribing: Sendable {
    func transcribe(wavData: Data) async throws -> String
    /// Stops any transcription currently in flight. The in-flight call throws
    /// `LocalVoiceError.cancelled`; callers that cannot cancel may keep the default no-op.
    func cancelCurrent() async
}

public extension VoiceTranscribing {
    func cancelCurrent() async {}
}

/// One model load/one short clip at a time. Calls arriving while a clip is being transcribed are
/// rejected with `.busy` instead of queueing unbounded audio uploads.
public actor LocalVoiceTranscriber: VoiceTranscribing {
    public let configuration: LocalVoiceConfiguration
    private var busy = false
    /// The whisper-cli process owned by the current `transcribe` call, if any. Kept so
    /// `cancelCurrent` can stop it when a game session starts (and so timeouts/cancellation
    /// never leave the actor permanently busy).
    private var activeProcess: LocalVoiceProcess?
    private var cancelRequested = false

    public init(configuration: LocalVoiceConfiguration) {
        self.configuration = configuration
    }

    /// Stops the whisper-cli process currently servicing `transcribe`. The in-flight call throws
    /// `LocalVoiceError.cancelled`; idle calls are a no-op and never poison the next request.
    public func cancelCurrent() async {
        guard busy else { return }
        cancelRequested = true
        if let process = activeProcess?.process, process.isRunning {
            process.terminate()
        }
    }

    public func transcribe(wavData: Data) async throws -> String {
        guard !busy else { throw LocalVoiceError.busy }
        busy = true
        cancelRequested = false
        activeProcess = nil
        defer {
            busy = false
            activeProcess = nil
            cancelRequested = false
        }
        guard FileManager.default.isExecutableFile(atPath: configuration.executableURL.path),
              FileManager.default.fileExists(atPath: configuration.modelURL.path) else {
            throw LocalVoiceError.runtimeUnavailable
        }
        _ = try LocalVoiceWAV.inspect(wavData, maxSeconds: configuration.maxAudioSeconds)

        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("mactheater-voice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        let wav = work.appendingPathComponent("input.wav")
        let prefix = work.appendingPathComponent("transcript")
        let log = work.appendingPathComponent("whisper.log")
        try wavData.write(to: wav, options: [.atomic])
        FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])

        // large-v3-turbo 的内存调优：默认 beam/30 秒窗口会超过 820MB 预算。
        // 默认 5-beam + 30 秒窗口的 peak footprint 约 886–896MB，超过 820MB 预算；改用 greedy
        // （-bs 1 -bo 1；Eddy 子集与 beam 同为 2/7 且 CER 更低）并把 audio context 收紧到
        // maxAudioSeconds 覆盖的窗口（20 秒 → 1024 帧）。两项合计 ≈ 785MB RSS / 790MB footprint。
        let audioContext = LocalVoiceAssets.audioContextFrameCount(
            maxAudioSeconds: configuration.maxAudioSeconds)
        let process = LocalVoiceProcess()
        process.process.executableURL = configuration.executableURL
        process.process.arguments = [
            "-m", configuration.modelURL.path,
            "-f", wav.path,
            "-l", configuration.language,
            "-nt", "-np", "-otxt",
            "-of", prefix.path,
            "-t", String(max(1, configuration.threadCount)),
            "-bs", "1", "-bo", "1",
            "-ac", String(audioContext),
        ]
        process.process.standardInput = FileHandle.nullDevice
        process.process.standardOutput = FileHandle.nullDevice
        var logHandle: FileHandle?
        if let handle = try? FileHandle(forWritingTo: log) {
            process.process.standardError = handle
            logHandle = handle
        } else {
            process.process.standardError = FileHandle.nullDevice
        }
        guard !cancelRequested else { throw LocalVoiceError.cancelled }
        do { try process.process.run() } catch { throw LocalVoiceError.runtimeUnavailable }
        activeProcess = process

        let flags = LocalVoiceProcessFlags()
        let timeout = configuration.timeoutSeconds
        let timer = Task.detached {
            try? await Task.sleep(for: .milliseconds(Int(max(0.1, timeout) * 1000)))
            guard !Task.isCancelled else { return }
            if process.process.isRunning {
                _ = flags.timeout()
                process.process.terminate()
            }
        }
        let status = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                process.process.waitUntilExit()
                continuation.resume(returning: process.process.terminationStatus)
            }
        }
        timer.cancel()
        try? logHandle?.close()
        if flags.didTimeOut { throw LocalVoiceError.timedOut }
        if cancelRequested { throw LocalVoiceError.cancelled }
        guard status == 0 else { throw LocalVoiceError.failed(status) }
        let output = prefix.appendingPathExtension("txt")
        guard let raw = try? String(contentsOf: output, encoding: .utf8) else {
            throw LocalVoiceError.failed(status)
        }
        let text = raw.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !text.isEmpty, text != "[BLANK_AUDIO]" else { throw LocalVoiceError.noSpeech }
        guard text.count <= 2_000 else { throw LocalVoiceError.audioTooLong }
        // Whisper's multilingual base model often emits Traditional Chinese. Normalize for the
        // command box and the AI request without changing numbers, Latin names or punctuation.
        return text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
    }
}
