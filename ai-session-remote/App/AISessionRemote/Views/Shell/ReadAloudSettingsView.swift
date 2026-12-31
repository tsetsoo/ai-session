#if os(iOS)
import AISessionCore
import AVFoundation
import SwiftUI

/// Settings → Read Aloud & Voice: the speed, the voice used for the phone's language, how to get
/// a better one when only the basic voice is installed, and how Voice Mode sends.
struct ReadAloudSettingsView: View {
    @AppStorage(ReadAloudSettings.rateKey) private var rate = ReadAloudSettings.normalRate
    @AppStorage(VoiceModeSettings.autoSendKey) private var autoSend = true
    @AppStorage(VoiceModeSettings.pauseKey) private var pause = 2.0
    @AppStorage(VoiceModeSettings.soundsKey) private var sounds = true
    @AppStorage(VoiceModeSettings.progressKey) private var progress = true
    @AppStorage(VoiceModeSettings.summariesKey) private var summaries = true
    @AppStorage(VoiceModeSettings.otherChatsKey) private var otherChats = ChatNews.Scope.followed.rawValue
    @State private var voice: VoiceCandidate?

    private static let sample = "Here's how replies will sound. The fix is in `ReadAloud.swift`, and the tests pass."

    var body: some View {
        Form {
            Section {
                Picker("Speed", selection: $rate) {
                    ForEach(ReadAloudSettings.rates, id: \.value) { option in
                        Text(option.name).tag(option.value)
                    }
                }
                LabeledContent("Voice", value: voiceLabel)
                Button(isPreviewing ? "Stop" : "Preview") {
                    if isPreviewing {
                        ReadAloud.shared.stop()
                    } else {
                        ReadAloud.shared.read(id: Self.previewID, markdown: Self.sample)
                    }
                }
            } footer: {
                if voice.map({ $0.quality < .premium }) ?? true {
                    Text("For a more natural voice, download a Premium or Enhanced one in iOS Settings → Accessibility → Spoken Content → Voices. Read Aloud picks the best one installed.")
                }
            }
            Section {
                Toggle("Send When I Stop Talking", isOn: $autoSend)
                Picker("Pause Before Sending", selection: $pause) {
                    ForEach(VoiceModeSettings.pauses, id: \.value) { option in
                        Text(option.name).tag(option.value)
                    }
                }
                .disabled(!autoSend)
                Toggle("Sounds", isOn: $sounds)
                Toggle("Say What the Agent Is Doing", isOn: $progress)
                Toggle("Short Spoken Summaries", isOn: $summaries)
                Picker("Tell Me About Other Chats", selection: $otherChats) {
                    Text("Ones I’ve Messaged").tag(ChatNews.Scope.followed.rawValue)
                    Text("All").tag(ChatNews.Scope.all.rawValue)
                    Text("None").tag(ChatNews.Scope.none.rawValue)
                }
            } header: {
                Text("Voice Mode")
            } footer: {
                Text((autoSend
                    ? "Voice Mode is the waveform button in a chat. It sends what you said when you pause, reads the start of each reply (say “read more” for the rest), and stops reading when you talk over it. It reads the agent’s questions too: answer yes, no, or an option number. It keeps going with the screen locked: sounds mark your turn, a sent message and each step the agent takes, and now and then it says what the agent is doing. While Claude or Codex works it listens only for “tell it…”, “stop the agent” and “what is it doing?”. From any chat, “tell the hotel chat to run the tests” sends to another one: it says the chat’s name first, and “stop” cancels."
                    : "Voice Mode is the waveform button in a chat. End a message with “voice send now” to send it. It reads the start of each reply (say “read more” for the rest), and stops reading when you talk over it. It reads the agent’s questions too: answer yes, no, or an option number. It keeps going with the screen locked: sounds mark your turn, a sent message and each step the agent takes, and now and then it says what the agent is doing. While Claude or Codex works it listens only for “tell it…”, “stop the agent” and “what is it doing?”. From any chat, “tell the hotel chat to run the tests” sends to another one: it says the chat’s name first, and “stop” cancels.")
                    + (summaries ? " With short spoken summaries, Claude and Codex are asked to end each reply with one line to hear, and that is read instead of the start. The request shows in the terminal." : "")
                    + " Voice Mode can say when another chat finishes or has a question: one you sent something to by voice, or any. Ask “which chats need me?” at any time.")
            }
        }
        .skinnedList()
        .formStyle(.grouped)
        .navigationTitle("Read Aloud & Voice")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { voice = Self.currentVoice() }
        .onDisappear { if isPreviewing { ReadAloud.shared.stop() } }
    }

    private static let previewID = "settings.preview"
    private var isPreviewing: Bool { ReadAloud.shared.speakingID == Self.previewID }

    private var voiceLabel: String {
        guard let voice else { return "System" }
        switch voice.quality {
        case .premium: return "\(voice.name) (Premium)"
        case .enhanced: return "\(voice.name) (Enhanced)"
        case .basic: return "\(voice.name) (Basic)"
        }
    }

    private static func currentVoice() -> VoiceCandidate? {
        let candidates = AVSpeechSynthesisVoice.speechVoices().map(VoiceCandidate.init)
        return VoiceCandidate.best(for: AVSpeechSynthesisVoice.currentLanguageCode(), among: candidates, locale: .current)
    }
}
#endif
