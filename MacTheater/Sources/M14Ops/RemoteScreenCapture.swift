// SPDX-License-Identifier: GPL-3.0-or-later
// M14 · Window-only remote preview and fragmented HEVC/AAC streaming.
//
// Lifecycle is MainActor-owned. JPEG conversion runs on one bounded serial queue;
// AVFoundation segment callbacks are forwarded on their callback queue. Callers must
// retain the service until stop() and must not synchronously stop/restart it from a
// JPEG or segment callback.
import AppKit
import AVFoundation
import CoreAudio
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public enum RemoteScreenCaptureError: Error, LocalizedError, Sendable, Equatable {
    case noWindow
    case windowNotVisible
    case screenRecordingPermissionDenied
    case windowNotFound
    case alreadyStopping
    case streamStartFailed(String)
    case streamStopped(String)
    case writerSetupFailed(String)
    case writerFailed(String)
    case invalidVideoFrame
    case unsupportedAudioFormat
    case audioUnavailableVideoOnly
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .noWindow:
            "尚未配置影院窗口。"
        case .windowNotVisible:
            "影院窗口当前不可见或已最小化。"
        case .screenRecordingPermissionDenied:
            "没有屏幕录制权限。系统设置会打开到「隐私与安全性 → 屏幕录制」，请打开 MacTheater 的开关。"
        case .windowNotFound:
            "窗口已关闭，或 ScreenCaptureKit 找不到该窗口。"
        case .alreadyStopping:
            "抓屏正在停止，请等待停止完成后再启动。"
        case .streamStartFailed(let message):
            "无法启动窗口抓屏：\(message)"
        case .streamStopped(let message):
            "窗口抓屏已中断：\(message)"
        case .writerSetupFailed(let message):
            "无法初始化 fragmented MP4 编码器：\(message)"
        case .writerFailed(let message):
            "fragmented MP4 编码失败：\(message)"
        case .invalidVideoFrame:
            "抓屏返回了无效视频帧。"
        case .unsupportedAudioFormat:
            "系统音频不是编码器支持的 PCM 格式。"
        case .audioUnavailableVideoOnly:
            "系统音频不可用，本次播放已降级为无声视频。"
        case .cancelled:
            "抓屏启动已取消。"
        }
    }
}

public enum RemoteScreenCaptureState: Sendable, Equatable {
    case idle
    case starting
    case running
    case stopping
    case stopped
    case failed
}

/// A fragmented MP4 (fMP4) segment. `.initialization` must be prepended to the first
/// `.media` segment and after any restart that emits a new initialization segment.
public enum RemoteScreenCaptureSegmentKind: Sendable, Equatable {
    case initialization
    case media
}

public struct RemoteScreenCaptureSegment: Sendable, Equatable {
    public let kind: RemoteScreenCaptureSegmentKind
    public let data: Data
    /// Monotonic within this service instance, starting at 1.
    public let sequence: Int
    public let recordingID: UUID

    public init(kind: RemoteScreenCaptureSegmentKind, data: Data, sequence: Int, recordingID: UUID) {
        self.kind = kind
        self.data = data
        self.sequence = sequence
        self.recordingID = recordingID
    }
}

public struct RemoteScreenCaptureStatus: Sendable, Equatable {
    public let state: RemoteScreenCaptureState
    public let configuredWindowID: CGWindowID?
    public let capturedWindowID: CGWindowID?
    public let width: Int
    public let height: Int
    public let playbackActive: Bool
    public let recordingActive: Bool
    public let hasAudioTrack: Bool
    public let jpegFrameCount: Int
    public let initializationSegmentCount: Int
    public let mediaSegmentCount: Int
    public let droppedJPEGFrames: Int
    public let lastErrorDescription: String?
    /// Active/finalizing recording whose initialization segment is authoritative.
    public let recordingID: UUID?
    public let initializationSequence: Int?

    public init(state: RemoteScreenCaptureState,
                configuredWindowID: CGWindowID?,
                capturedWindowID: CGWindowID?,
                width: Int,
                height: Int,
                playbackActive: Bool,
                recordingActive: Bool,
                hasAudioTrack: Bool,
                jpegFrameCount: Int,
                initializationSegmentCount: Int,
                mediaSegmentCount: Int,
                droppedJPEGFrames: Int,
                lastErrorDescription: String?,
                 recordingID: UUID? = nil,
                 initializationSequence: Int? = nil) {
        self.state = state
        self.configuredWindowID = configuredWindowID
        self.capturedWindowID = capturedWindowID
        self.width = width
        self.height = height
        self.playbackActive = playbackActive
        self.recordingActive = recordingActive
        self.hasAudioTrack = hasAudioTrack
        self.jpegFrameCount = jpegFrameCount
        self.initializationSegmentCount = initializationSegmentCount
        self.mediaSegmentCount = mediaSegmentCount
        self.droppedJPEGFrames = droppedJPEGFrames
        self.lastErrorDescription = lastErrorDescription
        self.recordingID = recordingID
        self.initializationSequence = initializationSequence
    }
}

public typealias RemoteScreenCaptureJPEGCallback = @Sendable (Data) -> Void
public typealias RemoteScreenCaptureSegmentCallback = @Sendable (RemoteScreenCaptureSegment) -> Void
public typealias RemoteScreenCaptureErrorCallback = @Sendable (RemoteScreenCaptureError) -> Void
public typealias RemoteScreenCaptureFrameCallback = @Sendable (UInt8, Data) -> Void
public typealias RemoteScreenCaptureTextCallback = @Sendable (String) -> Void
public typealias RemoteScreenCaptureStatusCallback = @Sendable (RemoteScreenCaptureStatus) -> Void

