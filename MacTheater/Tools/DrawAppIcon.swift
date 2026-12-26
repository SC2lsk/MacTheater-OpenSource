// SPDX-License-Identifier: GPL-3.0-or-later
// Vector artwork for MacTheater 1002; creates the preview and Apple iconset.
import AppKit
import CoreGraphics

let destination = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let iconset = destination.appendingPathComponent("MacTheater.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
let space = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
func gradient(_ c: [CGColor]) -> CGGradient { CGGradient(colorsSpace: space, colors: c as CFArray, locations: nil)! }
func png(_ size: Int) -> Data {
    let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let s = CGFloat(size) / 1024
    c.scaleBy(x: s, y: s)
    let panel = CGPath(roundedRect: CGRect(x: 86, y: 86, width: 852, height: 852), cornerWidth: 198, cornerHeight: 198, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -18), blur: 34, color: color(0.01, 0.03, 0.11, 0.66))
    c.addPath(panel); c.setFillColor(color(0.035, 0.075, 0.13)); c.fillPath()
    c.restoreGState()
    c.saveGState(); c.addPath(panel); c.clip()
    c.drawLinearGradient(gradient([color(0.16, 0.27, 0.40), color(0.024, 0.065, 0.13)]), start: CGPoint(x: 160, y: 980), end: CGPoint(x: 755, y: 120), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.drawRadialGradient(gradient([color(0.13, 0.81, 0.70, 0.37), color(0.13, 0.81, 0.70, 0)]), startCenter: CGPoint(x: 716, y: 810), startRadius: 0, endCenter: CGPoint(x: 716, y: 810), endRadius: 655, options: [])
    c.setStrokeColor(color(0.68, 0.85, 1, 0.06)); c.setLineWidth(2)
    for offset in stride(from: 0, through: 1400, by: 33) {
        c.move(to: CGPoint(x: -300, y: offset - 300)); c.addLine(to: CGPoint(x: 1120, y: offset + 60))
    }
    c.strokePath(); c.restoreGState()
    c.addPath(panel); c.setStrokeColor(color(0.64, 0.91, 1, 0.23)); c.setLineWidth(3); c.strokePath()
    let screen = CGPath(roundedRect: CGRect(x: 223, y: 337, width: 578, height: 389), cornerWidth: 88, cornerHeight: 88, transform: nil)
    c.saveGState(); c.setShadow(offset: CGSize(width: 0, height: -13), blur: 45, color: color(0.23, 1, 0.82, 0.36))
    c.addPath(screen); c.setFillColor(color(0.38, 0.97, 0.79)); c.fillPath(); c.restoreGState()
    c.saveGState(); c.addPath(screen); c.clip()
    c.drawLinearGradient(gradient([color(0.71, 1, 0.87), color(0.32, 0.96, 0.79), color(0.24, 0.70, 0.95)]), start: CGPoint(x: 260, y: 750), end: CGPoint(x: 740, y: 342), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]); c.restoreGState()
    let inset = CGPath(roundedRect: CGRect(x: 260, y: 374, width: 504, height: 315), cornerWidth: 52, cornerHeight: 52, transform: nil)
    c.addPath(inset); c.setFillColor(color(0.03, 0.15, 0.22)); c.fillPath()
    let play = CGMutablePath()
    play.move(to: CGPoint(x: 454, y: 614)); play.addLine(to: CGPoint(x: 596, y: 531)); play.addLine(to: CGPoint(x: 454, y: 449)); play.closeSubpath()
    c.addPath(play); c.setFillColor(color(0.65, 1, 0.87)); c.setStrokeColor(color(0.65, 1, 0.87)); c.setLineWidth(23); c.setLineJoin(.round); c.drawPath(using: .fillStroke)
    let base = CGPath(roundedRect: CGRect(x: 401, y: 263, width: 222, height: 26), cornerWidth: 13, cornerHeight: 13, transform: nil)
    c.addPath(base); c.setFillColor(color(0.51, 0.87, 0.92, 0.72)); c.fillPath()
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
}
for size in [16, 32, 128, 256, 512] {
    for multiplier in 1...2 {
        try png(size * multiplier).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)\(multiplier == 2 ? "@2x" : "").png"))
    }
}
try png(512).write(to: destination.appendingPathComponent("MacTheater-1002.png"))
