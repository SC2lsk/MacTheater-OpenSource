// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import CoreGraphics
import ContractKit
import IOKit.graphics

/// All reads run on the main actor so NSScreen metadata is sampled consistently.
@MainActor public enum DisplayProbe {
    public static func snapshot(scenario: String = "unspecified") throws -> MTEvent {
        try event(rows: readRows(), kind: "snapshot", scenario: scenario)
    }

    static func readRows(includeModes: Bool = false) throws -> [MTJSON] {
        // An online display can be mirrored or asleep and not have an NSScreen.
        var capacity: UInt32 = 8
        var ids: [CGDirectDisplayID] = []
        while true {
            ids = Array(repeating: 0, count: Int(capacity))
            var count: UInt32 = 0
            let result = CGGetOnlineDisplayList(capacity, &ids, &count)
            guard result == .success else { throw NSError(domain: "M02Display.enumerate", code: Int(result.rawValue)) }
            if count < capacity { ids = Array(ids.prefix(Int(count))); break }
            guard capacity < 4096 else { throw NSError(domain: "M02Display.enumerate.limit", code: 1) }
            capacity *= 2
        }
        let screens = NSScreen.screens
        return ids.sorted().map { id in
            let screen = screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }
            let mode = CGDisplayCopyDisplayMode(id)
            let builtin = CGDisplayIsBuiltin(id) != 0
            let name = screen?.localizedName
            let namedTarget = name.map { $0.localizedCaseInsensitiveContains("JMGO") || $0.contains("坚果") }
            let edr = screen?.maximumPotentialExtendedDynamicRangeColorComponentValue
            let bits = screen?.depth.bitsPerSample
            let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
            let uuidText = uuid.map { CFUUIDCreateString(nil, $0) as String }
            let w = mode?.pixelWidth, h = mode?.pixelHeight
            var row: [String: MTJSON] = [
                "displayId": .number(Double(id)), "uuid": uuidText.map(MTJSON.string) ?? .null,
                "name": name.map(MTJSON.string) ?? .null, "isBuiltin": .bool(builtin),
                "role": .string(builtin ? "builtin" : namedTarget == true ? "targetJMGO" : "unidentifiedExternal"),
                "vendor": .number(Double(CGDisplayVendorNumber(id))), "model": .number(Double(CGDisplayModelNumber(id))),
                "isMain": .bool(CGDisplayIsMain(id) != 0), "active": .bool(CGDisplayIsActive(id) != 0),
                "asleep": .bool(CGDisplayIsAsleep(id) != 0), "mirrored": .bool(CGDisplayIsInMirrorSet(id) != 0),
                "modeId": mode.map { .number(Double($0.ioDisplayModeID)) } ?? .null,
                "pixelWidth": w.map { .number(Double($0)) } ?? .null, "pixelHeight": h.map { .number(Double($0)) } ?? .null,
                "refreshHz": mode.flatMap { $0.refreshRate > 0 ? .number($0.refreshRate) : nil } ?? .null,
                "scale": w.flatMap { width in h.map { .number(min(Double(width)/1920, Double($0)/1080)) } } ?? .null,
                "edrPotential": edr.map { .number(Double($0)) } ?? .null,
                "screenBitsPerSample": bits.map { .number(Double($0)) } ?? .null,
                "isHDRCapable": edr.flatMap { potential in bits.flatMap { $0 > 0 ? .bool(potential > 1 && $0 >= 10) : nil } } ?? .null
            ]
            if includeModes {
                let modes = CGDisplayCopyAllDisplayModes(id, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode] ?? []
                let nativeWidths = Set(modes.filter { $0.ioFlags & UInt32(kDisplayModeNativeFlag) != 0 }.map(\.pixelWidth))
                row["nativePixelWidth"] = nativeWidths.count == 1 ? nativeWidths.first.map { .number(Double($0)) } ?? .null : .null
                row["modes"] = .array(modes.map { mode in .object([
                    "modeId": .number(Double(mode.ioDisplayModeID)), "pixelWidth": .number(Double(mode.pixelWidth)),
                    "pixelHeight": .number(Double(mode.pixelHeight)), "refreshHz": mode.refreshRate > 0 ? .number(mode.refreshRate) : .null
                ]) })
            }
            return .object(row)
        }
    }

    static func event(rows: [MTJSON], kind: String, scenario: String, extra: [String: MTJSON] = [:]) -> MTEvent {
        var payload = extra
        payload["kind"] = .string(kind)
        payload["scenario"] = .string(scenario) // Operator label, not a detected wake reason.
        payload["displays"] = .array(rows)
        payload["headless"] = .bool(!rows.contains { $0["isBuiltin"]?.boolValue == false })
        return MTEvent(topic: "display.observation", payload: .object(payload))
    }
}
