// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: Strings.swift · 责任: 集中管理静态首页及窗口文案

/// 入口名称是模拟目录；不代表已接通任何 NAS 或业务服务。
enum Strings {
    static let windowTitle = "MacTheater · 家庭影院"
    static let noScreen = "没有可用显示器"
    static let brand = "MacTheater"
    static let preview = "静态预览"
    static let homeTitle = "我的放映厅"
    static let section = "播放入口"
    static let network = "网络"
    static let nas = "NAS"
    static let cache = "实际可缓存空间"
    static let downloads = "下载中"
    static let temperature = "温度"
    enum Navigation {
        static let banner = "MacTheater   /   模拟放映厅"
        static let empty = "暂无影片，按 Esc 返回上一页"
        static let detailHint = "模拟媒体详情 · 不读取真实文件"
        static let playbackHint = "正在模拟播放 · 未启动解码器"
        static let keys = "方向键选择   ·   Enter 确认   ·   Esc 返回"
        static let edge = "已到边缘"
        static let movies = "电影 · NAS 模拟片库"
        static let directory = "NAS · 模拟收藏目录"
        static let play = "开始模拟播放"
        static let demoAlert = "演示播放中告警"
        static let alertTitle = "模拟播放提醒"
        static let alertDetail = "模拟告警，不中断播放"
        static func detail(_ name: String) -> String { "\(name) · 详情" }
        static func playback(_ name: String) -> String { "模拟播放 · \(name)" }
        static func collection(_ number: Int) -> String { "收藏短片 \(number)" }
        static func selection(_ category: String, _ number: Int) -> String { "\(category)精选 \(number)" }
    }

    enum FilePlayback {
        static let directoryLoading = "正在读取目录"
        static let directoryFailed = "目录暂时无法读取"
        static let retry = "重新读取"
        static let saving = "正在保存播放进度…"
        static let sourceLost = "文件来源未确认连接，请稍后重新选择"
        static let openFailed = "未能播放所选文件"
        static let saveFailed = "播放进度未能保存"
        static let updatesEnded = "已失去播放器状态，需重新选择文件"
        static let files = "文件列表"
        static let empty = "这个目录中没有文件"
        static let up = "上一项", down = "下一项", choose = "打开", back = "返回目录"
        static let pause = "暂停", resume = "继续", seek = "前进 10 秒", exit = "退出播放"
        static let pending = "正在打开", playing = "正在播放", paused = "已暂停", buffering = "正在缓冲"
        static let ended = "已播完", failed = "播放不可用", idle = "未播放"
        static func position(_ ms: Int64) -> String { "播放位置：\(ms / 1000) 秒" }
    }

    static let unavailable = "—"
    static let entries = ["电影", "剧集", "动画", "纪录片", "音乐现场", "家庭影像"]
    static func ordinal(_ value: Int) -> String { value < 10 ? "0\(value)" : "\(value)" }
    static func count(_ value: Int) -> String { "\(value) 个目录" }
}
