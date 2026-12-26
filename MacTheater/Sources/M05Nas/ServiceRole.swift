// SPDX-License-Identifier: GPL-3.0-or-later
import CoreKit
import Foundation

/// M05-only budgets; browse/stat and every other service keep their normal deadlines.
public enum M05ServiceTimeout {
    /// 20 s worker deadline plus transport/response headroom.
    public static let mount: Duration = .seconds(25)
    public static let unmount: Duration = .seconds(25)
    /// Allow a 10 s first byte and a 64 MiB sample even on a materially slower link than the reference 11.4 MB/s.
    public static let throughput: Duration = .seconds(30)

    /// Opt-in for the three slow calls only. Browsing uses the normal MTServiceClient.
    /// The additional 5 s covers request reception/response; don't auto-repeat a full slow sample or mount.
    public enum Operation: Sendable { case mount, unmount, throughput }

    public static func client(for operation: Operation, endpoint: MTServiceEndpoint = .nas) -> MTServiceClient {
        let duration = switch operation {
        case .mount: mount
        case .unmount: unmount
        case .throughput: throughput
        }
        return MTServiceClient(endpoint: endpoint, timeout: Double(duration.components.seconds) + 5, maxRetries: 0)
    }
}

import ContractKit

/// 正式 svc-nas 角色；由共享入口检查会话状态后在回环地址启动。
public enum M05ServiceRole {
    public static func run(port: UInt16) async throws {
        let configURL = MTConfigPath.fileURL
        let config = try ConfigStore(fileURL: configURL)
        // Public loopback callers cannot authorize a filesystem or select a keychain item.
        // Only the admitted UI pipe can publish authenticated mounts and directory grants.
        let nas = NasService(uiMounts: MountManager(credentials: M05LiveSecret()))
        let runtime = ServiceRuntime(spec: ServiceSpec(module: "M05", name: "svc-nas", port: port, rssBudgetBytes: 80_000_000),
                                     config: config, server: HTTPServer(port: port, binding: .loopback))
        attach(nas, to: runtime)
        try await runtime.run(onStop: { try await nas.shutdown() }, pendingCleanup: { await nas.ownedMountPaths().map { URL(fileURLWithPath: $0).lastPathComponent } }) { server in
            registerRoutes(nas, on: server)
            await nas.start()
        }
    }

    static func attach(_ nas: NasService, to runtime: ServiceRuntime) {
        runtime.addCheck { MTCheck(name: "config", ok: true) }
        runtime.addCheck { await nas.healthCheck() }
        runtime.onMemoryPressure { _ in nas.clearReadCaches() }
        runtime.addEventSubscriber { nas.subscribe($0) }
    }

    static func registerRoutes(_ nas: NasService, on server: HTTPServer) {
        nas.registerRoutes { method, path, timeout, handler in
            server.route(method, path, handlerTimeout: timeout, handler)
        }
    }
}
