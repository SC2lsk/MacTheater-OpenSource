import AppKit
import CoreMedia
import CoreImage
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

private struct Frame: @unchecked Sendable {
    let time: Double // mach host clock, seconds; image is an immutable owned copy
    let image: CVPixelBuffer
}
private struct FrameMatch {
    let tag: String
    let desired: Double
    let actual: Double?
}
private struct PendingClick {
    let number: Int
    let wall: Date
    let hostTime: Double
    let zoom: Int?
    let window: CGWindowID
    let windowMetadata: [String: String]
    let readLagMS: Double
    let related: [[String: String]]
}

private final class CaptureBuffer: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var ring: [Frame] = []
    private var stream: SCStream?
    func attach(_ value: SCStream?) {
        lock.lock(); defer { lock.unlock() }
        stream = value; ring.removeAll(keepingCapacity: true)
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              raw == SCFrameStatus.complete.rawValue || raw == SCFrameStatus.idle.rawValue else { return }
        let timestamp = CMTimeGetSeconds(sample.presentationTimeStamp)
        guard timestamp.isFinite, abs(timestamp - hostNow()) < 5 else { return }
        let owned = raw == SCFrameStatus.complete.rawValue ? sample.imageBuffer.flatMap(Self.copy) : nil
        lock.lock(); defer { lock.unlock() }
        guard self.stream === stream else { return }
        // An explicit WindowServer idle sample means its last completed image is unchanged.
        guard let image = owned ?? (raw == SCFrameStatus.idle.rawValue ? ring.last?.image : nil) else { return }
        ring.append(Frame(time: timestamp, image: image))
        ring.removeAll { $0.time < timestamp - 2.25 }
        if ring.count > 155 { ring.removeFirst(ring.count - 155) }
    }
    private static func copy(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let format = CVPixelBufferGetPixelFormatType(src)
        guard format == kCVPixelFormatType_32BGRA else { return nil }
        let width = CVPixelBufferGetWidth(src), height = CVPixelBufferGetHeight(src)
        var result: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, nil, &result) == 0, let dst = result else { return nil }
        CVPixelBufferLockBaseAddress(src, .readOnly); CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(dst, []); CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        guard let a = CVPixelBufferGetBaseAddress(src), let b = CVPixelBufferGetBaseAddress(dst) else { return nil }
        let sa = CVPixelBufferGetBytesPerRow(src), sb = CVPixelBufferGetBytesPerRow(dst)
        for row in 0..<height { memcpy(b + row * sb, a + row * sa, width * 4) }
        return dst
    }
    func frames() -> [Frame] { lock.lock(); defer { lock.unlock() }; return ring }
}

private func hostNow() -> Double { CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) }

private struct TailState {
    var identity = ""
    var offset: UInt64 = 0
    var pending = Data()
}

@MainActor private final class Monitor {
    let root: URL
    let logRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MacTheater", isDirectory: true)
    let buffer = CaptureBuffer()
    let framesQueue = DispatchQueue(label: "MacTheater.click.snapshot.capture")
    let io = DispatchQueue(label: "MacTheater.click.snapshot.disk")
    var stream: SCStream?
    var windowID: CGWindowID?
    var nextWindowSearch = 0.0
    var tail: [String: TailState] = [:]
    var lastScan = 0.0
    var waiting: [PendingClick] = []
    var counter = 0
    let startWall = Date()
    let iso = ISO8601DateFormatter()
    let isoSimple = ISO8601DateFormatter()
    let dateLabel = DateFormatter()
    let events = Set(["browser.click"])
    let contextEvents = Set(["browser.click", "browser.started", "browser.engine.popupOpenedInPlace", "browser.engine.popupBlocked", "browser.video.playback", "browser.focus.jump", "browser.load.stalled", "browser.load.stalled.giveUp"])
    var recentEvents: [[String: String]] = []
    var windowMetadata: [String: String] = [:]
    let limit = 120
    var reportsInFlight = 0

    init(_ root: URL) {
        self.root = root
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        dateLabel.locale = Locale(identifier: "en_US_POSIX")
        dateLabel.dateFormat = "yyyyMMdd-HHmmss-SSS"
    }

    func say(_ message: String) { print(message); fflush(stdout) }

    func run() async {
        say("监控已启动：只采影院主窗口；每次点击保存 -100/0/20/40/1000ms，最多保留最近 \(limit) 组。Ctrl-C 停止。")
        say("保存目录：\(root.path)")
        pollLogs() // prime current EOF before entering the capture loop
        while !Task.isCancelled {
            let now = hostNow()
            if now >= nextWindowSearch {
                nextWindowSearch = now + 1.0
                await updateWindow()
            }
            if now - lastScan > 0.027 { lastScan = now; pollLogs() }
            flush(now: now)
            try? await Task.sleep(for: .milliseconds(12))
        }
    }