/// Captures one NSWindow, not the whole desktop.
///
/// - Start is asynchronous and idempotent while starting/running. Failure is reported
///   both through `onError` and by throwing from `start`.
/// - `stop()` is synchronous and idempotent. It invalidates JPEG work immediately and
///   asynchronously stops SCStream/finalizes the current MP4 writer.
/// - `setPlaybackActive` only records the playback flag used in status. HEVC starts
///   when `setWantsStream(true)` and `armFreshRecording()` have both run, so a phone
///   can open MSE before the first keyframe. No stream demand keeps preview at 1 fps.
/// - ScreenCaptureKit system audio is enabled only while the window stream exists.
///   Audio is added to MP4 when its first PCM sample arrives before video (or during a
///   short grace period after the first video frame). If no audio arrives, video-only
///   MP4 is produced; audio is never invented.
@MainActor
public final class RemoteScreenCapture {
    private static let targetLongEdge = 1280
    private static let targetShortEdge = 720
    private static let framesPerSecond = 15
    fileprivate static let segmentIntervalSeconds = 2.0
    private static let audioGrace: Duration = .seconds(5)

    public private(set) var state: RemoteScreenCaptureState = .idle

    private var authoritativeRecordingID: UUID? {
        if let recording { return recording.id }
        if let cachedInitialization, deliverableRecordingIDs.contains(cachedInitialization.recordingID) {
            return cachedInitialization.recordingID
        }
        return nil
    }

    public var snapshot: RemoteScreenCaptureStatus {
        let authoritativeID = authoritativeRecordingID
        let initSequence = cachedInitialization.flatMap {
            $0.recordingID == authoritativeID ? $0.sequence : nil
        }
        return RemoteScreenCaptureStatus(
            state: state,
            configuredWindowID: desiredWindow.map { CGWindowID($0.windowNumber) },
            capturedWindowID: capturedWindowID,
            width: captureWidth,
            height: captureHeight,
            playbackActive: playbackActive,
            recordingActive: recording != nil,
            hasAudioTrack: recording?.hasAudioTrack ?? lastRecordingHasAudioTrack,
            jpegFrameCount: jpegFrameCount,
            initializationSegmentCount: initializationSegmentCount,
            mediaSegmentCount: mediaSegmentCount,
            droppedJPEGFrames: droppedJPEGFrames,
            lastErrorDescription: lastErrorDescription,
            recordingID: authoritativeID,
            initializationSequence: initSequence
        )
    }

    /// Latest initialization segment for the currently running recording. A WS
    /// upgrade should send this before any live media segments. It is only returned
    /// while the exact recording that produced it is active (`state == .running`):
    /// during late-audio re-record, finalization, or the 2s deliverable window an old
    /// recording's init is never replayed to a new client.
    public var currentInitializationSegment: (id: UUID, sequence: Int, data: Data)? {
        guard state == .running,
              let recording,
              let cachedInitialization,
              cachedInitialization.recordingID == recording.id else { return nil }
        return (cachedInitialization.recordingID, cachedInitialization.sequence, cachedInitialization.data)
    }

    /// Binary fMP4 transport: kind (2 init / 3 media), 16 raw UUID bytes, UInt32
    /// big-endian sequence, then the raw fMP4 segment. JPEG kind 1 has no header.
    public nonisolated static func encodeSegment(_ segment: RemoteScreenCaptureSegment) -> Data {
        var bytes: [UInt8] = [segment.kind == .initialization ? 2 : 3]
        withUnsafeBytes(of: segment.recordingID.uuid) { bytes.append(contentsOf: $0) }
        var sequence = UInt32(truncatingIfNeeded: segment.sequence).bigEndian
        withUnsafeBytes(of: &sequence) { bytes.append(contentsOf: $0) }
        bytes.append(contentsOf: segment.data)
        return Data(bytes)
    }

    private weak var desiredWindow: NSWindow?
    private weak var capturedWindow: NSWindow?
    private var capturedWindowID: CGWindowID?
    private var captureWidth = 0
    private var captureHeight = 0
    /// 正在抓的网页区域（窗口基坐标）。nil 表示整窗。由 `pageCropProvider` 刷新。
    private var appliedCrop: CGRect?
    private var lastCropCheck: ContinuousClock.Instant?
    /// 返回当前窗口里要单独抓的网页矩形。nil 表示整窗。
    public var pageCropProvider: (@MainActor (NSWindow) -> CGRect?)?
    private var playbackActive = false
    /// 手机正在看全屏视频。为真时抓 15fps，为假时预览最多 1fps，且不编码。
    private var wantsStream = false
    private var streamingEnabled = false
    /// 为真才允许写出新的 fMP4。进入串流后会晚一拍再武装，避免手机还在抓图时就把关键帧发出去。
    private var wantsRecording = false
    private var recordingArmed = false
    private var recordingGeneration: UInt64 = 0
    private var captureFramesPerSecond = 1
    private var lastJPEGAt: ContinuousClock.Instant?
    private var lastErrorDescription: String?
    private var jpegFrameCount = 0
    private var initializationSegmentCount = 0
    private var mediaSegmentCount = 0
    private var droppedJPEGFrames = 0
    private var segmentSequence = 0

    private var generation: UInt64 = 0
    private var runToken: CaptureRunToken?
    private var stream: SCStream?
    private var streamOutput: CaptureStreamOutput?
    private var startTask: Task<Void, Never>?
    private var stopTask: Task<Void, Never>?
    private var windowCloseObserver: NSObjectProtocol?

    private var onJPEGFrame: RemoteScreenCaptureJPEGCallback = { _ in }
    private var onMP4Segment: RemoteScreenCaptureSegmentCallback = { _ in }
    private var onError: RemoteScreenCaptureErrorCallback = { _ in }
    private var onStatusText: RemoteScreenCaptureTextCallback?
    private var onSnapshot: RemoteScreenCaptureStatusCallback?
    public private(set) var nextRetryAt: Date?

    private func transition(to newState: RemoteScreenCaptureState) {
        state = newState
        onStatusText?(String(describing: newState))
        publishSnapshot()
    }

    /// Full status is emitted synchronously on the MainActor whenever recording,
    /// initialization, audio-track, or error state changes.
    private func publishSnapshot() {
        onSnapshot?(snapshot)
    }

    private let encodingQueue = DispatchQueue(label: "org.mactheater.remote-capture.jpeg", qos: .userInitiated)
    private let deliveryQueue = DispatchQueue(label: "org.mactheater.remote-capture.delivery", qos: .utility)
    private let jpegContext = CIContext(options: [.cacheIntermediates: false])
    private var jpegEncoding = false
    private var jpegRunToken: CaptureRunToken?

