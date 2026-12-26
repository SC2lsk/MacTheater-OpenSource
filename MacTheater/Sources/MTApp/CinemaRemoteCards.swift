// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreImage
import SwiftUI
import M13Shell
import M14Ops

/// Local feedback box for the management card. Uses `@StateObject` (not the `@State` macro) so
/// the app builds with the plain `swift build` command used by the project scripts.
@MainActor private final class RemoteCardFeedback: ObservableObject { @Published var text = "" }

/// 录屏状态。不用 `@State`，打包脚本的 swift 找不到那个宏。
@MainActor final class ScreenRecordingStatus: ObservableObject {
    @Published var allowed = ScreenRecordingAccess.isAuthorized
    func refresh() { allowed = ScreenRecordingAccess.isAuthorized }
}

// MARK: - Shared QR rendering

/// White-background, black-module QR code generated from the pairing URL with CIQRCodeGenerator.
/// Shared by both phone-remote cards so the settings page and the management window always show
/// the same code for the same one-time nonce.
@MainActor
enum RemoteQRCode {
    nonisolated static let side: CGFloat = 180

    static func image(for text: String?, side: CGFloat = RemoteQRCode.side) -> NSImage? {
        guard let text, !text.isEmpty, let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let context = CIContext()
        guard let cg = context.createCGImage(output, from: output.extent), cg.width > 0, cg.height > 0 else { return nil }
        let source = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        let result = NSImage(size: NSSize(width: side, height: side))
        result.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: side, height: side).fill()
        NSGraphicsContext.current?.imageInterpolation = .none
        let margin: CGFloat = 12
        let available = max(1, side - margin * 2)
        let scale = max(1, floor(available / CGFloat(max(cg.width, cg.height))))
        let draw = NSSize(width: CGFloat(cg.width) * scale, height: CGFloat(cg.height) * scale)
        source.draw(in: NSRect(x: (side - draw.width) / 2, y: (side - draw.height) / 2, width: draw.width, height: draw.height))
        result.unlockFocus()
        return result
    }
}

/// QR image with a dashed placeholder while the service is stopped or preparing the code.
private struct RemoteQRCodeView: View {
    let url: URL?
    let side: CGFloat
    let placeholder: String

    var body: some View {
        Group {
            if let text = url?.absoluteString, let image = RemoteQRCode.image(for: text, side: side) {
                Image(nsImage: image).interpolation(.none).resizable().frame(width: side, height: side)
                    .accessibilityLabel("配对二维码")
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06))
                    VStack(spacing: 6) {
                        Image(systemName: "qrcode").font(.system(size: side * 0.26, weight: .regular)).foregroundStyle(.secondary)
                        Text(placeholder).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    }
                }
                .frame(width: side, height: side)
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [5, 4])))
                .accessibilityLabel("二维码不可用：\(placeholder)")
            }
        }
    }
}

/// Shared copy for the countdown and QR placeholder.
private func remoteCountdownText(_ remaining: Int) -> String {
    remaining > 0 ? "\(remaining) 秒后自动刷新" : "正在刷新二维码…"
}

// MARK: - Settings page embedded card (dark stage)

/// Embedded phone-remote card for Settings → 手机遥控. Appearing on the page automatically starts
/// the service (when stopped), generates the first pairing code and keeps it refreshed; leaving
/// releases the card. The QR code is shown directly — there is no "generate" step to click.
@MainActor
struct RemotePhoneCardView: View {
    @ObservedObject private var card: RemotePairingCardModel

