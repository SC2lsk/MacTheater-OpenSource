// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit

/// An in-memory UI cue, independent of the media player's output, volume and lifetime.
@MainActor final class FileFocusCue {
    private var sound: NSSound?

    func play() {
        if let enabled = UserDefaults.standard.object(forKey: "com.apple.sound.uiaudio.enabled") as? Bool, !enabled { return }
        if sound == nil { sound = NSSound(data: Self.waveform) }
        // Fast repeats retrigger instead of stacking audio or queuing delayed cues.
        sound?.stop()
        sound?.play()
    }

    func stop() { sound?.stop() }

    /// 76 ms two-partial pulse with a soft attack and a smooth tail (16-bit mono PCM).
    private static let waveform: Data = {
        let sampleRate = 22_050, frameCount = 1_676
        var data = Data()
        func write<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8); write(UInt32(36 + 2 * frameCount))
        data.append(contentsOf: "WAVEfmt ".utf8); write(UInt32(16)); write(UInt16(1)); write(UInt16(1))
        write(UInt32(sampleRate)); write(UInt32(sampleRate * 2)); write(UInt16(2)); write(UInt16(16))
        data.append(contentsOf: "data".utf8); write(UInt32(2 * frameCount))
        let attack = 190
        for i in 0..<frameCount {
            let t = Double(i) / Double(sampleRate)
            let onset = min(1, Double(i) / Double(attack))
            let tail = min(1, Double(frameCount - 1 - i) / Double(frameCount - 1 - attack))
            let envelope = pow(sin(onset * .pi / 2), 2) * pow(tail, 2)
            let tone = 0.82 * sin(2 * .pi * 523.25 * t) + 0.18 * sin(2 * .pi * 784 * t)
            write(Int16((1_900 * envelope * tone).rounded()))
        }
        return data
    }()
}