    private var recording: RemoteRecording?
    private var deliverableRecordingIDs = Set<UUID>()
    private var cachedInitialization: RemoteScreenCaptureSegment?
    private var lastRecordingHasAudioTrack = false
    private var recordingGraceTask: Task<Void, Never>?
    private var pendingAudioFormat: CMFormatDescription?
    private var audioDisabledForPlaybackVisit = false
    private var audioCaptureAvailable = true
    private var recordingRetryAfter: ContinuousClock.Instant?
    private var retryTask: Task<Void, Never>?
    private var retryAttempt = 0

    struct VideoFormat {
        let description: CMFormatDescription
        let width: Int
        let height: Int
    }
    private var pendingVideoFormat: VideoFormat?

    public init(window: NSWindow?) {
        self.desiredWindow = window
    }

    public convenience init(window: NSWindow) {
        self.init(window: Optional(window))
    }

    /// Configures the window used by the next start. It never interrupts an active
    /// stream; stop first when switching windows. Safe to call before the window exists
    /// only by calling again later with the created window.
    public func configureWindow(_ window: NSWindow?) {
        desiredWindow = window
        installWindowCloseObserver()
    }

    /// Starts one window stream. Repeated calls while starting/running are no-ops.
    /// JPEG callbacks run on a private serial queue; MP4/error callbacks run on the
    /// AVFoundation/SCStream callback queue. Both must return quickly and be thread safe.
    @discardableResult
    public func start(onJPEGFrame: @escaping RemoteScreenCaptureJPEGCallback,
                      onMP4Segment: @escaping RemoteScreenCaptureSegmentCallback = { _ in },
                      onError: @escaping RemoteScreenCaptureErrorCallback = { _ in },
                      onStatusText: RemoteScreenCaptureTextCallback? = nil,
                       onSnapshot: RemoteScreenCaptureStatusCallback? = nil) async throws -> Bool {
        if state == .failed, retryTask != nil { return false }
        return try await launch(onJPEGFrame: onJPEGFrame, onMP4Segment: onMP4Segment,
                                onError: onError, statusCallback: onStatusText,
                                snapshotCallback: onSnapshot)
    }

