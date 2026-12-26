#!/bin/bash
# SPDX-License-Identifier: GPL-3.0-or-later
# 模块: M08 · 文件: M08IsolatedCheck.sh · 责任: 用真实 M08/ContractKit/CoreKit 源码建立临时包，
# 运行隔离契约测试与真实 WKWebView 无头验证；不改共享包清单、不启动窗口、不写系统设置。
# 共享 Package.swift 已按 RFC 0002 为 ContractTests 追加 M08Browser 测试依赖；但默认 `swift test`
# 不定义 M08_ISOLATED_TESTS/M08_HEADLESS_WEBKIT，M08/T15 的 187 项门控测试不会运行。
# 本脚本只在 .build 下生成临时包，注入门控开关并运行完整门控套件；不改 Package.swift。
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD
mode=${1:-}
mkdir -p .build
work=$(mktemp -d "$root/.build/t15-m08.XXXXXX")
echo "ARTIFACTS=$work"

for module in ContractKit CoreKit M08Browser; do
    mkdir -p "$work/Sources/$module"
    cp "$root/Sources/$module/"*.swift "$work/Sources/$module/"
done
mkdir -p "$work/Tests/M08Checks" "$work/Sources/BrowserProbe"
cp "$root/Tests/ContractTests/M08"*.swift "$work/Tests/M08Checks/"
cp "$root/Tests/T15Browser/"*.swift "$work/Tests/M08Checks/"

cat > "$work/Package.swift" <<'SWIFT'
// swift-tools-version:6.0
import PackageDescription
let package = Package(
    name: "M08Isolation",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "ContractKit"),
        .target(name: "CoreKit", dependencies: ["ContractKit"]),
        .target(name: "M08Browser", dependencies: ["ContractKit", "CoreKit"]),
        .executableTarget(name: "BrowserProbe", dependencies: ["M08Browser", "CoreKit", "ContractKit"]),
        .testTarget(name: "M08Checks", dependencies: ["CoreKit", "M08Browser"],
                    swiftSettings: [.define("M08_ISOLATED_TESTS"), .define("M08_HEADLESS_WEBKIT")]),
    ]
)
SWIFT

cat > "$work/Sources/BrowserProbe/main.swift" <<'SWIFT'
import AppKit
import ContractKit
import CoreKit
import Foundation
import M08Browser

@main
struct BrowserProbe {
    @MainActor
    static func main() async {
        let environment = ProcessInfo.processInfo.environment
        let base = URL(fileURLWithPath: environment["MT_PROBE_DIR"] ?? FileManager.default.currentDirectoryPath,
                       isDirectory: true)
        let logs = base.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        setenv("MT_LOG_DIR", logs.path, 1)
        setenv("MT_CONFIG_FILE", base.appendingPathComponent("config.json").path, 1)
        setenv("MT_MODULE_ID", "M08", 1)
        MTLog.configure(module: "M08", minLevel: .debug)
        _ = NSApplication.shared
        NSApplication.shared.setActivationPolicy(.prohibited)

        var report: [String: Any] = ["module": "M08", "rssBaselineBytes": ServiceRuntime.currentRSSBytes()]
        let started = ContinuousClock.now
        let config = try? ConfigStore(fileURL: base.appendingPathComponent("config.json"))
        let controller = BrowserController(config: config,
                                           recentsURL: base.appendingPathComponent("recents.json"))
        let loaded = await waitUntil(timeout: .seconds(25)) {
            !controller.currentState().isLoading && !controller.currentState().title.isEmpty
        }
        let elapsed = ContinuousClock.now - started
        report["homeLoaded"] = loaded
        report["loadMs"] = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        report["homeTitle"] = controller.currentState().title
        report["homeURL"] = controller.currentState().url?.absoluteString ?? ""
        report["rssAfterLoadBytes"] = ServiceRuntime.currentRSSBytes()

        var outcomes: [String] = []
        for event in [MTBrowserInputEvent.move(.right), .move(.down), .confirm,
                      .zoomIn, .toggleReadingMode, .back] {
            outcomes.append(String(describing: await controller.handle(event)))
        }
        report["inputOutcomes"] = outcomes
        let checks = await controller.checks()
        report["checks"] = checks.map { check in
            ["name": check.name, "ok": check.ok, "detail": check.detail ?? ""]
        }
        if let data = try? Data(contentsOf: base.appendingPathComponent("config.json")),
           let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            report["configKeys"] = config.keys.sorted()
        } else {
            report["configKeys"] = [String]()
        }
        controller.shutdown()
        try? await Task.sleep(for: .milliseconds(500))
        report["rssAfterShutdownEarlyBytes"] = ServiceRuntime.currentRSSBytes()
        try? await Task.sleep(for: .seconds(3))
        report["rssAfterShutdownBytes"] = ServiceRuntime.currentRSSBytes()
        try? await Task.sleep(for: .seconds(5))
        report["rssAfterShutdownLateBytes"] = ServiceRuntime.currentRSSBytes()
        MTLog.flush()
        try? await Task.sleep(for: .milliseconds(200))
        report["logTail"] = readLogTail(logs)
        report["ok"] = loaded
        let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted])
        FileHandle.standardOutput.write(data ?? Data("{}".utf8))
        FileHandle.standardOutput.write(Data("\n".utf8))
        exit(0)
    }

    @MainActor
    static func waitUntil(timeout: Duration, _ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return predicate()
    }

    static func readLogTail(_ directory: URL) -> [String] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory,
                                                                     includingPropertiesForKeys: nil) else {
            return []
        }
        var lines: [String] = []
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            lines.append(contentsOf: text.split(separator: "\n").suffix(12).map { String($0).replacingOccurrences(of: directory.path, with: "<logs>") })
        }
        return Array(lines.suffix(24))
    }
}
SWIFT

args=(--disable-sandbox --package-path "$work" -j 6)
dev=$(xcode-select -p)
macros="$dev/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
testargs=(--disable-xctest)
if [[ -f "$macros" ]]; then testargs+=(-Xswiftc -load-plugin-library -Xswiftc "$macros"); fi

# 测试进程也要与真实用户数据隔离：缓存干净退出标记/日志都落到临时包目录，
# 避免测试首次创建 WKWebEngine 时读写真实 ~/Library/Application Support/MacTheater。
mkdir -p "$work/test-logs"
MT_CONFIG_FILE="$work/test-config.json" MT_LOG_DIR="$work/test-logs" \
    swift test "${args[@]}" "${testargs[@]}" --no-parallel --filter "${MT_M08_FILTER:-.*}" --xunit-output "$work/m08-tests.xml" 2>&1 | tee "$work/tests.log"
echo "TESTS_XML=$work/m08-tests.xml"

if [[ "$mode" == "--probe" ]]; then
    mkdir -p "$work/probe"
    MT_PROBE_DIR="$work/probe" swift run "${args[@]}" BrowserProbe > "$work/probe/probe.stdout.json" 2> "$work/probe/probe.err.log" || {
        cat "$work/probe/probe.err.log" >&2
        exit 1
    }
    echo "PROBE_JSON=$work/probe/probe.stdout.json"
    echo "PROBE_DIR=$work/probe"
fi
