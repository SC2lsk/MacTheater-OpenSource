// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

extension T18ShellModel {
    /// Bound to this visit only. Dismissing a stale sheet must not advance a later wizard.
    func nasDeferralAction() -> (@MainActor () -> Void)? {
        guard page == .wizard, step == 2 else { return nil }
        let visit = wizardVisit
        return { [weak self] in
            guard let self, page == .wizard, step == 2, wizardVisit == visit else { return }
            // No connection, credential or device status is inferred by deferring.
            step = 3; wizardCursor = 0
            notice = t("已跳过本次 NAS 设置。以后可在「设置 → 网络与 NAS」中连接。", "NAS setup skipped. To connect later, open Settings → Network & NAS.")
        }
    }
    /// Only a verified server catalog (not a saved username/password or an attempted connection) calls this.
    /// The boolean describes local persistence, not whether authentication succeeded.
    func nasVerificationAction() -> (@MainActor (Bool) -> Void)? {
        guard page == .wizard, step == 2 else { return nil }
        let visit = wizardVisit
        return { [weak self] remembered in
            guard let self, page == .wizard, step == 2, wizardVisit == visit else { return }
            step = 3; wizardCursor = 0
            notice = remembered ? t("NAS 已连接，已在本机记住账号。", "NAS connected; login saved on this Mac.") : t("NAS 已连接，仅当前会话有效；未在本机记住密码。", "NAS connected for this session; the password was not saved on this Mac.")
        }
    }

    var wizardTitle: String { [t("选择界面语言", "Choose your language"), t("确认显示四角", "Check the four corners"), t("连接 NAS", "Connect a NAS"), t("测试导航按键", "Test navigation input")][step] }
    var wizardChoices: [String] { switch step {
    case 0: ["简体中文", "English"]
    case 1: [t("四角均可见，继续", "All four corners are visible — continue")]
    case 2: [t("选择设备…", "Choose device…"), t("稍后设置 NAS", "Set up NAS later")]
    default: [padTested ? t("完成并返回影院", "Finish and return to the cinema") : t("请先按任意方向键", "Press a direction first")]
    } }
    func wizardChoose(_ i: Int) {
        guard page == .wizard, wizardChoices.indices.contains(i) else { return }
        notice = nil
        if step == 0 { setLanguage(i == 0 ? "zh" : "en") }
        if step == 2 {
            if i == 0 { configureNAS() } else { nasDeferralAction()?() }
            return
        }
        if step == 3 { if padTested { finishWizard() }; return }
        step += 1; wizardCursor = 0
    }
    func wizardInput(_ event: MTInputEvent) {
        switch event {
        case .confirm, .key(.enter): wizardChoose(wizardCursor)
        case .back, .key(.backspace), .key(.escape): if step > 0 { step -= 1; wizardCursor = 0; notice = nil } else { cancelWizard() }
        case .move(let d): wizardMove(d)
        case .key(.left), .key(.up): wizardMove(.up)
        case .key(.right), .key(.down): wizardMove(.down)
        default: break
        }
    }
    private func wizardMove(_ d: MTDirection) {
        if step == 3 { padTested = true }
        wizardCursor = min(wizardChoices.count-1, max(0, wizardCursor + ((d == .up || d == .left) ? -1 : 1)))
    }
}
@MainActor struct T18WizardView: View {
    @ObservedObject var model: T18ShellModel
    var body: some View {
        Text(verbatim: model.t("首次使用向导", "Cinema setup") + "　\(model.step+1) / 4").foregroundStyle(.secondary)
        Text(verbatim:model.wizardTitle).font(.largeTitle.bold())
        if model.step == 1 { Text(verbatim:model.t("请确认屏幕四角的标记均完整可见。本页不更改系统显示。", "Confirm all four screen markers are visible. No display settings are changed.")) }
        if model.step == 2 {
            if let status = model.device.nas { Text(verbatim:status) }
            Text(verbatim:model.t("不连接 NAS 也可完成向导。稍后请到「设置 → 网络与 NAS → 选择 NAS 设备」。", "No NAS is required. Connect later in Settings → Network & NAS → Choose a NAS device."))
        }
        if model.step == 3 { Text(verbatim:model.padTested ? model.t("已收到导航输入；按确认完成。", "Navigation received; confirm to finish.") : model.t("按手柄方向键，再按 A。键盘可用方向键和回车。", "Press a direction, then A. Arrow keys and Enter also work.")) }
        if let msg = model.notice { Text(verbatim:msg).foregroundStyle(.yellow) }
        ForEach(Array(model.wizardChoices.enumerated()),id:\.offset) { i,label in T18Button(title:label,focused:model.wizardCursor == i) { model.wizardChoose(i) } }
        if model.step > 0 { Button(model.t("上一步", "Previous step")) { model.wizardInput(.back) }.buttonStyle(.plain).foregroundStyle(.mint) }
        else if model.canCancelWizard { Button(model.t("取消并返回设置", "Cancel and return to Settings")) { model.cancelWizard() }.buttonStyle(.plain).foregroundStyle(.mint) }
    }
}
struct T18Corners: View {
    var body: some View { GeometryReader { p in
        Path { path in
            let length: CGFloat = min(48,min(p.size.width,p.size.height)/8)
            for x in [CGFloat(6),p.size.width-6] { for y in [CGFloat(6),p.size.height-6] {
                path.move(to: .init(x:x+(x<7 ? length : -length),y:y)); path.addLine(to:.init(x:x,y:y)); path.addLine(to:.init(x:x,y:y+(y<7 ? length : -length)))
            } }
        }.stroke(.mint,lineWidth:5)
    }.allowsHitTesting(false).accessibilityHidden(true) }
}