    private func launch(onJPEGFrame: @escaping RemoteScreenCaptureJPEGCallback,
                        onMP4Segment: @escaping RemoteScreenCaptureSegmentCallback,
                        onError: @escaping RemoteScreenCaptureErrorCallback,
                        statusCallback: RemoteScreenCaptureTextCallback?,
                         snapshotCallback: RemoteScreenCaptureStatusCallback? = nil,
                         isRetry: Bool = false) async throws -> Bool {
        if state == .starting || state == .running { return false }
        if state == .stopping { throw RemoteScreenCaptureError.alreadyStopping }
        if !isRetry {
            retryTask?.cancel()
            retryTask = nil
            retryAttempt = 0
        }

        self.onJPEGFrame = onJPEGFrame
        self.onMP4Segment = onMP4Segment
        self.onError = onError
        onStatusText = statusCallback
        if let snapshotCallback { onSnapshot = snapshotCallback }
        lastErrorDescription = nil
        lastFailure = nil
        nextRetryAt = nil
        generation &+= 1
        let currentGeneration = generation
        transition(to: .starting)
        guard state == .starting, generation == currentGeneration else { return false }
        let token = CaptureRunToken()
        runToken = token
        jpegRunToken = token
        jpegEncoding = false
        installWindowCloseObserver()

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.performStart(generation: currentGeneration, token: token)
            } catch {
                self.failStart(error, generation: currentGeneration, token: token)
            }
        }
        startTask = task
        await task.value
        startTask = nil
        if case .failed = state { throw lastFailure ?? RemoteScreenCaptureError.cancelled }
        return state == .running
    }

    /// Convenience transport API: frame kind 1 = JPEG, 2 = fMP4 initialization,
    /// 3 = fMP4 media. Status strings are `starting`, `running`, `stopping`,
    /// `stopped`, or `failed`; errors are localized descriptions.
    @discardableResult
    public func start(frameHandler: @escaping RemoteScreenCaptureFrameCallback,
                      onStatus: @escaping RemoteScreenCaptureTextCallback,
                      onError: @escaping RemoteScreenCaptureTextCallback,
                      onSnapshot: RemoteScreenCaptureStatusCallback? = nil) async throws -> Bool {
        if state == .failed, retryTask != nil { return false }
        return try await launch(
            onJPEGFrame: { frameHandler(1, $0) },
            onMP4Segment: { segment in
                frameHandler(segment.kind == .initialization ? 2 : 3, Self.encodeSegment(segment))
            },
            onError: { onError($0.localizedDescription) },
            statusCallback: onStatus,
            snapshotCallback: onSnapshot
        )
    }

    /// Explicit retry after a recoverable capture failure. Normal failures are also
    /// retried automatically with 1/2/4/8/15-second backoff until stop().
    @discardableResult
    public func retry() async throws -> Bool {
        guard state == .failed else { return false }
        return try await launch(onJPEGFrame: onJPEGFrame, onMP4Segment: onMP4Segment,
                                onError: onError, statusCallback: onStatusText)
    }

    /// Synchronously invalidates queued JPEG work and begins asynchronous cleanup.
    /// The next start is accepted after cleanup completes.
    public func stop() {
        guard state != .stopping, state != .stopped, state != .idle else { return }
        // Drop stale failure and retry state before publishing `.stopping`, so a
        // restart window cannot briefly display the previous run's error.
        lastErrorDescription = nil
        lastFailure = nil
        nextRetryAt = nil
        retryAttempt = 0
        retryTask?.cancel()
        retryTask = nil
        recordingRetryAfter = nil
        transition(to: .stopping)
        generation &+= 1
        runToken?.invalidate()
        jpegRunToken = nil
        jpegEncoding = false
        recordingGraceTask?.cancel()
        recordingGraceTask = nil
        installWindowCloseObserver()

        let frozenRecordingGeneration = recordingGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.startTask?.value
            self.startTask = nil
            let outgoingStream = self.stream
            let outgoingOutput = self.streamOutput
            self.stream = nil
            self.streamOutput = nil
            outgoingOutput?.invalidate()
            try? await outgoingStream?.stopCapture()

            let outgoingRecording = self.takeRecordingForShutdown()
            await self.finishRecording(outgoingRecording)

            self.capturedWindow = nil
            self.capturedWindowID = nil
            self.captureWidth = 0
            self.captureHeight = 0
            self.pendingVideoFormat = nil
            self.pendingAudioFormat = nil
            self.audioDisabledForPlaybackVisit = false
            self.recordingRetryAfter = nil
            self.lastRecordingHasAudioTrack = false
            self.playbackActive = false
            self.streamingEnabled = self.wantsStream
            if self.recordingGeneration == frozenRecordingGeneration {
                self.wantsRecording = false
                self.recordingArmed = false
            } else {
                self.recordingArmed = self.wantsStream && self.wantsRecording
            }
            self.runToken = nil
            self.transition(to: .stopped)
        }
        stopTask = task
    }

    /// Records whether cinema playback is active. This does not start the encoder.
    /// Streaming demand (`setWantsStream` + `armFreshRecording`) owns the HEVC writer,
    /// so a phone can be switched into MSE before the first keyframe exists.
    public func setPlaybackActive(_ active: Bool) {
        guard playbackActive != active else { return }
        playbackActive = active
        publishSnapshot()
    }

    /// `true`：有手机且即将/正在全屏视频，抓 15fps。`false`：有手机时只留 1fps 预览，并结束编码。
    public func setWantsStream(_ enabled: Bool) {
        wantsStream = enabled
        streamingEnabled = enabled
        captureFramesPerSecond = enabled ? Self.framesPerSecond : 1
        if !enabled {
            recordingGeneration &+= 1
            wantsRecording = false
            recordingArmed = false
            recordingGraceTask?.cancel()
            recordingGraceTask = nil
            let outgoing = takeRecordingForShutdown()
            Task { @MainActor [weak self] in await self?.finishRecording(outgoing) }
        }
        applyStreamConfiguration()
    }

    /// 结束当前写入，让下一帧从 t=0 重新产出 init + 关键帧。手机应已经在视频模式里等着。
    public func armFreshRecording() {
        guard wantsStream else { return }
        recordingGeneration &+= 1
        wantsRecording = true
        recordingArmed = true
        streamingEnabled = true
        audioDisabledForPlaybackVisit = false
        recordingRetryAfter = nil
        pendingVideoFormat = nil
        pendingAudioFormat = nil
        recordingGraceTask?.cancel()
        recordingGraceTask = nil
        let outgoing = takeRecordingForShutdown()
        Task { @MainActor [weak self] in await self?.finishRecording(outgoing) }
    }

    private func makeConfiguration(width: Int, height: Int) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, captureFramesPerSecond)))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.queueDepth = 3
        configuration.showsCursor = false
        configuration.scalesToFit = true
        if let crop = appliedCrop, let window = desiredWindow {
            let height = window.contentRect(forFrameRect: window.frame).height
            configuration.sourceRect = CGRect(x: crop.minX, y: height - crop.maxY,
                                             width: crop.width, height: crop.height)
        } else {
            configuration.sourceRect = .zero
        }
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = false
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        return configuration
    }

    private func applyStreamConfiguration() {
        guard state == .running, let stream, captureWidth > 0, captureHeight > 0 else { return }
        let configuration = makeConfiguration(width: captureWidth, height: captureHeight)
        let token = runToken
        Task { @MainActor in
            guard self.runToken === token, self.state == .running else { return }
            try? await stream.updateConfiguration(configuration)
        }
    }

    private var lastFailure: RemoteScreenCaptureError?

    private func performStart(generation currentGeneration: UInt64, token: CaptureRunToken) async throws {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else {
            throw RemoteScreenCaptureError.screenRecordingPermissionDenied
        }
        guard let window = desiredWindow else { throw RemoteScreenCaptureError.noWindow }
        guard window.isVisible, !window.isMiniaturized else {
            throw RemoteScreenCaptureError.windowNotVisible
        }

        let shareable = try await SCShareableContent.current
        try Task.checkCancellation()
        guard currentGeneration == generation, token.isValid,
              let scWindow = shareable.windows.first(where: { $0.windowID == window.windowNumber }) else {
            throw RemoteScreenCaptureError.windowNotFound
        }
        let crop = resolvedCrop(for: window)
        self.appliedCrop = crop
        let pointSize = crop?.size ?? CGSize(width: max(1, window.contentView?.bounds.width ?? scWindow.frame.width),
                                             height: max(1, window.contentView?.bounds.height ?? scWindow.frame.height))
        let size = fittedCaptureSize(width: Int(pointSize.width), height: Int(pointSize.height))
        let configuration = makeConfiguration(width: size.width, height: size.height)

        let output = CaptureStreamOutput(
            token: token,
            onVideo: { [weak self] sample, runToken in
                self?.receiveVideo(sample.value, runToken: runToken)
            },
            onAudio: { [weak self] sample, runToken in
                self?.receiveAudio(sample.value, runToken: runToken)
            },
            onFailure: { [weak self] error, runToken in
                guard let self else { return }
                Task { @MainActor in
                    guard runToken.isValid else { return }
                    self.failRuntime(.streamStopped(error), token: runToken)
                }
            }
        )
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: scWindow),
                              configuration: configuration,
                              delegate: output)
        audioCaptureAvailable = true
        do {
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: .main)
            do {
                try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: .main)
            } catch {
                audioCaptureAvailable = false
                audioDisabledForPlaybackVisit = true
                reportOnce(.audioUnavailableVideoOnly)
            }
            try await stream.startCapture()
        } catch {
            // This local stream has not been published to self.stream yet.
            output.invalidate()
            try? await stream.stopCapture()
            throw error
        }

        guard currentGeneration == generation, token.isValid else {
            try? await stream.stopCapture()
            throw CancellationError()
        }
        self.stream = stream
        self.streamOutput = output
        self.capturedWindow = window
        self.capturedWindowID = CGWindowID(window.windowNumber)
        self.captureWidth = size.width
        self.captureHeight = size.height
        self.retryAttempt = 0
        self.retryTask = nil
        self.nextRetryAt = nil
        self.lastErrorDescription = nil
        self.lastFailure = nil
        self.streamingEnabled = self.wantsStream
        self.recordingArmed = self.wantsStream && self.wantsRecording
        self.transition(to: .running)
    }

    private func fittedCaptureSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let aspect = Double(width) / Double(height)
        var w = Self.targetLongEdge
        var h = Int((Double(w) / aspect).rounded())
        if h > Self.targetShortEdge {
            h = Self.targetShortEdge
            w = Int((Double(h) * aspect).rounded())
        }
        return (max(2, w - w % 2), max(2, h - h % 2))
    }

    private func resolvedCrop(for window: NSWindow) -> CGRect? {
        pageCropProvider?(window)
    }

    /// 网页区域变了就改抓屏范围。正在编码时重开一段关键帧，并丢掉这一帧旧尺寸的画面。
    private func refreshCropIfNeeded() -> Bool {
        guard state == .running, let window = desiredWindow else { return false }
        let now = ContinuousClock.now
        if let lastCropCheck, now - lastCropCheck < .milliseconds(400) { return false }
        lastCropCheck = now
        let next = resolvedCrop(for: window)
        guard next != appliedCrop else { return false }
        let pointSize = next?.size ?? CGSize(width: max(1, window.contentView?.bounds.width ?? 1),
                                             height: max(1, window.contentView?.bounds.height ?? 1))
        let size = fittedCaptureSize(width: Int(pointSize.width), height: Int(pointSize.height))
        let sizeChanged = size.width != captureWidth || size.height != captureHeight
        let wasRecording = streamingEnabled && recordingArmed
        appliedCrop = next
        captureWidth = size.width
        captureHeight = size.height
        applyStreamConfiguration()
        if wasRecording && sizeChanged {
            armFreshRecording()
            return true
        }
        return false
    }

    private func receiveVideo(_ sample: CMSampleBuffer, runToken: CaptureRunToken) {
        guard state == .running, runToken.isValid, self.runToken === runToken else { return }
        if refreshCropIfNeeded() { return }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? NSNumber,
              let status = SCFrameStatus(rawValue: rawStatus.intValue),
              status == .complete || status == .started,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { return }

        if streamingEnabled && recordingArmed {
            appendVideoForRecording(sample, pixelBuffer: pixelBuffer, runToken: runToken)
            return
        }
        guard !streamingEnabled else { return }
        let now = ContinuousClock.now
        if let lastJPEGAt, now - lastJPEGAt < .milliseconds(900) { return }
        lastJPEGAt = now

        // Coalesce preview work: at most one CVPixelBuffer is retained by this queue.
        guard !jpegEncoding else {
            droppedJPEGFrames += 1
            return
        }
        jpegEncoding = true
        jpegRunToken = runToken
        let context = jpegContext
        let buffer = RetainedPixelBuffer(value: pixelBuffer)
        encodingQueue.async { [weak self] in
            guard let self else { return }
            let data = Self.jpegData(from: buffer.value, context: context)
            let valid = runToken.isValid
            Task { @MainActor in
                self.jpegEncoding = false
                self.jpegRunToken = nil
                guard valid, self.runToken === runToken, self.state == .running else { return }
                if let data {
                    self.jpegFrameCount += 1
                    let callback = self.onJPEGFrame
                    self.encodingQueue.async { callback(data) }
                }
            }
        }
    }

    private nonisolated static func jpegData(from pixelBuffer: CVPixelBuffer,
                                             context: CIContext) -> Data? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = context.createCGImage(image, from: image.extent) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    private func receiveAudio(_ sample: CMSampleBuffer, runToken: CaptureRunToken) {
        guard state == .running, runToken.isValid, self.runToken === runToken,
              CMSampleBufferDataIsReady(sample) else { return }
        guard let description = CMSampleBufferGetFormatDescription(sample) else { return }
        let audioDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description)
        guard audioDescription?.pointee.mFormatID == kAudioFormatLinearPCM else {
            audioDisabledForPlaybackVisit = true
            reportOnce(.audioUnavailableVideoOnly)
            return
        }
        if let recording {
            if recording.hasAudioTrack {
                appendAudioForRecording(sample, recording: recording)
            } else if streamingEnabled, recordingArmed, audioCaptureAvailable, !audioDisabledForPlaybackVisit {
                // Silence longer than the grace period established a video-only
                // recording. Late audio ends it and starts a fresh AAC recording;
                // its new init tells the phone to rebuild MSE with an audio MIME.
                restartRecordingWithLateAudio(description, replacing: recording)
            }
            return
        }
        guard streamingEnabled, recordingArmed, audioCaptureAvailable, !audioDisabledForPlaybackVisit,
              pendingAudioFormat == nil else { return }
        pendingAudioFormat = description
        if pendingVideoFormat != nil {
            startRecording(forceVideoOnly: false)
        }
    }

    private func restartRecordingWithLateAudio(_ format: CMFormatDescription, replacing outgoing: RemoteRecording) {
        guard recording === outgoing else { return }
        recording = nil
        pendingAudioFormat = format
        audioDisabledForPlaybackVisit = false
        recordingRetryAfter = nil
        lastRecordingHasAudioTrack = false
        publishSnapshot()
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.finishRecording(outgoing)
            guard self.state == .running, self.streamingEnabled, self.recordingArmed, self.recording == nil else { return }
            self.startRecording(forceVideoOnly: false)
        }
    }

    private func appendVideoForRecording(_ sample: CMSampleBuffer,
                                          pixelBuffer: CVPixelBuffer,
                                          runToken: CaptureRunToken) {
        guard runToken.isValid else { return }
        if let recordingRetryAfter, ContinuousClock.now < recordingRetryAfter { return }
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer) as OSType? else {
            reportOnce(.invalidVideoFrame)
            return
        }
        let format = VideoFormat(description: description,
                                 width: CVPixelBufferGetWidth(pixelBuffer),
                                 height: CVPixelBufferGetHeight(pixelBuffer))
        if recording == nil {
            pendingVideoFormat = format
            if pendingAudioFormat != nil {
                startRecording(forceVideoOnly: false)
            } else if audioDisabledForPlaybackVisit || !audioCaptureAvailable {
                startRecording(forceVideoOnly: true)
            } else if recordingGraceTask == nil {
                let currentGeneration = generation
                recordingGraceTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: Self.audioGrace) } catch { return }
                    guard let self, self.generation == currentGeneration,
                          self.state == .running, self.recording == nil else { return }
                    self.recordingGraceTask = nil
                    self.startRecording(forceVideoOnly: true)
                }
            }
        }
        guard let recording else { return }
        guard recording.videoInput.isReadyForMoreMediaData else { return }
        do {
            try recording.appendVideo(sample, pixelFormat: pixelFormat)
        } catch {
            failRecording(recording, error)
        }
    }

    private func appendAudioForRecording(_ sample: CMSampleBuffer, recording: RemoteRecording) {
        guard let audioInput = recording.audioInput, audioInput.isReadyForMoreMediaData else { return }
        do {
            try recording.appendAudio(sample)
        } catch {
            failRecording(recording, error, allowVideoOnlyFallback: true)
        }
    }

    private func startRecording(forceVideoOnly: Bool) {
        guard state == .running, streamingEnabled, recordingArmed, recording == nil, let video = pendingVideoFormat else { return }
        if let recordingRetryAfter, ContinuousClock.now < recordingRetryAfter { return }
        recordingGraceTask?.cancel()
        recordingGraceTask = nil
        let useAudio = !forceVideoOnly && audioCaptureAvailable && !audioDisabledForPlaybackVisit
        do {
            let recording = try RemoteRecording(video: video, audio: useAudio ? pendingAudioFormat : nil)
            let recordingID = recording.id
            recording.onSegment = { [weak self] kind, data in
                guard let self else { return }
                Task { @MainActor in
                    guard self.deliverableRecordingIDs.contains(recordingID) else { return }
                    self.deliverSegment(kind: kind, data: data, recordingID: recordingID)
                }
            }
            self.recording = recording
            lastRecordingHasAudioTrack = recording.hasAudioTrack
            deliverableRecordingIDs.insert(recording.id)
            do {
                try recording.start()
                recordingRetryAfter = nil
                lastErrorDescription = nil
                lastFailure = nil
                publishSnapshot()
            } catch {
                failRecording(recording, error, allowVideoOnlyFallback: useAudio && pendingAudioFormat != nil)
            }
        } catch {
            if useAudio && pendingAudioFormat != nil {
                // The AAC input/container rejected audio: retry this same video as
                // video-only on the next frame instead of losing the whole preview.
                audioDisabledForPlaybackVisit = true
                pendingAudioFormat = nil
                lastRecordingHasAudioTrack = false
                reportOnce(.audioUnavailableVideoOnly)
                startRecording(forceVideoOnly: true)
                return
            }
            recordingRetryAfter = ContinuousClock.now + .seconds(2)
            reportOnce((error as? RemoteScreenCaptureError) ?? .writerSetupFailed(error.localizedDescription))
        }
    }

    private func deliverSegment(kind: RemoteScreenCaptureSegmentKind, data: Data, recordingID: UUID) {
        guard deliverableRecordingIDs.contains(recordingID) else { return }
        segmentSequence += 1
        let segment = RemoteScreenCaptureSegment(kind: kind, data: data, sequence: segmentSequence, recordingID: recordingID)
        switch kind {
        case .initialization:
            initializationSegmentCount += 1
            cachedInitialization = segment
        case .media:
            mediaSegmentCount += 1
        }
        publishSnapshot()
        let callback = onMP4Segment
        deliveryQueue.async { callback(segment) }
    }

    private func emitError(_ error: RemoteScreenCaptureError) {
        let callback = onError
        deliveryQueue.async { callback(error) }
    }

    private func takeRecordingForShutdown() -> RemoteRecording? {
        let outgoing = recording
        recording = nil
        pendingVideoFormat = nil
        pendingAudioFormat = nil
        return outgoing
    }

    private func finishRecording(_ recording: RemoteRecording?) async {
        guard let recording else { return }
        recording.finishInputs()
        await recording.finishWriting()
        if let error = recording.writerError {
            reportOnce(.writerFailed(error.localizedDescription))
        }
        if self.recording === recording { self.recording = nil }
        // AVAssetWriter's delegate may hop to MainActor just after finishWriting's
        // completion. Keep this recording deliverable briefly so its final media
        // segment cannot be lost during stop()/playback-finalize.
        let recordingID = recording.id
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.deliverableRecordingIDs.remove(recordingID)
        }
    }

    private func failRecording(_ recording: RemoteRecording, _ error: Error,
                               allowVideoOnlyFallback: Bool = false) {
        guard self.recording === recording else { return }
        self.recording = nil
        deliverableRecordingIDs.remove(recording.id)
        recording.cancel()
        if allowVideoOnlyFallback && recording.hasAudioTrack {
            audioDisabledForPlaybackVisit = true
            pendingAudioFormat = nil
            lastRecordingHasAudioTrack = false
            recordingRetryAfter = nil
            reportOnce(.audioUnavailableVideoOnly)
            publishSnapshot()
            return
        }
        // Video/encoder failures are retried with backoff while playback remains active.
        recordingRetryAfter = ContinuousClock.now + .seconds(2)
        let remote = (error as? RemoteScreenCaptureError) ?? .writerFailed(error.localizedDescription)
        reportOnce(remote)
        publishSnapshot()
    }

    private func scheduleRetry(generation currentGeneration: UInt64) {
        retryTask?.cancel()
        let delay: Duration = switch retryAttempt {
        case 0: .seconds(1)
        case 1: .seconds(2)
        case 2: .seconds(4)
        case 3: .seconds(8)
        default: .seconds(15)
        }
        retryAttempt += 1
        let delaySeconds: TimeInterval = switch retryAttempt {
        case 1: 1
        case 2: 2
        case 3: 4
        case 4: 8
        default: 15
        }
        nextRetryAt = Date().addingTimeInterval(delaySeconds)
        retryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.state == .failed, self.generation == currentGeneration else { return }
            do {
                _ = try await self.launch(onJPEGFrame: self.onJPEGFrame,
                                      onMP4Segment: self.onMP4Segment,
                                      onError: self.onError,
                                      statusCallback: self.onStatusText,
                                      isRetry: true)
            } catch {
                // failStart already published the error and scheduled the next backoff.
            }
        }
    }

    private func failStart(_ error: Error, generation currentGeneration: UInt64, token: CaptureRunToken) {
        guard currentGeneration == generation else { return }
        let mapped: RemoteScreenCaptureError
        if let remote = error as? RemoteScreenCaptureError { mapped = remote }
        else if error is CancellationError { mapped = .cancelled }
        else { mapped = .streamStartFailed(error.localizedDescription) }
        lastFailure = mapped
        lastErrorDescription = mapped.errorDescription
        transition(to: .failed)
        guard currentGeneration == generation, state == .failed else { return }
        token.invalidate()
        runToken = nil
        jpegRunToken = nil
        jpegEncoding = false
        let outgoingStream = stream
        let outgoingOutput = streamOutput
        stream = nil
        streamOutput = nil
        outgoingOutput?.invalidate()
        emitError(mapped)
        Task { @MainActor [weak self] in
            try? await outgoingStream?.stopCapture()
            guard let self, self.generation == currentGeneration else { return }
            let recording = self.takeRecordingForShutdown()
            await self.finishRecording(recording)
        }
        scheduleRetry(generation: currentGeneration)
    }

    private func failRuntime(_ error: RemoteScreenCaptureError, token: CaptureRunToken) {
        guard token.isValid, state == .running || state == .starting else { return }
        lastFailure = error
        lastErrorDescription = error.errorDescription
        generation &+= 1
        let failedGeneration = generation
        transition(to: .failed)
        guard state == .failed, generation == failedGeneration else { return }
        token.invalidate()
        runToken = nil
        jpegRunToken = nil
        jpegEncoding = false
        recordingGraceTask?.cancel()
        recordingGraceTask = nil
        let outgoingStream = stream
        let outgoingOutput = streamOutput
        stream = nil
        streamOutput = nil
        outgoingOutput?.invalidate()
        emitError(error)
        Task { @MainActor [weak self] in
            try? await outgoingStream?.stopCapture()
            guard let self, self.generation == failedGeneration else { return }
            let recording = self.takeRecordingForShutdown()
            await self.finishRecording(recording)
            self.capturedWindow = nil
            self.capturedWindowID = nil
        }
        scheduleRetry(generation: failedGeneration)
    }

    private func reportOnce(_ error: RemoteScreenCaptureError) {
        if let lastErrorDescription, lastErrorDescription == error.errorDescription { return }
        lastErrorDescription = error.errorDescription
        emitError(error)
        publishSnapshot()
    }

    private func installWindowCloseObserver() {
        windowCloseObserver.map { NotificationCenter.default.removeObserver($0) }
        windowCloseObserver = nil
        guard state != .stopping, state != .stopped, let desiredWindow else { return }
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: desiredWindow,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.stop() }
        }
    }
}

