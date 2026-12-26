// SPDX-License-Identifier: GPL-3.0-or-later
// The release publisher checks this same ASCII marker in the linked image before installing its companion.
package enum SambaCatalogPin {
    static let marker = "MT_SAMBA_CATALOG_SHA256=e2710a5aff574be45ac1e22416cf767ff5f7135011d2ede3ab1d9b2807e3b537"
    static var digest: String { String(marker.suffix(64)) }
}
