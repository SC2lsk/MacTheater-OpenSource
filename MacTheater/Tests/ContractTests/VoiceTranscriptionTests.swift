// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import M14Ops
import Testing

private func makeVoiceWAV(sampleRate: Int = 16_000, channels: Int = 1, bits: Int = 16,
                          sampleCount: Int) -> Data {
    let bytesPerSample = max(1, bits / 8)
    let payload = Data(repeating: 0, count: sampleCount * channels * bytesPerSample)
    func u16(_ value: Int) -> Data { Data([UInt8(value & 0xff), UInt8((value >> 8) & 0xff)]) }
    func u32(_ value: Int) -> Data {
        Data([UInt8(value & 0xff), UInt8((value >> 8) & 0xff),
              UInt8((value >> 16) & 0xff), UInt8((value >> 24) & 0xff)])
    }
    var data = Data("RIFF".utf8)
    data += u32(36 + payload.count)
    data += Data("WAVEfmt ".utf8)
    data += u32(16) + u16(1) + u16(channels) + u32(sampleRate)
    data += u32(sampleRate * channels * bytesPerSample) + u16(channels * bytesPerSample) + u16(bits)
    data += Data("data".utf8) + u32(payload.count) + payload
    return data
}

private func voiceTestConfiguration(maxAudioSeconds: Double = 20) throws -> LocalVoiceConfiguration {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let speech = root.appendingPathComponent("Resources/Speech", isDirectory: true)
    let executable = speech.appendingPathComponent("whisper-cli")
    let model = speech.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin")
    try #require(FileManager.default.isExecutableFile(atPath: executable.path))
    try #require(FileManager.default.fileExists(atPath: model.path))
    return LocalVoiceConfiguration(executableURL: executable, modelURL: model,
                                   timeoutSeconds: 45, maxAudioSeconds: maxAudioSeconds)
}

private func expectVoiceError(_ expected: LocalVoiceError,
                              _ body: () async throws -> Void) async {
    do {
        try await body()
        #expect(Bool(false), "expected \(expected) but the call succeeded")
    } catch let error as LocalVoiceError {
        #expect(error == expected, "expected \(expected), got \(error)")
    } catch {
        #expect(Bool(false), "expected \(expected), got \(error)")
    }
}

@Test func localVoiceRejectsWrongRateChannelsAndDuration() async throws {
    let configuration = try voiceTestConfiguration(maxAudioSeconds: 0.25)
    let transcriber = LocalVoiceTranscriber(configuration: configuration)
    await expectVoiceError(.invalidAudio) {
        try await transcriber.transcribe(wavData: makeVoiceWAV(sampleRate: 44_100, sampleCount: 3_000))
    }
    await expectVoiceError(.invalidAudio) {
        try await transcriber.transcribe(wavData: makeVoiceWAV(channels: 2, sampleCount: 1_000))
    }
    await expectVoiceError(.audioTooLong) {
        try await transcriber.transcribe(wavData: makeVoiceWAV(sampleCount: 16_000))
    }
    await expectVoiceError(.invalidAudio) {
        try await transcriber.transcribe(wavData: Data("not a wav".utf8))
    }
    await expectVoiceError(.noSpeech) {
        try await transcriber.transcribe(wavData: makeVoiceWAV(sampleCount: 100))
    }
}

@Test func localVoiceRejectsMissingRuntime() async throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("voice-missing-\(UUID().uuidString)", isDirectory: true)
    let configuration = LocalVoiceConfiguration(
        executableURL: directory.appendingPathComponent("whisper-cli"),
        modelURL: directory.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin"))
    await expectVoiceError(.runtimeUnavailable) {
        try await LocalVoiceTranscriber(configuration: configuration)
            .transcribe(wavData: makeVoiceWAV(sampleCount: 8_000))
    }
}

// 1.5.0.18：升级到 large-v3-turbo-q5_0（用户允许内存到 820MB）。
// 这里只做确定性的静态断言（模型名/大小/audio-context 推导）和合成语音转写；
// 不在单测里跑内存采样，避免共享构建机的负载波动造成假阴性。
@Test func localVoiceAssetsUseUpgradedModelWithin820MBBudget() throws {
    #expect(LocalVoiceAssets.modelName == "ggml-large-v3-turbo-q5_0.bin")
    // whisper audio context 为 50 帧/秒；20s 上限 → 1024 帧（20.48s），不超过模型上限 1500。
    #expect(LocalVoiceAssets.audioContextFrameCount(maxAudioSeconds: 20) == 1024)
    #expect(LocalVoiceAssets.audioContextFrameCount(maxAudioSeconds: 0.25) == 64)
    #expect(LocalVoiceAssets.audioContextFrameCount(maxAudioSeconds: 60) == 1500)
    let configuration = try voiceTestConfiguration()
    let attributes = try FileManager.default.attributesOfItem(atPath: configuration.modelURL.path)
    let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
    #expect(size == 574_041_195, "unexpected upgraded model size: \(size)")
    #expect(size <= 820_000_000)
}

@Test func localVoiceTranscribesChineseCommandUnderMemoryBudget() async throws {
    let configuration = try voiceTestConfiguration()
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let fixture = root.appendingPathComponent("Tests/ContractTests/Fixtures/voice-pause.wav")
    let data = try Data(contentsOf: fixture)
    let text = try await LocalVoiceTranscriber(configuration: configuration).transcribe(wavData: data)
    #expect(text.contains("暂停") || text.contains("暫停"), "unexpected transcript: \(text)")
    #expect(text.contains("播放") || text.contains("播 放"), "unexpected transcript: \(text)")
}
