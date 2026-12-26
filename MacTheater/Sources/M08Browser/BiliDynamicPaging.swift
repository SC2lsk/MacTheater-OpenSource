// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Only used for explicit LT/RT page steps. The Bilibili desktop header marks this exact node
/// as the feed's scroll-con-selector. Its VPopover uses no-destroy, so presence alone is insufficient.
enum BiliDynamicPaging {
    static func supports(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return false }
        return host == "bilibili.com" || host.hasSuffix(".bilibili.com")
    }

    /// `fallback` is trusted source from BrowserScripts.scroll. Keep selection and scrolling in
    /// one WebKit turn; do not synthesize wheel events or scroll a popup's ancestors at an edge.
    static func script(down: Bool, fallback: String) -> String {
        """
        (() => {
          if (location.protocol === 'https:' && (!location.port || location.port === '443') &&
              (location.hostname === 'bilibili.com' || location.hostname.endsWith('.bilibili.com'))) {
            for (const list of document.querySelectorAll('.dynamic-panel-popover #biliHeaderDynScrollCon')) {
              let hidden = !list.clientHeight;
              for (let el = list; el && !hidden; el = el.parentElement) {
                const s = getComputedStyle(el);
                hidden = el.hidden || el.getAttribute('aria-hidden') === 'true' ||
                  s.display === 'none' || s.visibility !== 'visible' || Number(s.opacity) === 0;
              }
              if (hidden) continue;
              const r = list.getBoundingClientRect();
              const x = Math.max(0, r.left), y = Math.max(0, r.top);
              const w = Math.min(innerWidth, r.right) - x, h = Math.min(innerHeight, r.bottom) - y;
              if (w <= 0 || h <= 0) continue;
              // Ignore retained clones, clipped or fully obscured panels. A child at any
              // sampled point counts, including images and links in dynamic cards.
              if (![0.2, 0.5, 0.8].some(f => list.contains(document.elementFromPoint(x+w/2, y+h*f)))) continue;
              list.scrollTo({top: list.scrollTop + \(down ? "1" : "-1") * list.clientHeight, behavior: 'instant'});
              return 'scrolled';
            }
          }
          \(fallback)
        })()
        """
    }
}
