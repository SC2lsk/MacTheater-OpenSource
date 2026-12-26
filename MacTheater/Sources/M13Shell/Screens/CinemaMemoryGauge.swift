// SPDX-License-Identifier: GPL-3.0-or-later
import Darwin
import SwiftUI

struct CinemaMemorySnapshot {
    let used: UInt64
    let total: UInt64
    var fraction: Double { total > 0 ? Double(used) / Double(total) : 0 }
    var percentage: Int { Int((100 * fraction).rounded()) }

    static func system() -> Self? {
        let host = mach_host_self()
        defer { _ = mach_port_deallocate(mach_task_self_, host) }
        var pageSize: vm_size_t = 0
        guard host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }
        var stats = vm_statistics64_data_t()
        let capacity = MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) { words in
                host_statistics64(host, HOST_VM_INFO64, words, &count)
            }
        }
        guard result == KERN_SUCCESS, count >= capacity else { return nil }
        let total = ProcessInfo.processInfo.physicalMemory
        let anonymous = UInt64(stats.internal_page_count), purgeable = UInt64(stats.purgeable_count)
        // Estimate in-use physical RAM without counting reclaimable file cache or on-disk swap.
        let pages = anonymous - min(anonymous, purgeable) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
        return .init(used: min(total, pages * UInt64(pageSize)), total: total)
    }

    static func size(_ bytes: UInt64) -> String { String(format: "%.1f", Double(bytes) / 1_073_741_824) }
}

struct CinemaMemoryGauge: View {
    let scale: CGFloat
    private let mint = Color(red: 0.43, green: 0.96, blue: 0.82)

    var body: some View {
        TimelineView(.periodic(from: .now, by: 4)) { _ in
            gauge(CinemaMemorySnapshot.system())
        }
    }

    private func gauge(_ snapshot: CinemaMemorySnapshot?) -> some View {
        HStack(spacing: 9 * scale) {
            ZStack {
                Circle().fill(.white.opacity(0.11))
                if let snapshot { MemoryWedge(fraction: snapshot.fraction).fill(mint) }
                Circle().strokeBorder(.white.opacity(0.23))
            }.frame(width: 30 * scale, height: 30 * scale).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3 * scale) {
                Text(snapshot.map { "内存占用  \($0.percentage)%" } ?? "内存占用")
                    .font(.system(size: 13 * scale, weight: .semibold))
                Text(snapshot.map { "\(CinemaMemorySnapshot.size($0.used)) / \(CinemaMemorySnapshot.size($0.total)) GiB" } ?? "— / — GiB")
                    .font(.system(size: 12 * scale, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.65)).monospacedDigit()
            }.lineLimit(1)
        }
        .padding(.horizontal, 11 * scale).padding(.vertical, 7 * scale)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 11 * scale))
        .accessibilityElement(children: .combine)
        .accessibilityHint("系统物理内存估算，不含可回收的文件缓存")
    }
}

private struct MemoryWedge: Shape {
    let fraction: Double
    func path(in rect: CGRect) -> Path {
        guard fraction > 0 else { return Path() }
        if fraction >= 1 { return Path(ellipseIn: rect) }
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var path = Path()
        path.move(to: center)
        path.addArc(center: center, radius: min(rect.width, rect.height) / 2,
                    startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * fraction), clockwise: false)
        path.closeSubpath()
        return path
    }
}
