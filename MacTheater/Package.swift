// swift-tools-version:6.0
// SPDX-License-Identifier: GPL-3.0-or-later
//
// 本文件由项目经理一次性写定，**后续任何模块不得修改**。
// 新增 target、删除 target、引入依赖 = 必须提 RFC。
// 15 个模块的 target 已全部预先声明，因此没有模型需要碰这个文件。

import PackageDescription

let modules: [String] = [
    "M00Platform", "M01Power", "M02Display", "M03Audio", "M04Storage",
    "M05Nas", "M06Library", "M07Player", "M08Browser", "M09Input",
    "M10Download", "M11AI", "M12Discovery", "M13Shell", "M14Ops",
]

let package = Package(
    name: "MacTheater",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ContractKit", targets: ["ContractKit"]),
        .library(name: "CoreKit", targets: ["CoreKit"]),
        .executable(name: "MacTheater", targets: ["MTApp"]),
        .executable(name: "mt-fake-service", targets: ["MTFakeService"]),
    ],
    targets: [
        // RFC-0002: 本地 Homebrew libmpv。
        .systemLibrary(name: "CMpv", path: "Vendor/CMpv", pkgConfig: "mpv"),
        .target(name: "ContractKit"),
        .target(name: "CoreKit", dependencies: ["ContractKit"]),
    ] + modules.map { name in
        .target(name: name, dependencies: name == "M07Player"
            ? ["CoreKit", "ContractKit", "CMpv", "M13Shell"] : ["CoreKit", "ContractKit"],
            resources: name == "M09Input" ? [.copy("Resources/m09")] : [])
    } + [
        // 集成门：MTApp 依赖全部 15 个模块，任一模块编译失败则 App 也构建失败。
        // 这是故意的——保证主干永远可集成，避免并行开发末期才发现接口对不上。
        .executableTarget(name: "MTApp", dependencies: modules.map { .target(name: $0) }),
        .executableTarget(name: "MTFakeService", dependencies: ["M00Platform"]),
        // T02：验收卡要求 `swift test --filter M14`，测试必须能 import M14Ops；
        // 只追加测试依赖，不新增 target、不改产品与模块依赖。
        // M08 tests already import M08Browser; declare the test-only dependency so the test binary links.
        .testTarget(name: "ContractTests", dependencies: ["ContractKit", "CoreKit", "M00Platform", "M14Ops", "M02Display", "M13Shell", "M05Nas", "M06Library", "M07Player", "M08Browser", "M09Input"]),
    ]
)
