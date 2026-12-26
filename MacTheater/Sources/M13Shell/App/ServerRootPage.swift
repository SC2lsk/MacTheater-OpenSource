// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// One snapshot of the authenticated server catalog. Entering the root itself never mounts a share.
@MainActor public final class MTServerRootPage: ObservableObject {
    public let title: String
    public let shares: [String]
    let openShare: @MainActor (String) async throws -> MTFilePage
    @Published private(set) var selection: Int = 0
    @Published private(set) var loading = false
    @Published private(set) var failureMessage: String?
    var failed: Bool { failureMessage != nil }
    private static func safeMessage(_ error: any Error) -> String {
        guard let error = error as? NASLoginPanel.Failure else { return "无法打开此共享。按回车重试，或选择其他共享。" }
        switch error {
        case .catalog(let issue): return issue.message
        case .authentication: return "共享鉴权失败。请返回服务器登录页核对账号和密码。"
        case .mountDenied: return "系统或共享拒绝挂载，不代表密码错误。请先在「系统设置 → 隐私与安全性 → 文件与文件夹」中检查 MacTheater 的网络卷权限，再重试。"
        case .mountVerification: return "未能确认本次私有只读挂载，已停止打开共享。"
        case .cleanup: return "未能确认上次挂载已清理，请先检查；不要强制卸载。"
        case .credentialStore: return "无法访问本机凭据存储。请返回服务器登录页检查。"
        case .cancelled: return "已取消本次打开；未访问网络卷。"
        case .unavailable: return "无法连接此共享，请检查网络后按回车重试。"
        }
    }

    let historyIdentifier: @MainActor (String) -> String?
    let existingGrantLabel: @MainActor (String) -> String?
    public init(title: String, shares: [String],
                historyIdentifier: @escaping @MainActor (String) -> String? = { _ in nil },
                existingGrantLabel: @escaping @MainActor (String) -> String? = { _ in nil },
                openShare: @escaping @MainActor (String) async throws -> MTFilePage) {
        self.historyIdentifier = historyIdentifier; self.existingGrantLabel = existingGrantLabel
        self.title = title
        self.shares = shares
        self.openShare = openShare
    }
    func select(_ i: Int) {
        guard !loading, shares.indices.contains(i) else { return }
        if selection != i { selection = i; failureMessage = nil }
    }
    func setLoading(_ value: Bool, error: (any Error)? = nil) { failureMessage = error.map(Self.safeMessage); loading = value }
}

@MainActor struct ServerRootView: View {
    @ObservedObject var root: MTServerRootPage
    let choose: (Int) -> Void
    var body: some View {
        GeometryReader { pane in
            let d = DirectoryDensity(pane.size)
            VStack(alignment: .leading, spacing: d.gap * 1.5) {
                HStack(spacing: 10) {
                    Image(systemName: "externaldrive.connected.to.line.below").foregroundStyle(.mint)
                        .font(.system(size: d.font, weight: .semibold))
                        .frame(width: d.row, height: d.row)
                        .background(.mint.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("NAS · 共享目录").font(.system(size: d.font * 0.68, weight: .semibold)).foregroundStyle(.mint)
                        Text(verbatim: root.title).font(.system(size: d.font * 1.25, weight: .bold)).lineLimit(1).truncationMode(.middle)
                            .accessibilityAddTraits(.isHeader)
                    }
                    Spacer(minLength: 8); CinemaClock()
                }
                if root.shares.isEmpty { Text("此账号未列出可浏览的共享。请返回检查服务器登录状态。"); Spacer(minLength: 0) }
                else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: d.gap) {
                                ForEach(root.shares.indices, id: \.self) { i in
                                    Button { choose(i) } label: {
                                        DirectoryItemLabel(title: root.shares[i], icon: "folder", selected: i == root.selection, density: d)
                                            .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
                                            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(i == root.selection ? .mint : .white.opacity(0.11), lineWidth: i == root.selection ? 2 : 1) }
                                    }.buttonStyle(.plain).disabled(root.loading).id(i)
                                     .accessibilityAddTraits(i == root.selection ? .isSelected : [])
                                }
                            }
                        }.onChange(of: root.selection, initial: true) { _, id in proxy.scrollTo(id) }
                         .onChange(of: pane.size) { _, _ in proxy.scrollTo(root.selection) }
                    }
                }
                if root.loading { Text("正在打开共享…") }
                if let message = root.failureMessage { Text(verbatim: message) }
                Color.clear.frame(height:20).accessibilityHidden(true)
            }.padding(d.inset).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }.foregroundStyle(MTDesign.primaryText).background {
            LinearGradient(colors: [Color(red: 0.07, green: 0.14, blue: 0.20), Color(red: 0.027, green: 0.041, blue: 0.066)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
        }.colorScheme(.dark)
    }
}
