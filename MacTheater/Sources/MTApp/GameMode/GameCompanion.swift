// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import Darwin
import Security

/// Development-only, bounded companion. No LaunchAgent, incoming listener or
/// external executable selection. The parent passes one descriptor-bound request.
@MainActor final class GameCompanion {
    private struct Hello: Codable, Sendable {
        let version: Int
        let generation: UUID
        let pid: Int32
        let launch: Date
        let bundle: String
        let path: String
        let parent: Int32
    }
    static var recovery: GameRecovery {
        GameRecovery(directory: DevelopmentChannel.support.appendingPathComponent("games", isDirectory: true))
    }
    private var process: Process?
    private var generation: UUID?
    private var pipe: Pipe?
    static var eligible: Bool {
        guard getuid() != 0, !NSScreen.screens.isEmpty, let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true,
              session[kCGSessionLoginDoneKey as String] as? Bool == true,
              session[kCGSessionUserIDKey as String] as? Int == Int(getuid()),
              session["CGSSessionScreenIsLocked"] as? Bool != true else { return false }
        return true
    }
    private static func sameImage(_ pid: pid_t, _ image: URL) -> Bool {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath() == image.resolvingSymlinksInPath()
    }
    private static func verifiedImage() -> URL? {
        guard DevelopmentChannel.enabled, let image = Bundle.main.executableURL,
              Bundle.main.bundleURL.pathExtension == "app", sameImage(getpid(), image) else { return nil }
        var own: SecCode?, disk: SecStaticCode?
        let flags = SecCSFlags(rawValue: 0)
        guard SecCodeCopySelf(flags, &own) == errSecSuccess, let own,
              SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, flags, &disk) == errSecSuccess, let disk,
              SecStaticCodeCheckValidity(disk, flags, nil) == errSecSuccess else { return nil }
        func hash(_ code: SecStaticCode) -> Data? {
            var info: CFDictionary?
            guard SecCodeCopySigningInformation(code, flags, &info) == errSecSuccess else { return nil }
            return (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data
        }
        var live: SecStaticCode?
        guard SecCodeCheckValidity(own, flags, nil) == errSecSuccess,
              SecCodeCopyStaticCode(own, flags, &live) == errSecSuccess, let live,
              let current = hash(live), hash(disk) == current else { return nil }
        return image
    }

    func start(_ token: GameSession.Token, game: GameSession.Identity) throws {
        guard let image = Self.verifiedImage(), process == nil else { throw GameRecovery.Failure.unavailable }
        let hello = Hello(version: 1, generation: token.generation, pid: game.pid, launch: game.started,
                          bundle: game.bundle, path: game.path, parent: getpid())
        let data = try JSONEncoder().encode(hello)
        guard data.count < 8192 else { throw GameRecovery.Failure.unavailable }
        try Self.recovery.arm(token.generation)
        let child = Process(), pipe = Pipe()
        guard fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            try? Self.recovery.detach(token.generation)
            throw GameRecovery.Failure.unavailable
        }
        child.executableURL = image; child.arguments = ["--role", "game-watch"]
        child.standardInput = pipe; child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
        do {
            try child.run()
            try pipe.fileHandleForWriting.write(contentsOf: data + Data([10]))
            self.process = child; self.pipe = pipe; generation = token.generation
        } catch {
            try? Self.recovery.detach(token.generation)
            try? pipe.fileHandleForWriting.close()
            throw error
        }
    }
    func detach() {
        guard let generation else { return }
        try? Self.recovery.detach(generation)
        if let pipe { try? pipe.fileHandleForWriting.write(contentsOf: Data([1])) }
        try? pipe?.fileHandleForWriting.close()
        self.generation = nil; process = nil; pipe = nil
    }

    /// A normal close invalidates the durable ticket *before* the pipe closes.
    /// A crash leaves it armed. EOF alone is not evidence of process death.
    static func run() async throws {
        var st = stat()
        guard fstat(STDIN_FILENO, &st) == 0, st.st_mode & S_IFMT == S_IFIFO,
              let image = verifiedImage(), sameImage(getppid(), image) else { throw GameRecovery.Failure.unavailable }
        let input = FileHandle.standardInput
        var packet = Data()
        while packet.count < 8192 {
            guard let data = try input.read(upToCount: 1), let byte = data.first else { return }
            if byte == 10 { break }; packet.append(byte)
        }
        let hello = try JSONDecoder().decode(Hello.self, from: packet)
        guard hello.version == 1, hello.parent == getppid(), hello.pid > 1,
              let game = NSRunningApplication(processIdentifier: hello.pid),
              game.bundleIdentifier == hello.bundle, game.bundleURL?.standardizedFileURL.path == hello.path,
              let date = game.launchDate, abs(date.timeIntervalSince(hello.launch)) < 0.001 else { return }
        // Wait for parent shutdown without polling while the cinema is healthy.
        let closed = try await Task.detached { try input.read(upToCount: 1) }.value
        guard closed?.isEmpty != false else { return }
        let deadline = ContinuousClock.now + .seconds(24 * 3600)
        var policy = RecoveryDecision()
        while ContinuousClock.now < deadline {
            guard try recovery.isArmed(hello.generation) else { return }
            let gone = kill(hello.parent, 0) != 0 && errno == ESRCH
            let state: RecoveryDecision.Observation = game.isTerminated ? .ended : .alive
            if policy.evaluate(game: state, parentGone: gone, eligible: gone && game.isTerminated && eligible) == .launch {
                guard verifiedImage() == image, try recovery.claim(hello.generation) else { return }
                let config = NSWorkspace.OpenConfiguration()
                config.createsNewApplicationInstance = true
                config.activates = false
                config.arguments = ["--role", "ui", "--recover-game", hello.generation.uuidString]
                _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config)
                return
            }
            try await Task.sleep(for: .seconds(2))
        }
    }
}
