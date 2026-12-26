// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: M13 · 首页语音指令的展示状态（不持有麦克风或模型；由 MTApp 的控制器驱动）
import Foundation

/// The home page's voice-command overlay is intentionally a small, value-only bridge. The shell
/// target has no dependency on AppKit audio capture, the local model runtime, or the AI host.
public struct CinemaHomeVoiceState: Equatable, Sendable {
    public enum Phase: String, Equatable, Sendable {
        case listening, transcribing, thinking, done, failed
    }

    public var phase: Phase
    /// Text recognized on this Mac by the local speech model. Never contains raw audio.
    public var transcript: String
    /// The AI's final reply, when one was produced.
    public var reply: String
    /// Human-readable status or failure detail (never an API key or raw request body).
    public var detail: String

    public init(phase: Phase, transcript: String = "", reply: String = "", detail: String = "") {
        self.phase = phase
        self.transcript = transcript
        self.reply = reply
        self.detail = detail
    }

    public var isTerminal: Bool { phase == .done || phase == .failed }
}
