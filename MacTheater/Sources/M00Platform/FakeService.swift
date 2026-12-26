// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: FakeService.swift · 责任: 可运行的假服务

import ContractKit
import CoreKit
import Darwin
import Foundation

/// 弱引用使断开的订阅随连接一起释放；所有订阅共享一个两秒时钟。
private final class Heartbeats: @unchecked Sendable {
    private let lock = NSLock()
    private let subscribers = NSHashTable<AnyObject>.weakObjects()

    func subscribe(_ writer: SSEWriter) { lock.withLock { subscribers.add(writer as AnyObject) } }

    func tick(health: @Sendable () -> MTHealth) {
        let active = lock.withLock { subscribers.allObjects.compactMap { $0 as? SSEWriter } }
        guard !active.isEmpty else { return }
        do {
            let snapshot = try MTJSONCoding.encoder().encode(health())
            let event = MTEvent(topic: MTEventTopic.systemHealth,
                                payload: try MTJSONCoding.decoder().decode(MTJSON.self, from: snapshot))
            for writer in active { writer.send(event) }
        } catch {
            MTLog.error("service.heartbeat.encode.failed")
        }
    }
}

/// 假服务为波 1 消费方提供契约健康检查、JSON 回显和 SSE 心跳。
public enum FakeService {
    /// 加载本地配置后在指定 IPv4 回环端口运行，直到 SIGTERM、SIGINT 或任务取消。
    /// - Throws: 配置或监听失败；退出前关闭连接、取消事件源并刷新日志。
    public static func run(port: UInt16) async throws {
        MTLog.configure(module: "M00")
        defer { MTLog.flush() }
        // 先安装信号源，避免监听就绪但还无法执行有序停机。
        let (stop, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let oldTerm = signal(SIGTERM, SIG_IGN)
        let oldInt = signal(SIGINT, SIG_IGN)
        let signals = [SIGTERM, SIGINT].map { number in
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { continuation.finish() }
            source.resume()
            return source
        }
        defer {
            for source in signals { source.cancel() }
            signal(SIGTERM, oldTerm)
            signal(SIGINT, oldInt)
        }
        do {
            try await run(server: HTTPServer(port: port), configURL: MTConfigPath.fileURL, onReady: {
                MTLog.info("service.start", ["port": String(port), "host": "127.0.0.1"])
            }, stop: stop)
        } catch {
            MTLog.error("service.start.failed", ["message": "配置或监听初始化失败"])
            throw error
        }
    }

    /// 内嵌运行与可执行程序共用的路由、时钟和配置；调用者取消任务即可停机。
    static func run(server: HTTPServer, configURL: URL, onReady: @Sendable () -> Void,
                    stop: AsyncStream<Void> = AsyncStream { _ in }) async throws {
        let config = try ConfigStore(fileURL: configURL)
        let start = ProcessInfo.processInfo.systemUptime
        let health: @Sendable () -> MTHealth = {
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(
                MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
                }
            }
            return MTHealth(
                module: "M00", status: .ok, version: "0.1.0",
                uptimeSec: Int(ProcessInfo.processInfo.systemUptime - start),
                rssBytes: result == KERN_SUCCESS ? Int64(clamping: info.resident_size) : 0,
                checks: [.init(name: "config", ok: true)])
        }
        server.setHealthProvider(health)
        server.route(.post, "/v1/echo") { request in
            do { return .json(echoPayload(try request.decode(MTJSON.self))) } catch {
                return .json(MTError(code: .badRequest, message: "回显正文必须是 JSON"), status: 400)
            }
        }
        let pulses = Heartbeats()
        server.stream { pulses.subscribe($0) }

        try await server.start()
        onReady()
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
        timer.setEventHandler { pulses.tick(health: health) }
        timer.resume()
        for await _ in stop {}
        timer.cancel()
        await server.stop()
        withExtendedLifetime(config) {}
        MTLog.info("service.stop")
    }

    /// 将任意 JSON 输入放入 echo 并附加 UTC 毫秒时间戳；不修改输入、无需同步。
    public static func echoPayload(_ input: MTJSON) -> MTJSON {
        .object(["echo": input, "receivedAt": .string(MTISO8601.string(from: Date()))])
    }
}
