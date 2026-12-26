// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M09 · 文件: KeyboardMetrics.swift · 责任: 进程内存足迹测量（mach task_vm_info phys_footprint），供键盘打开开销验收

import Darwin
import Foundation

/// 进程内存足迹测量。
///
/// - Note: 用 `task_vm_info.phys_footprint`（与 Activity Monitor 的“内存”口径接近），
///   两次采样的差值用于验收“打开屏幕键盘内存增量 <30MB”。
public enum KeyboardMetrics {
    /// 读取当前进程的物理内存足迹。
    ///
    /// - Returns: `phys_footprint` 字节数；`task_info` 失败时返回 0。
    /// - Throws: 无。
    /// - Note: 纯读取，O(1)；可在主线程调用（只做一次 mach 系统调用）。
    public static func footprintBytes() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.phys_footprint)
    }

    /// 字节数换算为兆字节（MiB）。
    ///
    /// - Parameter bytes: 字节数。
    /// - Returns: `bytes / 1048576`。
    /// - Throws: 无。
    /// - Note: 纯函数；保留完整精度，由显示层决定小数位。
    public static func megabytes(_ bytes: Int) -> Double {
        Double(bytes) / 1_048_576.0
    }
}
