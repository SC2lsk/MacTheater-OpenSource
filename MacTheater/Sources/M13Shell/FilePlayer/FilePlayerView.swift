// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: FilePlayerView.swift · 责任: 文件页、持久视频插槽和语义焦点控制层
import SwiftUI
import ContractKit

@MainActor struct FilePlayerView: View {
    @ObservedObject private var slice: FilePlayerSlice
    @ObservedObject private var browser: FileBrowser
    @ObservedObject private var playback: PlaybackCoordinator
    @ObservedObject private var nas: NasAvailability
    let video: AnyView
    /// 阅读器实例唯一归属 FilePlayerSlice；这里只读取同一实例，避免出现第二个默认 controller。
    private var imageReader: ImageReaderController { slice.imageReader }

    init(slice: FilePlayerSlice, video: AnyView = AnyView(Color.clear)) {
        self.slice = slice; browser = slice.browser; playback = slice.playback; nas = slice.nas
        self.video = video
    }
    private var phaseText: String {
        switch playback.phase {
        case .idle: Strings.FilePlayback.idle
        case .loading: Strings.FilePlayback.pending
        case .playing: Strings.FilePlayback.playing
        case .paused: Strings.FilePlayback.paused
        case .buffering: Strings.FilePlayback.buffering
        case .ended: Strings.FilePlayback.ended
        case .failed: Strings.FilePlayback.failed
        }
    }
    var body: some View {
        // 主层占满页面提议尺寸；SwiftUI overlay 的理想尺寸不参与视频面的布局计算。
        GeometryReader { geometry in
            video.frame(width: geometry.size.width, height: geometry.size.height)
                .allowsHitTesting(false)
                .background(MTDesign.background)
                .overlay(alignment: .bottomLeading) {
                    if let entry = slice.presented {
                        if slice.controlsVisible { playerPanel(entry) }
                        else { Color.clear.contentShape(Rectangle()).onTapGesture { slice.showControls() } }
                    } else { filePage(DirectoryDensity(geometry.size)) }
                }
        }
        // 阅读器只在 isOpen 时返回内容，关闭时是 EmptyView，不参与布局、不挡文件页。
        .overlay { ImageReaderView(controller: imageReader) }
        .task(id: playback.phase) { await slice.refreshAudioNotice() }
        .onChange(of: playback.phase) { _, _ in slice.showControls() }
        .onChange(of: playback.notice) { _, _ in slice.showControls() }
        .font(.system(size: MTDesign.body)).foregroundStyle(MTDesign.primaryText)
        .onAppear { slice.start() }
    }
    private struct Timeline: View {
        @ObservedObject var clock: PlaybackClock
        @ObservedObject var slice: FilePlayerSlice
        let duration: Int64
        static func time(_ ms: Int64) -> String {
            let s = max(0, ms) / 1000
            return s >= 3600 ? String(format: "%lld:%02lld:%02lld", s / 3600, s / 60 % 60, s % 60) : String(format: "%lld:%02lld", s / 60, s % 60)
        }
        var body: some View {
            let position = slice.scrubMs ?? clock.positionMs
            VStack(alignment: .leading, spacing: 4) {
                HStack { Text(Self.time(position)); Spacer(); Text(duration > 0 ? Self.time(duration) : "时长未知") }.monospacedDigit()
                if duration > 0 {
                    Slider(value: Binding(get: { Double(min(duration, max(0, slice.scrubMs ?? clock.positionMs))) / Double(duration) }, set: { fraction in
                        let value = min(max(0, fraction), 1) * Double(duration)
                        slice.previewSeek(value >= Double(Int64.max) ? duration : Int64(value.rounded()))
                    }), in: 0...1, onEditingChanged: { editing in
                        if !editing { slice.finishSeek(commit: true) }
                    }).disabled(!slice.canScrub).tint(.mint).accessibilityLabel("播放进度")
                }
                if slice.scrubMs != nil { Text("← → 调整 10 秒 · 确认跳转 · 返回取消").font(.callout) }
            }
        }
    }
    private func playerPanel(_ entry: FileMediaEntry) -> some View {
        VStack(alignment: .leading, spacing: MTDesign.space16) {
            Text(verbatim: entry.title).font(.system(size: MTDesign.title, weight: .bold)).lineLimit(2).truncationMode(.middle)
            Text(verbatim: entry.playbackFileDetails).font(.system(size: MTDesign.body * 0.8)).foregroundStyle(MTDesign.secondaryText)
            Text(verbatim: slice.isLeaving ? Strings.FilePlayback.saving : phaseText)
            Timeline(clock: playback.clock, slice: slice, duration: playback.durationMs)
            if let n = slice.volumePercent { Text(verbatim: "播放器音量：\(n)%") }
            if let text = slice.conversionNotice { Text(verbatim: text) }
            if let subtitle = slice.subtitleNotice { Text(verbatim: subtitle).lineLimit(2) }
            HStack(spacing: MTDesign.space24) {
                control(.pause, Strings.FilePlayback.pause); control(.resume, Strings.FilePlayback.resume)
                control(.seek, "调整进度"); control(.exit, Strings.FilePlayback.exit)
            }
            notice
        }.padding(MTDesign.space32).padding(.bottom, 40).frame(maxWidth: .infinity, alignment: .leading)
            .background(MTDesign.background.opacity(0.92))
    }
    private func control(_ control: FilePlayerSlice.Control, _ title: String) -> some View {
        MTButton(title: title, isFocused: slice.focusedControl == control) {
            Task { await slice.activate(control) }
        }.disabled(!slice.controls.contains(control))
    }
    @ViewBuilder private var notice: some View {
        if let message = playback.notice { Text(verbatim: message).accessibilityAddTraits(.isStaticText) }
    }
    private func filePage(_ d: DirectoryDensity) -> some View {
        let focus = slice.focusedFileID
        return VStack(alignment: .leading, spacing: d.gap * 1.5) {
            HStack(spacing: d.gap) {
                Image(systemName: "folder")
                    .font(.system(size: d.font, weight: .semibold))
                    .foregroundStyle(FileSelectionPalette.mint)
                    .frame(width: d.row, height: d.row)
                    .background(FileSelectionPalette.selectedRow, in: RoundedRectangle(cornerRadius: 11))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("文件选择").font(.system(size: d.font * 0.65, weight: .semibold))
                        .foregroundStyle(FileSelectionPalette.mint)
                    Text(verbatim: browser.title).font(.system(size: d.font * 1.25, weight: .bold))
                        .lineLimit(1).truncationMode(.middle).accessibilityAddTraits(.isHeader)
                }
                Spacer(minLength: 8)
                if browser.canBrowse && !browser.rows.isEmpty {
                    let range = browser.visibleRange
                    Text(verbatim: "\(range.lowerBound + 1)–\(range.upperBound) / \(browser.rows.count)")
                        .font(.system(size: d.font * 0.72, weight: .semibold)).monospacedDigit().lineLimit(1)
                        .padding(.horizontal, d.gap * 1.5).padding(.vertical, d.gap * 0.7)
                        .foregroundStyle(FileSelectionPalette.secondary)
                        .background(FileSelectionPalette.header, in: Capsule())
                        .accessibilityLabel("当前显示第 \(range.lowerBound + 1) 至 \(range.upperBound) 项，共 \(browser.rows.count) 项")
                }
                CinemaClock()
            }
            if browser.loading {
                directoryStatus(Strings.FilePlayback.directoryLoading, symbol: "hourglass", density: d)
            } else if browser.loadFailed {
                directoryStatus(Strings.FilePlayback.directoryFailed, symbol: "exclamationmark.circle", density: d)
                MTButton(title: Strings.FilePlayback.retry, isFocused: true) { Task { await slice.handle(.confirm) } }
            } else if !browser.canBrowse {
                directoryStatus(Strings.FilePlayback.sourceLost, symbol: "network.slash", density: d)
            } else if browser.rows.isEmpty {
                directoryStatus(Strings.FilePlayback.empty, symbol: "tray", density: d)
            } else {
                FileDirectoryHeader(density: d)
                GeometryReader { area in
                    let capacity = d.capacity(height: area.size.height)
                    VStack(spacing: d.gap) {
                        ForEach(browser.visible(capacity: capacity)) { row in
                            Button { slice.choose(rowID: row.id) } label: {
                                FileDirectoryRow(row: row, selected: focus == row.id, density: d)
                            }
                            .buttonStyle(.plain).disabled(!slice.canChoose(row))
                            .opacity(slice.canChoose(row) ? 1 : 0.56)
                            .accessibilityAddTraits(focus == row.id ? .isSelected : [])
                        }
                    }.onChange(of: capacity, initial: true) { _, n in browser.resize(capacity: n) }
                }
                if focus == nil { directoryStatus(Strings.FilePlayback.sourceLost, symbol: "network.slash", density: d) }
            }
            if !browser.canBrowse || browser.rows.isEmpty { Spacer(minLength: 0) }
            notice
            // Workspace supplies the single bottom-leading input guide, outside the video layout.
            Color.clear.frame(height: 40).accessibilityHidden(true).allowsHitTesting(false)
        }
        .padding(d.inset).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(FileSelectionPalette.text)
        .background {
            LinearGradient(colors: [FileSelectionPalette.deepBlue, FileSelectionPalette.midnight],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .onChange(of: focus, initial: true) { _, id in
            if let id, browser.selected?.id != id { browser.focus(rowID: id) }
        }
    }
    private func directoryStatus(_ message: String, symbol: String, density: DirectoryDensity) -> some View {
        Label { Text(verbatim: message) } icon: {
            Image(systemName: symbol).foregroundStyle(FileSelectionPalette.mint).accessibilityHidden(true)
        }
        .font(.system(size: density.font * 0.8, weight: .medium))
        .foregroundStyle(FileSelectionPalette.secondary)
        .padding(density.gap * 1.5).frame(maxWidth: .infinity, alignment: .leading)
        .background(FileSelectionPalette.row, in: RoundedRectangle(cornerRadius: 9))
    }
}
