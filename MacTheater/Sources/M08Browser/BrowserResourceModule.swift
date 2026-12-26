// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import WebKit

/// Only validated, explicitly enabled packages from the module library belong here.
public struct MTBrowserResourceModule: Sendable, Equatable {
    let id: String, name: String, version: String
    let patterns: [MTBrowserSitePattern], styles: [String], scripts: [String]
    let profiles: [MTBrowserSiteProfile], hints: [String]
    public init(id: String, name: String, version: String, patterns: [MTBrowserSitePattern], styles: [String], scripts: [String], profiles: [MTBrowserSiteProfile], hints: [String]) {
        self.id = id; self.name = name; self.version = version; self.patterns = patterns
        self.styles = styles; self.scripts = scripts; self.profiles = profiles; self.hints = hints
    }
    var isValid: Bool {
        !id.isEmpty && !patterns.isEmpty && patterns.allSatisfy(\.isValid) && profiles.allSatisfy {
            $0.validationError() == nil && $0.patterns == patterns && $0.actions.injectCSS == nil && $0.actions.injectJS == nil && $0.actions.hideSelectors == nil
        } && (styles + scripts).allSatisfy { $0.utf8.count <= 256 * 1024 } && (styles + scripts).reduce(0, { $0 + $1.utf8.count }) <= 1024 * 1024
    }
    /// Validate inside the document, not just before an asynchronous evaluate call.
    var source: String {
        let data = (try? JSONEncoder().encode(patterns)) ?? Data()
        let rules = String(decoding: data, as: UTF8.self)
        let eachScript = scripts.map { "try { (new Function(\(BrowserScripts.jsString($0))))() } catch (_) { globalThis.webkit?.messageHandlers?.mtModuleFault?.postMessage(1) }" }.joined(separator: "\n")
        return """
        (()=>{ if(!['http:','https:'].includes(location.protocol) || !(\(rules)).some(p=>p.hosts.some(raw=>{let h=raw.toLowerCase();return location.hostname===h || location.hostname.endsWith('.'+h)}) && location.pathname.startsWith(p.pathPrefix||'')))return;
        if(globalThis.__mtModuleInstalled)return; globalThis.__mtModuleInstalled=true;
        const css=\(BrowserScripts.jsString(styles.joined(separator: "\n"))); if(css){let s=document.createElement('style');s.textContent=css; (document.head||document.documentElement).appendChild(s)}
        \(eachScript)
        })()
        """
    }
}

@MainActor final class ResourceProfilePlugin: MTBrowserPlugin {
    let module: MTBrowserResourceModule
    init(_ module: MTBrowserResourceModule) { self.module = module }
    var manifest: MTBrowserPluginManifest {
        .init(id: module.id, name: module.name, version: module.version, capabilities: [.siteProfile, .pageHints], sitePatterns: module.patterns)
    }
    func activate(context: MTBrowserPluginContext) throws {
        for profile in module.profiles { try context.registerSiteProfile(profile) }
    }
    func deactivate() {}
}