    func updateWindow() async {
        do {
            let front = NSWorkspace.shared.frontmostApplication
            let pid = front?.processIdentifier
            let isCinema = front?.bundleIdentifier == "com.mactheater.cinema"
            if isCinema && windowID != nil {
                // Query lightweight WindowServer metadata, not a screenshot or any other app's pixels.
                let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
                if rows.contains(where: { $0[kCGWindowNumber as String] as? UInt32 == windowID && $0[kCGWindowOwnerPID as String] as? pid_t == pid }) { return }
            }
            if let stream {
                flush(now: hostNow(), all: true)
                windowID = nil; self.stream = nil; buffer.attach(nil)
                try? await stream.stopCapture()
                say("影院窗口已离开前台，已暂停采集。");
            }
            guard isCinema, let pid else { return }
            let shareable = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let window = shareable.windows.filter({ candidate in
                candidate.owningApplication?.processID == pid && candidate.windowLayer == 0 &&
                candidate.frame.width >= 500 && candidate.frame.height >= 300 &&
                (candidate.title?.hasPrefix("MacTheater · 家庭影院") ?? false)
            }).max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else { return }
            let config = SCStreamConfiguration()
            let size = min(1.0, 1200.0 / window.frame.width)
            config.width = max(2, Int(window.frame.width * size) / 2 * 2)
            config.height = max(2, Int(window.frame.height * size) / 2 * 2)
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            config.queueDepth = 5
            config.showsCursor = false // capture the theater's drawn ring, not the macOS pointer
            config.capturesAudio = false
            config.captureMicrophone = false
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let current = SCStream(filter: filter, configuration: config, delegate: nil)
            try current.addStreamOutput(buffer, type: .screen, sampleHandlerQueue: framesQueue)
            buffer.attach(current)
            do { try await current.startCapture() } catch { buffer.attach(nil); throw error }
            stream = current; windowID = window.windowID
            let version = front?.bundleURL.flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String } ?? "unknown"
            windowMetadata = ["app_version": version, "pid": String(pid), "window_id": String(window.windowID),
                              "origin_x_pt": String(Double(window.frame.origin.x)), "origin_y_pt": String(Double(window.frame.origin.y)),
                              "width_pt": String(Double(window.frame.width)), "height_pt": String(Double(window.frame.height)),
                              "capture_width_px": String(config.width), "capture_height_px": String(config.height),
                              "requested_fps": "60"]
            say("已接入 MacTheater \(version) PID=\(pid)，画面保留在内存；收到点击才保存。")
        } catch {
            nextWindowSearch = hostNow() + 4.0
            say("暂时无法采集影院窗口，稍后重试：\(error.localizedDescription)")
        }
    }

    func pollLogs() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: logRoot, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return }
        for file in files where file.pathExtension == "log" {
            guard let attrs = try? fm.attributesOfItem(atPath: file.path), attrs[.type] as? FileAttributeType == .typeRegular,
                  let inode = attrs[.systemFileNumber] as? NSNumber, let size = (attrs[.size] as? NSNumber)?.uint64Value else { continue }
            let key = file.path
            let identity = inode.stringValue
            var state = tail[key] ?? TailState(identity: identity, offset: lastScan == 0 ? size : 0)
            if state.identity != identity || size < state.offset { state = TailState(identity: identity) }
            guard size > state.offset else { tail[key] = state; continue }
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            do {
                try handle.seek(toOffset: max(state.offset, size > 262144 ? size - 262144 : 0))
                let bytes = try handle.read(upToCount: 262144) ?? Data()
                state.offset = try handle.offset()
                state.pending.append(bytes)
                while let newline = state.pending.firstIndex(of: 10) {
                    let line = Data(state.pending[..<newline]); state.pending.removeSubrange(...newline)
                    if line.count <= 8192 { process(line) }
                }
                if state.pending.count > 8192 { state.pending.removeAll() }
                tail[key] = state
            } catch { continue }
        }
    }

    func process(_ line: Data) {
        guard let id = windowID, waiting.count < 32,
              let record = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let event = record["event"] as? String, contextEvents.contains(event),
              let raw = record["ts"] as? String, let time = iso.date(from: raw) ?? isoSimple.date(from: raw),
              time >= startWall else { return }
        let delta = time.timeIntervalSinceNow
        guard delta >= -1.5 && delta <= 0.15 else { return }
        let zoom = (record["zoom"] as? String).flatMap(Int.init) ?? record["zoom"] as? Int
        var summary = ["time_utc": raw, "event": event]
        if let zoom { summary["zoom_percent"] = String(zoom) }
        recentEvents.append(summary)
        if recentEvents.count > 36 { recentEvents.removeFirst(recentEvents.count - 36) }
        guard event == "browser.click" else { return }
        counter += 1
        waiting.append(PendingClick(number: counter, wall: time, hostTime: hostNow() + delta, zoom: zoom,
                                    window: id, windowMetadata: windowMetadata,
                                    readLagMS: -delta * 1000, related: Array(recentEvents.suffix(12))))
    }

    func flush(now: Double, all: Bool = false) {
        guard let id = windowID else { return }
        let hits = waiting.filter { $0.window == id && (all || now >= $0.hostTime + 1.115) }
        waiting.removeAll { click in hits.contains(where: { $0.number == click.number }) }
        guard !hits.isEmpty else { return }
        let candidates = buffer.frames()
        for hit in hits {
            guard reportsInFlight < 16 else { say("保存队列过载，跳过一组截图。"); continue }
            reportsInFlight += 1
            let name = "click-" + dateLabel.string(from: hit.wall) + String(format: "-%05d", hit.number)
            let directory = root.appendingPathComponent(name, isDirectory: true)
            let targets = [("pre-100ms",-0.1),("0000ms",0.0),("0020ms",0.02),("0040ms",0.04),("1000ms",1.0)]
            let recent = recentEvents.suffix(24).filter { row in
                guard let raw = row["time_utc"], let when = iso.date(from: raw) ?? isoSimple.date(from: raw) else { return false }
                return abs(when.timeIntervalSince(hit.wall)) <= 1.5
            }
            let interval = candidates.count > 1 ? (candidates.last!.time - candidates.first!.time) / Double(candidates.count - 1) : 0
            let matched = targets.map { tag, seconds -> (FrameMatch, Frame?) in
                let wanted = hit.hostTime + seconds
                let nearby = candidates.min { abs($0.time - wanted) < abs($1.time - wanted) }
                let frame = nearby.flatMap { abs($0.time - wanted) <= 0.15 ? $0 : nil }
                return (FrameMatch(tag: tag, desired: seconds, actual: frame.map { $0.time - hit.hostTime }), frame)
            }
            let stamp = iso.string(from: hit.wall)
            let retention = limit
            let outRoot = root
            io.async { [weak self] in
                let count = Self.save(directory, matched: matched, stamp: stamp, zoom: hit.zoom,
                                      window: hit.windowMetadata, lag: hit.readLagMS, events: Array(recent), averageInterval: interval)
                Self.rotate(outRoot, keep: retention)
                Task { @MainActor [weak self] in
                    self?.reportsInFlight -= 1
                    self?.say("\(name)：\(count)/5 张已保存；未匹配到的时间点不会伪造截图。")
                }
            }
        }
    }

    nonisolated static func save(_ directory: URL, matched: [(FrameMatch, Frame?)], stamp: String, zoom: Int?,
                                window: [String: String], lag: Double, events: [[String: String]], averageInterval: Double) -> Int {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let context = CIContext(options: [.cacheIntermediates: false])
            var results: [[String: Any]] = []
            var count = 0
            for (mark, frame) in matched {
                var row: [String: Any] = ["requested_ms": Int((mark.desired * 1000).rounded()), "saved": false]
                if let frame, let actual = mark.actual {
                    let image = CIImage(cvPixelBuffer: frame.image)
                    let url = directory.appendingPathComponent(mark.tag + ".jpg")
                    if let cg = context.createCGImage(image, from: image.extent),
                       let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                        CGImageDestinationAddImage(writer, cg, [kCGImageDestinationLossyCompressionQuality: 0.87] as CFDictionary)
                        if CGImageDestinationFinalize(writer) {
                            let actualMS = (actual * 10000).rounded() / 10
                            row["saved"] = true; row["actual_ms"] = actualMS
                            row["deviation_ms"] = (abs(actual - mark.desired) * 10000).rounded() / 10
                            row["file"] = url.lastPathComponent; count += 1
                        }
                    }
                }
                results.append(row)
            }
            var metadata: [String: Any] = ["time_utc": stamp, "source": "MacTheater browser.click log", "frames": results,
                                           "window": window, "log_read_lag_ms": (lag * 10).rounded() / 10,
                                           "mean_frame_interval_ms": (averageInterval * 10000).rounded() / 10,
                                           "related_browser_events": events,
                                           "known_limits": ["Physical A time and DOM target are not available in current production log", "Frames use nearest available timestamp; repeated frames or gaps are possible"]]
            if let zoom { metadata["page_zoom_percent"] = zoom }
            let data = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: directory.appendingPathComponent("timing.json"), options: .atomic)
            return count
        } catch { return 0 }
    }
    nonisolated static func rotate(_ root: URL, keep: Int) {
        let factory = FileManager.default
        guard let children = try? factory.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return }
        let groups = children.filter { url in
            let attrs = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return attrs?.isDirectory == true && attrs?.isSymbolicLink == false &&
                url.lastPathComponent.range(of: #"^click-\d{8}-\d{6}-\d{3}-\d{5,}$"#, options: .regularExpression) != nil &&
                url.resolvingSymlinksInPath().deletingLastPathComponent().standardizedFileURL.path == root.path &&
                factory.fileExists(atPath: url.appendingPathComponent("timing.json").path)
        }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        for url in groups.dropFirst(keep) { try? factory.removeItem(at: url) }
    }
}

@main private struct Main {
    @MainActor static func main() async {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        guard CommandLine.arguments.count == 2 else { print("用法: BrowserClickMonitor 输出目录"); exit(2) }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            print("macOS 尚未允许屏幕录制，监控未启动。在系统设置授予终端相关权限后，重新启动本工具。")
            exit(3)
        }
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        catch { print("无法创建截图目录：\(error.localizedDescription)"); exit(4) }
        await Monitor(root).run()
    }
}
