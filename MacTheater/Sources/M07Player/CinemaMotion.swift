// SPDX-License-Identifier: GPL-3.0-or-later
// Opt-in multiscale motion interpolation. No clock/monitor changes, IPC, scripts or external process.
import CMpv
import Foundation

enum CinemaMotion {
    static let label = "mactheater-motion60"
    // Keep original detail at the source cadence. Only low spatial frequencies are motion-compensated.
    static func graph(width w: Int, height h: Int) -> String {
        // Reserve extra CPU headroom on a 4K projector immediately after a timing-mode switch.
        // This only sizes the motion-estimation grid; output and the unwarped detail stay native.
        let factor = min(1, min(224.0 / Double(w), 126.0 / Double(h)))
        let lw = max(2, 2 * Int((Double(w)*factor/2).rounded())), lh = max(2, 2 * Int((Double(h)*factor/2).rounded()))
        let mci = "minterpolate=fps=60:mi_mode=mci:mc_mode=obmc:me_mode=bilat:me=tss:mb_size=16:search_param=4:scd=fdiff"
        if w == lw && h == lh { return "format=yuv420p," + mci }
        let up = "scale=\(w):\(h):flags=fast_bilinear"
        // MCI delta is “motion sample minus nearest source sample”. Estimate that correction at
        // low resolution, upscale ONCE and add to the original at 60 Hz. Avoid two native-size
        // scales + native grain extraction on every frame while retaining source spatial detail.
        return "format=yuv420p,split=2[orig][l];[orig]fps=60[detail];[l]scale=\(lw):\(lh):flags=fast_bilinear,split=2[low][base];[base]fps=60[nearest];[low]\(mci)[motion];[motion][nearest]blend=all_mode=grainextract:shortest=1,\(up)[delta];[detail][delta]blend=all_mode=grainmerge:shortest=1"
    }
    static func eligible(_ s: MpvSession) -> (Int, Int)? {
        guard let w=s.string("video-params/w").flatMap(Int.init), let h=s.string("video-params/h").flatMap(Int.init),
              w>=32, h>=32, w<=1920, h<=1080, w.isMultiple(of:2), h.isMultiple(of:2),
              let fps=s.string("container-fps").flatMap(Double.init), (19...31).contains(fps),
              s.string("current-tracks/video/image") == "no", s.string("video-frame-info/interlaced") != "yes",
              let gamma=s.string("video-params/gamma"), ["bt.1886","srgb","gamma2.2","gamma2.4"].contains(gamma),
              let fmt=s.string("video-params/hw-pixelformat") ?? s.string("video-params/pixelformat"),
              ["nv12","yuv420p","yuvj420p"].contains(fmt) else { return nil }
        return (w,h)
    }
}
extension MpvSession {
    /// Read structured native vf inventory; no string parsing or replacement of other users' filters.
    func motionRow() -> (present: Bool, graph: String?)? {
        var node = mpv_node()
        guard mpv_get_property(handle,"vf",MPV_FORMAT_NODE,&node)>=0 else { return nil }
        defer { mpv_free_node_contents(&node) }
        guard node.format==MPV_FORMAT_NODE_ARRAY, let list=node.u.list?.pointee, (0...256).contains(list.num) else { return nil }
        func field(_ n:mpv_node,_ key:String)->mpv_node? {
            guard n.format==MPV_FORMAT_NODE_MAP, let m=n.u.list?.pointee,(0...128).contains(m.num),let keys=m.keys,let values=m.values else { return nil }
            for j in 0..<Int(m.num) where keys[j].map({String(cString:$0)==key}) == true {return values[j]};return nil
        }
        func text(_ n:mpv_node?)->String? {guard let n, n.format==MPV_FORMAT_STRING,let p=n.u.string else{return nil};return String(validatingCString:p)}
        if let rows=list.values {for i in 0..<Int(list.num) where text(field(rows[i],"label"))==CinemaMotion.label {
            let n=rows[i], enabled=field(n,"enabled");guard text(field(n,"name"))=="lavfi", enabled?.format==MPV_FORMAT_FLAG, enabled?.u.flag != 0,let params=field(n,"params") else{return (true,nil)}
            return (true,text(field(params,"graph")))
        }}
        return (false,nil)
    }
    func motionCommand(add graph:String?) -> Bool {
        let args = graph.map { ["vf","add","@\(CinemaMotion.label):lavfi=graph=%\($0.utf8.count)%\($0):o=%9%threads=4"] } ?? ["vf","remove","@\(CinemaMotion.label)"]
        let strings = args.map { strdup($0) }; defer { strings.forEach { free($0) } }; guard !strings.contains(where:{$0==nil}) else { return false }
        var vector = strings.map { $0.map { UnsafePointer<CChar>($0) } }; vector.append(nil)
        return mpv_command(handle,&vector)>=0
    }
    func removeMotion() -> Bool {
        guard let row = motionRow() else{return false}; if row.present {
            guard motionCommand(add:nil), motionRow()?.present == false else {return false}
        }
        motionGraph=nil
        if let old=motionRestoreHW {
            guard set("hwdec",old),string("hwdec")==old else{return false};motionRestoreHW=nil
        }
        return true
    }
}
