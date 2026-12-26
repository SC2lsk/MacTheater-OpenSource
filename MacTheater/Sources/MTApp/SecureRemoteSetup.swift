// SPDX-License-Identifier: GPL-3.0-or-later
import M14Ops
import SwiftUI

/// LAN phone remote setup. HTTPS is the default because phone browser microphone access
/// (语音指令 / 持续语音) only exists in a secure context. Unchecking the box is an explicit
/// opt-out to plaintext HTTP for the home network; the phone's voice buttons then stop
/// working and the page says why. The checkbox requires an app-private self-signed
/// certificate whenever it is on.
///
/// The PKCS#12 is imported into memory only; no Keychain is read, enumerated or written, and
/// there is no "choose an existing certificate" route.
struct SecureRemoteSetup: View {
    @ObservedObject var service: CinemaRemoteService
    @StateObject private var form: FormState

    private final class FormState: ObservableObject {
        @Published var host: String
        @Published var tlsRequired: Bool
        @Published var message = ""
        @Published var busy = false

        init(host: String, tlsRequired: Bool) {
            self.host = host
            self.tlsRequired = tlsRequired
        }
    }

    init(service: CinemaRemoteService) {
        self.service = service
        let initialHost = service.secureHost ?? SelfSignedIdentityStore.suggestedHostname() ?? ""
        _form = StateObject(wrappedValue: FormState(host: initialHost, tlsRequired: service.requiresTLS))
    }

    var body: some View {
        GroupBox("局域网手机遥控 · 端口 \(String(service.port))") {
            VStack(alignment: .leading, spacing: 9) {
                Toggle("使用 HTTPS 证书", isOn: tlsBinding)
                    .disabled(form.busy || service.isRunning)
                if service.isRunning {
                    Text("要改 HTTPS 选项，请先停止手机遥控服务。切换明文或 HTTPS 后，手机需要重新配对。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if form.tlsRequired {
                    httpsBody
                } else {
                    plaintextBody
                }
                if form.busy {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(form.tlsRequired ? "正在准备证书并启动服务…" : "正在开启内网明文遥控…")
                            .foregroundStyle(.secondary)
                    }
                }
                if !form.message.isEmpty {
                    Text(form.message).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let error = service.lastError, !service.isRunning {
                    Text(error).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if service.isRunning {
                    let paired = service.devices.map(\.name).joined(separator: "、")
                    Text(service.devices.isEmpty
                         ? "尚未配对手机；扫码配对成功后自动获得全部遥控、AI 对话与审批权限，不需要逐项开启。"
                         : "已配对 \(service.devices.count) 台设备（\(paired)）；自动授予全部遥控、AI 对话与审批权限，不需要逐项开启。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel("已配对设备自动拥有全部权限")
                }
            }.padding(8)
        }
        .task {
            form.tlsRequired = service.requiresTLS
            guard service.requiresTLS else { return }
            if let host = service.secureHost {
                form.host = host
            } else if let loadedHost = try? service.loadStoredSelfSignedTLS() {
                form.host = loadedHost
            }
        }
        .onChange(of: service.secureHost) { _, newHost in
            if let newHost, !form.busy { form.host = newHost }
        }
        .onChange(of: service.requiresTLS) { _, required in
            if !form.busy { form.tlsRequired = required }
        }
    }

    private var tlsBinding: Binding<Bool> {
        Binding(
            get: { form.tlsRequired },
            set: { newValue in
                guard !service.isRunning, !form.busy else { return }
                do {
                    try service.setRequiresTLS(newValue)
                    form.tlsRequired = newValue
                    form.message = ""
                    if newValue, let host = service.secureHost ?? (try? service.loadStoredSelfSignedTLS()) {
                        form.host = host
                    }
                } catch {
                    form.message = error.localizedDescription
                }
            }
        )
    }

    @ViewBuilder private var httpsBody: some View {
        if let host = service.secureHost {
            Label(service.isRunning ? "已启用 HTTPS · \(host)" : "HTTPS 已配置 · \(host)（服务未运行）",
                  systemImage: "lock.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.green)
        }
        Text("勾选后必须使用证书。首次开启自动生成自签名 HTTPS 证书，只存在本机应用目录里，不使用钥匙串、不装系统信任。手机首次访问需核对主机名后继续；仅用于家庭局域网。")
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if !service.isRunning {
            TextField("本机主机名（不含协议和端口）", text: $form.host)
                .textFieldStyle(.roundedBorder)
                .disabled(form.busy)
            Button("一键生成证书并开启手机遥控") { startRemote() }
                .buttonStyle(.borderedProminent)
                .disabled(form.busy)
            Text("主机名默认取自本机；手机访问不到时改成本机局域网 IP（会重新生成证书，需重新配对）。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text("如需更换主机名或重新生成证书，请先停止手机遥控服务。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var plaintextBody: some View {
        Label(service.isRunning ? "已启用内网明文 HTTP" : "未勾选证书，将使用内网明文",
              systemImage: "network")
            .font(.callout.weight(.semibold))
        Text("不勾选时不需要证书，手机在家庭局域网用 HTTP 连接。仅用于可信内网。")
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        Text("注意：手机浏览器只允许 HTTPS 安全连接使用麦克风。关闭证书后，手机「语音指令」和「持续语音」会被浏览器拦截，文字指令仍可用。要恢复语音，请勾选「使用 HTTPS 证书」并重新配对手机。")
            .font(.callout).foregroundStyle(.orange)
            .fixedSize(horizontal: false, vertical: true)
        if !service.isRunning {
            Button("开启手机遥控") { startRemote() }
                .buttonStyle(.borderedProminent)
                .disabled(form.busy)
        }
    }

    /// HTTPS: ensure certificate then start. Plaintext: start HTTP with no certificate work.
    private func startRemote() {
        guard !form.busy else { return }
        let requested = form.host.trimmingCharacters(in: .whitespacesAndNewlines)
        form.busy = true
        form.message = ""
        Task { @MainActor in
            defer { form.busy = false }
            do {
                if service.requiresTLS {
                    let host = try service.configureSelfSignedTLS(host: requested.isEmpty ? nil : requested)
                    form.host = host
                }
                try await service.start()
            } catch {
                form.message = error.localizedDescription
            }
        }
    }
}
