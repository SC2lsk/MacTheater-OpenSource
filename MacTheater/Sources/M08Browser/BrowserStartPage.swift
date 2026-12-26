// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserStartPage.swift · 责任: 内建大字号首页（搜索框 + 最近访问）

import Foundation

/// 内建首页生成器。首页完全内联，不发网络请求，不读写 WebKit 持久化存储。
enum BrowserStartPage {
    /// 生成内建首页 HTML。
    ///
    /// - Parameters:
    ///   - recents: 最近访问记录，最多展示前 8 条。
    ///   - searchTemplate: 含 `{query}` 的搜索地址模板。
    /// - Returns: 完整 HTML 文本。
    /// - Throws: 无。
    /// - Note: 所有记录文本做 HTML 转义；模板做 JS 字面量转义，禁止把网页数据拼进可执行代码。
    static func html(recents: [MTBrowserVisit], searchTemplate: String) -> String {
        let sites = [("哔哩哔哩", "https://www.bilibili.com/"), ("央视网", "https://www.cctv.com/"),
                     ("腾讯视频", "https://v.qq.com/"), ("优酷", "https://www.youku.com/")]
        let shortcuts = sites.map { "<a href=\"\($0.1)\" rel=\"noreferrer\">\($0.0)</a>" }.joined()
        let rows = recents.prefix(8).map { visit -> String in
            let title = escapeText(visit.title)
            let host = escapeText(URL(string: visit.url)?.host ?? visit.url)
            let url = escapeAttribute(visit.url)
            return """
            <button class="recent" type="button" data-url="\(url)">
              <span class="recent-title">\(title)</span>
              <span class="recent-host">\(host)</span>
            </button>
            """
        }.joined(separator: "\n")
        let recentsSection = recents.isEmpty
            ? "<p class=\"empty\">\(escapeText(BrowserStrings.StartPage.recentsEmpty))</p>"
            : "<h2 class=\"section\">\(escapeText(BrowserStrings.StartPage.recentsTitle))</h2>\n\(rows)"
        return """
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <title>\(escapeText(BrowserStrings.StartPage.title))</title>
        <style>
          :root { color-scheme: dark; }
          * { box-sizing: border-box; }
          body {
            margin: 0; padding: 6vh 6vw max(8rem, 6vh); background: #0b0b0d; color: #f2f2f2;
            font-family: -apple-system, "PingFang SC", "Helvetica Neue", sans-serif;
            font-size: 28px; line-height: 1.6;
          }
          h1 { margin: 0 0 4vh; font-size: 56px; letter-spacing: 2px; color: #ffb454; }
          .hint { margin: 0 0 3vh; font-size: 26px; color: #b9b9c0; }
          .search-row { display: flex; gap: 18px; align-items: center; }
          #mt-search {
            flex: 1; min-height: 96px; padding: 0 28px; border-radius: 18px;
            border: 3px solid #6b6b76; background: #16161b; color: #f7f7fa;
            font-size: 36px; outline: none;
          }
          #mt-search:focus { border-color: #ffb454; box-shadow: 0 0 0 6px rgba(255,180,84,0.25); }
          nav { display:grid;grid-template-columns:repeat(auto-fit,minmax(min(195px,100%),1fr));gap:12px;margin:12px 0 24px; }
          nav a { display:grid;place-items:center;min-height:72px;border:2px solid #676779;border-radius:12px;background:#22232e;color:white;font-size:30px;text-decoration:none; }
          nav a:focus, nav a:hover { outline:3px solid #ffb454; }
          h2.section { margin: 0 0 2vh; font-size: 34px; color: #d7d7de; }
          .recent {
            display: flex; flex-direction: column; align-items: flex-start; gap: 6px;
            width: 100%; margin: 0 0 18px; padding: 22px 26px; text-align: left;
            border: 3px solid #2f2f38; border-radius: 16px; background: #16161b; color: #f2f2f2;
            font-size: 30px;
          }
          .recent:hover, .recent:focus { border-color: #ffb454; background: #1e1e25; outline: none; }
          .recent-title { font-weight: 600; }
          .recent-host { font-size: 22px; color: #9a9aa4; }
          .empty { font-size: 26px; color: #9a9aa4; max-width: 52rem; }
          .pad-guide { position:fixed; left:clamp(12px,3vw,48px); bottom:clamp(10px,2vh,30px);
            max-width:calc(100% - 2 * clamp(12px,3vw,48px)); padding:8px 14px; border-radius:10px;
            background:#17171e; border:1px solid #525261; font-size:clamp(14px,1.7vw,22px); pointer-events:none; }
          .pad-guide kbd { color:#ffb454; font:inherit; font-weight:700; }
          @media (max-height:480px) { .pad-guide { position:static; margin-top:16px; } }
        </style>
        </head>
        <body>
          <h1>\(escapeText(BrowserStrings.StartPage.title))</h1>
          <p class="hint">\(escapeText(BrowserStrings.StartPage.hint))</p>
          <div class="search-row">
            <input id="mt-search" type="text" inputmode="search" autocomplete="off"
                   spellcheck="false" placeholder="\(escapeAttribute(BrowserStrings.StartPage.prompt))">
          </div>
          <h2 class="section">常用网站</h2><nav aria-label="常用中文网站">\(shortcuts)</nav>
          \(recentsSection)
          <aside class="pad-guide" aria-label="手柄操作指南"><strong>手柄操作：</strong>
            <kbd>方向键</kbd> 焦点跳转 · <kbd>左摇杆</kbd> 移动光标 · <kbd>A</kbd> 点击 ·
            <kbd>LT / RT</kbd> 翻页 · <kbd>X / Y</kbd> 缩放 ·
            <kbd>Start</kbd> 播放/暂停 · <kbd>R3</kbd> 视频全屏 · <kbd>菜单键</kbd> 快捷设置 · <kbd>B</kbd> 返回
          </aside>
          <script>
          (function () {
            var template = \(BrowserScripts.jsString(searchTemplate));
            var input = document.getElementById("mt-search");
            function looksLikeHost(value) {
              if (value.indexOf(" ") >= 0) { return false; }
              var dot = value.indexOf(".");
              if (dot <= 0 || value.charAt(value.length - 1) === ".") { return false; }
              return value.slice(dot + 1).length >= 2;
            }
            function go(raw) {
              var value = String(raw || "").trim();
              if (!value) { return; }
              if (/^https?:\\/\\//i.test(value)) { window.location.href = value; return; }
              if (looksLikeHost(value)) { window.location.href = "https://" + value; return; }
              var target = template.indexOf("{query}") >= 0
                ? template.replace("{query}", encodeURIComponent(value))
                : template + encodeURIComponent(value);
              window.location.href = target;
            }
            if (input) {
              input.addEventListener("keydown", function (event) {
                if (event.key === "Enter") {
                  event.preventDefault();
                  go(input.value);
                }
              });
            }
            var entries = document.querySelectorAll(".recent");
            for (var i = 0; i < entries.length; i += 1) {
              entries[i].addEventListener("click", function (event) {
                var target = event.currentTarget;
                if (target && target.dataset && target.dataset.url) { window.location.href = target.dataset.url; }
              });
            }
          })();
          </script>
        </body>
        </html>
        """
    }

    /// HTML 文本节点转义。
    ///
    /// - Parameter value: 原始文本。
    /// - Returns: 转义后的文本。
    /// - Throws: 无。
    /// - Note: 纯计算。
    static func escapeText(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    /// HTML 属性值转义。
    ///
    /// - Parameter value: 原始文本。
    /// - Returns: 属性内安全的文本。
    /// - Throws: 无。
    /// - Note: 纯计算；属性值一律用双引号包裹，因此只需文本级转义。
    static func escapeAttribute(_ value: String) -> String {
        escapeText(value)
    }
}
