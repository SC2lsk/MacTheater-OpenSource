// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

@MainActor public struct T18StatusBar: View {
    @ObservedObject private var model: T18ShellModel
    public init(model: T18ShellModel) { self.model = model }
    private var health: (Color,String) {
        if model.verifyFailed { return (.red,model.t("核验失败", "Verify failed")) }
        guard let r = model.report, r.checked > 0 else { return (.gray,model.t("状态未知", "Unknown")) }
        if !r.drifts.isEmpty { return (.yellow,model.t("上次有漂移", "Drift found")) }
        if r.skipped > 0 { return (.yellow,model.t("部分已核验", "Partial check")) }
        return (.green,model.t("上次核验一致", "Last check clean"))
    }
    public var body: some View {
        let d = model.device, missing = "—"
        let values = [(model.t("网络", "Network"),d.network), ("NAS",d.nas), (model.t("可缓存", "Cache free"), d.cacheWritableBytes.map { ByteCountFormatter.string(fromByteCount:$0,countStyle:.file) }), (model.t("下载", "Downloads"),d.downloads.map(String.init)), (model.t("温度", "Temp"),d.temperatureC.map { String(format:"%.0f °C",$0) })]
        HStack(spacing:10) {
            let state = health
            VStack(alignment:.leading,spacing:2) {
                Label { Text(verbatim:state.1) } icon: { Circle().fill(state.0).frame(width:10,height:10) }
                if let date = model.verifiedAt { Text(date,style:.time).font(.caption) }
            }
            ViewThatFits(in:.horizontal) {
            HStack(spacing:14) { ForEach(values.indices,id:\.self) { i in Text(verbatim:"\(values[i].0) \(values[i].1 ?? missing)") } }
            VStack(alignment:.leading,spacing:3) { Text(verbatim:values.prefix(3).map { "\($0.0) \($0.1 ?? missing)" }.joined(separator:"　")); Text(verbatim:values.suffix(2).map { "\($0.0) \($0.1 ?? missing)" }.joined(separator:"　")) }
            }
        }.font(.system(size:18,weight:.medium)).foregroundStyle(.white).padding(8).background(.black.opacity(0.78),in:RoundedRectangle(cornerRadius:10)).accessibilityElement(children:.combine).accessibilityHint(model.t("横线表示无数据", "Dash means unavailable"))
    }
}