    init(card: RemotePairingCardModel) { self.card = card }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "iphone.gen3").font(.system(size: 22, weight: .semibold)).foregroundStyle(.mint)
                Text("手机遥控").font(.system(size: 22, weight: .bold))
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    Circle().fill(card.isRunning ? Color.green : Color.orange).frame(width: 8, height: 8)
                    Text(statusText).font(.system(size: 13, weight: .semibold)).foregroundStyle(card.isRunning ? Color.mint : Color.orange)
                }
            }
            HStack(alignment: .top, spacing: 16) {
                RemoteQRCodeView(url: card.pairingURL, side: 180, placeholder: qrPlaceholder)
                VStack(alignment: .leading, spacing: 8) {
                    if let code = card.pairingCode {
                        Text("扫码配对（\(CinemaRemoteService.pairingNonceLifetimeLabel)内有效，仅可使用一次）").font(.system(size: 14, weight: .semibold))
                        Text("配对码：\(code)").font(.system(size: 18, weight: .semibold).monospaced()).textSelection(.enabled)
                        Text(remoteCountdownText(card.remainingSeconds)).font(.system(size: 14)).foregroundStyle(.mint)
                    } else if card.isRunning {
                        Text("正在准备配对二维码…").font(.system(size: 15, weight: .semibold))
                        Text("服务已开启，二维码会自动出现，无需点击生成。").font(.system(size: 13)).foregroundStyle(.secondary)
                    } else {
                        Text("手机遥控服务未开启").font(.system(size: 15, weight: .semibold))
                        Text(card.lastError ?? "进入本页会自动开启服务；也可以点下方按钮重试。").font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Button("开启手机遥控服务") { Task { await card.startService() } }
                            .buttonStyle(.borderedProminent).tint(.mint)
                    }
                    if card.isRunning, card.pairingCode != nil, card.pairingURL == nil {
                        Text("未找到可用的内网地址，请检查网络连接后重试。").font(.system(size: 13)).foregroundStyle(.orange)
                    }
                    if let error = card.lastError, card.isRunning, card.pairingCode == nil {
                        Text(error).font(.system(size: 13)).foregroundStyle(.orange)
                    }
                    Text("用手机相机扫描二维码，在同一局域网内打开遥控页即可扫码配对。配对成功或二维码过期后会自动显示下一张，无需手动生成；离开本页不会断开已连接的手机。")
                        .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .frame(maxWidth: 760, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.mint.opacity(0.45), lineWidth: 1.5))
        .foregroundStyle(.white)
        .colorScheme(.dark)
        .onAppear { Task { await card.activate() } }
        .onDisappear { card.deactivate() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("手机遥控配对二维码卡片")
    }

    private var statusText: String {
        if card.isRunning { return card.deviceCount > 0 ? "运行中 · 已配对 \(card.deviceCount) 台" : "运行中" }
        return card.lastError == nil ? "未开启" : "未就绪"
    }

    private var qrPlaceholder: String {
        if !card.isRunning { return "服务未开启" }
        if card.pairingCode != nil, card.pairingURL == nil { return "无可用内网地址" }
        return "准备二维码…"
    }
}

// MARK: - 放映厅连接手机页

/// 影院窗口里的连接页：大二维码和用法，不经过管理窗口。
@MainActor
struct CinemaPhonePage: View {
    @ObservedObject private var card: RemotePairingCardModel
    let onBack: () -> Void
    private let mint = Color(red: 0.43, green: 0.96, blue: 0.82)
    private let slate = Color(red: 0.66, green: 0.74, blue: 0.82)

    init(card: RemotePairingCardModel, onBack: @escaping () -> Void) {
        self.card = card
        self.onBack = onBack
    }

