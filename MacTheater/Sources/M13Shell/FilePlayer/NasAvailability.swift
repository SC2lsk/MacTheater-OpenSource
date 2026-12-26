// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: NasAvailability.swift · 责任: 监督 NAS 事件源与可打开条件
import Combine
import ContractKit
import Foundation

/// confirm 必须主动查询，返回已连接的配置名，而非本类或事件层的缓存。
/// 只有订阅建立后的确认可以授权；事件和流终止可以立即撤权。宿主结束时调用 stop()。
@MainActor final class NasAvailability: ObservableObject {
    typealias Subscribe = @MainActor () async throws -> AsyncThrowingStream<MTEvent, Error>
    typealias Confirm = @MainActor () async throws -> Set<String>
    @Published private(set) var trusted: Set<String> = []
    private let subscribe: Subscribe
    private let confirm: Confirm
    private let onLoss: @MainActor (String) -> Void
    private let forward: @MainActor (MTEvent) async -> Void
    private let retryDelay: Duration
    private var reader: Task<Void, Never>?
    private var probe: Task<Void, Never>?
    private var session = UUID()
    private var request = UUID()
    // 断线后若探针与事件竞态，不可仅凭迟到的在线快照解禁。新连接事件或新订阅才能解除屏障。
    private var disconnected: Set<String> = []

    init(subscribe: @escaping Subscribe, confirm: @escaping Confirm,
         onLoss: @escaping @MainActor (String) -> Void,
         forward: @escaping @MainActor (MTEvent) async -> Void,
         retryDelay: Duration = .seconds(1)) {
        self.subscribe = subscribe; self.confirm = confirm; self.onLoss = onLoss
        self.forward = forward; self.retryDelay = max(.milliseconds(1), retryDelay)
    }

    func canOpen(share: String) -> Bool { trusted.contains(share) }

    func start() {
        guard reader == nil else { return }
        listen()
    }

    func stop() {
        session = UUID(); reader?.cancel(); reader = nil
        cancelProbe(); disconnected.removeAll(); publish([])
    }

    private func listen() {
        let token = UUID(); session = token
        reader = Task { [weak self, subscribe, forward] in
            do {
                let stream = try await subscribe()
                guard self?.session == token, !Task.isCancelled else { return }
                self?.refresh(token)
                for try await event in stream {
                    guard self?.session == token, !Task.isCancelled else { return }
                    guard event.topic == MTEventTopic.nasMount else { continue }
                    guard case .object(let p) = event.payload, case .string(let share) = p["name"],
                          !share.isEmpty, case .string(let state) = p["state"] else { break }
                    let online: Bool
                    switch state {
                    case "connected", "capabilitiesUpdated": online = true
                    case "disconnected", "degraded", "reconnecting": online = false
                    default: self?.streamEnded(token); return
                    }
                    guard case .bool(let connected) = p["connected"], connected == online else { break }
                    if !online { self?.revoke(share) }
                    guard self?.session == token else { return }
                    await forward(event)
                    guard self?.session == token, !Task.isCancelled else { return }
                    if online {
                        self?.disconnected.remove(share)
                        self?.refresh(token)
                    }
                }
            } catch { /* 未建立或异常终止与 EOF 使用相同的失信策略。 */ }
            self?.streamEnded(token)
        }
    }

    private func revoke(_ share: String) {
        disconnected.insert(share)
        publish(trusted.subtracting([share]))
    }

    private func streamEnded(_ token: UUID) {
        guard session == token else { return }
        cancelProbe(); disconnected.removeAll()
        publish([])
        guard session == token else { return }
        reader = Task { [weak self, retryDelay] in
            do { try await Task.sleep(for: retryDelay) } catch { return }
            guard self?.session == token else { return }
            self?.listen()
        }
    }

    private func cancelProbe() { request = UUID(); probe?.cancel(); probe = nil }

    private func refresh(_ token: UUID) {
        cancelProbe(); let id = request
        probe = Task { [weak self, confirm, retryDelay] in
            while !Task.isCancelled {
                do {
                    let current = try await confirm()
                    guard let self, self.session == token, self.request == id else { return }
                    self.publish(current.subtracting(self.disconnected)); return
                } catch {
                    guard self?.session == token, self?.request == id else { return }
                    self?.publish([])
                    do { try await Task.sleep(for: retryDelay) } catch { return }
                }
            }
        }
    }

    private func publish(_ next: Set<String>) {
        guard next != trusted else { return }
        let lost = trusted.subtracting(next)
        trusted = next
        for name in lost.sorted() { onLoss(name) }
    }

    deinit { reader?.cancel(); probe?.cancel() }
}
