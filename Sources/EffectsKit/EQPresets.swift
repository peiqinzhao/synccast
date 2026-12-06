import Foundation

extension EffectsChain {
    /// Built-in presets; gains in dB for 32, 64, 128, 250, 500, 1k, 2k, 4k, 8k, 16k Hz.
    public static let presets: [EQPreset] = [
        EQPreset(name: "Flat",           gains: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        EQPreset(name: "Acoustic",       gains: [4, 4, 3, 1, 1.5, 1.5, 3, 3.5, 3, 2]),
        EQPreset(name: "Bass Boost",     gains: [6, 5, 4, 2.5, 1, 0, 0, 0, 0, 0]),
        EQPreset(name: "Bass Reducer",   gains: [-6, -5, -4, -2.5, -1, 0, 0, 0, 0, 0]),
        EQPreset(name: "Classical",      gains: [4, 3.5, 3, 2, -1, -1, 0, 2, 3, 3.5]),
        EQPreset(name: "Dance",          gains: [3.5, 6, 4.5, 0, 2, 3, 4.5, 4, 3, 0]),
        EQPreset(name: "Deep",           gains: [5, 3.5, 1.5, 1, 3, 2.5, 1.5, -2, -3.5, -4.5]),
        EQPreset(name: "Electronic",     gains: [4.5, 4, 1.5, 0, -2, 2, 1, 1.5, 4, 5]),
        EQPreset(name: "Hip-Hop",        gains: [5, 4.5, 1.5, 3, -1, -1, 1.5, -0.5, 2, 3]),
        EQPreset(name: "Jazz",           gains: [4, 3, 1.5, 2, -1.5, -1.5, 0, 1.5, 3, 3.5]),
        EQPreset(name: "Latin",          gains: [4.5, 3, 0, 0, -1.5, -1.5, -1.5, 0, 3, 4.5]),
        EQPreset(name: "Loudness",       gains: [6, 4, 0, 0, -2, 0, -1, -4, 4, 1]),
        EQPreset(name: "Lounge",         gains: [-3, -1.5, -0.5, 1.5, 4, 2.5, 0, -1.5, 2, 1]),
        EQPreset(name: "Piano",          gains: [3, 2, 0, 2.5, 3, 1.5, 3.5, 4.5, 3, 3.5]),
        EQPreset(name: "Pop",            gains: [-1.5, -1, 0, 2, 4, 4, 2, 0, -1, -1.5]),
        EQPreset(name: "R&B",            gains: [2.5, 7, 5.5, 1.5, -2.5, -1.5, 2.5, 3, 3, 4]),
        EQPreset(name: "Rock",           gains: [5, 4, 3, 1.5, -0.5, -1, 0.5, 2.5, 3.5, 4.5]),
        EQPreset(name: "Small Speakers", gains: [5.5, 4, 3.5, 2.5, 1, 0, -1.5, -2.5, -3.5, -4]),
        EQPreset(name: "Spoken Word",    gains: [-3.5, -0.5, 0, 0.5, 3.5, 4.5, 5, 4, 2.5, 0]),
        EQPreset(name: "Treble Boost",   gains: [0, 0, 0, 0, 0, 1, 2.5, 4, 5, 6]),
        EQPreset(name: "Treble Reducer", gains: [0, 0, 0, 0, 0, -1, -2.5, -4, -5, -6]),
        EQPreset(name: "Vocal Boost",    gains: [-1.5, -3, -3, 1.5, 4, 4, 3, 1.5, 0, -1.5]),
    ]

    /// The preset whose gains equal `gains`, if any (for showing the selected preset in the UI).
    public static func preset(matching gains: [Float]) -> EQPreset? {
        presets.first { $0.gains == gains }
    }
}
