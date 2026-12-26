// SPDX-License-Identifier: GPL-3.0-or-later
// 模块: MTApp · 首页麦克风 → 本机高精度语音模型 → CinemaAI
import AVFoundation
import Foundation
import M13Shell
import M14Ops

/// 首页语音按钮的 App 侧控制器。录音、静音检测、转写和 AI 发送都从一个状态机串行执行；
/// 首页只看到 `CinemaHomeVoiceState` 值，不接触原始音频或模型子进程。
@MainActor
final class CinemaVoiceController {
    private let ai: CinemaAI
    private let transcriber: (any VoiceTranscribing)?
    private var update: (@MainActor (CinemaHomeVoiceState?) -> Void)?
    private var runID: UUID?
    private var phase: CinemaHomeVoiceState.Phase = .listening
    private var recorder: AVAudioRecorder?
    private var audioURL: URL?
    private var recordingTask: Task<Void, Never>?
    private var preparationTask: Task<Void, Never>?
    private var stopRequested = false
    private var heardSpeech = false
    private var silentFor: TimeInterval = 0
    private var submittedAI = false

    private static let maximumSeconds: TimeInterval = 12
    private static let noSpeechSeconds: TimeInterval = 6
    private static let silenceSeconds: TimeInterval = 0.9
    private static let speechThreshold: Float = -38
    private static let quietThreshold: Float = -43

    init(ai: CinemaAI, transcriber: (any VoiceTranscribing)?) {
        self.ai = ai
        self.transcriber = transcriber
    }

    /// 点一下首页的麦克风按钮：先检查 AI 配置与模型，再请求麦克风并开始聆听。
    /// 回调是唯一的输出通道；取消时回调 nil，首页随即关闭语音卡片。
    func startHomeVoice(update: @escaping @MainActor (CinemaHomeVoiceState?) -> Void) {
        guard runID == nil else { return }
        self.update = update
        if let reason = ai.voiceUnavailableReason() {
            update(CinemaHomeVoiceState(phase: .failed, detail: reason))
            self.update = nil
            return
        }
        guard transcriber != nil else {
            update(CinemaHomeVoiceState(phase: .failed,
                                        detail: "内置语音模型未安装；请重新安装完整开发包。"))
            self.update = nil
            return
        }
        let run = UUID()
        runID = run
        phase = .listening
        stopRequested = false
        heardSpeech = false
        silentFor = 0
        submittedAI = false
        update(CinemaHomeVoiceState(
            phase: .listening,
            detail: "正在准备麦克风…点一下即同意把本机转写后的指令发送给已配置的 AI 服务。"))
        preparationTask = Task { @MainActor [weak self] in await self?.prepare(run) }
    }

    /// 用户说完了。只改变监视任务的条件，不在 UI 事件里同步停止录音或阻塞主线程。
    func stopHomeVoice() {
        guard phase == .listening else { return }
        stopRequested = true
        if recorder == nil {
            // Still waiting for the TCC prompt. Treat "说完了" as ending this attempt.
            cancelHomeVoice()
        }
    }

    /// 覆盖层里的取消。若 AI 已经接管本轮，取消对应的 AI 任务；原始音频和临时文件一并清掉。
    func cancelHomeVoice() {
        guard runID != nil || update != nil else { return }
        let wasSubmitted = submittedAI
        runID = nil
        submittedAI = false
        preparationTask?.cancel(); preparationTask = nil
        recordingTask?.cancel(); recordingTask = nil
        if recorder?.isRecording == true { recorder?.stop() }
        recorder = nil
        if let audioURL { try? FileManager.default.removeItem(at: audioURL) }
        audioURL = nil
        if wasSubmitted { ai.cancel() }
        let callback = update
        update = nil
        callback?(nil)
    }

    // MARK: - Permission + capture

