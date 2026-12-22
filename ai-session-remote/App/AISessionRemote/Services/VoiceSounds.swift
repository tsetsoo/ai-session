#if os(iOS)
import AVFoundation
import Foundation

/// Voice Mode's short sounds, so it can be followed without looking: your turn to talk, message
/// sent, the agent took a step, Voice Mode ended. Settings → Read Aloud & Voice turns them off.
@MainActor
enum VoiceSounds {
    enum Sound: CaseIterable {
        case listening, sent, step, ended

        /// Notes played one after the other, in hertz; rising to begin, falling to end.
        fileprivate var notes: [Double] {
            switch self {
            case .listening: [659, 880]
            case .sent: [880]
            case .step: [440]
            case .ended: [659, 440]
            }
        }
        fileprivate var noteLength: Double { self == .step ? 0.05 : 0.11 }
        fileprivate var volume: Float { self == .step ? 0.25 : 0.5 }
        var length: Double { Double(notes.count) * noteLength }
    }

    private static var players: [Sound: AVAudioPlayer] = [:]

    static func play(_ sound: Sound) {
        guard VoiceModeSettings.sounds else { return }
        if players[sound] == nil { players[sound] = try? AVAudioPlayer(data: wav(samples(sound))) }
        guard let player = players[sound] else { return }
        player.volume = sound.volume
        player.currentTime = 0
        player.play()
    }

    /// After iOS restarts its audio services the old players are dead.
    static func reset() { players = [:] }

    private static let rate = 22050

    /// Each note fades in and out, so it doesn't click.
    static func samples(_ sound: Sound) -> [Int16] {
        let count = Int(sound.noteLength * Double(rate))
        let fade = Double(rate) * 0.01
        return sound.notes.flatMap { note in
            (0..<count).map { index in
                let edge = min(1, Double(min(index, count - 1 - index)) / fade)
                return Int16(sin(2 * .pi * note * Double(index) / Double(rate)) * edge * 0.8 * Double(Int16.max))
            }
        }
    }

    /// A mono 16-bit WAV file.
    static func wav(_ samples: [Int16]) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + samples.count * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(rate)); append(UInt32(rate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(samples.count * 2))
        samples.forEach { append($0) }
        return data
    }

    /// One second of silence.
    static func silence() -> Data { wav([Int16](repeating: 0, count: rate)) }
}
#endif