    var body: some View {
        GeometryReader { pane in
            let scale = min(1.4, max(0.58, min(pane.size.width / 1280, pane.size.height / 760)))
            VStack(alignment: .leading, spacing: 16 * scale) {
                header(scale)
                if pane.size.width >= 980 {
                    HStack(alignment: .top, spacing: 40 * scale) {
                        codeColumn(scale)
                        steps(scale)
                    }
                } else {
                    codeColumn(scale)
                    steps(scale)
                }
                Spacer(minLength: 4)
                backButton(scale)
            }
            .padding(.horizontal, max(28, pane.size.width * 0.055))
            .padding(.top, 26 * scale)
            .padding(.bottom, 32 * scale)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background { backdrop }
            .foregroundStyle(.white)
            .colorScheme(.dark)
        }
        .onAppear { Task { await card.activate() } }
        .onDisappear { card.deactivate() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("连接手机")
    }

    private var backdrop: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.06, green: 0.12, blue: 0.18), Color(red: 0.032, green: 0.049, blue: 0.078)], startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [mint.opacity(0.20), .clear], center: .topTrailing, startRadius: 0, endRadius: 820)
        }.ignoresSafeArea()
    }

    private func header(_ s: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 6 * s) {
            Text("放映厅").font(.system(size: 14 * s, weight: .semibold)).tracking(3 * s).foregroundStyle(mint)
            HStack(spacing: 12 * s) {
                Text("连接手机").font(.system(size: 48 * s, weight: .heavy))
                Text(card.isRunning ? "运行中" : "正在打开")
                    .font(.system(size: 16 * s, weight: .bold))
                    .foregroundStyle(card.isRunning ? mint : Color.orange)
                    .padding(.horizontal, 12 * s).padding(.vertical, 5 * s)
                    .background(Capsule().fill((card.isRunning ? mint : Color.orange).opacity(0.16)))
                Spacer()
            }
            Text(card.deviceCount > 0 ? "已经连上 \(card.deviceCount) 台手机。再扫一张码可以再加一台。" : "手机和这台 Mac 连同一个无线网，然后用相机扫码。")
                .font(.system(size: 18 * s, weight: .medium)).foregroundStyle(slate)
        }
    }

    private func codeColumn(_ s: CGFloat) -> some View {
        let side = 300 * s
        return VStack(alignment: .leading, spacing: 12 * s) {
            RemoteQRCodeView(url: card.pairingURL, side: side, placeholder: qrPlaceholder)
            if let code = card.pairingCode {
                Text("配对码 \(code)").font(.system(size: 28 * s, weight: .bold).monospaced())
                Text(remoteCountdownText(card.remainingSeconds)).font(.system(size: 18 * s, weight: .semibold)).foregroundStyle(mint)
            } else if let error = card.lastError {
                Text(error).font(.system(size: 18 * s, weight: .semibold)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("正在准备二维码…").font(.system(size: 20 * s, weight: .semibold)).foregroundStyle(slate)
            }
            if card.isRunning, card.pairingCode != nil, card.pairingURL == nil {
                Text("没有找到可用的内网地址。请确认 Mac 已经连上无线网。").font(.system(size: 16 * s)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func steps(_ s: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12 * s) {
            Text("使用方法").font(.system(size: 26 * s, weight: .bold))
            step(1, "手机和这台 Mac 连同一个无线网。", s)
            step(2, "打开相机，对准左边的二维码，点开网页并确认加入。", s)
            step(3, "配对成功后，手机上方是这块屏幕的画面，下方是遥控器。", s)
            step(4, "默认下方是 Xbox 手柄：摇杆/十字键移动，A 确认，B 返回，X 字幕，Y 音轨，View 播放/暂停，Menu 菜单，LB/RB 与扳机快进退。", s)
            step(5, "打开 Mac 浏览器后，下方自动变触摸板：单指移光标，轻点确认，双指上下滑滚动，右侧上下摇杆也能滚；只留 A、B、菜单、音量、静音、全屏。", s)
            step(6, "下方一直有文字输入框，候选在手机键盘候选栏；全屏键横屏全屏播放画面，全屏时在画面上直接上下滑=滚动、左右滑=翻页/前进后退/切图。", s)
            step(7, "图片浏览器：小白点或 B 返回，A 下一张、X 上一张；小白点轻点返回、拖动挪位置。全屏视频自动静音，点手机静音键开声。二维码 \(CinemaRemoteService.pairingNonceLifetimeLabel)换一次。", s)
        }
    }

    private func step(_ n: Int, _ text: String, _ s: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12 * s) {
            Text("\(n)").font(.system(size: 18 * s, weight: .bold)).foregroundStyle(.black)
                .frame(width: 32 * s, height: 32 * s)
                .background(mint, in: Circle())
            Text(text).font(.system(size: 20 * s, weight: .medium)).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func backButton(_ s: CGFloat) -> some View {
        Button(action: onBack) {
            Text("返回").font(.system(size: 20 * s, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 28 * s).padding(.vertical, 12 * s)
                .background(mint, in: RoundedRectangle(cornerRadius: 14 * s))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("返回")
    }

    private var qrPlaceholder: String {
        if !card.isRunning { return "正在打开" }
        if card.pairingCode != nil, card.pairingURL == nil { return "无内网地址" }
        return "准备二维码"
    }
}

/// 遥控服务没有装上时，放映厅仍给出一页说明，而不是跳去管理窗口。
@MainActor
struct CinemaPhoneUnavailablePage: View {
    let onBack: () -> Void
    private let mint = Color(red: 0.43, green: 0.96, blue: 0.82)

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("连接手机").font(.system(size: 48, weight: .heavy))
            Text("手机遥控还没准备好。请先退出影院再打开一次。已经连上的手机不会因为这一页断开。")
                .font(.system(size: 22, weight: .medium)).foregroundStyle(Color(red: 0.66, green: 0.74, blue: 0.82))
                .fixedSize(horizontal: false, vertical: true)
            Button(action: onBack) {
                Text("返回").font(.system(size: 20, weight: .bold)).foregroundStyle(.black)
                    .padding(.horizontal, 28).padding(.vertical, 12)
                    .background(mint, in: RoundedRectangle(cornerRadius: 14))
            }.buttonStyle(.plain)
            Spacer()
        }
        .padding(48)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(red: 0.04, green: 0.07, blue: 0.10))
        .foregroundStyle(.white)
        .colorScheme(.dark)
    }
}

// MARK: - Management window entry card (overview)

/// Standalone entry card on the management overview page. It always renders — including when the
/// service is off ("未开启") — shows the live running state and paired-device count, and opens the
/// management 手机遥控 page where the QR code is shown directly.
@MainActor
struct RemoteOverviewCard: View {
    @ObservedObject private var card: RemotePairingCardModel
    let open: @MainActor () -> Void

    init(card: RemotePairingCardModel, open: @escaping @MainActor () -> Void) {
        self.card = card
        self.open = open
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: "iphone.gen3").font(.system(size: 30, weight: .semibold)).foregroundStyle(.teal)
                Text("手机遥控").font(.system(size: 28, weight: .bold))
                Text(card.isRunning ? "运行中" : "未开启")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(card.isRunning ? Color.green : Color.orange)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill((card.isRunning ? Color.green : Color.orange).opacity(0.16)))
                Spacer()
            }
            Text(overviewLine).font(.system(size: 14)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .center, spacing: 14) {
                Button("在放映厅打开连接页") { open() }
                    .controlSize(.large)
                Text("打开的是影院画面上的连接页，上面有二维码和使用方法。不会再进入管理窗口里的手机遥控页。")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.teal.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.teal.opacity(0.55), lineWidth: 2))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("手机遥控，\(card.isRunning ? "运行中" : "未开启")，已配对 \(card.deviceCount) 台。在放映厅打开连接页。")
    }

    private var overviewLine: String {
        if card.isRunning {
            return "已配对 \(card.deviceCount) 台手机。在放映厅打开连接页，即可看到二维码和使用方法。"
        }
        return "服务未开启 · 已配对 \(card.deviceCount) 台手机。在放映厅打开连接页后会自动开始，并显示二维码。"
    }
}

