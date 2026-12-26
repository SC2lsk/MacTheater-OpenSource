// SPDX-License-Identifier: GPL-3.0-or-later
// M02 · Read-only role entry. All output goes to the caller's stdout/stderr.
import ContractKit
import Foundation

public enum DisplayProbeCLI {
    /// Arguments after `--role probe --display`; a single snapshot by default.
    @MainActor public static func run(arguments: [String]) async -> Int32 {
        let scenarios = ["unspecified", "cold-start", "projector-resume", "keyboard-hid", "controller-hid"]
        func output(_ event: MTEvent) throws {
            var data = try MTJSONCoding.encoder().encode(event)
            data.append(10)
            try FileHandle.standardOutput.write(contentsOf: data)
        }
        do {
            if arguments.isEmpty {
                try output(DisplayProbe.snapshot())
                return 0
            }
            guard arguments.count == 3, arguments[0] == "--watch",
                  let seconds = UInt64(arguments[1]), (1...3600).contains(seconds),
                  scenarios.contains(arguments[2]) else {
                FileHandle.standardError.write(Data("usage: --display [--watch SECONDS unspecified|cold-start|projector-resume|keyboard-hid|controller-hid]\n".utf8))
                return 64
            }
            let monitor = Task { @MainActor in
                try await LinkMonitor.watch(scenario: arguments[2]) { try output($0) }
            }
            let deadline = Task { try await Task.sleep(for: .seconds(seconds)); monitor.cancel() }
            defer { deadline.cancel() }
            do {
                try await withTaskCancellationHandler { try await monitor.value } onCancel: { monitor.cancel() }
            } catch is CancellationError { /* observer window closed */ }
            return 0
        } catch {
            FileHandle.standardError.write(Data("M02 display probe: \(error)\n".utf8))
            return 1
        }
    }
}
