// SPDX-License-Identifier: GPL-3.0-or-later
import Combine
import Foundation

public struct T18StateReport: Sendable, Equatable {
    public let checked: Int, skipped: Int, latestSnapshot: String?, drifts: [String]
    public init(checked: Int, skipped: Int, latestSnapshot: String?, drifts: [String]) {
        self.checked = checked; self.skipped = skipped; self.latestSnapshot = latestSnapshot; self.drifts = drifts
    }
}
@MainActor public struct T18StateBackend {
    let verify: @MainActor () async throws -> T18StateReport
    let repair: (@MainActor (String) async throws -> Void)?
    public init(verify: @escaping @MainActor () async throws -> T18StateReport, repair: (@MainActor (String) async throws -> Void)? = nil) {
        self.verify = verify; self.repair = repair
    }
}
public struct T18DeviceStatus: Sendable {
    let network: String?, nas: String?, cacheWritableBytes: Int64?, downloads: Int?, temperatureC: Double?, display: String?, audio: String?, gamepad: String?, input: String?
    public init(network: String? = nil, nas: String? = nil, cacheWritableBytes: Int64? = nil, downloads: Int? = nil, temperatureC: Double? = nil, display: String? = nil, audio: String? = nil, gamepad: String? = nil, input: String? = nil) {
        self.network = network; self.nas = nas; self.cacheWritableBytes = cacheWritableBytes; self.downloads = downloads; self.temperatureC = temperatureC
        self.display = display; self.audio = audio; self.gamepad = gamepad; self.input = input
    }
}
public enum T18Page { case none, settings, wizard }
enum T18Section: Int, CaseIterable { case display, audio, nas, local, pad, input, state, about, remote }
struct T18Choice: Identifiable {
    let id: String, title: String
    let action: @MainActor () -> Void
    init(_ id: String, _ title: String, _ action: @escaping @MainActor () -> Void) { self.id = id; self.title = title; self.action = action }
}

/// 首页「观看记录」卡片开关；存储在 App 层（CoreKit），设置页只依赖这个接口。
@MainActor protocol T18WatchHistoryToggle: AnyObject {
    var enabled: Bool { get }
    func setEnabled(_ value: Bool) throws
    var toggleChanges: AnyPublisher<Void, Never> { get }
}