    private func prepare(_ run: UUID) async {
        guard runID == run else { return }
        let granted = await requestMicrophone()
        guard runID == run, !Task.isCancelled else { return }
        guard granted else {
            fail(run, detail: "没有麦克风权限。请在「系统设置 → 隐私与安全性 → 麦克风」允许 MacTheater 后重试。")
            return
        }
        do {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("mactheater-voice-capture-\(run.uuidString).wav")
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
            ]
            let recorder = try AVAudioRecorder(url: url, settings: settings)
            recorder.isMeteringEnabled = true
            guard recorder.prepareToRecord(), recorder.record() else {
                throw NSError(domain: "MacTheater.Voice", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "无法启动麦克风。"])
            }
            audioURL = url
            self.recorder = recorder
            emit(.init(phase: .listening,
                       detail: "请直接说指令，例如「暂停播放」「返回首页」「现在下载到哪了」。说完会自动停止；语音只在本机转写，识别文字会发送给已配置的 AI 服务。"))
            startMonitoring(run)
        } catch {
            fail(run, detail: "无法使用麦克风：\(error.localizedDescription)")
        }
    }

    private func requestMicrophone() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        default: return false
        }
    }

    private func startMonitoring(_ run: UUID) {
        recordingTask?.cancel()
        let started = Date()
        recordingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                guard let self, self.runID == run, let recorder = self.recorder else { return }
                recorder.updateMeters()
                let level = recorder.averagePower(forChannel: 0)
                let elapsed = Date().timeIntervalSince(started)
                if level > Self.speechThreshold { self.heardSpeech = true }
                if self.heardSpeech {
                    if level > Self.quietThreshold { self.silentFor = 0 } else { self.silentFor += 0.08 }
                }
                let finished = self.stopRequested
                    || (self.heardSpeech && self.silentFor >= Self.silenceSeconds)
                    || elapsed >= Self.maximumSeconds
                    || (!self.heardSpeech && elapsed >= Self.noSpeechSeconds)
                if self.stopRequested || finished {
                    if self.stopRequested || self.heardSpeech || elapsed >= Self.maximumSeconds {
                        await self.finishListening(run)
                    } else {
                        recorder.stop(); self.recorder = nil
                        if let url = self.audioURL { try? FileManager.default.removeItem(at: url) }
                        self.audioURL = nil
                        self.fail(run, detail: "没有听到清晰语音，请再点一下麦克风重试。")
                    }
                    return
                }
            }
        }
    }

    private func finishListening(_ run: UUID) async {
        guard runID == run, let recorder else { return }
        recordingTask = nil
        recorder.stop()
        self.recorder = nil
        self.phase = .transcribing
        let url = audioURL
        emit(.init(phase: .transcribing,
                   detail: "正在用内置的离线语音模型把刚才的话转成文字；音频只在本机处理。"))
        guard let url, let data = try? Data(contentsOf: url) else {
            fail(run, detail: "没有录到音频，请再试一次。")
            return
        }
        try? FileManager.default.removeItem(at: url)
        audioURL = nil
        guard let transcriber else {
            fail(run, detail: "内置语音模型未安装；请重新安装完整开发包。")
            return
        }
        do {
            let text = try await transcriber.transcribe(wavData: data)
            guard runID == run else { return }
            await submit(run, text: text)
        } catch is CancellationError {
            guard runID == run else { return }
            fail(run, detail: "语音转写已取消。")
        } catch let error as LocalVoiceError {
            guard runID == run else { return }
            fail(run, detail: error.localizedDescription)
        } catch {
            guard runID == run else { return }
            fail(run, detail: "语音转写失败：\(error.localizedDescription)")
        }
    }

    private func submit(_ run: UUID, text: String) async {
        guard runID == run else { return }
        let transcript = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else {
            fail(run, detail: "没有听清语音指令，请再试一次。")
            return
        }
        if let reason = ai.voiceUnavailableReason() {
            fail(run, detail: reason, transcript: transcript)
            return
        }
        phase = .thinking
        emit(CinemaHomeVoiceState(phase: .thinking, transcript: transcript,
                                  detail: "已在本机识别，正在交给 AI 处理…"))
        submittedAI = true
        if let error = ai.sendVoice(transcript) {
            submittedAI = false
            fail(run, detail: error, transcript: transcript)
            return
        }
        while ai.busy, runID == run, !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
        }
        guard runID == run else { return }
        let reply = ai.answer.isEmpty ? ai.results.joined(separator: "\n") : ai.answer
        if ai.lastTurnWasSuccessful {
            succeed(run, transcript: transcript, reply: reply, detail: ai.status)
        } else {
            fail(run, detail: ai.status.isEmpty ? "AI 没有完成这条指令。" : ai.status,
                 transcript: transcript, reply: reply)
        }
    }

    // MARK: - Terminal updates

    private func emit(_ state: CinemaHomeVoiceState) {
        update?(state)
    }

    private func succeed(_ run: UUID, transcript: String, reply: String, detail: String) {
        guard runID == run else { return }
        let callback = update
        runID = nil; update = nil; submittedAI = false; recordingTask = nil; preparationTask = nil
        callback?(CinemaHomeVoiceState(phase: .done, transcript: transcript, reply: reply, detail: detail))
    }

    private func fail(_ run: UUID, detail: String, transcript: String = "", reply: String = "") {
        guard runID == run else { return }
        let callback = update
        runID = nil; update = nil; submittedAI = false; recordingTask = nil; preparationTask = nil
        callback?(CinemaHomeVoiceState(phase: .failed, transcript: transcript,
                                       reply: reply, detail: detail))
    }
}
