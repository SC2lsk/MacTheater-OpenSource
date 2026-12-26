// SPDX-License-Identifier: GPL-3.0-or-later
// User-session, read-only physical downstream detection. Does not install services or change display/power state.
import AppKit
import CoreGraphics
import Darwin
import Foundation
import IOKit

struct HDMIIdentity: Hashable { let vendor, product, serial: UInt32 }
struct HDMIRegistryRecord { let identity: HDMIIdentity; let downstream: String? }
struct HDMIDisplay { let id: UInt32; let identity: HDMIIdentity; let isExternal, isMain, isActive, mirrored: Bool }
enum HDMICondition: Equatable { case unknown, off, on(UInt32) }

struct HDMIEdge {
    // The edge drives window placement; the stable level independently drives process recovery.
    private var prior = HDMICondition.unknown, consecutive = 0
    private var latched: UInt32?
    var stableDisplayID: UInt32? {
        guard consecutive >= 3, case .on(let id) = prior else { return nil }
        return id
    }
    init(initialDisplayID: UInt32? = nil) { latched = initialDisplayID }
    mutating func sample(_ input: HDMICondition) -> UInt32? {
        if input == prior { consecutive = min(3, consecutive + 1) } else { prior = input; consecutive = 1 }
        guard consecutive >= 3 else { return nil }
        switch input {
        case .unknown: break
        case .off: latched = nil
        case .on(let id): if latched != id { latched = id; return id }
        }
        return nil
    }
}

enum HDMILidWatcher {
    static func classify(displays: [HDMIDisplay]?, links: [HDMIRegistryRecord]?) -> HDMICondition {
        guard let displays, !displays.isEmpty else { return .unknown }
        let externals = displays.filter(\.isExternal)
        guard !externals.isEmpty else { return .off }
        let active = externals.filter { $0.id != 0 && $0.isActive && !$0.mirrored }
        // A sleeping or reconfiguring screen isn't evidence that the cable was removed.
        guard let links else { return .unknown }
        var targets: [HDMIDisplay] = []
        var hasUnknown = false
        for display in active {
            let matches = links.filter { $0.identity == display.identity }
            guard externals.filter({ $0.identity == display.identity }).count == 1,
                  matches.count == 1, let wire = matches[0].downstream?.uppercased() else {
                hasUnknown = true; continue
            }
            switch wire {
            case "HDMI", "DP", "DISPLAYPORT": targets.append(display)
            case "DVI", "VGA": break
            default: hasUnknown = true
            }
        }
        // HDMI and DisplayPort are equivalent; among multiple qualified displays prefer the main one.
        if targets.count == 1 { return .on(targets[0].id) }
        if targets.count > 1 {
            let main = targets.filter(\.isMain)
            if main.count == 1 { return .on(main[0].id) }
        }
        if targets.isEmpty && !hasUnknown && active.count == externals.count { return .off }
        return .unknown
    }