/// Overview fallback when the remote service itself could not be constructed: the entry card must
/// still appear so the page can explain the problem instead of silently disappearing.
@MainActor
struct RemoteOverviewUnavailableCard: View {
    let open: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: "iphone.gen3").font(.system(size: 30, weight: .semibold)).foregroundStyle(.orange)
                Text("手机遥控").font(.system(size: 28, weight: .bold))
                Text("未就绪").font(.system(size: 16, weight: .bold)).foregroundStyle(.orange)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill(Color.orange.opacity(0.16)))
                Spacer()
            }
            Text("手机遥控服务初始化失败，请检查白名单存储文件后重启影院。").font(.system(size: 14)).foregroundStyle(.secondary)
            Button("在放映厅打开连接页") { open() }.controlSize(.large)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.orange.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.orange.opacity(0.55), lineWidth: 2))
    }
}

// MARK: - Management 手机遥控 page card

/// Management window's 手机遥控 page: opening it automatically starts the service and shows the
/// pairing QR code directly (no "generate" click needed). Also offers manual refresh, start/stop,
/// paired-device removal, Mac mute and instructions. Leaving the page stops polling but keeps any
/// already-connected phone connected.
@MainActor
struct RemoteManagementCard: View {
    @ObservedObject private var card: RemotePairingCardModel
    @StateObject private var feedback = RemoteCardFeedback()

