// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M00 · 文件: main.swift · 责任: mt-fake-service 可执行入口

import Darwin
import Foundation
import M00Platform

let args = CommandLine.arguments.dropFirst()
guard args.count <= 1, let port = UInt16(args.first ?? "47800"), port > 0 else {
    FileHandle.standardError.write(Data("用法：mt-fake-service [1…65535 的端口]\n".utf8))
    exit(EX_USAGE)
}
do { try await FakeService.run(port: port) } catch {
    FileHandle.standardError.write(Data("假服务未能启动：\(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
