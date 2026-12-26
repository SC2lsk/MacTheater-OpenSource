// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import Foundation

enum DevelopmentChannel {
    static let identifier = "com.mactheater.cinema.development"
    static let enabled = Bundle.main.bundleIdentifier == identifier || Bundle.main.infoDictionary?["MTDevelopmentRevision"] != nil

    /// 开发打包脚本会编译这个标记。带此标记的二进制一旦丢掉 Info.plist 也不得退回正式通道。
    static let compiledForDevelopment: Bool = {
#if MT_DEVELOPMENT_CHANNEL
        return true
#else
        return false
#endif
    }()

    static let version: String = {
        let info = Bundle.main.infoDictionary
        let base = info?["CFBundleShortVersionString"] as? String ?? "开发版"
        guard enabled, let n = info?["MTDevelopmentRevision"] as? Int else { return base }
        return "\(base).\(n)（开发版）"
    }()

    static var support: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            enabled ? "Library/Application Support/MacTheater-Development" : "Library/Application Support/MacTheater", isDirectory: true)
    }

    static func suite(_ name: String) -> String { enabled ? identifier + "." + name : name }

    // MARK: - 1.5.0.18 开发快照的“完整功能 + 隔离”规则（纯逻辑，可离屏测试）

    /// 正式服务默认回环端口在开发通道统一错开 1000（47802→48802、47803→48803、47807→48807），
    /// 与 48808 的开发遥控端口同属 488xx 开发段；正式通道保持 478xx 不变。
    static let servicePortOffset: UInt16 = 1_000
    static func isolatedServicePort(_ formalPort: UInt16, development: Bool = DevelopmentChannel.enabled) -> UInt16 {
        development ? formalPort &+ servicePortOffset : formalPort
    }

    /// 开发后台 LaunchAgent 用开发 bundle id 前缀的专属 label，绝不复用正式 `com.mactheater.*`。
    static func backgroundAgentLabel(_ suffix: String, development: Bool = DevelopmentChannel.enabled) -> String {
        development ? "\(identifier).\(suffix)" : "com.mactheater.\(suffix)"
    }

    static func backgroundLogDirectoryName(development: Bool = DevelopmentChannel.enabled) -> String {
        development ? "MacTheater-Development" : "MacTheater"
    }

    static func backgroundLogsDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                        development: Bool = DevelopmentChannel.enabled) -> URL {
        home.appendingPathComponent("Library/Logs/" + backgroundLogDirectoryName(development: development), isDirectory: true)
    }

    /// 与正式 `install.sh` / `HDMILidWatcher` 相同：`running`/`standby` 允许自动拉起与后台服务，`exited` 不允许。
    static let activeSessionStates: Set<String> = ["running", "standby"]
    static let sessionStateBootstrap = "running\n"

    /// 1.5.0.18 起，开发快照和正式版一样需要 NAS、本地网络、启动提示、HDMI/自动回家与常驻后台。
    /// 这里只开放这些功能实际使用的角色/参数；`--files`、`--mock`、`--play-file`、probe/state 等调试入口仍拒绝。
    /// 服务角色带显式 `--port` 时拒绝 478xx（正式服务段）；不带时由 main.swift 改用 488xx 的开发默认端口。
    static func developmentAllowsArguments(_ arguments: [String]) -> Bool {
        if arguments.isEmpty { return true }
        guard arguments.first == "--role", arguments.count >= 2 else { return false }
        let options = Array(arguments.dropFirst(2))
        switch arguments[1] {
        case "ui":
            switch options {
            case [], ["--home"], ["--wizard"], ["--connect-nas"]: return true
            default: break
            }
            if options.count == 2 {
                if options[0] == "--auto-home" { return (UInt32(options[1]) ?? 0) > 0 }
                if options[0] == "--recover-game" { return UUID(uuidString: options[1]) != nil }
            }
            return false
        case "game-watch", "hdmi-lid-watch":
            return options.isEmpty
        case "svc-nas":
            return developmentAllowsServiceArguments(options, uiPipe: true)
        case "svc-library":
            if options.count == 5, options[0] == "--ui-pipe", options[1] == "--port", options[3] == "--nas-port" {
                return developmentAllowsPort(options[2]) && developmentAllowsPort(options[4])
            }
            return developmentAllowsServiceArguments(options, uiPipe: false)
        case "svc-ops":
            return developmentAllowsServiceArguments(options, uiPipe: false)
        default:
            return false
        }
    }

    private static func developmentAllowsServiceArguments(_ options: [String], uiPipe: Bool) -> Bool {
        if options.isEmpty { return true }
        if options.count == 2, options[0] == "--port" { return developmentAllowsPort(options[1]) }
        if uiPipe, options.count == 3, options[0] == "--ui-pipe", options[1] == "--port" { return developmentAllowsPort(options[2]) }
        return false
    }

    private static func developmentAllowsPort(_ raw: String) -> Bool {
        guard let port = UInt16(raw), port > 0 else { return false }
        return !(47800...47899).contains(port)
    }

    /// 给开发 support 建立自己的 `session.state`（正式安装器在安装时写 `running`）。
    /// 只有缺失时才写 `running`；已存在的 `standby` / `exited` 原样保留。符号链接或非普通文件一律拒绝。
    static func ensureSessionState(in root: URL) -> Bool {
        let target = root.appendingPathComponent("session.state")
        var info = stat()
        if lstat(target.path, &info) == 0 { return info.st_mode & S_IFMT == S_IFREG }
        guard errno == ENOENT else { return false }
        var rootInfo = stat()
        if lstat(root.path, &rootInfo) != 0 {
            guard errno == ENOENT else { return false }
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch { return false }
        } else if rootInfo.st_mode & S_IFMT != S_IFDIR {
            return false
        }
        let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd >= 0 {
            defer { close(fd) }
            let data = Data(sessionStateBootstrap.utf8)
            let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            guard written == data.count else { return false }
            _ = fchmod(fd, 0o600)
            return true
        }
        if errno == EEXIST { return lstat(target.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG }
        return false
    }

    /// 裸 `swift build` 的产物没有开发元数据。若它来自仍带 `Scripts/development.py`
    /// 的开发树 `.build`，直接拒绝启动，避免它以正式通道身份触碰正式配置和 47808 等端口。
    static func isLocalSourceTreeBuild(executable: URL? = Bundle.main.executableURL) -> Bool {
        guard let executable else { return false }
        let exe = executable.resolvingSymlinksInPath().standardizedFileURL
        var directory = exe.deletingLastPathComponent()
        for _ in 0..<12 {
            let script = directory.appendingPathComponent("Scripts/development.py")
            let source = directory.appendingPathComponent("Sources/MTApp/DevelopmentChannel.swift")
            if FileManager.default.fileExists(atPath: script.path),
               FileManager.default.fileExists(atPath: source.path) {
                let build = directory.appendingPathComponent(".build").path
                return exe.path == build || exe.path.hasPrefix(build + "/")
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { break }
            directory = parent
        }
        return false
    }

    /// 开发支持目录本身或其中任何已有符号链接都拒绝；不让链接把开发写入带向正式数据。
    static func supportRootIsSafe(_ root: URL) -> Bool {
        let manager = FileManager.default
        guard root.isFileURL, root.path.hasPrefix("/"),
              root.resolvingSymlinksInPath().standardizedFileURL.path == root.standardizedFileURL.path else { return false }
        var rootInfo = stat()
        if lstat(root.path, &rootInfo) == 0 {
            guard rootInfo.st_mode & S_IFMT == S_IFDIR else { return false }
        } else if errno != ENOENT {
            return false
        } else {
            return true
        }
        var enumerationFailed = false
        guard let enumerator = manager.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [],
                                                  errorHandler: { _, _ in enumerationFailed = true; return false }) else { return false }
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == false else { return false }
        }
        return !enumerationFailed
    }

    /// - Parameter supportRoot: 仅测试/离屏夹具可显式传入临时目录；生产调用走 `support`。
    static func prepare(arguments: [String], supportRoot: URL = DevelopmentChannel.support) -> Bool {
        // 开发构建缺元数据、或元数据缺一不可时，都不能进入正式通道。
        if compiledForDevelopment && !enabled { return false }
        guard enabled else {
            if isLocalSourceTreeBuild() { return false }
            return true
        }
        guard Bundle.main.bundleIdentifier == identifier,
              let n = Bundle.main.infoDictionary?["MTDevelopmentRevision"] as? Int, n > 0,
              developmentAllowsArguments(arguments) else { return false }
        let root = supportRoot
        guard supportRootIsSafe(root) else { return false }
        // 影院登录 NAS 的私有 ui-pipe 子进程必须继续用 NASLogin 自己的配置和库。
        // 若这里改写成开发目录的 config.json，子进程会打开与后台 svc-nas 同一把
        // db/svc-nas.sqlite 占用锁，启动即 runtime.failed，界面表现为 NAS 连不上。
        let uiPipe = arguments.contains("--ui-pipe")
        let login = loginRoot(root)
        if uiPipe {
            guard ensurePrivateDirectory(login) else { return false }
        }
        let targets: [(String, String, Bool)] = [
            ("MT_CONFIG_FILE", uiPipe ? "NASLogin/config.json" : "config.json", false),
            ("MT_STATE_DIR", "state", true),
            ("MT_LOG_DIR", uiPipe ? "NASLogin/logs" : "logs", true),
            // 1.5.0.18：开发快照也用自己的 session.state（HDMI/自动回家/后台服务读取 running/standby）。
            ("MT_SESSION_STATE_FILE", "session.state", false),
            // 1.5.0.18：NAS 密码库只写开发目录；M05 未设此变量时保持正式路径与行为完全不变。
            ("MT_NAS_VAULT_ROOT", "NASLocalVault", true),
        ]
        for (key, name, wantsDirectory) in targets {
            let fallback = root.appendingPathComponent(name)
            let target: URL
            if uiPipe, key == "MT_CONFIG_FILE" || key == "MT_LOG_DIR",
               let existing = getenv(key).map({ String(cString: $0) }),
               pathIsInsideSupport(existing, root: loginRoot(root)) {
                target = URL(fileURLWithPath: existing)
            } else {
                target = fallback
            }
            var info = stat()
            if lstat(target.path, &info) == 0 {
                let kind = info.st_mode & S_IFMT
                if kind == S_IFLNK { return false }
                if wantsDirectory ? kind != S_IFDIR : kind != S_IFREG { return false }
            } else if errno != ENOENT {
                return false
            }
            guard setenv(key, target.path, 1) == 0 else { return false }
        }
        guard ensureSessionState(in: root) else { return false }
        return true
    }

    static func loginRoot(_ support: URL) -> URL {
        support.appendingPathComponent("NASLogin", isDirectory: true)
    }

    /// 路径必须落在开发 support 根之内，防止 ui-pipe 继承到的环境变量把配置指到正式目录。
    static func pathIsInsideSupport(_ path: String, root: URL) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let resolved = URL(fileURLWithPath: path).standardizedFileURL.path
        let rootPath = root.standardizedFileURL.path
        return resolved == rootPath || resolved.hasPrefix(rootPath + "/")
    }

    static func ensurePrivateDirectory(_ url: URL) -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            return info.st_mode & S_IFMT == S_IFDIR
        }
        guard errno == ENOENT else { return false }
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            return true
        } catch {
            return false
        }
    }
}
