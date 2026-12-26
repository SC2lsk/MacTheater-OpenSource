// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M02 · 文件: ModeSelector.swift · 责任: 只读观测适配和确定性选模
import ContractKit
import Foundation

public struct DisplayMode: Equatable, Sendable {
    public let id: Int
    public let width, height: Int
    public let hz: Double

    public init(id: Int, width: Int, height: Int, hz: Double) {
        self.id = id; self.width = width; self.height = height; self.hz = hz
    }
}

public struct DisplayObservation: Equatable, Sendable {
    public let id: UInt32
    public let isBuiltin, isMain, mirrored: Bool
    public let nativePixelWidth: Int?
    public let current: DisplayMode?
    public let modes: [DisplayMode]
    public let hdrCapable: Bool?

    public init(id: UInt32, isBuiltin: Bool, isMain: Bool, mirrored: Bool, nativePixelWidth: Int?,
                current: DisplayMode?, modes: [DisplayMode], hdrCapable: Bool?) {
        self.id = id; self.isBuiltin = isBuiltin; self.isMain = isMain; self.mirrored = mirrored
        self.nativePixelWidth = nativePixelWidth; self.current = current; self.modes = modes; self.hdrCapable = hdrCapable
    }

    /// A missing mode is not a missing display. Unknown HDR is never promoted to true.
    init(row: MTJSON) throws {
        guard case let .object(r) = row, case let .number(id) = r["displayId"], let id = UInt32(exactly: id),
              case let .bool(builtin) = r["isBuiltin"], case let .bool(main) = r["isMain"],
              case let .bool(mirror) = r["mirrored"] else { throw DisplayError.invalidObservation }
        func integer(_ v: MTJSON?) -> Int? {
            if case let .number(n) = v { return Int(exactly: n) }; return nil
        }
        func mode(_ item: [String: MTJSON]) -> DisplayMode? {
            guard let id = integer(item["modeId"]), let width = integer(item["pixelWidth"]), width > 0,
                  let height = integer(item["pixelHeight"]), height > 0 else { return nil }
            let hz: Double = if case let .number(n) = item["refreshHz"] { n } else { 0 }
            return DisplayMode(id: id, width: width, height: height, hz: hz)
        }
        let modes: [DisplayMode] = if case let .array(list) = r["modes"] {
            list.compactMap { if case let .object(item) = $0 { mode(item) } else { nil } }
        } else { [] }
        let hdr: Bool? = if case let .bool(value) = r["isHDRCapable"] { value } else { nil }
        self.init(id: id, isBuiltin: builtin, isMain: main, mirrored: mirror, nativePixelWidth: integer(r["nativePixelWidth"]),
                  current: mode(r), modes: modes, hdrCapable: hdr)
    }
}

public enum ModeSelector {
    public static func target(in displays: [DisplayObservation]) -> DisplayObservation? {
        displays.first { !$0.isBuiltin && $0.isMain } ?? displays.first { !$0.isBuiltin }
    }

    public static func automatic(_ display: DisplayObservation) -> DisplayMode? {
        display.modes.filter { $0.width > 0 && $0.height > 0 && $0.hz > 0 && $0.hz <= 60 }.max { a, b in
            let nativeA = a.width == display.nativePixelWidth, nativeB = b.width == display.nativePixelWidth
            if nativeA != nativeB { return !nativeA }
            let areaA = Double(a.width) * Double(a.height), areaB = Double(b.width) * Double(b.height)
            if areaA != areaB { return areaA < areaB }
            if a.hz != b.hz { return a.hz < b.hz }
            if a == display.current { return false }; if b == display.current { return true }
            return a.id > b.id
        }
    }
}