/// CVPixelBuffer is deliberately non-Sendable in CoreMedia. This immutable retained
/// wrapper is the single hand-off to the serial JPEG queue; the buffer is never mutated.
private struct RetainedPixelBuffer: @unchecked Sendable {
    let value: CVPixelBuffer
}

/// A lock-protected cancellation flag shared with the JPEG encoding queue.
private final class CaptureRunToken: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true

    var isValid: Bool { lock.withLock { valid } }

    func invalidate() {
        lock.withLock { valid = false }
    }
}

/// CMSampleBuffer is non-Sendable. ScreenCaptureKit hands us an immutable retained
/// sample; this wrapper is the explicit, single-owner boundary into MainActor.
private struct RetainedSampleBuffer: @unchecked Sendable {
    let value: CMSampleBuffer
}

/// SCStream callbacks are value-copied before crossing to the MainActor.
private final class CaptureStreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let onVideo: @MainActor @Sendable (RetainedSampleBuffer, CaptureRunToken) -> Void
    private let onAudio: @MainActor @Sendable (RetainedSampleBuffer, CaptureRunToken) -> Void
    private let onFailure: @Sendable (String, CaptureRunToken) -> Void
    private let lock = NSLock()
    private var active = true
    private let token: CaptureRunToken

    init(token: CaptureRunToken,
         onVideo: @escaping @MainActor @Sendable (RetainedSampleBuffer, CaptureRunToken) -> Void,
         onAudio: @escaping @MainActor @Sendable (RetainedSampleBuffer, CaptureRunToken) -> Void,
         onFailure: @escaping @Sendable (String, CaptureRunToken) -> Void) {
        self.onVideo = onVideo
        self.onAudio = onAudio
        self.onFailure = onFailure
        self.token = token
        super.init()
    }

    func invalidate() {
        lock.withLock { active = false }
        token.invalidate()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        let active = lock.withLock { active }
        guard active, token.isValid, Thread.isMainThread,
              CMSampleBufferDataIsReady(sampleBuffer) else { return }
        // This private output is installed only with sampleHandlerQueue: .main.
        let retained = RetainedSampleBuffer(value: sampleBuffer)
        MainActor.assumeIsolated {
            switch type {
            case .screen: onVideo(retained, token)
            case .audio: onAudio(retained, token)
            case .microphone: break
            @unknown default: break
            }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let active = lock.withLock { active }
        guard active else { return }
        onFailure(error.localizedDescription, token)
    }
}

