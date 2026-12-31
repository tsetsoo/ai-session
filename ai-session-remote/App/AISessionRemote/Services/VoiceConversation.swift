#if os(iOS)
import AISessionCore
import AVFoundation
import Foundation
import Observation

/// Voice Mode, one at a time across the app: on while a chat's waveform button is on.
///
/// It holds one audio session from start to stop (`VoiceAudio`) so the microphone can listen
/// while a reply is read, and it plays silence on a loop so iOS keeps the app running with the
/// screen locked (the `audio` background mode): otherwise the app would be suspended while the
/// agent works and the microphone is off. A call or Siri taking the audio ends it.
@MainActor
@Observable
final class VoiceConversation {
    static let shared = VoiceConversation()

    private(set) var isOn = false
    /// The chat composer that has it; starting it in another chat moves it there.
    private(set) var owner: UUID?

    @ObservationIgnored private var keepAlive: AVAudioPlayer?

    private init() {
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
            guard (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue else { return }
            MainActor.assumeIsolated { VoiceConversation.shared.stop() }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                VoiceSounds.reset()
                VoiceConversation.shared.stop()
            }
        }
    }

    func start(owner: UUID) throws {
        if isOn {
            self.owner = owner
            return
        }
        try VoiceAudio.hold()
        keepAlive = Self.silence()
        keepAlive?.play()
        self.owner = owner
        VoiceNews.shared.restart()
        isOn = true
    }

    func stop() {
        guard isOn else { return }
        isOn = false
        owner = nil
        keepAlive?.stop()
        keepAlive = nil
        SpeechHints.names = []
        ReadAloud.shared.stop()
        // Heard with the screen locked too, e.g. when the connection drops.
        VoiceSounds.play(.ended)
        VoiceAudio.release(after: .milliseconds(Int(VoiceSounds.Sound.ended.length * 1000) + 100))
    }

    /// Silence, looped, at volume zero.
    private static func silence() -> AVAudioPlayer? {
        let player = try? AVAudioPlayer(data: VoiceSounds.silence())
        player?.numberOfLoops = -1
        player?.volume = 0
        return player
    }
}

/// The audio session while Voice Mode is on: speaking and listening at once, with the phone's
/// echo cancellation (voice processing) on the microphone and the loudspeaker rather than the
/// earpiece. AirPods work as headset. While it is held, dictation and Read Aloud leave the
/// session alone.
@MainActor
enum VoiceAudio {
    private(set) static var isHeld = false
    /// No sound came with echo cancellation on, only without: left off until Voice Mode starts
    /// again. `BargeIn` still tells a reading's echo from the user by its words.
    static var echoCancellationFails = false

    static func hold() throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetooth, .duckOthers])
        try audio.setActive(true)
        isHeld = true
        echoCancellationFails = false
    }

    /// Gives the session back. Reading or voice processing that was just stopped may still be
    /// running, and deactivating fails then, so it tries again for a moment. `delay` lets the
    /// closing sound finish.
    static func release(after delay: Duration) {
        guard isHeld else { return }
        isHeld = false
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            let audio = AVAudioSession.sharedInstance()
            for _ in 0..<5 {
                // Voice Mode started again meanwhile: the session is its own again.
                // Or dictation or Read Aloud has set it up for itself.
                guard !isHeld, audio.mode == .voiceChat else { return }
                do {
                    try audio.setActive(false, options: .notifyOthersOnDeactivation)
                    break
                } catch {
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            guard !isHeld, audio.mode == .voiceChat else { return }
            try? audio.setCategory(.soloAmbient, mode: .default, options: [])
        }
    }

    /// Echo cancellation on a speech engine's microphone, so a reply being read is not heard as
    /// the user. Called before the engine reads its input format (voice processing changes it).
    /// Read Aloud's own voice must stay loud, so other audio isn't ducked.
    static func prepare(_ engine: AVAudioEngine) {
        guard isHeld, !echoCancellationFails else { return }
        do {
            try engine.inputNode.setVoiceProcessingEnabled(true)
            engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
            // Voice processing runs input and output as one unit: the output needs its mixer.
            _ = engine.mainMixerNode
        } catch {}
    }
}

