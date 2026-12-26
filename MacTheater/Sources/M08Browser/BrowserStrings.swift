// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserStrings.swift · 责任: 浏览器面向用户的中文文案集中定义

import Foundation

/// 面向用户的中文文案。界面与错误提示只从这里取文本，不散落在逻辑里。
enum BrowserStrings {
    enum StartPage {
        static let title = "浏览器"
        static let prompt = "搜索或输入网址"
        static let hint = "搜索网页，或选择常用网站。"
        static let recentsTitle = "最近访问"
        static let recentsEmpty = "还没有访问记录。点击搜索框，用屏幕键盘输入片名或网址。"
        static let readingModeOn = "阅读模式"
    }

    enum Chrome {
        static let loading = "正在加载…"
        static let backHint = "B 返回"
        static let clickHint = "A 点击"
        static let downHint = "方向键移光标"
        static let zoom = "缩放"
        static let readingMode = "阅读模式"
        static let recentCount = "最近访问"
        static let noTitle = "网页"
        static let exitHint = "按 B 返回上一页；再按 B 回到首页"
    }

    enum Error {
        static let badURL = "这个地址不能在内置浏览器中打开"
        static let badURLDetail = "只支持 http、https 与 about 页面；外部协议需要改用其他入口。"
        static let unsupportedLink = "不支持在当前页面打开该链接"
        static let unsupportedLinkDetail = "外部应用链接或下载地址不会在影院界面里打开。"
        static let network = "网络不可用，稍后重试"
        static let networkDetail = "请检查局域网或外网连接；NAS 影片不受此影响。"
        static let timeout = "网页加载超时"
        static let timeoutDetail = "页面没有在预期时间内响应，可以按 B 返回或按 A 重试。"
        static let loadFailed = "网页加载失败"
        static let processTerminated = "网页进程被系统回收，正在重新加载"
        static let scriptFailed = "网页脚本执行失败"
        static let emptyPage = "当前没有打开的网页"
    }

    enum DRM {
        static let knownTitle = "该站点使用版权保护（DRM），本机浏览器无法播放"
        static let knownDetail = "内置浏览器不支持 Widevine/PlayReady 视频。可以返回后改用其他片源；这一页的文字内容仍可阅读。"
        static let encryptedTitle = "视频受版权保护，无法在本机播放"
        static let encryptedDetail = "检测到加密媒体。请按 B 返回，换用其他资源站或本地影片。"
        static let mediaTitle = "此网页视频无法播放"
        static let mediaDetail = "视频编码不受支持或受版权保护。请按 B 返回首页，或换一个页面。"
        static let unsupportedLinkTitle = "该链接不能在影院界面打开"
        static let unsupportedLinkDetail = "下载、邮件或应用跳转链接被拦截。请按 B 返回。"
    }

    enum Recents {
        static let fallbackTitle = "未命名页面"
    }

    enum Notice {
        static let slowTitle = "页面加载较慢"
        static let slowDetail = "正在等待网页响应；菜单键 → 浏览器功能 → 刷新 可重试。"
        static let stalledTitle = "页面长时间没有响应"
        static let stalledDetail = "已自动重新加载一次；仍无响应时可按 B 返回或换一个页面。"
        static let recoveredTitle = "页面已自动恢复"
        static let recoveredDetail = "刚才的加载被中断，已重新载入。"
        static let failedTitle = "页面加载失败"
        static let processTitle = "网页进程异常，正在恢复"
        static let processFailedTitle = "网页进程反复异常"
        static let processFailedDetail = "请按 B 返回起始页后重试；多次失败可能是站点或系统内存问题。"
        static let videoPlayback = "已切换视频播放"
    }

    enum Health {
        static let ready = "浏览器就绪"
        static let homeNotLoaded = "首页未开始加载"
        static let engineTornDown = "网页引擎已释放"
        static let lastErrorPrefix = "最近错误："
    }
}
