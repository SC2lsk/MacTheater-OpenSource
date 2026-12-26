// SPDX-License-Identifier: GPL-3.0-or-later
import Combine
import ContractKit
import Foundation

/// Shared state machine: a navigation/control overlay, never a second window or a playback route.
@MainActor final class CinemaDisplayPicker: ObservableObject {
    enum Origin { case quick, settings }
    struct Size: Hashable {
        let pixelsW: Int, pixelsH: Int, pointsW: Int, pointsH: Int
        init(_ m: CinemaDisplayMode) { pixelsW=m.pixelWidth; pixelsH=m.pixelHeight; pointsW=m.width; pointsH=m.height }
        var text: String {
            let physical="\(pixelsW)×\(pixelsH)"
            return pixelsW == pointsW && pixelsH == pointsH ? physical + " · 1:1" : physical + " · HiDPI / UI \(pointsW)×\(pointsH)"
        }
    }
    enum Step { case resolutions, rates, proposal, trial }
    enum Action: Hashable { case size(Size), mode(Int32), preview, keep, revert, refresh, back }
    struct Option: Identifiable { let id: Action, title: String }
    @Published private(set) var origin: Origin?
    @Published private(set) var step = Step.resolutions
    @Published private(set) var cursor = 0
    @Published private(set) var busy = false
    @Published private(set) var snapshot: CinemaDisplaySnapshot?
    @Published private(set) var proposed: CinemaDisplayMode?
    @Published private(set) var message: String?
    @Published private(set) var seconds = 0
    private(set) var trial: CinemaDisplayTrial?
    private var backend: CinemaDisplayBackend?, timer: Task<Void,Never>?, visit=UUID(), selection: Size?, language="zh", readInFlight=false
    var available: Bool { backend != nil }
    func t(_ zh:String,_ en:String)->String { language == "en" ? en : zh }
    func configure(_ value: CinemaDisplayBackend?) { close(); backend=value }
    func open(_ source: Origin, language: String) {
        close(); self.language=language; origin=source; step = .resolutions; message=nil; busy=true
        let id=visit
        Task { [weak self] in await self?.reload(id:id,initial:true) }
        timer=Task { [weak self] in
            var ticks=0
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
                guard let self, self.visit==id else { return }; ticks+=1
                if let trial=self.trial {
                    let remaining=ContinuousClock.now.duration(to:trial.deadline).components
                    let seconds=max(0,Int(remaining.seconds)+(remaining.attoseconds>0 ? 1:0))
                    if seconds != self.seconds { self.seconds=seconds }
                    if .now >= trial.deadline && !self.busy { self.finish(keep:false,expired:true) }
                } else if ticks.isMultiple(of:8) && !self.busy { await self.reload(id:id,initial:false) }
            }
        }
    }
    func close() {
        visit=UUID(); timer?.cancel(); timer=nil
        if let trial, let backend { Task { _ = try? await backend.finish(trial,false) } }
        origin=nil; self.trial=nil; proposed=nil; snapshot=nil; selection=nil; busy=false; readInFlight=false; cursor=0; seconds=0; message=nil
    }
    private func reload(id: UUID, initial: Bool) async {
        guard visit==id, !readInFlight else {return}; readInFlight=true
        defer { if visit==id { readInFlight=false; if initial {busy=false} } }
        do {
            guard let backend else {throw PickerError.missing}; let current=try await backend.read()
            guard visit==id, trial==nil, initial || !busy else {return}
            if initial {busy=false}
            if current != snapshot {
                if snapshot != nil { message=t("显示状态已改变，请重新选择。","Display changed. Choose the mode again.") }
                setRoot(current)
            }
        } catch {
            guard visit==id, trial==nil, initial || !busy else {return}
            if snapshot != nil || initial { setRoot(nil); message=t("无法确认外接显示器；连接后可刷新。","External display unavailable. Connect it and refresh.") }
        }
    }
    private enum PickerError: Error { case missing }
    private func setRoot(_ value: CinemaDisplaySnapshot?) {
        snapshot=value; trial=nil; proposed=nil; selection=nil; step = .resolutions
        cursor=value.map { row in options.firstIndex(where:{$0.id == .size(Size(row.current))}) ?? 0 } ?? 0
    }
    var options: [Option] {
        let back=Option(id:.back,title:t("返回","Back")); if busy {return []}
        switch step {
        case .resolutions:
            var groups=[Size](), seen=Set<Size>()
            for m in snapshot?.modes ?? [] where m.hz.isFinite && m.hz>0 { let s=Size(m); if seen.insert(s).inserted {groups.append(s)} }
            let sorted=groups.sorted { ($0.pixelsW,$0.pixelsH,$0.pointsW,$0.pointsH) > ($1.pixelsW,$1.pixelsH,$1.pointsW,$1.pointsH) }
            return sorted.map { size in Option(id:.size(size),title:(snapshot.map { Size($0.current) == size } == true ? "✓ " : "")+size.text) }+[.init(id:.refresh,title:t("重新读取","Refresh")),back]
        case .rates:
            let compatible=(snapshot?.modes ?? []).filter { Size($0)==selection && $0.hz.isFinite && $0.hz>0 }.sorted { ($0.hz,$0.id) > ($1.hz,$1.id) }
            return compatible.map { m in
                let duplicate=compatible.contains { $0.id != m.id && Self.hertz($0)==Self.hertz(m) }
                return .init(id:.mode(m.id),title:(snapshot?.current.id==m.id ? "✓ " : "")+Self.hertz(m)+(duplicate ? " · #\(m.id)" : ""))
            }+[back]
        case .proposal: return [back, .init(id:.preview,title:t("开始临时试用","Preview mode"))]
        case .trial: return [.init(id:.revert,title:t("还原原模式","Revert")),.init(id:.keep,title:t("保留此模式","Keep this mode"))]
        }
    }
    static func hertz(_ m: CinemaDisplayMode)->String {m.hz.isFinite && m.hz>0 ? m.hz.formatted(.number.precision(.fractionLength(0...3)))+" Hz" : "— Hz"}
    static func label(_ m: CinemaDisplayMode)->String { Size(m).text+" · "+hertz(m) }
    func handle(_ event: MTInputEvent) -> Bool {
        guard origin != nil else {return false}
        switch event {
        case .move(.up), .move(.left), .key(.up), .key(.left): cursor=max(0,cursor-1)
        case .move(.down), .move(.right), .key(.down), .key(.right): cursor=min(max(0,options.count-1),cursor+1)
        case .confirm, .key(.enter): if options.indices.contains(cursor) { choose(options[cursor].id) }
        case .menu, .openSettings, .back, .key(.escape), .key(.backspace): back()
        default: break
        }; return true
    }
    func back() {
        if busy { close(); return }
        switch step {
        case .resolutions: close()
        case .rates: setRoot(snapshot)
        case .proposal: proposed=nil; step = .rates; cursor=0
        case .trial: finish(keep:false)
        }
    }
    func choose(_ choice: Action) {
        guard origin != nil, !busy, options.contains(where:{$0.id==choice}) else {return};message=nil
        switch choice {
        case .size(let size): selection=size; step = .rates;cursor=snapshot.flatMap { row in options.firstIndex(where:{$0.id == .mode(row.current.id)}) } ?? 0
        case .mode(let id): guard let mode=snapshot?.modes.first(where:{$0.id==id}) else {return}; if id==snapshot?.current.id { message=t("已在使用此模式。","This mode is already active.");return }; proposed=mode;step = .proposal;cursor=0
        case .preview: preview()
        case .keep: finish(keep:true)
        case .revert: finish(keep:false)
        case .back: back()
        case .refresh: let id=visit; Task { await reload(id:id,initial:false) }
        }
    }
    private func preview() {
        guard let backend,let snapshot,let proposed else {return}; busy=true;let id=visit
        Task { [weak self] in
            do {
                let test=try await backend.preview(snapshot,proposed.id)
                guard let self, self.visit==id, test.snapshot.displayID==snapshot.displayID,test.snapshot.identity==snapshot.identity,test.snapshot.current.id==proposed.id,.now < test.deadline else {
                    _ = try? await backend.finish(test,false); throw PickerError.missing
                }
                self.snapshot=test.snapshot;self.trial=test;self.step = .trial;self.cursor=0;self.seconds=max(0,Int(ContinuousClock.now.duration(to:test.deadline).components.seconds)+1);self.busy=false
            } catch { guard let self,self.visit==id else{return};self.setRoot(nil);self.message=self.t("未能确认试用模式，请重新读取。","Preview not confirmed. Refresh the display.");self.busy=false }
        }
    }
    private func finish(keep:Bool,expired:Bool=false) {
        guard !busy,let backend,let test=trial else{return}; busy=true;trial=nil; let id=visit
        Task { [weak self] in
            let keepNow=keep && ContinuousClock.now < test.deadline
            let done=try? await backend.finish(test,keepNow)
            // The backend may have reverted on its own deadline before our UI timer fired.
            let actual: CinemaDisplaySnapshot?
            if let done { actual=done } else { actual=try? await backend.read() }
            guard let self,self.visit==id else {return};self.busy=false;self.setRoot(actual)
            if actual==nil || (!expired && done==nil) { self.message=self.t("模式确认失败；请核对当前输出。","Mode not confirmed; check current output.") }
            else if expired || (keep && !keepNow) { self.message=self.t("试用已超时；已重新读取当前输出。","Preview expired. Current output was checked again.") }
            else { self.message=keepNow ? self.t("影院已保留此模式。","Mode kept for this cinema session.") : self.t("试用已结束，已重新读取输出。","Preview ended. Output checked.") }
        }
    }
}