/// One fragmented MP4 recording. All appends/finalization are serialized by the
/// owning RemoteScreenCapture MainActor; AVAssetWriter does compression internally.
@MainActor
private final class RemoteRecording {
    let id = UUID()
    let hasAudioTrack: Bool
    private let writer: AVAssetWriter
    fileprivate let videoInput: AVAssetWriterInput
    fileprivate let audioInput: AVAssetWriterInput?
    private let segmentDelegate: RecordingSegmentDelegate
    private var writingStarted = false
    private var sessionStarted = false
    private var finished = false
    private var origin: CMTime?
    fileprivate(set) var onSegment: (@Sendable (RemoteScreenCaptureSegmentKind, Data) -> Void)?

    init(video: RemoteScreenCapture.VideoFormat, audio: CMFormatDescription?) throws {
        let writer = AVAssetWriter(contentType: UTType.mpeg4Movie)
        // MPEG4CMAFCompliant rejects two tracks at startWriting (-11875 "More than
        // one track is not allowed for file type profile MPEG4CMAFCompliant."), which
        // forced every recording with system audio to degrade to video-only. The
        // Apple HLS fMP4 profile accepts HEVC + AAC and still emits init/media
        // segments; video-only keeps the previously verified CMAF profile.
        writer.outputFileTypeProfile = audio == nil
            ? AVFileTypeProfile.mpeg4CMAFCompliant
            : AVFileTypeProfile.mpeg4AppleHLS
        writer.shouldOptimizeForNetworkUse = true
        writer.initialSegmentStartTime = .zero
        writer.preferredOutputSegmentInterval = CMTime(seconds: RemoteScreenCapture.segmentIntervalSeconds,
                                                       preferredTimescale: 1000)
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: video.width,
                AVVideoHeightKey: video.height,
                AVVideoCompressionPropertiesKey: [
                    // HEVC 15fps + 2s segments otherwise fails at the first segment
                    // boundary (-11800/-16364) on the audited encoder configuration.
                    AVVideoAllowFrameReorderingKey: false,
                    // 约每秒一个关键帧。晚加入的手机不必等到下一次整段重开才能解出画面。
                    AVVideoMaxKeyFrameIntervalKey: 15
                ]
            ]
        )
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else {
            throw RemoteScreenCaptureError.writerSetupFailed("MP4 不接受视频输入。")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if let audio {
            guard let description = CMAudioFormatDescriptionGetStreamBasicDescription(audio) else {
                throw RemoteScreenCaptureError.writerSetupFailed("音频格式描述无效。")
            }
            let format = description.pointee
            guard format.mFormatID == kAudioFormatLinearPCM else {
                throw RemoteScreenCaptureError.unsupportedAudioFormat
            }
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: Int(format.mSampleRate),
                AVNumberOfChannelsKey: Int(format.mChannelsPerFrame),
                AVEncoderBitRateKey: 128_000
            ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else {
                throw RemoteScreenCaptureError.writerSetupFailed("MP4 不接受音频输入。")
            }
            writer.add(input)
            audioInput = input
        }
        self.writer = writer
        self.videoInput = videoInput
        self.audioInput = audioInput
        hasAudioTrack = audioInput != nil
        let delegate = RecordingSegmentDelegate()
        segmentDelegate = delegate
        writer.delegate = delegate
        delegate.onSegment = { [weak self] kind, data in
            Task { @MainActor in self?.onSegment?(kind, data) }
        }
    }

    func start() throws {
        guard !writingStarted else { return }
        guard writer.startWriting() else {
            throw writer.error ?? RemoteScreenCaptureError.writerSetupFailed("编码器启动失败。")
        }
        writingStarted = true
    }

    func appendVideo(_ sample: CMSampleBuffer, pixelFormat: OSType) throws {
        let sampleOrigin: CMTime
        if let origin {
            sampleOrigin = origin
        } else {
            sampleOrigin = CMSampleBufferGetPresentationTimeStamp(sample)
            origin = sampleOrigin
            writer.startSession(atSourceTime: .zero)
            sessionStarted = true
        }
        let retimed = try Self.retimed(sample, origin: sampleOrigin)
        guard CMSampleBufferGetImageBuffer(retimed) != nil else {
            throw RemoteScreenCaptureError.invalidVideoFrame
        }
        guard videoInput.append(retimed) else {
            throw writer.error ?? RemoteScreenCaptureError.writerFailed("视频追加失败。")
        }
        _ = pixelFormat // SCStreamConfiguration requests BGRA; AVAssetWriter encodes to HEVC.
    }

    func appendAudio(_ sample: CMSampleBuffer) throws {
        guard sessionStarted else { return }
        let retimed = try Self.retimed(sample, origin: origin ?? CMSampleBufferGetPresentationTimeStamp(sample))
        guard audioInput?.append(retimed) == true else {
            throw writer.error ?? RemoteScreenCaptureError.writerFailed("音频追加失败。")
        }
    }

    func finishInputs() {
        guard sessionStarted, !finished, writer.status == .writing else { return }
        finished = true
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
    }

    func finishWriting() async {
        guard writingStarted, writer.status != .completed, writer.status != .cancelled else { return }
        if writer.status == .writing {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                writer.finishWriting { continuation.resume() }
            }
        }
        segmentDelegate.invalidate()
    }

    func cancel() {
        // Invalidate the delegate even when startWriting() failed, so a rejected
        // audio profile cannot report segments while the fallback recording runs.
        segmentDelegate.invalidate()
        guard writingStarted else { return }
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        writer.cancelWriting()
    }

    var writerError: Error? {
        writer.status == .failed ? writer.error : nil
    }

    private static func retimed(_ sample: CMSampleBuffer, origin: CMTime) throws -> CMSampleBuffer {
        let presentation = CMSampleBufferGetPresentationTimeStamp(sample)
        let duration = CMSampleBufferGetDuration(sample)
        var timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: CMTimeSubtract(presentation, origin),
            decodeTimeStamp: CMTime.invalid
        )
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sample,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &copy
        )
        guard status == noErr, let copy else {
            throw RemoteScreenCaptureError.writerFailed("无法重置媒体时间戳（OSStatus \(status)）。")
        }
        return copy
    }
}

private final class RecordingSegmentDelegate: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var callback: (@Sendable (RemoteScreenCaptureSegmentKind, Data) -> Void)?

    var onSegment: (@Sendable (RemoteScreenCaptureSegmentKind, Data) -> Void)? {
        get { lock.withLock { callback } }
        set { lock.withLock { callback = newValue } }
    }

    override init() {
        super.init()
    }

    func invalidate() {
        lock.withLock { active = false }
    }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData segmentData: Data,
                     segmentType: AVAssetSegmentType) {
        let current = lock.withLock { (active, callback) }
        guard current.0, let callback = current.1 else { return }
        switch segmentType {
        case .initialization:
            callback(.initialization, segmentData)
        case .separable:
            callback(.media, segmentData)
        @unknown default:
            break
        }
    }
}
