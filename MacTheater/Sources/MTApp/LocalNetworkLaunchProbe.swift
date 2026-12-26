// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: MTApp · 文件: LocalNetworkLaunchProbe.swift · 责任: 进入影院时触发本地网络设备搜索授权
import CoreKit
import Foundation
import Network

/// Starts one Bonjour browse as soon as the cinema UI is entered.
///
/// macOS shows 「查找并连接到本地网络上的设备」the first time the app browses the local network.
/// NAS discovery used to wait until the user pressed “查找局域网设备”. Holding an `NWBrowser`
/// for `_smb._tcp` from launch makes that system prompt appear immediately. Results are not
/// logged and are not shown; the browse only exists to surface the permission.
@MainActor
enum LocalNetworkLaunchProbe {
    private static var browser: NWBrowser?

    static func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: "local."), using: .tcp)
        browser.stateUpdateHandler = { state in
            let label: String?
            switch state {
            case .ready: label = "ready"
            case .failed: label = "failed"
            case .waiting: label = "waiting"
            default: label = nil
            }
            guard let label else { return }
            Task { @MainActor in MTLog.info("net.localPermission.browse", ["state": label]) }
        }
        // Keep the handler so the browse stays subscribed. Do not record names or addresses.
        browser.browseResultsChangedHandler = { _, _ in }
        browser.start(queue: .main)
        self.browser = browser
    }
}