/// Talking over a reply that is being read. What the microphone hears then is the reply itself
/// (whatever echo cancellation misses) plus maybe the user, so the user is the words that are
/// not in the reply. The recognizer's slips on the echo are scattered through it, so it takes
/// three new words close together, or a stop word, to interrupt.
struct BargeIn {
    static let stopWords: Set<String> = ["stop", "wait", "skip", "enough", "pause", "quiet", "shush"]
    static let threshold = 3
    /// The new words must fall within this many words of each other.
    static let window = 4
    /// Numbers may come back as digits or as words, whichever way the reply wrote them.
    private static let numberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "twenty", "thirty", "forty", "fifty", "hundred", "thousand", "first", "second", "third",
    ]

    private let vocabulary: Set<String>
    /// The reading's last words: whatever is heard after their echo is the user.
    private let ending: [String]

    init(reading spoken: String) {
        let words = Self.words(in: spoken).map(\.word)
        vocabulary = Set(words)
        ending = Array(words.suffix(2))
    }

    private func isNew(_ word: String) -> Bool {
        !vocabulary.contains(word) && !word.contains(where: \.isNumber) && !Self.numberWords.contains(word)
    }

    /// The index of the word in `heard` where the user starts talking over the reading, or nil
    /// while it all sounds like the reply.
    func userStart(in heard: String) -> Int? {
        let words = Self.words(in: heard).map(\.word)
        let new = words.indices.filter { isNew(words[$0]) }
        if let stop = new.first(where: { Self.stopWords.contains(words[$0]) }) {
            return new.first { $0 >= stop - 2 } ?? stop
        }
        guard new.count >= Self.threshold else { return nil }
        for index in 0...(new.count - Self.threshold) where new[index + Self.threshold - 1] - new[index] < Self.window {
            return new[index]
        }
        return nil
    }

    /// After the reading ends by itself: a short answer said over its last words ("Yes"). It is
    /// what follows the echo of the reading's last words, even words the reading used too
    /// (a question ends "say yes, no, or a number"); failing that, the new words at the end.
    /// Nil when what was heard ends with the reading itself.
    func answerStart(in heard: String) -> Int? {
        let words = Self.words(in: heard).map(\.word)
        if ending.count == 2, words.count > 2 {
            for index in stride(from: words.count - 2, through: 0, by: -1)
            where words[index] == ending[0] && words[index + 1] == ending[1] {
                return index + 2 < words.count ? index + 2 : nil
            }
        }
        var start = words.count
        while start > 0, isNew(words[start - 1]) { start -= 1 }
        return start < words.count ? start : nil
    }

    /// `heard` from its `index`th word on, punctuation kept.
    static func suffix(of heard: String, fromWord index: Int) -> String {
        guard index > 0 else { return heard }
        let words = words(in: heard)
        guard index < words.count else { return "" }
        return String(heard[words[index].range.lowerBound...])
    }

    /// Just "stop", "wait a second", "okay stop reading" and the like: the user wanted quiet,
    /// not to say something to the agent.
    static func isOnlyStop(_ phrase: String) -> Bool {
        let filler: Set<String> = ["ok", "okay", "please", "reading", "it", "a", "second", "sec", "now", "that", "talking", "hold", "on", "thanks"]
        let words = words(in: phrase).map(\.word)
        return !words.isEmpty && words.contains(where: stopWords.contains)
            && words.allSatisfy { stopWords.contains($0) || filler.contains($0) }
    }

    static func words(in text: String) -> [(word: String, range: Range<String.Index>)] {
        var result: [(String, Range<String.Index>)] = []
        var start: String.Index?
        var index = text.startIndex
        func close(at end: String.Index) {
            if let begin = start {
                result.append((text[begin..<end].lowercased().replacingOccurrences(of: "’", with: "'"), begin..<end))
            }
            start = nil
        }
        while index < text.endIndex {
            let character = text[index]
            if character.isLetter || character.isNumber || character == "'" || character == "’" {
                if start == nil { start = index }
            } else {
                close(at: index)
            }
            index = text.index(after: index)
        }
        close(at: text.endIndex)
        return result
    }
}

/// Settings → Read Aloud → Voice Mode.
enum VoiceModeSettings {
    static let autoSendKey = "voice.autoSend"
    static let pauseKey = "voice.pause"
    static let soundsKey = "voice.sounds"
    static let progressKey = "voice.progress"
    static let summariesKey = "voice.summaries"
    static let otherChatsKey = "voice.otherChats"
    static let pauses: [(name: String, value: Double)] = [("Short", 1.5), ("Normal", 2), ("Long", 3)]

    static var autoSend: Bool { UserDefaults.standard.object(forKey: autoSendKey) as? Bool ?? true }
    static var sounds: Bool { UserDefaults.standard.object(forKey: soundsKey) as? Bool ?? true }
    static var progress: Bool { UserDefaults.standard.object(forKey: progressKey) as? Bool ?? true }
    static var summaries: Bool { UserDefaults.standard.object(forKey: summariesKey) as? Bool ?? true }
    static var otherChats: ChatNews.Scope {
        UserDefaults.standard.string(forKey: otherChatsKey).flatMap(ChatNews.Scope.init) ?? .followed
    }
    static var pause: Duration {
        let seconds = UserDefaults.standard.object(forKey: pauseKey) as? Double ?? 2
        return .milliseconds(Int(seconds * 1000))
    }
    /// The end of a phrase when the user sends by saying "voice send now".
    static let phrasePause = Duration.milliseconds(1400)
}
#endif
