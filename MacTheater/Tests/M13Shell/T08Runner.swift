// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: T08Runner.swift · 责任: 渲染首页夹具并检查可见内容边界
import AppKit
import SwiftUI

private enum Failure: Error { case invalidArguments, layout(String), render(String) }

@main struct T08Runner {
    @MainActor static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--check-file-route"] { try await FileRouteChecks.run(); return }
        if args == ["--check-field-ui-events"] { try FieldUIEventChecks.run(); return }
        if args == ["--check-home-visibility"] { try HomeVisibilityChecks.run(); return }
        if args == ["--check-home-voice-focus"] { try await HomeVoiceFocusChecks.run(); return }
        if args == ["--check-watch-history"] { try await WatchHistoryChecks.run(); return }
        if args == ["--check-local-download"] { try await LocalDownloadChecks.run(); return }
        if args == ["--check-ai-tools"] { try await AIToolChecks.run(); return }
        if args == ["--check-media-map"] { try await MediaMapChecks.run(); return }
        if args == ["--check-management-entry"] { try ManagementEntryChecks.run(); return }
        if args == ["--window"] { try ShellApp.runMock(); return }
        guard args.count == 1 else { throw Failure.invalidArguments }
        let directory = URL(fileURLWithPath: args[0], isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard HomeFixture.hd1080.logicalSize == HomeFixture.uhd4K.logicalSize,
              HomeFixture.hd1080.safeRect == HomeFixture.uhd4K.safeRect,
              Set(Strings.entries).count == 6, Strings.entries.count == 6 else { throw Failure.layout("fixtures") }
        try DesignChecks.run()
        for (name, scale, inset, focus) in [("1080p-safe0", 1, 0.0, 0), ("1080p-safe8", 1, 0.08, 5), ("4k-2x-safe5", 2, 0.05, 2)] {
            let pixels = CGSize(width: 1920 * scale, height: 1080 * scale)
            let fixture = HomeFixture(pixelSize: pixels, backingScale: CGFloat(scale), safeAreaFraction: inset, focusedIndex: focus)
            guard fixture.logicalSize == CGSize(width: 1920, height: 1080) else { throw Failure.layout(name) }
            let start = ProcessInfo.processInfo.systemUptime
            let renderer = ImageRenderer(content: HomeView(fixture: fixture).frame(width: fixture.logicalSize.width, height: fixture.logicalSize.height))
            renderer.scale = CGFloat(scale)
            guard let cg = renderer.cgImage, cg.width == Int(pixels.width), cg.height == Int(pixels.height) else { throw Failure.render(name) }
            let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
            let rect = try foregroundBounds(cg)
            // Light text and focus strokes, unlike decorative dark surfaces, must all fit.
            let safe = CGRect(origin: .zero, size: pixels).insetBy(dx: pixels.width * inset - 1, dy: pixels.height * inset - 1)
            guard safe.contains(rect), rect.width > pixels.width * 0.55, rect.height > pixels.height * 0.5 else { throw Failure.layout("\(name): \(rect) outside \(safe) or empty") }
            guard let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { throw Failure.render(name) }
            try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
            print(String(format: "%@ pixels=%dx%d focus=%d foreground=%@ offscreenRenderMs=%.2f", name, cg.width, cg.height, focus, NSStringFromRect(rect), ms))
        }
        try DesignChecks.checkComponents()
    }

    private static func foregroundBounds(_ image: CGImage) throws -> CGRect {
        let w = image.width, h = image.height
        var bytes = [UInt8](repeating: 0, count: w*h*4)
        return try bytes.withUnsafeMutableBytes { raw -> CGRect in
            guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { throw Failure.render("bitmap") }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            var left = w, top = h, right = -1, bottom = -1
            for y in 0..<h { for x in 0..<w {
                let i = (y*w+x)*4
                if raw[i] > 130 && raw[i+1] > 130 && raw[i+2] > 130 {
                    left = min(left,x); right = max(right,x); top = min(top,y); bottom = max(bottom,y)
                }
            } }
            return CGRect(x: left, y: top, width: max(0,right-left+1), height: max(0,bottom-top+1))
        }
    }
}
