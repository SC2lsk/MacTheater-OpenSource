// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M08 · 文件: BrowserScripts.swift · 责任: 注入网页的只读监听脚本与交互脚本构造

import Foundation

/// 网页脚本构造。所有脚本一次性执行，不安装轮询计时器。
enum BrowserScripts {
    /// 网页 → 原生脚本桥名，与 `WKUserContentController` 注册名一致。
    static let bridgeName = "m08Bridge"

    /// 把 Swift 字符串编码为可嵌入 JS 的字面量。
    ///
    /// - Parameter value: 原始文本。
    /// - Returns: 带引号的 JS 字符串字面量。
    /// - Throws: 无。
    /// - Note: 用 JSON 编码，正确处理引号、反斜杠与 `<`；失败时返回 `""`。
    static func jsString(_ value: String) -> String {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return text
            .replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e")
            .replacingOccurrences(of: "&", with: "\\u0026")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    /// 让网页里的 video/audio 使用影院同一套输出音量。
    ///
    /// 硬件音量设备上传入 1（系统音量已经统一衰减，网页不再打第二层折扣），
    /// 没有硬件音量时传入影院记住的 0…1。0 为真静音。
    /// 子框架只接受父框架转发的同一数值，页面自己的音量滑块不会变成另一套档位。
    static let outputGain = """
    (function () {
      if (window.__mtGainInstalled) { return; }
      window.__mtGainInstalled = true;
      var target = null;
      var holdMute = false;
      function isMedia(el) {
        return !!el && (el.tagName === "VIDEO" || el.tagName === "AUDIO");
      }
      function apply(el, leavingMute) {
        if (target === null || !isMedia(el)) { return; }
        try {
          if (target === 0) {
            if (el.volume !== 0) { el.volume = 0; }
            if (!el.muted) { el.muted = true; }
            return;
          }
          if (Math.abs(el.volume - target) > 0.015) { el.volume = target; }
          if (leavingMute && el.muted) { el.muted = false; }
        } catch (error) {}
      }
      function scan(root, leavingMute) {
        if (!root || !root.querySelectorAll) { return; }
        var nodes = root.querySelectorAll("video,audio");
        for (var i = 0; i < nodes.length; i++) { apply(nodes[i], leavingMute); }
      }
      function broadcast(level) {
        var frames = document.querySelectorAll("iframe,frame");
        for (var i = 0; i < frames.length; i++) {
          try { frames[i].contentWindow.postMessage({ type: "mt-output-gain", level: level }, "*"); } catch (error) {}
        }
      }
      window.__mtSetOutputGain = function (level) {
        if (typeof level !== "number" || !isFinite(level)) { return; }
        var next = Math.min(1, Math.max(0, level));
        var leavingMute = holdMute && next > 0;
        holdMute = next === 0;
        target = next;
        scan(document, leavingMute);
        broadcast(next);
      };
      document.addEventListener("play", function (event) { apply(event.target, false); }, true);
      document.addEventListener("playing", function (event) { apply(event.target, false); }, true);
      document.addEventListener("volumechange", function (event) { apply(event.target, false); }, true);
      document.addEventListener("loadedmetadata", function (event) { apply(event.target, false); }, true);
      if (window.top !== window) {
        window.addEventListener("message", function (event) {
          if (event.source !== window.parent) { return; }
          var data = event.data;
          if (!data || data.type !== "mt-output-gain" || typeof data.level !== "number") { return; }
          window.__mtSetOutputGain(data.level);
        });
      }
      var root = document.documentElement || document;
      if (typeof MutationObserver === "function" && root) {
        new MutationObserver(function (records) {
          for (var i = 0; i < records.length; i++) {
            var nodes = records[i].addedNodes;
            if (!nodes) { continue; }
            for (var j = 0; j < nodes.length; j++) {
              apply(nodes[j], false);
              scan(nodes[j], false);
            }
          }
        }).observe(root, { childList: true, subtree: true });
      }
    })();
    """

    /// 页面事件监听脚本，在文档开始时注入。
    ///
    /// - Returns: 监听 encrypted/fullscreen/焦点/媒体错误的 JS 源码。
    /// - Throws: 无。
    /// - Note: 只监听，不修改页面元素；所有上报经 `m08Bridge` 单向上行。
    static var listener: String {
        """
        (function () {
          if (window.__mtListenerInstalled) { return; }
          window.__mtListenerInstalled = true;
          var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(bridgeName);
          function send(payload) {
            if (!bridge) { return; }
            try { bridge.postMessage(JSON.stringify(payload)); } catch (error) { }
          }
          // WebKit owns physical clicks, selection, paste and IME. Only record the exact link
          // of a genuine activation so target=_blank can be opened in the existing web view.
          document.addEventListener('click', event => {
            if (!event.isTrusted || event.button !== 0 || window !== top) return;
            const a=event.composedPath().find(n=>n?.matches?.('a[href],area[href]'));
            // A literal '#' is a placeholder used by script-driven cards, not a
            // destination. Only treat it as a button when it resolves to this page
            // (a <base> can make even '#' point to a different document).
            let href = '';
            if (a) {
              try { href = new URL(a.getAttribute('href'), a.baseURI).href; }
              catch (_) { return; } // An invalid link is not a script-card grant.
            }
            const placeholder = a?.getAttribute('href')?.trim() === '#' &&
              typeof href === 'string' && href === location.href.split('#')[0] + '#';
            const source = location.href;
            const notify = (value, canceledPlaceholder = false) => send({type:'native-link',href:value,documentURL:source,
              canceledPlaceholder:canceledPlaceholder ? '1' : '0'});
            if (placeholder) {
              // Inspect the final cancellation state after page listeners have run,
              // even when a handler stops propagation. Plain anchors stay URL-bound.
              setTimeout(() => notify(href, event.defaultPrevented), 0);
            } else { notify(href); }
          }, true);
          function describe(element) {
            if (!element || !element.tagName) { return { tag: "", inputType: "", label: "" }; }
            var tag = String(element.tagName).toLowerCase();
            var type = element.getAttribute ? String(element.getAttribute("type") || "").toLowerCase() : "";
            var label = "";
            if (element.getAttribute) {
              label = String(element.getAttribute("aria-label") || element.getAttribute("placeholder") || element.getAttribute("name") || "");
            }
            if (label.length > 60) { label = label.slice(0, 60); }
            return { tag: tag, inputType: type, label: label };
          }
          function isTextEntry(info) {
            if (info.tag === "textarea" || info.tag === "select") { return true; }
            if (info.tag === "input") {
              return ["", "text", "search", "url", "email", "number", "tel", "password"].indexOf(info.inputType) >= 0;
            }
            return false;
          }
          for (const type of ['playing','pause','ended','emptied']) document.addEventListener(type, event => {
            if (event.target instanceof HTMLMediaElement) send({type:'media-activity'});
          }, true);
          document.addEventListener("encrypted", function () {
            send({ type: "drm", reason: "encrypted-media" });
          }, true);
          document.addEventListener("fullscreenchange", function () {
            // The page-world fullscreen guard only overrides Document.fullscreenElement in the
            // page world. This listener runs in WKContentWorld.listenerWorld, where the native
            // (still-null) getter is visible. Read the DOM marker instead; attributes are shared
            // across content worlds. Otherwise a real click on B 站「全屏/网页全屏」would expand
            // the player but BrowserCore would never hear that controller fullscreen started.
            var root = document.documentElement;
            var expanded = !!root && (root.hasAttribute("data-mt-player-expanded")
              || root.hasAttribute("data-mt-generic-fullscreen-active"));
            send({ type: "fullscreen", active: !!document.fullscreenElement || expanded });
          }, true);
          document.addEventListener("focusin", function (event) {
            var target = event.composedPath()[0] || event.target;
            var info = describe(target);
            send({ type: "focus", active: target.isContentEditable === true || isTextEntry(info), tag: info.tag, inputType: info.inputType, label: info.label });
          }, true);
          document.addEventListener("focusout", function () {
            send({ type: "focus", active: false, tag: "", inputType: "", label: "" });
          }, true);
          window.addEventListener("error", function (event) {
            var target = event && event.target;
            if (target && target.tagName && ["video","audio"].includes(String(target.tagName).toLowerCase()) && target.isConnected) {
              if (target.error?.code === 4) send({ type: "media-error", code: "NotSupportedError" });
              return;
            }
            // 只上报“发生了 JS 错误”的事实，不携带脚本内容/堆栈/页面数据。
            send({ type: "js-error", reason: "error" });
          }, true);
          window.addEventListener("unhandledrejection", function () {
            send({ type: "js-error", reason: "rejection" });
          }, true);
          var originalPlay = HTMLMediaElement.prototype.play;
          if (originalPlay && !originalPlay.__mtPatched) {
            HTMLMediaElement.prototype.play = function () {
              var element = this, source = this.currentSrc;
              var result = originalPlay.apply(this, arguments);
              if (result && typeof result.catch === "function") {
                result.catch(function (error) {
                  var name = error && error.name ? String(error.name) : "media-error";
                  if (name === "NotSupportedError" && element.isConnected && element.currentSrc === source)
                    send({ type: "media-error", code: name });
                });
              }
              return result;
            };
            HTMLMediaElement.prototype.play.__mtPatched = true;
          }
        })();
        """
    }

    /// 阅读模式样式表：加大字号与行高、限宽、提高对比度。
    ///
    /// - Note: 注入 CSS 的近似实现；不重排页面 DOM，复杂站点可能效果有限。
    static let readingModeCSS = """
    html { font-size: 150% !important; }
    body { background: #0b0b0d !important; color: #f2f2f2 !important; font-size: 22px !important; line-height: 1.7 !important; }
    p, li, dd, dt, td, th, blockquote { font-size: 1.05em !important; line-height: 1.8 !important; }
    h1, h2, h3, h4 { line-height: 1.35 !important; }
    a { color: #ffb454 !important; }
    main, article, [role="main"], #content, .content, .article, .post {
      max-width: 72rem !important; margin-left: auto !important; margin-right: auto !important;
    }
    img, video, picture { max-width: 100% !important; height: auto !important; }
    """

    /// 开关阅读模式的脚本。
    ///
    /// - Parameter enabled: `true` 注入样式，`false` 移除。
    /// - Returns: 幂等的 JS 源码。
    /// - Throws: 无。
    /// - Note: 以固定 id 去重，多次切换不会叠加样式。
    static func readingMode(_ enabled: Bool) -> String {
        """
        (function (enabled, css) {
          var id = "mt-reading-mode";
          var existing = document.getElementById(id);
          if (!enabled) {
            if (existing && existing.parentNode) { existing.parentNode.removeChild(existing); }
            return "off";
          }
          if (existing) { return "on"; }
          var style = document.createElement("style");
          style.id = id;
          style.textContent = css;
          (document.head || document.documentElement).appendChild(style);
          return "on";
        })(\(enabled ? "true" : "false"), \(jsString(readingModeCSS)));
        """
    }

    // Identifies the native click script so WK can evaluate it with unmodified DOM prototypes.
    static let clickPrefix = "/* MacTheater controller click */\n"

    // Marks the explicit confirm click among the scripts sharing `clickPrefix` (hover and
    // fullscreen probes are not clicks). A page-requested new window is only converted to an
    // in-place navigation when it follows this marker, i.e. inside a user confirm.
    static let controllerClickMarker = "/* MacTheater controller confirm */\n"
    static let controllerClickPrefix = clickPrefix + controllerClickMarker

    /// Reveal Bilibili controls under the virtual pointer. In production WebKit owns motion events.
    static func controllerHover(at point: CGPoint?, dispatchEvents: Bool = true,
                                forceControllerStrip: Bool = true) -> String {
        let coordinates = point.map { "\(number($0.x)), \(number($0.y))" } ?? "null, null"
        return clickPrefix + """
        ((x, y, dispatchEvents, forceControllerStrip) => {
          const hit = x === null ? null : document.elementFromPoint(x, y);
          if (dispatchEvents) {
            const old = window.__mtHoverTarget;
            const emit = (node, name, related, bubbles) => {
              if (!node?.isConnected) return;
              const opts = {clientX:x ?? 0, clientY:y ?? 0, bubbles, composed:true, relatedTarget:related, buttons:0};
              node.dispatchEvent(name.startsWith('pointer') ? new PointerEvent(name, {...opts, pointerId:1, pointerType:'mouse', isPrimary:true}) : new MouseEvent(name, opts));
            };
            const chain = node => { const path = []; while (node) { path.push(node); node = node.parentElement; } return path; };
            if (old !== hit) {
              const before = chain(old), after = chain(hit);
              for (const type of ['pointerout', 'mouseout']) emit(old, type, hit, true);
              for (const node of before.filter(node => !after.includes(node)))
                for (const type of ['pointerleave', 'mouseleave']) emit(node, type, hit, false);
              for (const type of ['pointerover', 'mouseover']) emit(hit, type, old, true);
              for (const node of after.filter(node => !before.includes(node)).reverse())
                for (const type of ['pointerenter', 'mouseenter']) emit(node, type, old, false);
              window.__mtHoverTarget = hit;
            }
            for (const type of ['pointermove', 'mousemove']) emit(hit, type, null, true);
          }
          if (['www.bilibili.com','bilibili.com','player.bilibili.com'].includes(location.hostname)) {
            const player = hit?.closest('.bpx-player-container, .bilibili-player-area');
            if (forceControllerStrip) {
              const previous = window.__mtHoverPlayer;
              if (player !== previous) {
                previous?.removeAttribute('data-mt-controller-hover');
                player?.setAttribute('data-mt-controller-hover', '');
                window.__mtHoverPlayer = player;
              }
              if (player && !window.__mtHoverStyle?.isConnected) {
                const style = document.createElement('style');
                style.textContent = '[data-mt-controller-hover] :is(.bpx-player-control-wrap,.bpx-player-control-bottom,.bilibili-player-video-control-wrap){opacity:1!important;visibility:visible!important;pointer-events:auto!important;transform:none!important}';
                (document.head || document.documentElement).append(style);
                window.__mtHoverStyle = style;
              }
            } else if (window.__mtHoverPlayer) {
              window.__mtHoverPlayer.removeAttribute('data-mt-controller-hover');
              window.__mtHoverPlayer = null;
            }
          }
          return 'hover-updated';
        })(\(coordinates), \(dispatchEvents ? "true" : "false"), \(forceControllerStrip ? "true" : "false"))
        """
    }

    /// Release the Bilibili control strip without sending any pointer/leave event.
    ///
    /// The virtual ring can auto-hide while the page keeps its hover state (1006.27: no synthetic
    /// `mouseleave`, so B站 hover popups stay open). The forced-visible strip must not survive that
    /// hide, otherwise B站 hides its progress bar but MacTheater keeps the bottom bar (elapsed time)
    /// visible forever. Clearing the attribute returns control of the bar to the page; the next
    /// real hover re-adds it when the ring is visible again.
    static let releaseControllerStrip = clickPrefix + """
    (() => {
      const previous = window.__mtHoverPlayer;
      previous?.removeAttribute('data-mt-controller-hover');
      window.__mtHoverPlayer = null;
      document.querySelectorAll('[data-mt-controller-hover]').forEach(el => el.removeAttribute('data-mt-controller-hover'));
      return 'released';
    })()
    """

    /// In-page player CSS. Keeps the video composited inside the page.
    ///
    /// System element fullscreen in this WebKit builds a black fullscreen space for B站:
    /// the player calls `requestFullscreen()` on a container, and the video layer does not
    /// move into that space. Hiding every other node with `visibility:hidden` also blacks the
    /// video when an ancestor is hidden, because a hidden ancestor suppresses the video layer
    /// even if a descendant later says `visible`. Descendants of the expanded player are forced
    /// visible, and the video box is stretched to the player.
    static let playerFullscreenCSS = """
        html[data-mt-player-expanded],html[data-mt-player-expanded] body{overflow:hidden!important}
        html[data-mt-player-expanded] body :not([data-mt-player-fullscreen], [data-mt-player-fullscreen] *, :has([data-mt-player-fullscreen])){visibility:hidden!important;pointer-events:none!important}
        [data-mt-player-fullscreen]{position:fixed!important;inset:0!important;width:100vw!important;height:100vh!important;max-width:none!important;max-height:none!important;margin:0!important;z-index:2147483646!important;background:#000!important}
        [data-mt-player-fullscreen],[data-mt-player-fullscreen] *{visibility:visible!important}
        [data-mt-player-fullscreen] :is(.bpx-player-video-area,.bpx-player-video-wrap,.bpx-player-primary-area,.bilibili-player-video-wrap,.bilibili-player-video){position:absolute!important;inset:0!important;width:100%!important;height:100%!important;max-width:none!important;max-height:none!important;margin:0!important;transform:none!important;opacity:1!important}
        [data-mt-player-fullscreen] video{position:absolute!important;inset:0!important;width:100%!important;height:100%!important;max-width:none!important;max-height:none!important;margin:0!important;transform:none!important;opacity:1!important;object-fit:contain!important}
        [data-mt-player-fullscreen] :is(.bpx-player-sending-area,.bilibili-player-video-sendbar,.bilibili-player-video-sendbox){display:none!important}
        """

    /// Shared by explicit confirmation on the fullscreen button and the browser-only R3 shortcut.
    static let bilibiliFullscreen: String = """
    if (!['www.bilibili.com','bilibili.com','player.bilibili.com'].includes(location.hostname) && !location.hostname.endsWith('.bilibili.com')) return 'other';
    function mtDeepClosest(node, selector) {
      let current = node;
      while (current) {
        if (current.matches?.(selector)) return current;
        const root = current.getRootNode?.();
        current = current.parentElement || (root instanceof ShadowRoot ? root.host : null);
      }
      return null;
    }
    if (shortcut && (document.activeElement?.matches('input,textarea,select') || document.activeElement?.isContentEditable)) return 'other';
    const playerSelector = '.bpx-player-container, .bilibili-player-area, #bilibili-player, #playerWrap';
    let player;
    if (shortcut) {
      function visibleArea(el) {
        if (!el.checkVisibility({checkOpacity:true, checkVisibilityCSS:true})) return 0;
        const r = el.getBoundingClientRect();
        return Math.max(0, Math.min(r.right, innerWidth) - Math.max(r.left, 0)) *
               Math.max(0, Math.min(r.bottom, innerHeight) - Math.max(r.top, 0));
      }
      let bestArea = 0;
      for (const video of document.querySelectorAll('video')) {
        const owner = mtDeepClosest(video, playerSelector), area = visibleArea(video);
        if (owner && area > bestArea) { player = owner; bestArea = area; }
      }
    } else {
      const hit = document.elementFromPoint(x, y);
      if (!mtDeepClosest(hit, '.bpx-player-ctrl-full, .bilibili-player-video-btn-fullscreen, .bpx-player-ctrl-web, .bilibili-player-video-btn-web-fullscreen')) return 'other';
      player = mtDeepClosest(hit, playerSelector);
    }
    if (!player) return 'other';
    if (!player.querySelector('video')) {
      const video = document.querySelector('video');
      const owner = video && mtDeepClosest(video, playerSelector);
      if (owner) player = owner;
    }
    if (!document.getElementById('mt-player-fullscreen-style')) {
      const style = document.createElement('style');
      style.id = 'mt-player-fullscreen-style';
      style.textContent = \(jsString(playerFullscreenCSS));
      (document.head || document.documentElement).append(style);
    }
    player.setAttribute('data-mt-player-fullscreen', '');
    player.classList.add('bpx-state-fullscreen');
    document.documentElement.setAttribute('data-mt-player-expanded', '');
    window.__mtFsEl = player;
    return 'fullscreen';
    """

    /// Page-world hook installed at document start on B站.
    ///
    /// A trusted click that still reaches the fullscreen control calls `requestFullscreen()`.
    /// WebKit then opens a system fullscreen space that stays black and draws 「轻点以退出全屏」.
    /// Replace that call with the same in-page player expansion, and report a fullscreen element
    /// so the player lays the video out instead of covering it with its own black standby.
    static let bilibiliFullscreenGuard: String = """
    (() => {
      const host = location.hostname;
      const onBili = host === 'bilibili.com' || host.endsWith('.bilibili.com');
      if (!onBili || window.__mtBiliFsGuard) return;
      window.__mtBiliFsGuard = true;
      const css = \(jsString(playerFullscreenCSS));
      const playerSelector = '.bpx-player-container, .bilibili-player-area, #bilibili-player, #playerWrap';
      function ensureStyle() {
        if (document.getElementById('mt-player-fullscreen-style')) return;
        const style = document.createElement('style');
        style.id = 'mt-player-fullscreen-style';
        style.textContent = css;
        (document.head || document.documentElement).append(style);
      }
      function playerOf(el) {
        const node = el && el.nodeType === 1 ? el : null;
        if (!node) return null;
        return node.closest?.(playerSelector) || (node.matches?.('video') ? (node.parentElement || node) : null);
      }
      function expand(el) {
        ensureStyle();
        let player = playerOf(el) || document.querySelector(playerSelector);
        if (player && !player.querySelector('video')) {
          const video = document.querySelector('video');
          const owner = video?.closest?.(playerSelector);
          if (owner) player = owner;
        }
        if (!player) return false;
        player.setAttribute('data-mt-player-fullscreen', '');
        player.classList.add('bpx-state-fullscreen');
        document.documentElement.setAttribute('data-mt-player-expanded', '');
        window.__mtFsEl = player;
        const video = player.querySelector('video');
        if (video && !video.paused) {
          const pending = video.play();
          if (pending && typeof pending.catch === 'function') pending.catch(() => {});
        }
        document.dispatchEvent(new Event('fullscreenchange'));
        try { window.dispatchEvent(new Event('resize')); } catch (error) {}
        return true;
      }
      function collapse() {
        document.querySelectorAll('[data-mt-player-fullscreen]').forEach(node => {
          node.removeAttribute('data-mt-player-fullscreen');
          node.classList.remove('bpx-state-fullscreen');
        });
        document.documentElement.removeAttribute('data-mt-player-expanded');
        window.__mtFsEl = null;
        document.dispatchEvent(new Event('fullscreenchange'));
      }
      // Bilibili 的「网页全屏」是站点自己的能力，不走 requestFullscreen()。真实鼠标或
      // 辅助功能点击不会经过 BrowserCore 的 fullscreenControl 分支，于是页面只换了站点
      // 自己的网页全屏样式，外壳顶栏和底部按键条仍在、视频比例也被剩余视口压扁。
      // 在文档捕获阶段先接住这类点击，用同一套页内控制器全屏展开并通知 BrowserCore。
      function webFullscreenControlOf(event) {
        const path = event.composedPath ? event.composedPath() : [event.target];
        for (const node of path) {
          if (!node || !node.matches) continue;
          if (node.matches('.bpx-player-ctrl-web, .bilibili-player-video-btn-web-fullscreen')) return node;
          if (node.matches('button,[role="button"],a,[aria-label],[title]')) {
            const label = String(node.getAttribute('aria-label') || node.getAttribute('title')
              || node.textContent || '').replace(/\\s+/g, ' ').trim();
            if (label === '网页全屏' || label.toLowerCase() === 'web fullscreen') return node;
          }
        }
        return null;
      }
      document.addEventListener('click', function (event) {
        if (window.__mtFsEl) return;
        const control = webFullscreenControlOf(event);
        if (!control) return;
        let player = null;
        const path = event.composedPath ? event.composedPath() : [control];
        for (const node of path) {
          if (node && node.matches && node.matches(playerSelector)) { player = node; break; }
        }
        if (!player) player = playerOf(control) || document.querySelector(playerSelector);
        if (!player) return;
        event.preventDefault();
        event.stopImmediatePropagation();
        expand(player);
      }, true);
      try {
        const desc = Object.getOwnPropertyDescriptor(Document.prototype, 'fullscreenElement');
        if (desc && desc.get && desc.configurable) {
          const nativeGet = desc.get;
          Object.defineProperty(Document.prototype, 'fullscreenElement', {
            configurable: true,
            enumerable: desc.enumerable,
            get() { return window.__mtFsEl || nativeGet.call(this); }
          });
        }
      } catch (error) {}
      // WKWebEngine 关闭了原生元素全屏（它在本机 WebKit 会打开黑屏系统全屏），所以
      // document.fullscreenEnabled 不存在；B 站据此隐藏最右侧的「进入全屏」按钮。
      // 这里在页面世界声明该能力已启用（requestFullscreen 已被替换为页内展开），让按钮
      // 重新出现；点击后仍走同一个 expand() → fullscreenchange → 控制器全屏。
      try {
        Object.defineProperty(Document.prototype, 'fullscreenEnabled', {
          configurable: true, enumerable: true, get() { return true; }
        });
        Object.defineProperty(Document.prototype, 'webkitFullscreenEnabled', {
          configurable: true, enumerable: true, get() { return true; }
        });
        Object.defineProperty(Document.prototype, 'webkitFullscreenElement', {
          configurable: true, enumerable: true, get() { return window.__mtFsEl || null; }
        });
      } catch (error) {}
      function hook(object, name, replacement) {
        if (!object) return;
        try {
          const desc = Object.getOwnPropertyDescriptor(object, name);
          if (desc && desc.configurable === false && !desc.writable) return;
          Object.defineProperty(object, name, { configurable: true, writable: true, value: replacement });
        } catch (error) {
          try { object[name] = replacement; } catch (ignored) {}
        }
      }
      function blockFullscreen(element) {
        if (!element || element.__mtFsHooked) return;
        element.__mtFsHooked = true;
        hook(element, 'requestFullscreen', function () { expand(this); return Promise.resolve(); });
        hook(element, 'webkitRequestFullscreen', function () { expand(this); });
        hook(element, 'webkitRequestFullScreen', function () { expand(this); });
        if (element.tagName === 'VIDEO') {
          hook(element, 'webkitEnterFullscreen', function () { expand(this); });
          hook(element, 'webkitSetPresentationMode', function (mode) {
            if (mode === 'fullscreen') { expand(this); return; }
          });
        }
      }
      const proto = Element.prototype;
      hook(proto, 'requestFullscreen', function () { expand(this); return Promise.resolve(); });
      hook(proto, 'webkitRequestFullscreen', function () { expand(this); });
      hook(proto, 'webkitRequestFullScreen', function () { expand(this); });
      const videoProto = window.HTMLVideoElement && HTMLVideoElement.prototype;
      hook(videoProto, 'webkitEnterFullscreen', function () { expand(this); });
      hook(videoProto, 'webkitSetPresentationMode', function (mode) {
        if (mode === 'fullscreen') { expand(this); return; }
      });
      try {
        Object.defineProperty(videoProto, 'webkitSupportsFullscreen', { configurable: true, get() { return false; } });
      } catch (error) {}
      document.querySelectorAll('video, .bpx-player-container, .bilibili-player-area, #bilibili-player, #playerWrap').forEach(blockFullscreen);
      const created = Document.prototype.createElement;
      if (typeof created === 'function') {
        hook(Document.prototype, 'createElement', function () {
          const element = created.apply(this, arguments);
          if (element && /^(VIDEO|DIV)$/.test(element.tagName)) blockFullscreen(element);
          return element;
        });
      }
      try {
        const observer = new MutationObserver(records => {
          for (const record of records) {
            record.addedNodes.forEach(node => {
              if (node.nodeType !== 1) return;
              blockFullscreen(node);
              node.querySelectorAll?.('video, .bpx-player-container, .bilibili-player-area, #bilibili-player, #playerWrap').forEach(blockFullscreen);
            });
          }
        });
        observer.observe(document.documentElement, { childList: true, subtree: true });
      } catch (error) {}
      const nativeExit = Document.prototype.exitFullscreen;
      if (typeof nativeExit === 'function') {
        Document.prototype.exitFullscreen = function () {
          if (window.__mtFsEl && !window.__mtFsIgnoreExit) { collapse(); return Promise.resolve(); }
          return nativeExit.apply(this, arguments);
        };
      } else {
        Document.prototype.exitFullscreen = function () {
          if (window.__mtFsEl) { collapse(); }
          return Promise.resolve();
        };
      }
      const nativeWebkitExit = Document.prototype.webkitExitFullscreen;
      if (typeof nativeWebkitExit === 'function') {
        Document.prototype.webkitExitFullscreen = function () {
          if (window.__mtFsEl && !window.__mtFsIgnoreExit) { collapse(); return; }
          return nativeWebkitExit.apply(this, arguments);
        };
      } else {
        Document.prototype.webkitExitFullscreen = function () {
          if (window.__mtFsEl) { collapse(); }
        };
      }
    })();
    """

    /// Fullscreen controls must not receive a trusted click: that enters system fullscreen.
    static func fullscreenControl(at point: CGPoint) -> String {
        clickPrefix + """
        (() => {
          const x = \(number(point.x)), y = \(number(point.y));
          let hit = document.elementFromPoint(x, y);
          for (let guard = 0; hit?.shadowRoot && guard < 8; guard++) {
            const inner = hit.shadowRoot.elementFromPoint(x, y);
            if (!inner || inner === hit) break;
            hit = inner;
          }
          function deepClosest(node, selector) {
            let current = node;
            while (current) {
              if (current.matches?.(selector)) return current;
              const root = current.getRootNode?.();
              current = current.parentElement || (root instanceof ShadowRoot ? root.host : null);
            }
            return null;
          }
          const host = location.hostname;
          const onBili = host === 'bilibili.com' || host.endsWith('.bilibili.com');
          const explicit = deepClosest(hit, '.bpx-player-ctrl-full, .bilibili-player-video-btn-fullscreen, .bpx-player-ctrl-web, .bilibili-player-video-btn-web-fullscreen, .bpx-player-ctrl-full-icon, [class*="ctrl-full"], [class*="btn-fullscreen"]');
          if (explicit && onBili) return "native";
          const button = hit?.closest('button, [role="button"], [aria-label], [title]');
          const label = [button?.getAttribute('aria-label'), button?.getAttribute('title'), button?.textContent?.trim()].filter(Boolean);
          return label.some(text => /^(?:(?:enter|exit|toggle)\\s+)?full[ -]?screen$|^(?:进入|退出|切换)?全屏(?:播放)?$|^网页全屏$|^web fullscreen$/i.test(text)) ? "native" : "other";
        })()
        """
    }

    /// 在光标位置点击网页元素的脚本。
    ///
    /// - Parameters:
    ///   - point: 网页视口 CSS 坐标（已除以 pageZoom）。
    ///   - zoomFactor: 当前页面缩放，用于换算辅助说明。
    /// - Returns: 派发鼠标事件序列的 JS 源码。
    /// - Throws: 无。
    /// - Note: 对文本输入元素先 `focus()`；对 `<video>` 切换播放/暂停；不合成用户不可见的点击。
    static func click(at point: CGPoint, zoomFactor: CGFloat) -> String {
        let x = number(point.x)
        let y = number(point.y)
        let zoom = number(zoomFactor)
        return controllerClickPrefix + """
        (function (x, y, zoom) {
          var doc = document;
          var x0 = x, y0 = y;
          var element = hitAt(doc, x, y);
          function descendShadow(hit, px, py) {
            while (hit?.shadowRoot) {
              var inner = hit.shadowRoot.elementFromPoint(px, py);
              if (!inner || inner === hit || !hit.shadowRoot.contains(inner)) break;
              hit = inner;
            }
            return hit;
          }
          function hitAt(documentAtPoint, px, py) {
            return descendShadow(documentAtPoint.elementFromPoint(px, py), px, py);
          }
          function framePoint(frame, documentAtPoint, px, py) {
            var rect = frame.getBoundingClientRect();
            var sx = frame.offsetWidth ? rect.width / frame.offsetWidth : 1;
            var sy = frame.offsetHeight ? rect.height / frame.offsetHeight : 1;
            var style = documentAtPoint.defaultView.getComputedStyle(frame);
            return [(px - rect.left) / sx - frame.clientLeft - (parseFloat(style.paddingLeft) || 0),
                    (py - rect.top) / sy - frame.clientTop - (parseFloat(style.paddingTop) || 0)];
          }
          // The top-level hit is the frame element, not its contents. DOM fallback
          // descends only through accessible documents; cross-origin uses native input.
          var frames = [];
          for (var depth = 0; element && /^(IFRAME|FRAME)$/.test(element.tagName); depth++) {
            if (depth >= 8) return "miss";
            try {
              var child = element.contentDocument;
              if (!child) return "miss";
              var coords = framePoint(element, doc, x, y);
              x = coords[0]; y = coords[1];
              if (x < 0 || y < 0 || x >= child.defaultView.innerWidth || y >= child.defaultView.innerHeight) return "miss";
              frames.push(element);
              doc = child;
              element = hitAt(doc, x, y);
            } catch (_) { return "miss"; }
          }
          if (!element) { return "miss"; }
          var eventWindow = doc.defaultView;
          function releaseHit() {
            try {
              var current = document, px = x0, py = y0;
              for (var frame of frames) {
                if (hitAt(current, px, py) !== frame || !frame.contentDocument) return null;
                var coords = framePoint(frame, current, px, py);
                px = coords[0]; py = coords[1]; current = frame.contentDocument;
              }
              if (current !== doc) return null;
              var node = hitAt(current, px, py);
              return node?.isConnected ? {node, x:px, y:py} : null;
            } catch (_) { return null; }
          }
          var focusable = element.closest ? element.closest('input, textarea, select, [contenteditable="true"], [contenteditable=""]') : null;
          if (focusable && focusable.focus) {
            try { focusable.focus(); } catch (error) { }
          }
          var tag = element.tagName ? String(element.tagName).toLowerCase() : "";
          var selectElement = element.closest ? element.closest('select') : null;
          if (selectElement && selectElement.options && selectElement.options.length) {
            try {
              var next = selectElement.selectedIndex + 1;
              if (next >= selectElement.options.length || next < 0) { next = 0; }
              selectElement.selectedIndex = next;
              selectElement.dispatchEvent(new eventWindow.Event("input", { bubbles: true }));
              selectElement.dispatchEvent(new eventWindow.Event("change", { bubbles: true }));
              selectElement.focus();
            } catch (error) { }
            return "select";
          }
          var control = element.closest('a[href], button, input, textarea, select, label, summary');
          var link = control && control.matches('a[href]') ? control : null;
          if (tag === "video" && !link) {
            var video = element;
            try {
              if (video.paused) {
                var playing = video.play();
                if (playing && typeof playing.catch === "function") { playing.catch(function () { }); }
              } else {
                video.pause();
              }
            } catch (error) { }
            return "video";
          }
          var options = {
            bubbles: true, cancelable: true, composed: true, view: eventWindow,
            clientX: x, clientY: y, button: 0, buttons: 1, detail: 1
          };
          function mouse(target, type) {
            try { target.dispatchEvent(new eventWindow.MouseEvent(type, options)); } catch (error) { }
          }
          function pointer(target, type) {
            try {
              return target.dispatchEvent(new eventWindow.PointerEvent(type, Object.assign({}, options, {
                pointerId: 1, pointerType: "mouse", isPrimary: true
              })));
            } catch (error) { return true; }
          }
          if (pointer(element, "pointerdown")) mouse(element, "mousedown");
          var release = releaseHit();
          if (!release) return "miss";
          options.buttons = 0;
          options.clientX = release.x;
          options.clientY = release.y;
          pointer(release.node, "pointerup");
          mouse(release.node, "mouseup");
          // Page event handlers can move or replace the target between phases. Never
          // activate the old control or the newly uncovered one with the same press.
          if (release.node !== element || releaseHit()?.node !== element) return "miss";

          // One explicit controller click may follow the hit anchor in this tab.
          // Never promote a script-created window or a non-web/download link.
          // Let the document cancel default activation as it could on a real click.
          var originalTarget = link && link.getAttribute("target");
          var base = link && originalTarget === null ? document.querySelector("base[target]") : null;
          var targetName = originalTarget === null && base ? base.getAttribute("target") : originalTarget;
          var inPlace = doc === document && link && link.isConnected && element.closest('a[href], button, input, textarea, select, label, summary') === link
            && /^_blank$/i.test(targetName || "") && !link.hasAttribute("download")
            && link instanceof HTMLAnchorElement && /^https?:$/.test(link.protocol) && !!link.hostname;
          try {
            if (inPlace) { link.setAttribute("target", "_self"); }
            mouse(element, "click");
          } finally {
            if (inPlace && link.getAttribute("target") === "_self") {
              if (originalTarget === null) { link.removeAttribute("target"); }
              else { link.setAttribute("target", originalTarget); }
            }
          }
          return tag || "unknown";
        })(\(x), \(y), \(zoom));
        """
    }

    /// 把文本写入当前网页焦点元素。
    ///
    /// - Parameter text: 屏幕键盘提交的文本。
    /// - Returns: 更新 value 并派发 input/change 事件的 JS 源码。
    /// - Throws: 无。
    /// - Note: 使用原生 value setter，兼容 React 等受控输入；不读取或记录页面内容。
    ///   屏幕键盘的整段提交（含 secure 输入框）走 `mtEditor.finish`，不依赖本脚本；本脚本
    ///   保持既有拒绝边界（password/OTP/cc- 等仍返回 `not-editable`）。手机文本框的密码转发
    ///   由 ``remoteText(_:backspaces:)`` 处理（1.4.0 用户要求，见该函数说明）。
    static func insertText(_ text: String) -> String {
        """
        (function (text) {
          var element = document.activeElement;
          if (!element) { return "none"; }
          var tag = element.tagName ? String(element.tagName).toLowerCase() : "";
          if (tag === "input" && !["text","search","url","email","tel","number"].includes(element.type)) { return "not-editable"; }
          if (element.disabled || element.readOnly || /(password|one-time-code|cc-)/i.test(element.autocomplete || '')) { return "not-editable"; }
          if (tag === "input" || tag === "textarea") {
            var prototype = tag === "textarea" ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
            var descriptor = Object.getOwnPropertyDescriptor(prototype, "value");
            if (descriptor && descriptor.set) { descriptor.set.call(element, text); } else { element.value = text; }
          } else if (element.isContentEditable) {
            element.textContent = text;
          } else {
            return "not-editable";
          }
          try { element.dispatchEvent(new Event("input", { bubbles: true })); } catch (error) { }
          try { element.dispatchEvent(new Event("change", { bubbles: true })); } catch (error) { }
          return element.isContentEditable ? "editable" : tag;
        })(\(jsString(text)));
        """
    }

    /// 手机输入法：在同源 iframe 的当前焦点元素中，从光标/选区插入文本并执行退格。
    /// 与屏幕键盘的整段提交不同，这里保留已有内容，也不提交表单。
    ///
    /// - Note: `input`/`textarea` 用 `setRangeText` 改写值，补发一次 `beforeinput` + `input`；
    ///   `contenteditable` 只调用 `execCommand`，使用浏览器原生事件，不再手工补发（避免每次
    ///   输入收到两套事件）。有选区时只替换/删除选区；无选区时退格 N 才删光标前 N 个字符。
    ///   与真实打字一致，本路径不派发 `change`（提交语义仍由回车/失焦/整段提交负责）。
    /// - 1.4.0：按用户明确要求「密码也能直接走手机文本框」，`input[type=password]` 与
    ///   `autocomplete` 含 `password`（`current-password`/`new-password` 等）现在允许写入/退格，
    ///   行为与普通 `input` 完全一致（光标/选区/事件）。OTP（`one-time-code`）、信用卡（`cc-`）、
    ///   `readonly`/`disabled` 及数字等不在白名单的 type 仍返回 `not-editable`；屏幕键盘的
    ///   secure 提交通道（`mtEditor.finish`/`insertText`）与日志脱敏不变。本函数不读取或记录明文。
    static func remoteText(_ text: String, backspaces: Int) -> String {
        """
        (function (text, backspaces) {
          function activeDocument() {
            var doc = document;
            for (var depth = 0; depth < 8; depth++) {
              var element = doc.activeElement;
              if (!element) { return null; }
              if (element.tagName === "IFRAME" || element.tagName === "FRAME") {
                try { if (!element.contentDocument) { return null; } doc = element.contentDocument; continue; } catch (error) { return null; }
              }
              return { doc: doc, element: element };
            }
            return null;
          }
          var found = activeDocument();
          if (!found) { return "none"; }
          var element = found.element, doc = found.doc;
          var tag = element.tagName ? String(element.tagName).toLowerCase() : "";
          // 1.4.0：允许 autocomplete 含 password（current-password/new-password 等）；仍拒绝
          // OTP（one-time-code）、信用卡（cc-）、readonly/disabled。
          if (element.disabled || element.readOnly || /(one-time-code|cc-)/i.test(element.autocomplete || '')) { return "not-editable"; }
          function inputEvent(type, inputType, data) {
            try { element.dispatchEvent(new InputEvent(type, { bubbles: true, composed: true, inputType: inputType, data: data })); } catch (error) { }
          }
          // 向前数一个用户可见字符（字素簇；退化到码点），避免把代理对/组合字符拆成半个。
          function previousCharacterStart(value, index) {
            if (index <= 0) { return 0; }
            if (typeof Intl !== "undefined" && Intl.Segmenter) {
              try {
                var segments = Array.from(new Intl.Segmenter(undefined, { granularity: "grapheme" }).segment(value.slice(0, index)));
                if (segments.length) { return segments[segments.length - 1].index; }
                return 0;
              } catch (error) { }
            }
            var low = value.charCodeAt(index - 1);
            if (low >= 0xDC00 && low <= 0xDFFF && index >= 2) {
              var high = value.charCodeAt(index - 2);
              if (high >= 0xD800 && high <= 0xDBFF) { return index - 2; }
            }
            return index - 1;
          }
          if (tag === "input" || tag === "textarea") {
            // 1.4.0：password 加入白名单（手机文本框可写密码框）；number 仍在白名单内，但由下面的 selectionStart 检查拒绝。
            if (tag === "input" && !["text","search","url","email","tel","number","password"].includes(element.type)) { return "not-editable"; }
            if (typeof element.selectionStart !== "number") { return "not-editable"; }
            var start = element.selectionStart, end = element.selectionEnd;
            var inputType = text ? "insertText" : "deleteContentBackward";
            if (backspaces > 0 || text) { inputEvent("beforeinput", inputType, text || null); }
            if (backspaces > 0) {
              var from = start, to = end;
              if (start === end) {
                // 无选区：从光标向前数 N 个字符删除。
                var boundary = start;
                for (var i = 0; i < backspaces && boundary > 0; i++) { boundary = previousCharacterStart(element.value, boundary); }
                from = boundary; to = start;
              }
              // 有选区：from/to 就是选区本身，只删选区，不再多删光标前字符。
              element.setRangeText("", from, to, "end");
              start = from; end = from;
            }
            if (text) { element.setRangeText(text, start, end, "end"); }
            if (backspaces > 0 || text) { inputEvent("input", inputType, text || null); }
            return tag;
          }
          if (element.isContentEditable) {
            var selection = doc.getSelection();
            if (!selection || !selection.rangeCount) { return "not-editable"; }
            var range = selection.getRangeAt(0);
            // 下面只调用 execCommand：浏览器会派发可信的原生 beforeinput/input。
            // 再手工 dispatch 一份会让页面每次输入收到两套事件（R2-UI-10）。
            if (backspaces > 0) {
              if (!range.collapsed) {
                // 有选区：只删选区，不再多删光标前字符。
                doc.execCommand("delete", false, null);
              } else if (typeof selection.modify === "function") {
                // 先把光标向前扩展 backspaces 个字符，再一次性删除：删除的字符与连按 N 次
                // 退格一致，但只产生一组原生 beforeinput/input。modify 会在可编辑元素边界停下。
                for (var step = 0; step < backspaces; step++) {
                  var before = selection.getRangeAt(0);
                  var beforeNode = before.startContainer, beforeOffset = before.startOffset;
                  selection.modify("extend", "backward", "character");
                  var after = selection.getRangeAt(0);
                  if (after.startContainer === beforeNode && after.startOffset === beforeOffset) { break; }
                }
                if (!selection.getRangeAt(0).collapsed) { doc.execCommand("delete", false, null); }
              } else {
                for (var count = 0; count < backspaces; count++) { if (!doc.execCommand("delete", false, null)) { break; } }
              }
            }
            if (text) { doc.execCommand("insertText", false, text); }
            return "editable";
          }
          return "not-editable";
        })(\(jsString(text)), \(min(backspaces, 128)));
        """
    }

    /// 手机画布输入兜底前的焦点探测（1.3.8 缺陷一）：当前 `activeElement` 是否为可编辑表单控件。
    ///
    /// - Returns: JS 源码；`"form"` 表示焦点在 `input`/`textarea`/`contenteditable` 上（含同源 iframe、
    ///   shadow DOM，以及无法读取的跨域 iframe 等保守情形），`"none"` 表示焦点在画布/页面本身或没有焦点。
    /// - Throws: 无。
    /// - Note: 只在 `remoteText`/`pressEnter` 返回不可编辑且手机画布输入目标活跃时使用。只有 `"none"`
    ///   才允许改走 `typeText` 按键通道；OTP/cc/`readonly`/`number` 字段返回 `"form"`，沿用既有拒绝边界，
    ///   不因画布兜底被绕过。1.4.0：`password` 字段也返回 `"form"`，但它已由 `remoteText` 直接写入，
    ///   不会进入兜底。只读 DOM，不改页面。
    static var canvasTextFallbackProbe: String {
        """
        (function () {
          var doc = document, element = doc.activeElement;
          for (var depth = 0; depth < 8; depth++) {
            if (!element) { return "none"; }
            var shadow = element.shadowRoot && element.shadowRoot.activeElement;
            if (shadow) { element = shadow; continue; }
            var tag = element.tagName ? String(element.tagName).toLowerCase() : "";
            if (tag === "input" || tag === "textarea" || element.isContentEditable === true) { return "form"; }
            if (tag === "iframe" || tag === "frame") {
              try {
                var child = element.contentDocument;
                if (!child) { return "form"; }
                doc = child; element = doc.activeElement; continue;
              } catch (error) { return "form"; }
            }
            return "none";
          }
          return "form";
        })()
        """
    }

    /// 把文本作为键盘事件送给当前焦点/画布（Unity、WebGL、自定义画布页面的兜底输入）。
    ///
    /// - Parameter text: 屏幕键盘提交的文本。
    /// - Returns: 派发键盘事件或写入可编辑元素的 JS 源码；返回 `"inserted"`、`"typed"` 或 `"none"`。
    /// - Throws: 无。
    /// - Note: 只发送输入，不读取页面内容。WebKit 的 `KeyboardEvent` 构造器接受旧式
    ///   `keyCode`/`charCode`，Unity WebGL 的按键检测与 `Input.inputString` 依赖这两个字段。
    static func typeText(_ text: String) -> String {
        """
        (function (text) {
          var target = document.activeElement || document.body || document.documentElement;
          if (!target) { return "none"; }
          var tag = target.tagName ? String(target.tagName).toLowerCase() : "";
          var editable = (tag === "input" || tag === "textarea") && !target.disabled && !target.readOnly;
          if (tag === "input") {
            var type = String(target.getAttribute("type") || "text").toLowerCase();
            editable = ["", "text", "search", "url", "email", "tel", "number", "password"].indexOf(type) >= 0;
          }
          editable = editable || target.isContentEditable === true;
          if (editable) {
            try {
              if (tag === "input" || tag === "textarea") {
                var proto = tag === "textarea" ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
                var descriptor = Object.getOwnPropertyDescriptor(proto, "value");
                var next = String(target.value || "") + String(text);
                if (descriptor && descriptor.set) { descriptor.set.call(target, next); } else { target.value = next; }
              } else {
                target.textContent = String(target.textContent || "") + String(text);
              }
              target.dispatchEvent(new Event("input", { bubbles: true }));
              target.dispatchEvent(new Event("change", { bubbles: true }));
            } catch (error) { }
            return "inserted";
          }
          function fire(type, character) {
            var single = character.length === 1;
            var code = single ? character.toUpperCase().charCodeAt(0) : 0;
            var key = single ? character : (character === "\n" ? "Enter" : character);
            var options = { bubbles: true, cancelable: true, composed: true, key: key, code: single ? "" : key,
                            keyCode: type === "keyup" ? 0 : code, which: type === "keyup" ? 0 : code,
                            charCode: type === "keypress" ? (single ? character.charCodeAt(0) : 0) : 0 };
            try { target.dispatchEvent(new KeyboardEvent(type, options)); } catch (error) { }
          }
          var characters = Array.from(String(text));
          for (var i = 0; i < characters.length; i += 1) {
            fire("keydown", characters[i]);
            fire("keypress", characters[i]);
            fire("keyup", characters[i]);
          }
          return "typed";
        })(\(jsString(text)));
        """
    }

    /// 键盘能力探针：确认当前页面的焦点元素、隐藏输入框与 KeyboardEvent 旧字段是否可用。
    ///
    /// - Returns: 需要 await 的函数体，返回 JSON 字符串；只读 DOM，不修改页面。
    static var keyboardProbe: String {
        """
        return await (async () => {
          var event = new KeyboardEvent("keypress", { key: "a", keyCode: 97, charCode: 97 });
          var hidden = Array.from(document.querySelectorAll("textarea, input")).filter(function (element) {
            var style = window.getComputedStyle(element);
            return style.opacity === "0" || style.visibility === "hidden" || element.offsetWidth === 0;
          }).map(function (element) { return String(element.tagName).toLowerCase() + "#" + (element.id || ""); });
          return JSON.stringify({
            active: document.activeElement ? String(document.activeElement.tagName).toLowerCase() : "",
            canvas: document.querySelectorAll("canvas").length,
            hiddenInputs: hidden,
            keyboardEventKeyCode: event.keyCode,
            keyboardEventCharCode: event.charCode
          });
        })();
        """
    }

    /// 在当前网页焦点元素上派发回车键事件。
    ///
    /// - Returns: 依次派发 keydown/keypress/keyup 的 JS 源码。
    /// - Throws: 无。
    /// - Note: 不直接提交表单，避免与页面自身的回车处理重复触发导航。
    static var pressEnter: String {
        """
        (function () {
          var doc = document;
          for (var depth = 0; depth < 8; depth++) {
            var element = doc.activeElement;
            if (!element) { return "none"; }
            if (element.tagName === "IFRAME" || element.tagName === "FRAME") {
              try { if (!element.contentDocument) { return "none"; } doc = element.contentDocument; continue; } catch (error) { return "none"; }
            }
            break;
          }
          var tag = element.tagName ? String(element.tagName).toLowerCase() : "";
          var editable = element.isContentEditable || ((tag === "input" || tag === "textarea") && !element.disabled && !element.readOnly);
          if (!editable) { return "not-editable"; }
          var options = { bubbles: true, cancelable: true, key: "Enter", code: "Enter", keyCode: 13, which: 13 };
          ["keydown", "keypress", "keyup"].forEach(function (type) {
            try { element.dispatchEvent(new KeyboardEvent(type, options)); } catch (error) { }
          });
          return "enter";
        })();
        """
    }

    /// 手机触摸板/滚动摇杆按像素滚动网页（1.3.7）。
    ///
    /// - Parameter pixels: 像素增量；正数=向下滚动（内容向上），与画面「手指上滑」和鼠标滚轮 up 一致。
    /// - Returns: `window.scrollBy` 的 JS 源码。
    /// - Note: 使用即时滚动（非 smooth），避免连续滚动调用叠加平滑动画；不改变页面 DOM。
    static func scrollByPixels(_ pixels: CGFloat) -> String {
        "window.scrollBy(0, \(number(pixels)));"
    }

    /// 整页滚动脚本。
    ///
    /// - Parameters:
    ///   - direction: 滚动方向。
    ///   - viewport: 网页视口尺寸，用于按 80% 翻页。
    /// - Returns: `window.scrollBy` 的 JS 源码。
    /// - Throws: 无。
    /// - Note: 平滑滚动，不改变页面 DOM。
    static func scroll(_ direction: MTBrowserDirection, viewport: CGSize) -> String {
        let horizontal = viewport.width * 0.8
        let vertical = viewport.height * 0.8
        let dx: CGFloat
        let dy: CGFloat
        switch direction {
        case .up: dx = 0; dy = -vertical
        case .down: dx = 0; dy = vertical
        case .left: dx = -horizontal; dy = 0
        case .right: dx = horizontal; dy = 0
        }
        return "window.scrollBy({ left: \(number(dx)), top: \(number(dy)), behavior: \"smooth\" });"
    }

    /// 光标贴近边缘时的自动滚动脚本。
    ///
    /// - Parameter direction: 滚动方向。
    /// - Returns: 小步滚动的 JS 源码。
    /// - Throws: 无。
    /// - Note: 每次移动最多触发一次，避免长按方向键时滚飞。
    static func edgeScroll(_ direction: MTBrowserDirection) -> String {
        let step: CGFloat = 64
        switch direction {
        case .up: return "window.scrollBy({ left: 0, top: \(-step) });"
        case .down: return "window.scrollBy({ left: 0, top: \(step) });"
        case .left: return "window.scrollBy({ left: \(-step), top: 0 });"
        case .right: return "window.scrollBy({ left: \(step), top: 0 });"
        }
    }

    static let exitControllerFullscreen = """
    document.querySelectorAll('[data-mt-player-fullscreen], [data-mt-generic-fullscreen]').forEach(e => {
      e.removeAttribute('data-mt-player-fullscreen');
      e.removeAttribute('data-mt-generic-fullscreen');
      e.classList.remove('bpx-state-fullscreen');
    });
    document.documentElement.removeAttribute('data-mt-player-expanded');
    document.documentElement.removeAttribute('data-mt-generic-fullscreen-active');
    window.__mtFsEl = null;
    window.__mtFsIgnoreExit = false;
    // Tell page-side fullscreen managers (B 站) that fullscreen ended. Without this they keep
    // their own «fullscreen» model and the next click on 全屏/网页全屏 may first try to exit
    // instead of entering.
    document.dispatchEvent(new Event('fullscreenchange'));
    'exited';
    """

    /// 退出 HTML5 全屏。
    ///
    /// - Returns: 幂等的退出全屏 JS 源码。
    /// - Throws: 无。
    /// - Note: 同时兼容标准与 webkit 前缀。
    static var exitFullscreen: String {
        """
        (function () {
          try {
            if (document.fullscreenElement) { document.exitFullscreen(); return "exited"; }
            if (document.webkitFullscreenElement && document.webkitExitFullscreen) { document.webkitExitFullscreen(); return "exited"; }
          } catch (error) { }
          return "none";
        })();
        """
    }

    /// 方向键焦点导航：跳到该方向上最近的可交互元素并把高亮环移过去。
    ///
    /// - Parameter direction: 方向（上下左右）。
    /// - Returns: 返回 JSON 的 JS 源码：`{"hit":true,"x":中心CSSx,"y":中心CSSy,"tag":"A","label":"文字"}`；
    ///   没有候选元素时 `{"hit":false}`。
    /// - Note: 只读 DOM + 注入一次高亮样式；滚动到目标位置使用 instant，避免和后续点击赛跑。
    static func focusJump(_ direction: MTBrowserDirection) -> String {
        let key: String
        switch direction {
        case .up: key = "up"
        case .down: key = "down"
        case .left: key = "left"
        case .right: key = "right"
        }
        return """
        (function (dir) {
          var selector = 'a[href], button, input:not([type="hidden"]), textarea, select, summary, [contenteditable="true"], [contenteditable=""], [tabindex]:not([tabindex="-1"]), [role="button"], [role="link"]';
          function visible(el) {
            if (!el || !el.isConnected) { return false; }
            if (el.disabled || el.getAttribute('aria-hidden') === 'true') { return false; }
            var rect = el.getBoundingClientRect();
            if (rect.width < 2 || rect.height < 2) { return false; }
            if (rect.bottom <= 0 || rect.top >= innerHeight || rect.right <= 0 || rect.left >= innerWidth) { return false; }
            try {
              if (el.checkVisibility && !el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true })) { return false; }
            } catch (error) { }
            var style = getComputedStyle(el);
            return style.visibility !== 'hidden' && style.display !== 'none';
          }
          var candidates = [];
          var nodes = document.querySelectorAll(selector);
          for (var i = 0; i < nodes.length; i += 1) {
            if (visible(nodes[i])) { candidates.push(nodes[i]); }
          }
          if (!candidates.length) { return JSON.stringify({ hit: false }); }
          var current = window.__mtFocusNode;
          if (!current || !visible(current)) {
            var best = null, bestScore = Infinity;
            for (var j = 0; j < candidates.length; j += 1) {
              var rect = candidates[j].getBoundingClientRect();
              var score = rect.top * 2 + rect.left;
              if (score < bestScore) { bestScore = score; best = candidates[j]; }
            }
            window.__mtFocusNode = best;
          } else {
            var base = current.getBoundingClientRect();
            var bcx = base.left + base.width / 2, bcy = base.top + base.height / 2;
            var chosen = null, chosenScore = Infinity;
            for (var k = 0; k < candidates.length; k += 1) {
              var node = candidates[k];
              if (node === current) { continue; }
              var r = node.getBoundingClientRect();
              var cx = r.left + r.width / 2, cy = r.top + r.height / 2;
              var dx = cx - bcx, dy = cy - bcy;
              var primary = 0, secondary = 0, overlapping = false;
              if (dir === 'right') { primary = dx; secondary = Math.abs(dy); overlapping = r.right > base.right && r.bottom > base.top && r.top < base.bottom; }
              else if (dir === 'left') { primary = -dx; secondary = Math.abs(dy); overlapping = r.left < base.left && r.bottom > base.top && r.top < base.bottom; }
              else if (dir === 'down') { primary = dy; secondary = Math.abs(dx); overlapping = r.bottom > base.bottom && r.right > base.left && r.left < base.right; }
              else { primary = -dy; secondary = Math.abs(dx); overlapping = r.top < base.top && r.right > base.left && r.left < base.right; }
              if (primary <= 4) { continue; }
              var score = primary + secondary * (overlapping ? 0.6 : 2.0);
              if (score < chosenScore) { chosenScore = score; chosen = node; }
            }
            if (!chosen) { return JSON.stringify({ hit: false }); }
            window.__mtFocusNode = chosen;
          }
          var target = window.__mtFocusNode;
          try { target.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' }); } catch (error) { }
          // Raw centers can land offscreen, under fixed content, or outside an overflow clip.
          function hotspot(el) {
            var r = el.getBoundingClientRect();
            var left = Math.max(0, r.left), top = Math.max(0, r.top);
            var right = Math.min(innerWidth, r.right), bottom = Math.min(innerHeight, r.bottom);
            if (right <= left || bottom <= top) return null;
            for (var fy of [0.5, 0.2, 0.8]) for (var fx of [0.5, 0.2, 0.8]) {
              var x = left + (right - left) * fx, y = top + (bottom - top) * fy;
              var hit = document.elementFromPoint(x, y);
              if (hit === el || el.contains(hit)) return {x, y};
            }
            return null;
          }
          var point = hotspot(target);
          if (!point) {
            window.__mtFocusNode = null;
            window.__mtFocusRing?.classList.remove('__mt-focus-ring');
            window.__mtFocusRing = null;
            return JSON.stringify({hit: false});
          }
          if (!document.getElementById('mt-focus-ring-style')) {
            var style = document.createElement('style');
            style.id = 'mt-focus-ring-style';
            style.textContent = '.__mt-focus-ring{outline:4px solid #ffb454!important;outline-offset:3px!important;border-radius:4px!important;box-shadow:0 0 0 8px rgba(255,180,84,.25)!important}';
            (document.head || document.documentElement).appendChild(style);
          }
          if (window.__mtFocusRing && window.__mtFocusRing !== target) {
            try { window.__mtFocusRing.classList.remove('__mt-focus-ring'); } catch (error) { }
          }
          try { target.classList.add('__mt-focus-ring'); } catch (error) { }
          window.__mtFocusRing = target;
          var label = (target.getAttribute('aria-label') || target.getAttribute('title') || target.textContent || '').trim().slice(0, 60);
          return JSON.stringify({
            hit: true,
            x: point.x,
            y: point.y,
            tag: String(target.tagName || ''),
            label: label
          });
        })(\(jsString(key)));
        """
    }

    /// 切换页面当前可见视频的播放/暂停（浏览器 Start 键）。
    ///
    /// - Returns: `"playing"` / `"paused"` / `"pending"` / `"failed"` / `"none"`.
    /// - Note: 仅在媒体确认接受播放后报告成功；等待有上限，不让缓冲阻塞输入。
    static let toggleVideoPlayback = """
    return await (async function () {
      function visible(el) {
        var rect = el.getBoundingClientRect();
        return rect.width > 2 && rect.height > 2 && rect.bottom > 0 && rect.top < innerHeight
          && rect.right > 0 && rect.left < innerWidth;
      }
      var videos = [];
      function collect(doc, depth) {
        doc.querySelectorAll('video,audio').forEach(function (media) { if (visible(media) || media.tagName === 'AUDIO') videos.push(media); });
        if (depth < 4) doc.querySelectorAll('iframe').forEach(function(f){try { if(visible(f) && f.contentDocument)collect(f.contentDocument,depth+1); } catch (_) {} });
      } collect(document, 0);
      if (!videos.length) { return 'none'; }
      videos.sort(function (a, b) {
        var ra = a.getBoundingClientRect(), rb = b.getBoundingClientRect();
        return (rb.width * rb.height) - (ra.width * ra.height);
      });
      var target = videos[0];
      try {
        if (target.paused) {
          // A site's placeholder may expose a video with no source while its player boots.
          const request = target.play();
          let timer;
          try {
            return await Promise.race([
              Promise.resolve(request).then(() => target.paused ? 'failed' : 'playing', () => 'failed'),
              new Promise(resolve => { timer = setTimeout(() => resolve('pending'), 1200); })
            ]);
          } finally { clearTimeout(timer); }
        }
        target.pause();
        return target.paused ? 'paused' : 'failed';
      } catch (error) { return 'failed'; }
    })();
    """

    /// 非 B 站视频的控制器级全屏：把可见面积最大的 `<video>` 固定到整屏。
    ///
    /// - Returns: `"fullscreen"` / `"none"`。
    /// - Note: 与 B 站控制器全屏共用 `exitControllerFullscreen` 退出；不调用原生 requestFullscreen，
    ///   避免依赖用户手势与系统全屏窗口的输入门禁。
    static let genericVideoFullscreen = """
    (function () {
      function visibleArea(el) {
        var r = el.getBoundingClientRect();
        return Math.max(0, Math.min(r.right, innerWidth) - Math.max(r.left, 0)) *
               Math.max(0, Math.min(r.bottom, innerHeight) - Math.max(r.top, 0));
      }
      var best = null, bestArea = 0;
      // For a same-origin embedded video enlarge its outer frame (the iframe owns the player controls).
      document.querySelectorAll('video,iframe').forEach(function (video) {
        if (video.tagName === 'IFRAME' && !video.contentDocument?.querySelector('video')) return;
        var area = visibleArea(video);
        if (area > bestArea) { bestArea = area; best = video; }
      });
      if (!best || bestArea < 10000) { return 'none'; }
      if (!document.getElementById('mt-generic-fullscreen-style')) {
        var style = document.createElement('style');
        style.id = 'mt-generic-fullscreen-style';
        style.textContent = 'html[data-mt-generic-fullscreen-active]{overflow:hidden!important}'
          + 'html[data-mt-generic-fullscreen-active] body :not([data-mt-generic-fullscreen],[data-mt-generic-fullscreen] *,:has([data-mt-generic-fullscreen])){visibility:hidden!important;pointer-events:none!important}'
          + '[data-mt-generic-fullscreen]{position:fixed!important;inset:0!important;width:100vw!important;height:100vh!important;max-width:none!important;max-height:none!important;margin:0!important;padding:0!important;z-index:2147483646!important;background:#000!important;object-fit:contain!important}';
        (document.head || document.documentElement).appendChild(style);
      }
      best.setAttribute('data-mt-generic-fullscreen', '');
      document.documentElement.setAttribute('data-mt-generic-fullscreen-active', '');
      try { best.focus(); } catch (error) { }
      return 'fullscreen';
    })();
    """

    /// 一条站点优化规则：命中任一 pattern 时注入 css/js/隐藏选择器。
    struct SiteRule {
        var patterns: [MTBrowserSitePattern]
        var css: String?
        var js: String?
        var hideSelectors: [String]?
    }

    /// 雀魂登录页把账号/密码画在 Unity 画布上，页面没有可聚焦的 DOM 输入框。
    ///
    /// 用画布相对坐标识别两个登录字段，点击后只派发本机自定义事件
    /// `mth-canvas-focus`；是否呼出屏幕键盘由 M08 字段编辑器决定，不读取或修改字段内容。
    /// 坐标取自雀魂 4.0.51 登录页（16:9 画布）的电邮/账号与密码输入框；游戏改版或其它
    /// 登录标签页不命中时仍可按 L3 手动呼出。
    static let majsoulLoginKeyboardZones = #"""
    (() => {
      if (window.__mtMajsoulKeyboardZones) { return; }
      window.__mtMajsoulKeyboardZones = true;
      const fields = [
        { x1: 0.625, x2: 0.855, y1: 0.250, y2: 0.340 },
        { x1: 0.625, x2: 0.855, y1: 0.392, y2: 0.482 }
      ];
      function inside(rect, event, zone) {
        const x = (event.clientX - rect.left) / rect.width;
        const y = (event.clientY - rect.top) / rect.height;
        return x >= zone.x1 && x <= zone.x2 && y >= zone.y1 && y <= zone.y2;
      }
      function notify(event) {
        const target = event.target;
        const canvas = document.querySelector('#unity-canvas');
        if (!canvas) { return; }
        if (!(target === canvas || (target && target.closest && target.closest('#unity-container')))) { return; }
        const rect = canvas.getBoundingClientRect();
        if (!(rect.width > 0 && rect.height > 0)) { return; }
        if (!fields.some(function (zone) { return inside(rect, event, zone); })) { return; }
        document.dispatchEvent(new CustomEvent('mth-canvas-focus'));
      }
      document.addEventListener('click', notify, true);
    })();
    """#

    /// 文档开始时的站点优化脚本：按主机/路径匹配，注入样式并执行站点脚本。
    ///
    /// - Parameter rules: 用户站点档案 + 已启用插件的贡献（按顺序执行）。
    /// - Returns: 注入到主框架 document start 的 JS。
    /// - Note: 站点脚本来自本机可信配置/插件，按原生用户脚本注入；不做 eval，避免被页面 CSP 拦截。
    static func siteOptimization(_ rules: [SiteRule]) -> String {
        let encodedRules: [[String: Any]] = rules.map { rule in
            [
                "patterns": rule.patterns.map { pattern -> [String: Any] in
                    ["hosts": pattern.hosts, "path": pattern.pathPrefix ?? NSNull()]
                },
                "css": rule.css ?? "",
                "js": rule.js ?? "",
                "hide": rule.hideSelectors ?? [],
            ]
        }
        let json: String
        if let data = try? JSONSerialization.data(withJSONObject: encodedRules, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            json = jsString(text)
        } else {
            json = "[]"
        }
        return """
        (function (rules) {
          if (window.__mtSiteOptimizationInstalled) { return; }
          window.__mtSiteOptimizationInstalled = true;
          function hostMatches(host, list) {
            for (var i = 0; i < list.length; i += 1) {
              var rule = String(list[i] || '').toLowerCase().replace(/^\\.+|\\.+$/g, '');
              if (!rule) { continue; }
              if (host === rule || host.slice(-(rule.length + 1)) === '.' + rule) { return true; }
            }
            return false;
          }
          function patternMatches(pattern) {
            if (!hostMatches(location.hostname.toLowerCase(), pattern.hosts || [])) { return false; }
            var path = pattern.path;
            if (path && String(location.pathname).indexOf(String(path)) !== 0) { return false; }
            return true;
          }
          var css = [], scripts = [], hide = [];
          for (var r = 0; r < rules.length; r += 1) {
            var rule = rules[r];
            var matched = false;
            for (var p = 0; p < rule.patterns.length; p += 1) {
              if (patternMatches(rule.patterns[p])) { matched = true; break; }
            }
            if (!matched) { continue; }
            if (rule.css) { css.push(rule.css); }
            if (rule.js) { scripts.push(rule.js); }
            if (rule.hide && rule.hide.length) { hide = hide.concat(rule.hide); }
          }
          if (css.length || hide.length) {
            var style = document.createElement('style');
            style.id = 'mt-site-optimization';
            var text = css.join('\\n');
            if (hide.length) {
              text += '\\n' + hide.map(function (selector) {
                return String(selector) + '{display:none!important}';
              }).join('\\n');
            }
            style.textContent = text;
            (document.head || document.documentElement).appendChild(style);
          }
          for (var s = 0; s < scripts.length; s += 1) {
            try { (new Function(scripts[s]))(); } catch (error) { }
          }
        })(JSON.parse(\(json)));
        """
    }

    /// 对当前已加载页面立即重放站点优化（注入样式 + 执行脚本）；用于配置变化/SPA 站内跳转。
    ///
    /// - Parameters:
    ///   - css: 合并后的样式。
    ///   - js: 合并后的脚本。
    ///   - hideSelectors: 需要隐藏的选择器。
    /// - Returns: 幂等 JS：样式按固定 id 去重，脚本每次调用执行一次。
    static func applySiteOptimizationNow(css: String, js: String, hideSelectors: [String]) -> String {
        let hideCSS = hideSelectors.map { "\($0){display:none!important}" }.joined(separator: "\n")
        let combined = [css, hideCSS].filter { !$0.isEmpty }.joined(separator: "\n")
        return """
        (function (css, js) {
          var styleId = 'mt-site-optimization';
          var existing = document.getElementById(styleId);
          if (existing && existing.parentNode) { existing.parentNode.removeChild(existing); }
          if (css) {
            var style = document.createElement('style');
            style.id = styleId;
            style.textContent = css;
            (document.head || document.documentElement).appendChild(style);
          }
          if (js) { try { (new Function(js))(); } catch (error) { } }
          return 'ok';
        })(\(jsString(combined)), \(jsString(js)));
        """
    }

    /// DRM 能力探测脚本，使用异步 Web API 判断可用密钥系统。
    ///
    /// - Returns: 需要 await 的函数体，返回 JSON 字符串。
    /// - Throws: 无。
    /// - Note: 探测失败按不可用处理；不发起任何网络请求。
    static var drmProbe: String {
        """
        return await (async () => {
          var systems = { widevine: "com.widevine.alpha", playready: "com.microsoft.playready", fairplay: "com.apple.fps" };
          var result = {};
          var names = Object.keys(systems);
          for (var i = 0; i < names.length; i += 1) {
            var name = names[i];
            try {
              var access = await navigator.requestMediaKeySystemAccess(systems[name], [{
                initDataTypes: ["cenc"],
                videoCapabilities: [{ contentType: "video/mp4; codecs=\\"avc1.42E01E\\"" }]
              }]);
              result[name] = !!access;
              if (access && access.release) { access.release(); }
            } catch (error) {
              result[name] = false;
            }
          }
          return JSON.stringify(result);
        })();
        """
    }

    /// 页面基本信息探测，用于自检与调试。
    ///
    /// - Returns: 需要 await 的函数体，返回 JSON 字符串。
    /// - Throws: 无。
    /// - Note: 只读 `document.title`、视口尺寸与就绪状态，不收集用户数据。
    static var pageProbe: String {
        """
        return await (async () => {
          var reading = document.getElementById("mt-reading-mode");
          var style = null;
          try { style = window.getComputedStyle(document.body); } catch (error) { }
          return JSON.stringify({
            title: String(document.title || ""),
            width: window.innerWidth,
            height: window.innerHeight,
            ready: document.readyState,
            readingMode: !!reading,
            bodyFontSize: style ? style.fontSize : "",
            fullscreenElement: !!document.fullscreenElement,
            canFullscreen: !!(document.documentElement && document.documentElement.requestFullscreen)
          });
        })();
        """
    }

    /// 数字转 JS 字面量，避免区域化小数点。
    ///
    /// - Parameter value: 任意实数。
    /// - Returns: 不含千分位与区域化的字符串。
    /// - Throws: 无。
    /// - Note: 纯计算。
    static func number(_ value: CGFloat) -> String {
        let rounded = (value * 100).rounded() / 100
        if rounded == rounded.rounded() { return String(Int(rounded)) }
        return String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), Double(rounded))
    }
}
