// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: DesignChecks.swift · 责任: 校验渲染采用的对比度和焦点令牌
import SwiftUI

private enum DesignFailure: Error { case contrast(Double), focus }

enum DesignChecks {
    static func run() throws {
        // Secondary ink belongs on the page background, not on card surfaces.
        for (ink, surface) in [(MTDesign.primaryTextRGB, MTDesign.backgroundRGB),
                               (MTDesign.primaryTextRGB, MTDesign.cardRGB),
                               (MTDesign.secondaryTextRGB, MTDesign.backgroundRGB)] {
            let ratio = (luminance(ink) + 0.05) / (luminance(surface) + 0.05)
            print(String(format: "WCAG #%06X / #%06X = %.3f:1", ink, surface, ratio))
            guard ratio >= 7 else { throw DesignFailure.contrast(ratio) }
        }
        guard MTDesign.focusStroke == 2, MTDesign.focusScale == 1.04, MTDesign.focusDuration == 0.12 else { throw DesignFailure.focus }
    }

    @MainActor static func checkComponents() throws {
        for component in 0..<6 {
            func raster(_ focused: Bool) -> Data? {
                let view = Group {
                    switch component {
                    case 0: MTButton(title: "Button", isFocused: focused) {}
                    case 1: MTCard(isFocused: focused) { Text("Card") }
                    case 2: MTListRow(title: "List", isFocused: focused)
                    case 3: MTPosterCard(title: "Poster", systemImage: "film", isFocused: focused)
                    case 4: MTProgressBar(value: 0.5, isFocused: focused)
                    default: MTDialog(title: "Dialog", message: "Message", isFocused: focused) { Text("OK") }
                    }
                }.padding(48).frame(width: 720, height: 480)
                return ImageRenderer(content: view).cgImage?.dataProvider?.data as Data?
            }
            guard let idle = raster(false), let focused = raster(true), idle != focused else { throw DesignFailure.focus }
        }
        print("6/6 component rasters change with injected focus")
    }

    private static func luminance(_ rgb: UInt32) -> Double {
        func channel(_ shift: Int) -> Double {
            let c = Double((rgb >> shift) & 255) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }
}
