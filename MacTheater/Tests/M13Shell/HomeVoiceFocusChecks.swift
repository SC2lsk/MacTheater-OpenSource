// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 文件: HomeVoiceFocusChecks.swift · 责任: 首页语音按钮可由手柄方向键到达并启动
import CoreKit
import Foundation

@MainActor enum HomeVoiceFocusChecks {
    private enum Issue: Error { case mismatch }

    static func run() async throws {
        let slots: [CinemaHomeItem?] = [.nas, .browser, .localFiles, .downloads, .phone, .add]
        guard CinemaHomeLayout.move(0, in: slots, direction: .up) == CinemaHomeLayout.settings,
              CinemaHomeLayout.move(CinemaHomeLayout.settings, in: slots, direction: .left) == CinemaHomeLayout.voice,
              CinemaHomeLayout.move(CinemaHomeLayout.voice, in: slots, direction: .right) == CinemaHomeLayout.settings,
              CinemaHomeLayout.move(CinemaHomeLayout.voice, in: slots, direction: .down) == 2,
              CinemaHomeLayout.move(CinemaHomeLayout.settings, in: slots, direction: .down) == 2
        else { throw Issue.mismatch }

        let session = ShellPageSession(webLinks: CinemaWebLinks(fileURL: nil), makeFiles: { _ in nil })
        session.openNAS = {}
        var starts = 0, stops = 0
        session.homeVoiceStart = { update in
            starts += 1
            update(CinemaHomeVoiceState(phase: .listening))
        }
        session.homeVoiceStop = { stops += 1 }

        _ = await session.handle(.move(.up))
        guard session.homeSelection == CinemaHomeLayout.settings else { throw Issue.mismatch }
        _ = await session.handle(.move(.left))
        guard session.resolvedHomeSelection == CinemaHomeLayout.voice else { throw Issue.mismatch }
        _ = await session.handle(.confirm)
        guard starts == 1, session.homeVoice?.phase == .listening,
              session.homeSelection == CinemaHomeLayout.voice else { throw Issue.mismatch }
        _ = await session.handle(.move(.down)) // 语音弹层打开时方向键不应离开顶栏
        guard session.homeSelection == CinemaHomeLayout.voice else { throw Issue.mismatch }
        _ = await session.handle(.back)
        guard session.homeVoice == nil, session.homeSelection == CinemaHomeLayout.voice else { throw Issue.mismatch }
        _ = await session.handle(.move(.down))
        guard session.homeSelection == 2 else { throw Issue.mismatch }
        _ = await session.handle(.move(.up))
        guard session.homeSelection == CinemaHomeLayout.settings else { throw Issue.mismatch }
        _ = await session.handle(.move(.left))
        _ = await session.handle(.confirm)
        guard starts == 2, session.homeVoice != nil else { throw Issue.mismatch }
        _ = await session.handle(.back)
        guard session.homeVoice == nil else { throw Issue.mismatch }
        session.cancelHomeVoice()
        await session.finish()
        guard stops == 0 else { throw Issue.mismatch } // 取消回调由宿主控制器负责；会话只清状态
        print("PASS home voice focus: ↑ settings → ← voice → A starts; overlay blocks grid navigation; down returns to top row")
    }
}
