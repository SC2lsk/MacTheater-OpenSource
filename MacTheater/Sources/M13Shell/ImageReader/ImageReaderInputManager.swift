// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: ImageReader · 文件: ImageReaderInputManager.swift · 责任: 按配置启停手柄/键盘输入适配器
//
// 输入所有权约定：阅读器打开时，手柄与键盘由本模块接管；M13 侧只需在阅读器打开期间
// 吞掉原有的输入事件（见集成补丁），避免同一按键在文件页再触发一次“打开”。

import Foundation

@MainActor
final class ImageReaderInputManager {
    private weak var controller: ImageReaderController?
    private let config: ImageReaderConfig
    private var gamepad: ImageReaderGamepadInput?
    private var keyboard: ImageReaderKeyboardInput?

    init(controller: ImageReaderController, config: ImageReaderConfig) {
        self.controller = controller
        self.config = config
    }

    func start() {
        guard let controller else { return }
        if config.enableGamepad, gamepad == nil {
            let input = ImageReaderGamepadInput(controller: controller, config: config)
            gamepad = input
            input.start()
        }
        if config.enableKeyboard, keyboard == nil {
            let input = ImageReaderKeyboardInput(controller: controller)
            keyboard = input
            input.start()
        }
    }

    func stop() {
        gamepad?.stop()
        gamepad = nil
        keyboard?.stop()
        keyboard = nil
    }
}