    init(card: RemotePairingCardModel) { self.card = card }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "iphone.gen3").font(.title2).foregroundStyle(.teal)
                    Text("手机遥控").font(.title2.bold())
                    Text(card.isRunning ? "运行中 · 已配对 \(card.deviceCount) 台" : "未开启")
                        .foregroundStyle(card.isRunning ? Color.green : Color.secondary)
                    Spacer()
                }
                Text(card.service.requiresTLS
                     ? "仅限家庭局域网（HTTPS/WSS）。手机首次访问需在证书提示里核对主机名后继续。"
                     : "仅限家庭局域网明文 HTTP。管理页未勾选 HTTPS 证书时不需要证书。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ScreenRecordingSettingsRow()
                HStack(spacing: 10) {
                    Button(card.isRunning ? "停止服务" : "开启服务") {
                        Task {
                            await card.toggleService()
                            feedback.text = card.isRunning ? "" : (card.lastError ?? "")
                        }
                    }
                    Button("刷新配对二维码") {
                        if let code = card.refreshCode() { feedback.text = "已生成新的配对二维码：" + code }
                        else { feedback.text = "请先开启手机遥控服务。" }
                    }.disabled(!card.isRunning)
                    if let url = card.service.url {
                        Text("手机访问：\(url.deletingLastPathComponent().absoluteString)").textSelection(.enabled).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 8) {
                    Circle().fill(card.isRunning ? Color.green : Color.orange).frame(width: 8, height: 8)
                    Text(card.statusText).font(.callout).foregroundStyle(card.isRunning ? Color.green : Color.secondary)
                    Spacer()
                }
                Divider()
                Text("扫码配对 · \(CinemaRemoteService.pairingNonceLifetimeLabel)有效（过期/配对成功后自动换新）").font(.headline)
                HStack(alignment: .top, spacing: 18) {
                    RemoteQRCodeView(url: card.pairingURL, side: 180, placeholder: qrPlaceholder)
                    VStack(alignment: .leading, spacing: 10) {
                        if let code = card.pairingCode {
                            Text("配对码：\(code)").font(.title3.monospaced()).textSelection(.enabled)
                            Text(remoteCountdownText(card.remainingSeconds)).foregroundStyle(card.remainingSeconds > 0 ? Color.green : Color.orange)
                        } else if card.isRunning {
                            Text("正在准备配对二维码…").foregroundStyle(.secondary)
                        } else {
                            Text(card.service.requiresTLS
                                 ? "服务未开启。点击“开启服务”会自动生成或复用证书并显示二维码。"
                                 : "服务未开启。未勾选 HTTPS 证书时，点击“开启服务”即以明文 HTTP 打开。")
                                .foregroundStyle(.secondary)
                        }
                        if card.isRunning, card.pairingCode != nil, card.pairingURL == nil {
                            Text("未找到可用的内网地址，请检查网络连接后重试。").foregroundStyle(.orange)
                        }
                        if let error = card.lastError, card.isRunning, card.pairingCode == nil {
                            Text(error).foregroundStyle(.orange)
                        }
                        Text(card.service.requiresTLS
                             ? "手机相机扫码后自动完成配对（无需手输配对码）；首次打开需在证书提示里核对主机名。离开本页不会断开已连接的手机。"
                             : "手机相机扫码后自动完成配对（无需手输配对码）。当前为内网明文，无需证书。离开本页不会断开已连接的手机。")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                HStack {
                    Text("已配对设备").font(.headline)
                    Spacer()
                    Button("Mac 主屏静音：\(card.macMuted ? "开" : "关")") {
                        Task { if !(await card.setMacMuted(!card.macMuted)) { feedback.text = "Mac 静音操作未确认" } }
                    }
                }
                if card.devices.isEmpty { Text("还没有已配对的手机。").foregroundStyle(.secondary) }
                ForEach(card.devices, id: \.id) { device in
                    HStack {
                        Image(systemName: "iphone")
                        VStack(alignment: .leading) {
                            Text(device.name)
                            Text(device.id.uuidString.prefix(8)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("移除") {
                            feedback.text = card.removeDevice(device.id) ? "已移除 \(device.name)" : "移除失败，请重试"
                        }.foregroundStyle(.red)
                    }
                }
                if !feedback.text.isEmpty { Text(feedback.text).foregroundStyle(.orange) }
                Text("移除后该设备的 cookie 立即失效；停止服务只断开连接，不清除已配对设备。Mac 静音只关主屏声音，不停止画面。").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                DisclosureGroup("手机遥控使用说明") {
    Text("使用说明：配对后手机上方是影院画面，下方默认是 Xbox 手柄；在 Mac 打开内置浏览器后自动变成触摸板（单指移动光标、轻点确认、双指上下滑滚动，右侧上下摇杆也能滚动），只保留 A、B、菜单、音量加减、Mac 静音、手机静音和画面全屏键。下方常驻文字输入框，手机键盘候选栏正常显示；全屏键会横屏全屏播放画面；画面可直接上下滑动滚动，左右滑动在文件列表翻页、浏览器前进后退、播放器快进退、图片浏览器切换图片；图片浏览器里小白点或 B 返回、A 下一张、X 上一张。小白点始终保留，可拖动、轻点返回。点按画面时，网页/光标界面会先把虚拟光标移到点按处再按 A，原生界面则在点按处直接点击（黑边点击忽略）。进入软件时若未授权录屏会先提示。受 DRM 保护的视频可能无法显示在远程画面中。").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
        }.padding(4).frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { Task { await card.activate() } }
        .onDisappear { card.deactivate() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("手机遥控管理与配对二维码")
    }

    private var qrPlaceholder: String {
        if !card.isRunning { return "服务未开启" }
        if card.pairingCode != nil, card.pairingURL == nil { return "无可用内网地址" }
        return "准备二维码…"
    }
}

/// 手机遥控页上的录屏入口。系统没有询问框，按钮直接打开设置页。
@MainActor private struct ScreenRecordingSettingsRow: View {
    @StateObject private var status = ScreenRecordingStatus()

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "video.circle.fill").foregroundStyle(status.allowed ? Color.green : Color.orange)
            Text(status.allowed ? "屏幕录制已允许" : "屏幕录制未允许，手机看不到画面")
                .foregroundStyle(.secondary)
            Button("打开屏幕录制设置") { ScreenRecordingAccess.openSettings() }
            Spacer()
        }
        .onAppear { status.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status.refresh()
        }
    }
}

// MARK: - Host wiring helper for Settings → 手机遥控

/// Builds the `AnyView` for `T18ShellModel.remoteCardView` so `main.swift` needs no SwiftUI import.
@MainActor
func remoteSettingsCardView(_ card: RemotePairingCardModel) -> AnyView {
    AnyView(RemotePhoneCardView(card: card))
}

/// Wires the Settings → 手机遥控 card view and its three service rows to one shared card model.
/// `main.swift` only needs `wireRemoteSettingsCard(model, card: remoteCard)` inside
/// `configureWorkspace`; the expanded statements are documented in the cards 结果.md.
@MainActor
func wireRemoteSettingsCard(_ model: T18ShellModel, card: RemotePairingCardModel?) {
    guard let card else { return }
    model.remoteCardView = remoteSettingsCardView(card)
    model.remoteStartService = { [weak card] in
        guard let card else { return "手机遥控服务尚未装配。" }
        await card.startService()
        if card.isRunning { return "手机遥控服务已开启，配对二维码已就绪。" }
        return card.lastError ?? "手机遥控服务未能开启，请稍后重试。"
    }
    model.remoteStopService = { [weak card] in
        guard let card else { return "手机遥控服务尚未装配。" }
        card.stopService()
        return "手机遥控服务已停止；已配对设备仍保留。"
    }
    model.remoteRefreshPairing = { [weak card] in
        guard let card else { return "手机遥控服务尚未装配。" }
        if let code = card.refreshCode() { return "已生成新的配对二维码：\(code)" }
        return "请先开启手机遥控服务，或稍后重试。"
    }
}
