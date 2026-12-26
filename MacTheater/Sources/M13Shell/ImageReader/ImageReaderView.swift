// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: ImageReaderView.swift · 责任: SwiftUI 阅读器视图（图片面 + 顶部信息 + 底部按键提示 + 加载/失败态）
//
// 视图不拥有会话逻辑：所有状态来自 `ImageReaderController`，所有输入由模块输入适配器接管。
// 宿主只需要：`if reader.isOpen` 时把它叠到文件页上方（见集成补丁）。

import AppKit
import SwiftUI

public struct ImageReaderView: View {
    @ObservedObject private var controller: ImageReaderController

    public init(controller: ImageReaderController) {
        self.controller = controller
    }

    public var body: some View {
        Group {
            if controller.isOpen {
                GeometryReader { geometry in
                    ZStack {
                        Color.black.ignoresSafeArea()
                        SurfaceHost(frame: controller.frame, imageRect: controller.model.imageRect,
                                    revision: controller.renderRevision)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                        hud(size: geometry.size)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { controller.showHUD() }
                    .onAppear { controller.setViewport(geometry.size) }
                    .onChange(of: geometry.size) { _, newValue in controller.setViewport(newValue) }
                }
                .ignoresSafeArea()
                .transition(.opacity)
            } else {
                EmptyView()
            }
        }
        .animation(.easeInOut(duration: 0.18), value: controller.isOpen)
    }

    // MARK: - HUD

    private func hud(size: CGSize) -> some View {
        // 1920×1080 逻辑基准，4K 输出时等比放大；极小窗口不缩到不可读。
        let unit = min(2.0, max(0.7, size.width / 1920))
        return ZStack {
            VStack(spacing: 0) {
                topBar(unit: unit)
                Spacer(minLength: 0)
                bottomBar(unit: unit)
            }
            .opacity(controller.isHUDVisible ? 1 : 0)
            .animation(.easeOut(duration: 0.2), value: controller.isHUDVisible)

            if controller.phase == .loading {
                loadingOverlay(unit: unit)
            } else if case .failed(let error) = controller.phase {
                failureOverlay(error, unit: unit)
            }
        }
        .foregroundStyle(.white)
    }

    private func topBar(unit: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 24 * unit) {
            VStack(alignment: .leading, spacing: 6 * unit) {
                Text(verbatim: controller.title)
                    .font(.system(size: 44 * unit, weight: .bold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle = controller.subtitle, !subtitle.isEmpty {
                    Text(verbatim: subtitle)
                        .font(.system(size: 22 * unit, weight: .regular))
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 16 * unit)
            VStack(alignment: .trailing, spacing: 6 * unit) {
                Text(verbatim: controller.strings.pageIndicator(controller.index + 1, total: controller.itemCount))
                    .font(.system(size: 30 * unit, weight: .semibold).monospacedDigit())
                Text(verbatim: controller.strings.zoomLabel(controller.zoomPercent))
                    .font(.system(size: 24 * unit, weight: .medium).monospacedDigit())
                    .foregroundStyle(.mint)
            }
        }
        .padding(.horizontal, 44 * unit)
        .padding(.top, 34 * unit)
        .padding(.bottom, 60 * unit)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.82), .black.opacity(0.0)],
                startPoint: .top, endPoint: .bottom
            )
        )
    }

    private func bottomBar(unit: CGFloat) -> some View {
        VStack(spacing: 10 * unit) {
            if let notice = controller.notice, !notice.isEmpty {
                Text(verbatim: notice)
                    .font(.system(size: 24 * unit, weight: .semibold))
                    .padding(.horizontal, 20 * unit)
                    .padding(.vertical, 9 * unit)
                    .background(.black.opacity(0.7), in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 1))
            }
            HStack(spacing: 12 * unit) {
                ForEach(Array(controller.guideItems.enumerated()), id: \.offset) { _, item in
                    guideChip(key: item.0, action: item.1, unit: unit)
                }
            }
        }
        .padding(.horizontal, 40 * unit)
        .padding(.bottom, 30 * unit)
        .padding(.top, 90 * unit)
        .frame(maxWidth: .infinity, alignment: .center)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.0), .black.opacity(0.86)],
                startPoint: .top, endPoint: .bottom
            )
        )
    }

    private func guideChip(key: String, action: String, unit: CGFloat) -> some View {
        HStack(spacing: 9 * unit) {
            Text(verbatim: key)
                .font(.system(size: 19 * unit, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 10 * unit)
                .padding(.vertical, 4 * unit)
                .background(.mint, in: RoundedRectangle(cornerRadius: 7 * unit))
            Text(verbatim: action)
                .font(.system(size: 20 * unit, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
        }
        .padding(.horizontal, 12 * unit)
        .padding(.vertical, 8 * unit)
        .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 11 * unit))
        .overlay(RoundedRectangle(cornerRadius: 11 * unit).strokeBorder(.white.opacity(0.14), lineWidth: 1))
    }

    private func loadingOverlay(unit: CGFloat) -> some View {
        VStack(spacing: 16 * unit) {
            ProgressView()
                .controlSize(.large)
                .tint(.mint)
            Text(verbatim: controller.strings.loading)
                .font(.system(size: 26 * unit, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
        }
        .padding(30 * unit)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 18 * unit))
    }

    private func failureOverlay(_ error: ImageReaderError, unit: CGFloat) -> some View {
        VStack(spacing: 14 * unit) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 44 * unit))
                .foregroundStyle(.orange)
            Text(verbatim: controller.strings.failure(error))
                .font(.system(size: 27 * unit, weight: .semibold))
                .multilineTextAlignment(.center)
            Text(verbatim: controller.strings.failedHint)
                .font(.system(size: 21 * unit, weight: .regular))
                .foregroundStyle(.white.opacity(0.66))
        }
        .padding(.horizontal, 40 * unit)
        .padding(.vertical, 30 * unit)
        .background(.black.opacity(0.74), in: RoundedRectangle(cornerRadius: 18 * unit))
        .overlay(RoundedRectangle(cornerRadius: 18 * unit).strokeBorder(.white.opacity(0.16), lineWidth: 1))
    }
}

/// 显式传入绘制状态：控制器引用不变，不能让 SwiftUI 把异步出图/缩放误判为同一个子视图。
private struct SurfaceHost: NSViewRepresentable {
    let frame: ImageFrame?
    let imageRect: CGRect
    let revision: UInt64

    func makeNSView(context: Context) -> ImageReaderSurface {
        ImageReaderSurface(frame: .zero)
    }

    func updateNSView(_ nsView: ImageReaderSurface, context: Context) {
        nsView.apply(frame: frame, imageRect: imageRect, revision: revision)
    }
}
