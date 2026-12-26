// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// The authenticated server catalog is not a permission list. Each ungranted row
/// is still the user's own share name; the read-only authorization action is implied
/// by the page and guide bar and must not be glued onto the displayed name.
struct CinemaNASChoice {
    let share:String, parts:[String], needsGrant:Bool
    var label:String { ([share]+parts).joined(separator:"/") }
    var historyPath:String { ([share]+parts).joined(separator:"/") }
    static func existingLabel(_ path:String, rows:[Self])->String? {
        rows.first(where:{!$0.needsGrant && $0.historyPath.utf8.elementsEqual(path.utf8)})?.label
    }
    static func rows(shares:[String], selectedShare:String?, paths:[[String]]) -> [Self] {
        shares.flatMap { share -> [Self] in
            if let selectedShare, share.utf8.elementsEqual(selectedShare.utf8), !paths.isEmpty {
                return paths.map { Self(share:share,parts:$0,needsGrant:false) }
            }
            return [Self(share:share,parts:[],needsGrant:true)]
        }
    }
}
