// SPDX-License-Identifier: GPL-3.0-or-later
import ContractKit
import SwiftUI

@MainActor public struct T18AlertLayer: View {
    @ObservedObject private var model: T18ShellModel
    @ObservedObject private var center: T18AlertCenter
    public init(model: T18ShellModel) { self.model = model; self.center = model.alerts }
    public var body: some View {
        if let a = center.current {
            if a.surface == .overlay {
                ZStack {
                    Color.black.opacity(0.72).ignoresSafeArea()
                    VStack(alignment: .leading, spacing: 20) {
                        Text(a.code).font(.headline).foregroundStyle(.secondary)
                        Text(verbatim: a.title).font(.largeTitle.bold()); Text(verbatim: a.detail).font(.title3)
                        let labels = [model.t("关闭", "Dismiss"), model.t("本次不再提醒", "Mute this session")] + (center.onAction == nil ? [] : a.actions.map(\.label))
                        ForEach(labels.indices, id: \.self) { i in T18Button(title: labels[i], focused: center.focus == i) { center.activate(i) } }
                    }.padding(32).frame(maxWidth: 680).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24)).padding()
                }.colorScheme(.dark)
            } else if center.inline {
                HStack { VStack(alignment:.leading) { Text(a.title).bold(); if !a.detail.isEmpty { Text(a.detail) } }
                    if let run = center.onAction { ForEach(a.actions, id:\.id) { action in Button(action.label) { center.dismiss(); run(action) } } }
                    Button("关闭") { center.dismiss() }
                }.padding().background(.regularMaterial,in:RoundedRectangle(cornerRadius:12)).padding()
                 .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.top)
            } else {
                Text(verbatim: a.title).font(.title3.bold()).foregroundStyle(.white).padding(.horizontal, 24).padding(.vertical, 12)
                    .background(.black.opacity(0.85), in: Capsule()).padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).allowsHitTesting(false)
            }
        }
    }
}
