// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Desktop Bilibili decorates the same video href between pointerdown and the site's click handler.
/// Never treat a different part, timestamp, fragment, host or unknown parameter as interchangeable.
enum BiliCardNavigation {
    static func isDesktop(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        let host = url.host?.lowercased() ?? ""
        return host == "bilibili.com" || host.hasSuffix(".bilibili.com")
    }

    private static let tracking: Set<String> = ["spm_id_from", "trackid", "from_source"]
    private struct Identity: Equatable { let video: String, query: [String], fragment: String? }
    private static func identity(_ url: URL) -> Identity? {
        guard isDesktop(url), let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let p = c.percentEncodedPath
        guard p.range(of: #"^/(?:(?:zh-Hans|zh-Hant|en)/)?video/BV[0-9A-Za-z]{10}/?$"#, options: .regularExpression) != nil else { return nil }
        // Preserve encoding, duplicates and order of all semantic query items; do not decode redirect targets.
        let rest = (c.percentEncodedQuery ?? "").split(separator: "&", omittingEmptySubsequences: false).map(String.init).filter {
            !$0.isEmpty && !tracking.contains(String($0.prefix(while: { $0 != "=" })))
        }
        return Identity(video: p.hasSuffix("/") ? String(p.dropLast()) : p, query: rest, fragment: c.percentEncodedFragment)
    }
    static func sameVideo(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let a = identity(lhs), let b = identity(rhs) else { return false }; return a == b
    }

    /// Tracking parameters Bilibili decorates a link with between pointerdown and the
    /// site's navigation request. They carry no destination meaning.
    private static let destinationTracking: Set<String> = [
        "spm", "spm_id_from", "trackid", "from_source", "from_spm_id", "vd_source", "live_from",
        "share_source", "share_medium", "share_plat", "share_session_id", "share_tag", "share_times",
        "bsource",
    ]

    /// Same page destination even when the site decorated the trusted click with tracking
    /// parameters. The engine only applies this to a trusted controller click on a Bilibili
    /// page (``ClickToken/biliControllerLink``); paths, the non-tracking query and the
    /// fragment still have to match exactly, so a page cannot redirect a press elsewhere.
    static func sameTrustedDestination(_ clicked: URL, _ requested: URL) -> Bool {
        guard let clickedScheme = clicked.scheme?.lowercased(),
              [ "http", "https" ].contains(clickedScheme),
              clicked.scheme?.lowercased() == requested.scheme?.lowercased(),
              clicked.host?.lowercased() == requested.host?.lowercased(),
              effectivePort(clicked) == effectivePort(requested),
              let a = URLComponents(url: clicked, resolvingAgainstBaseURL: false),
              let b = URLComponents(url: requested, resolvingAgainstBaseURL: false) else { return false }
        func normalizedPath(_ path: String) -> String { path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path }
        guard normalizedPath(a.percentEncodedPath) == normalizedPath(b.percentEncodedPath),
              (a.percentEncodedFragment ?? "") == (b.percentEncodedFragment ?? "") else { return false }
        func query(_ components: URLComponents) -> [String] {
            (components.percentEncodedQuery ?? "").split(separator: "&", omittingEmptySubsequences: true)
                .map(String.init)
                .filter { !destinationTracking.contains(String($0.prefix(while: { $0 != "=" }))) }
                .sorted()
        }
        return query(a) == query(b)
    }

    private static func effectivePort(_ url: URL) -> Int? {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }
}
