// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// `--role probe --audio` composition point. Does not open config, register listeners,
/// start the player, or write device settings. The app owns argument parsing and exit status.
public enum MTAudioProbe {
    public static func json(source: any MTAudioOutputSource = CoreAudioOutputSource()) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(source.snapshot())
    }
}