    private static func property(_ service: io_service_t, _ name: String) -> Any? {
        IORegistryEntryCreateCFProperty(service, name as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
    private static func lid() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }; defer { IOObjectRelease(service) }
        guard let value = property(service, "AppleClamshellState") as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }
    static func displays() -> [HDMIDisplay]? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32); var n: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &n) == .success, n < 32 else { return nil }
        return ids.prefix(Int(n)).map { id in HDMIDisplay(id: id, identity: .init(vendor: CGDisplayVendorNumber(id), product: CGDisplayModelNumber(id), serial: CGDisplaySerialNumber(id)), isExternal: CGDisplayIsBuiltin(id) == 0, isMain: CGDisplayIsMain(id) != 0, isActive: CGDisplayIsActive(id) != 0 && CGDisplayIsAsleep(id) == 0, mirrored: CGDisplayIsInMirrorSet(id) != 0) }
    }
    static func links() -> [HDMIRegistryRecord]? {
        // On the A18 Pro's DCP, AppleCLCD2 conforms to IOMobileFramebuffer; use the *same* service
        // for the EDID identity and current Transport.Downstream. USB-C upstream may legitimately be DP.
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebuffer"), &it) == KERN_SUCCESS else { return nil }; defer { IOObjectRelease(it) }
        var out = [HDMIRegistryRecord]()
        while true {
            let s = IOIteratorNext(it); guard s != 0 else { break }; defer { IOObjectRelease(s) }
            guard let attrs = property(s, "DisplayAttributes") as? [String:Any], let product = attrs["ProductAttributes"] as? [String:Any],
                  let v = product["LegacyManufacturerID"] as? NSNumber, let m = product["ProductID"] as? NSNumber,
                  let sn = product["SerialNumber"] as? NSNumber,
                  let vendor = UInt32(exactly: v.uint64Value), let model = UInt32(exactly: m.uint64Value), let serial = UInt32(exactly: sn.uint64Value) else { continue }
            let transport = property(s, "Transport") as? [String:Any]
            out.append(.init(identity: .init(vendor: vendor, product: model, serial: serial), downstream: transport?["Downstream"] as? String))
        }
        return IOIteratorIsValid(it) != 0 ? out : nil
    }
    private static func current() -> HDMICondition {
        guard let info = CGSessionCopyCurrentDictionary() as? [String:Any], info[kCGSessionOnConsoleKey as String] as? Bool == true,
              (info[kCGSessionUserIDKey as String] as? NSNumber)?.uint32Value == getuid(),
              info["CGSSessionScreenIsLocked"] as? Bool != true else { return .unknown }
        return classify(displays: displays(), links: links())
    }
    static func stateAllowsLaunch(path: String, explicit: Bool) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return !explicit && errno == ENOENT }; defer { close(fd) }
        var st = stat(); guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size > 0, st.st_size < 64 else { return false }
        var bytes = [UInt8](repeating: 0, count: 64); let n = read(fd, &bytes, bytes.count)
        guard n == st.st_size, let value = String(bytes: bytes.prefix(n), encoding:.utf8)?.trimmingCharacters(in:.whitespacesAndNewlines) else { return false }
        return value == "running" || value == "standby"
    }
    private static func stateAllowsLaunch() -> Bool {
        let explicit = ProcessInfo.processInfo.environment["MT_SESSION_STATE_FILE"]
        let path = explicit ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MacTheater/session.state").path
        return stateAllowsLaunch(path: path, explicit: explicit != nil)
    }
    private static func automaticUIAllowed() -> Bool {
        (try? LaptopApplianceStore.standard.update().paused) == false
    }

    struct Monitor {
        var edge: HDMIEdge
        var lid = LaptopLidDebounce()
        // Capture the first observed generation without replaying an already handled lid edge.
        var lastGeneration: UUID?
        var initialized = false
        var stableDisplayID: UInt32? { edge.stableDisplayID }

        mutating func sample(_ state: LaptopApplianceState, connection: @autoclosure () -> HDMICondition) -> UInt32? {
            if initialized && state.generation != lastGeneration { edge = HDMIEdge() }
            initialized = true
            lastGeneration = state.generation
            if state.paused {
                edge = HDMIEdge()
                return nil
            }
            return edge.sample(connection())
        }
    }

    private static func samplePolicy(_ monitor: inout Monitor) -> UInt32? {
        guard let state = try? LaptopApplianceStore.standard.update({ state in
            if let stableLid = monitor.lid.sample(lid()) { state.observeStableLid(stableLid) }
        }) else { return monitor.edge.sample(.unknown) }
        return monitor.sample(state, connection: stateAllowsLaunch() ? current() : .unknown)
    }

    @MainActor static func matches(displayID: UInt32) -> Bool {
        automaticUIAllowed() && stateAllowsLaunch() && current() == .on(displayID)
    }

    /// UI-local edges are derived from live system state, not cross-process notifications.
    /// Pre-latch the auto-home launch that already raised this window.
    @MainActor static func foregroundRequests(initialDisplayID: UInt32? = nil) -> AsyncStream<UInt32> {
        let (stream, sink) = AsyncStream<UInt32>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task { @MainActor in
            var monitor = Monitor(edge: HDMIEdge(initialDisplayID: initialDisplayID))
            while !Task.isCancelled {
                if let id = samplePolicy(&monitor) { sink.yield(id) }
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
            sink.finish()
        }
        sink.onTermination = { _ in task.cancel() }
        return stream
    }

    // Same-uid process inventory; inspect argv only for MacTheater executables, never log argv.
    private static func executable(_ pid: pid_t) -> URL? {
        var b = [CChar](repeating: 0, count: 4096); guard proc_pidpath(pid, &b, UInt32(b.count)) > 0 else { return nil }
        return URL(fileURLWithPath: String(decoding: b.prefix(while: {$0 != 0}).map { UInt8(bitPattern: $0) }, as: UTF8.self)).resolvingSymlinksInPath()
    }
    static func isUI(arguments a: [String]) -> Bool {
        if a.first == "state" { return false }
        guard a.count >= 2, a[0] == "--role" else { return true }
        return !["svc-nas","svc-library","svc-ops","probe","hdmi-lid-watch"].contains(a[1])
    }
    /// Product shell variants already have their own debounced hardware-edge subscriber. The
    /// watcher must not activate them ahead of the shell's onboarding/foreground policy.
    static func ownsHardwareEdges(arguments a: [String]) -> Bool {
        if a.isEmpty || a == ["--role","ui"] { return true }
        guard a.starts(with:["--role","ui"]) else { return false }
        let options = Array(a.dropFirst(2))
        if options.count == 1 { return ["--home","--files","--mock","--connect-nas","--wizard"].contains(options[0]) }
        return options.count == 2 && options[0] == "--auto-home" && (UInt32(options[1]) ?? 0) > 0
    }

    private static func args(_ pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid], count = 0
        guard sysctl(&mib, 3, nil, &count, nil, 0) == 0, count > 4, count <= 4*1024*1024 else { return nil }
        var b = [UInt8](repeating: 0, count: count);guard sysctl(&mib, 3, &b, &count, nil, 0)==0, count > 4 else { return nil }
        let argc = b.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) };guard argc > 0, argc < 4096 else { return nil }
        var i = 4; while i<count && b[i] != 0 { i+=1 };while i<count && b[i]==0 {i+=1};var argv=[String]()
        for _ in 0..<argc {guard i<count, let end=b[i..<count].firstIndex(of:0) else {return nil};argv.append(String(decoding:b[i..<end],as:UTF8.self));i=end+1}
        return Array(argv.dropFirst())
    }
    enum ExistingUI: Equatable { case none, managed, activate(pid_t), ambiguous }
    private static func existingUI(_ image: URL) -> ExistingUI {
        var mib: [Int32] = [CTL_KERN,KERN_PROC,KERN_PROC_UID,Int32(bitPattern:getuid())], bytes=0
        guard sysctl(&mib,4,nil,&bytes,nil,0)==0 else{return .ambiguous};let size=MemoryLayout<kinfo_proc>.stride
        var rows=[kinfo_proc](repeating:kinfo_proc(),count:bytes/size+32);bytes=rows.count*size
        guard sysctl(&mib,4,&rows,&bytes,nil,0)==0 else{return .ambiguous}
        var found: ExistingUI = .none
        for row in rows.prefix(bytes/size) {let pid=row.kp_proc.p_pid;guard pid != getpid(), pid > 0 else {continue}
            var comm=row.kp_proc.p_comm;let short=withUnsafeBytes(of:&comm){String(decoding:$0.prefix(while:{$0 != 0}),as:UTF8.self)}
            guard let path=executable(pid) else { if short == image.lastPathComponent || short == "MacTheater" {return .ambiguous};continue }
            guard path == image || path.lastPathComponent == "MacTheater" else { continue }
            guard let argv=args(pid) else { return .ambiguous }
            guard isUI(arguments:argv) else { continue }
            // Never activate a process by basename alone; older/unrecognized copies only suppress duplicate launch.
            guard path == image, found == .none else { return .ambiguous }
            found = ownsHardwareEdges(arguments:argv) ? .managed : .activate(pid)
        }
        return found
    }
    @MainActor static func run() async throws {
        guard getuid() != 0, let image = executable(getpid()) else { throw CocoaError(.executableNotLoadable) }
        var monitor = Monitor(edge: HDMIEdge())
        let clock = ContinuousClock()
        var retryAfter: ContinuousClock.Instant?
        while !Task.isCancelled {
            let edge = samplePolicy(&monitor)
            if let id = monitor.stableDisplayID {
                switch existingUI(image) {
                case .managed, .ambiguous: break // A live shell consumes its own hardware edges.
                case .activate(let pid):
                    if edge != nil, executable(pid) == image, let target = NSRunningApplication(processIdentifier: pid) {
                        _ = target.activate(options: [])
                    }
                case .none:
                    // Reopen on the stable level, not just a plug/lid edge. Pace retries if launch fails or the UI crashes.
                    if retryAfter.map({ clock.now >= $0 }) ?? true, matches(displayID: id) {
                        retryAfter = clock.now.advanced(by: .seconds(5))
                        await launchUI(image, on: id)
                    }
                }
            }
            try await Task.sleep(for:.seconds(1))
        }
    }

    @MainActor private static func launchUI(_ image: URL, on id: UInt32) async {
        let app = image.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if app.pathExtension == "app", Bundle(url: app)?.executableURL?.resolvingSymlinksInPath() == image {
            // Let LaunchServices establish the signed app as the UI's responsible process.
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.createsNewApplicationInstance = true // the watcher itself runs this executable
            config.arguments = ["--role", "ui", "--auto-home", String(id)]
            do { _ = try await NSWorkspace.shared.openApplication(at: app, configuration: config) }
            catch { FileHandle.standardError.write(Data("hdmi-lid: bundled UI launch failed; retry paced\n".utf8)) }
            return
        }
        let child = Process();child.executableURL=image;child.arguments=["--role","ui","--auto-home",String(id)]
        // Do not inherit diagnostic display overrides or field recording from a prior trial.
        var env=ProcessInfo.processInfo.environment;env.removeValue(forKey:"MT_FIELD_UI_EVENTS");env.removeValue(forKey:"MT_FIELD_VX_DISPLAY_ID");child.environment=env
        child.standardInput=FileHandle.nullDevice
        do {try child.run()} catch {FileHandle.standardError.write(Data("hdmi-lid: UI launch failed; retry paced\n".utf8))}
    }
}
