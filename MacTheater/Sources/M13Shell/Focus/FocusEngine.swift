// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: FocusEngine.swift · 责任: 确定性的焦点选择及作用域记忆
import CoreGraphics
import Foundation

enum FocusMove: Equatable {
    case moved(String)
    case scrolled(String)
    /// 请求反馈的语义结果；由视图呈现轻微阻尼，焦点与滚动位置均不变。
    case boundary(String, FocusDirection)
    case empty
}

struct FocusEngine: Equatable {
    let items: [FocusItem]
    private(set) var scopes: [FocusScope]
    private(set) var currentID: String?
    private let scopeIndex: [String: Int]
    private let itemIndex: [String: Int]

    init(items: [FocusItem], scopes: [FocusScope], preferredID: String? = nil) {
        precondition(Set(items.map(\.id)).count == items.count, "页面内焦点 ID 必须唯一")
        precondition(Set(scopes.map(\.id)).count == scopes.count, "页面内 scope ID 必须唯一")
        self.items = items
        self.scopes = scopes
        self.scopeIndex = Dictionary(uniqueKeysWithValues: scopes.indices.map { (scopes[$0].id, $0) })
        self.itemIndex = Dictionary(uniqueKeysWithValues: items.indices.map { (items[$0].id, $0) })
        self.currentID = nil
        if let preferredID, let i = itemIndex[preferredID], focus(items[i]) { return }
        if let first = items.first(where: { item in scopeIndex[item.scopeID].map { scopes[$0].sees(item) } ?? false }) {
            _ = focus(first)
        }
    }

    @discardableResult
    private mutating func focus(_ item: FocusItem) -> Bool {
        guard item.available, let index = scopeIndex[item.scopeID] else { return false }
        var dest = scopes[index]
        dest.reveal(item)
        guard dest.sees(item) else { return false }
        dest.remember(item)
        scopes[index] = dest
        currentID = item.id
        return true
    }

    /// 恢复只发生在指定容器，优先显式目标、其次记忆、最后按声明顺序取可见首项。
    @discardableResult
    mutating func restore(in scopeID: String, preferredID: String? = nil) -> String? {
        guard let index = scopeIndex[scopeID] else { return nil }
        for id in [preferredID, scopes[index].rememberedID].compactMap({ $0 }) {
            if let i = itemIndex[id], items[i].scopeID == scopeID, focus(items[i]) { return currentID }
        }
        if let item = items.first(where: { scopes[index].sees($0) }) { _ = focus(item); return currentID }
        currentID = nil
        return nil
    }

    private func candidate(from origin: FocusItem, in source: FocusScope, direction: FocusDirection) -> FocusItem? {
        let center = source.projectedCenter(of: origin)
        var best: FocusItem?
        var bestScore = CGFloat.infinity
        // score 相同时保留声明顺序；不依赖字典顺序或屏幕像素舍入。
        for item in items where item.id != origin.id {
            guard let i = scopeIndex[item.scopeID], scopes[i].sees(item) else { continue }
            let point = scopes[i].projectedCenter(of: item)
            let dx = point.x - center.x, dy = point.y - center.y
            let horizontal = direction.axis == .horizontal
            let primary = direction.sign * (horizontal ? dx : dy)
            let cross = abs(horizontal ? dy : dx)
            guard primary > 0 else { continue }
            let local = source.id == item.scopeID
            // 按 M13 §5.3 字面将“主轴显著小于副轴”固定为严格小于一半；不开隐式跨容器路径。
            if !local && !(source.exits[direction]?.contains(item.scopeID) == true && primary < cross * 0.5) { continue }
            let score = (primary + 2 * cross) * (local ? 0.8 : 1.0)
            if score < bestScore { best = item; bestScore = score }
        }
        return best
    }

    @discardableResult
    mutating func move(_ direction: FocusDirection) -> FocusMove {
        guard let id = currentID, let n = itemIndex[id], let i = scopeIndex[items[n].scopeID] else { return .empty }
        let origin = items[n], source = scopes[i]
        if let item = candidate(from: origin, in: source, direction: direction), focus(item) { return .moved(item.id) }
        var next = source
        if next.page(direction) {
            // 按布局声明顺序聚焦新一屏中的第一项。不为没有目标的空白页牺牲现有焦点。
            if let item = items.first(where: { next.sees($0) && !source.sees($0) }) {
                scopes[i] = next
                if focus(item) { return .scrolled(item.id) }
                scopes[i] = source
            }
        }
        return .boundary(id, direction)
    }
}
