#if os(iOS)
import AISessionCore
import SwiftUI

enum ChatComposerMode: Equatable {
    case normal
    /// Typing the words for a prompt option that asks for them ("Type something").
    case answering(prompt: TerminalPrompt, option: Int)
}

/// The message field: grows with the text, send arrow inside, dictation beside it, and quick
/// replies above. While a question is on screen only its typed answer can be sent, so text
/// never lands in the agent's menu.
struct ChatComposer: View {
    @Binding var draft: String
    @Binding var focused: Bool
    @Binding var mode: ChatComposerMode
    let editor: ChatDraftEditorHandle
    let connected: Bool
    let promptShowing: Bool
    let isSending: Bool
    let attachmentsUploading: Bool
    /// A photo pasted into the field; nil where photos can't be sent.
    var onPastePhoto: ((PastedPhoto) -> Void)?
    let onSend: () -> Void
    let onQuickReply: (String) -> Void
    /// "Uploading photo…" or why the last one failed.
    var photoStatus: String?
    let voiceAvailable: Bool
    let voiceReady: Bool
    let latestReply: ConversationMessage?

    /// This composer's claim on Voice Mode, which is one at a time across the app.
    @State private var voiceOwner = UUID()
    @State private var voiceCapture = Dictation()
    @State private var voiceLease: UUID?
    @State private var lastSpokenReply: String?
    @State private var voicePreview = ""
    /// The part of the last reply not read yet, for "read more".
    @State private var voiceRest: VoiceRest?
    @AppStorage(VoiceModeSettings.autoSendKey) private var autoSend = true

    struct VoiceRest: Equatable {
        let id: String
        let text: String
        let language: String?
    }

    private var voiceEnabled: Bool {
        VoiceConversation.shared.isOn && VoiceConversation.shared.owner == voiceOwner
    }

    @State private var dictation = Dictation()
    @State private var typedBeforeDictation = ""
    @State private var dictationError: String?

    enum VoiceCommand: Equatable {
        /// `quiet`: only "stop", "wait" and the like, said over a reading to silence it.
        case send(String?), discard, stop, readMore, quiet, dictate(String)

        /// `interrupting`: the phrase was said over a reading. Otherwise "Skip." is an answer.
        init(_ phrase: String, interrupting: Bool = false) {
            let text = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
            let command = text.trimmingCharacters(in: CharacterSet(charactersIn: ".!?")).lowercased()
            switch command {
            case "send message", "send to agent", "voice send now": self = .send(nil)
            case "discard message": self = .discard
            case "stop voice mode": self = .stop
            case "read more", "read the rest", "keep reading", "continue reading": self = .readMore
            default:
                if interrupting, BargeIn.isOnlyStop(text) {
                    self = .quiet
                } else if let cue = text.range(of: #"(?i)(?<=\s)voice send now[.!?]*$"#, options: .regularExpression) {
                    var message = text[..<cue.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                    if message.last == "," {
                        message.removeLast()
                        message = message.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    self = message.isEmpty ? .dictate(phrase) : .send(message)
                } else {
                    self = .dictate(phrase)
                }
            }
        }
    }

    static let quickReplies = ["continue", "yes", "run the tests", "/compact"]

    static func canSend(mode: ChatComposerMode, draft: String, connected: Bool, promptShowing: Bool) -> Bool {
        guard connected, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if case .answering = mode { return true }
        return !promptShowing
    }

    private var sendEnabled: Bool {
        !isSending && !attachmentsUploading && Self.canSend(mode: mode, draft: draft, connected: connected, promptShowing: promptShowing)
    }

    var body: some View {
        VStack(spacing: 8) {
            if case let .answering(prompt, option) = mode {
                HStack {
                    Text("Answering: \(prompt.options[option].label)")
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                    Spacer()
                    Button("Cancel") { mode = .normal }
                        .font(.footnote)
                }
            } else {
                quickReplies
            }
            HStack(alignment: .bottom, spacing: 8) {
                Button(action: toggleDictation) {
                    Image(systemName: dictation.isRunning ? "stop.circle.fill" : "mic")
                        .font(.system(size: 20))
                        .frame(width: 32, height: 36)
                }
                .foregroundStyle(dictation.isRunning ? DS.accentSolid : .secondary)
                .accessibilityLabel(dictation.isRunning ? "Stop Dictation" : "Dictate")
                .disabled(voiceEnabled)

                Button(action: toggleVoice) {
                    Image(systemName: voiceEnabled ? "waveform.circle.fill" : "waveform.circle")
                        .font(.system(size: 22))
                        .frame(width: 32, height: 36)
                }
                .foregroundStyle(voiceEnabled ? DS.accentSolid : .secondary)
                .disabled(!voiceEnabled && (!voiceAvailable || !connected || dictation.isRunning))
                .accessibilityLabel(voiceEnabled ? "Stop Voice Mode" : "Start Voice Mode")

                ChatDraftEditor(text: $draft, focused: $focused, handle: editor, onPastePhoto: onPastePhoto)
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text(placeholder).foregroundStyle(.tertiary)
                                .padding(.horizontal, 12).padding(.vertical, 9)
                                .allowsHitTesting(false)
                        }
                    }
                    .padding(.trailing, 34)
                    .overlay(alignment: .bottomTrailing) {
                        Button(action: onSend) {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 28))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(DS.onAccent, sendEnabled ? DS.accentSolid : Color.secondary.opacity(0.4))
                        }
                        .disabled(!sendEnabled)
                        .accessibilityLabel(isSending ? "Sending" : "Send")
                        .padding(4)
                    }
                    .background((DS.surface ?? Color(uiColor: .secondarySystemGroupedBackground)), in: RoundedRectangle(cornerRadius: DS.radius(20)))
                    .overlay(RoundedRectangle(cornerRadius: DS.radius(20)).stroke(Color.secondary.opacity(0.25)))
            }
            if voiceEnabled {
                Text(voicePreview.isEmpty ? voiceStatus : voicePreview)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let photoStatus {
                Text(photoStatus).font(.footnote).foregroundStyle(.secondary)
            }
            if let dictationError {
                Text(dictationError).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(.bar)
        .onChange(of: dictation.isRunning) { _, running in ReadAloud.shared.isDictating = running }
        .onDisappear { ReadAloud.shared.isDictating = false }
        .onChange(of: dictation.transcript) { _, transcript in
            draft = QuickAdd.text(typed: typedBeforeDictation, dictated: transcript)
        }
        .onDisappear {
            dictation.cancel()
            stopVoice()
        }
        .onChange(of: voiceAvailable) { _, available in if !available { stopVoice() } }
        .onChange(of: connected) { _, connected in if !connected { stopVoice() } }
        .onChange(of: VoiceConversation.shared.isOn) { _, on in if !on { stopVoice() } }
        // The listening loop notices the reading start and listens on, for the user talking over it.
        .onChange(of: readyReply) { _, reply in
            guard voiceEnabled, let reply, reply.id != lastSpokenReply else { return }
            lastSpokenReply = reply.id
            let brief = SpokenText.brief(reply.text)
            let language = SpokenText.language(of: reply.text)
            voiceRest = brief.rest.map { VoiceRest(id: reply.id, text: $0, language: language) }
            let more = brief.rest == nil ? "" : "\n\nThere’s more. Say “read more” to hear it."
            speak(brief.text + more, id: reply.id, language: language)
        }
        .task(id: canListen) {
            if canListen { await listenForVoice() }
        }
    }

    private var placeholder: String {
        if case .answering = mode { return "Your answer…" }
        return "Message"
    }

    private var quickReplies: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Self.quickReplies, id: \.self) { reply in
                    Button(reply) { onQuickReply(reply) }
                        .font(.footnote)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(DS.chipFill, in: Capsule())
                }
            }
        }
        .disabled(isSending || attachmentsUploading || !connected || promptShowing)
        .opacity(isSending || attachmentsUploading || !connected || promptShowing ? 0.4 : 1)
    }

    private var readyReply: ConversationMessage? { voiceReady ? latestReply : nil }

    private var canListen: Bool {
        voiceEnabled && voiceAvailable && voiceReady && connected && !promptShowing
            && !isSending && !attachmentsUploading
    }

    private var voiceStatus: String {
        if promptShowing { return "Answer the prompt to resume Voice Mode." }
        if ReadAloud.shared.isSpeaking { return "Reading the reply. Talk to interrupt." }
        if attachmentsUploading { return "Uploading attachments…" }
        if !voiceReady || isSending { return "Waiting for the agent…" }
        return autoSend ? "Listening. Pause to send." : "End your message with “Voice send now.”"
    }

    private func toggleVoice() {
        if voiceEnabled {
            stopVoice()
        } else {
            dictation.cancel()
            ReadAloud.shared.stop()
            ReadAloud.shared.isDictating = false
            lastSpokenReply = latestReply?.id
            dictationError = nil
            do {
                try VoiceConversation.shared.start(owner: voiceOwner)
            } catch {
                dictationError = "Voice Mode couldn’t start: another app is using the microphone or speaker."
            }
        }
    }

    /// Ends Voice Mode if this composer has it, and anything it was hearing. Also tidies up
    /// after Voice Mode ended elsewhere (a call, another chat taking it).
    private func stopVoice() {
        voiceLease = nil
        voiceCapture.cancel()
        voicePreview = ""
        voiceRest = nil
        if voiceEnabled { VoiceConversation.shared.stop() }
    }

    private func speak(_ spoken: String, id: String, language: String?) {
        ReadAloud.shared.read(id: id, spoken: spoken, language: language)
    }

    /// Listens phrase after phrase until Voice Mode stops or can't listen (the agent is working,
    /// a prompt is showing). A phrase ends after a pause. While a reply is read the microphone
    /// stays on: the user talking over it stops the reading and is heard from their first word.
    @MainActor
    private func listenForVoice() async {
        let lease = UUID()
        voiceLease = lease
        let capture = voiceCapture
        capture.cancel()
        defer {
            if voiceLease == lease {
                capture.cancel()
                voicePreview = ""
                voiceLease = nil
            }
        }
        let clock = ContinuousClock()
        while !Task.isCancelled && voiceLease == lease {
            do {
                let bargeIn = ReadAloud.shared.isSpeaking ? BargeIn(reading: ReadAloud.shared.spokenText ?? "") : nil
                let pause = autoSend ? VoiceModeSettings.pause : VoiceModeSettings.phrasePause
                try await capture.start()
                // The word where the user starts; nil while only the reply's echo is heard.
                var userFrom: Int? = bargeIn == nil ? 0 : nil
                var heard = ""
                var changedAt = clock.now
                var restart = false
                while capture.isRunning {
                    try await Task.sleep(for: .milliseconds(150))
                    guard voiceLease == lease else { return }
                    if let bargeIn, userFrom == nil {
                        if ReadAloud.shared.isSpeaking {
                            guard let start = bargeIn.userStart(in: capture.transcript) else { continue }
                            ReadAloud.shared.stop()
                            userFrom = start
                        } else if let start = bargeIn.answerStart(in: capture.transcript) {
                            // A short answer over the reading's last words.
                            userFrom = start
                        } else {
                            // The reading ended by itself: listen afresh, without its echo.
                            restart = true
                            break
                        }
                    } else if bargeIn == nil, ReadAloud.shared.isSpeaking {
                        // A reply started being read: listen again, telling it apart from the user.
                        restart = true
                        break
                    }
                    let mine = BargeIn.suffix(of: capture.transcript, fromWord: userFrom ?? 0)
                    if mine != heard {
                        heard = mine
                        voicePreview = mine
                        changedAt = clock.now
                    }
                    if !heard.isEmpty, clock.now - changedAt >= pause { break }
                }
                if restart {
                    capture.cancel()
                    voicePreview = ""
                    continue
                }
                if capture.isRunning {
                    capture.stop()
                    let deadline = clock.now + .seconds(3)
                    while !capture.didFinish && clock.now < deadline && voiceLease == lease {
                        try await Task.sleep(for: .milliseconds(100))
                    }
                }
                guard !Task.isCancelled, voiceLease == lease else { return }
                // Act only on the final transcript. Said over a reading, the user's words are
                // found in it afresh (its words need not line up with the live ones). Without
                // a final one, or when it no longer tells the user from the echo, the words
                // only go into the draft for the user to check.
                var phrase = heard
                var confirmed = false
                if userFrom != nil, let final = capture.finalTranscript, !final.isEmpty {
                    if let bargeIn {
                        if let start = bargeIn.userStart(in: final) ?? bargeIn.answerStart(in: final) {
                            phrase = BargeIn.suffix(of: final, fromWord: start)
                            confirmed = true
                        }
                    } else {
                        phrase = final
                        confirmed = true
                    }
                }
                if userFrom == nil { phrase = "" }
                capture.cancel()
                voicePreview = ""
                if phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try await Task.sleep(for: .seconds(1))
                } else {
                    handleVoice(phrase, interrupting: bargeIn != nil, confirmed: confirmed)
                    // Let the send and reply state update before opening the microphone again.
                    try await Task.sleep(for: .milliseconds(350))
                }
            } catch is CancellationError {
                return
            } catch {
                dictationError = error.localizedDescription
                stopVoice()
                return
            }
        }
    }

    private func handleVoice(_ phrase: String, interrupting: Bool, confirmed: Bool) {
        let command = VoiceCommand(phrase, interrupting: interrupting)
        guard confirmed else {
            switch command {
            case let .dictate(text), let .send(text?): draft = QuickAdd.text(typed: draft, dictated: text)
            default: break
            }
            return
        }
        switch command {
        case .stop:
            stopVoice()
        case .discard:
            draft = ""
        case .quiet:
            break
        case .readMore:
            guard let rest = voiceRest else { return }
            voiceRest = nil
            speak(rest.text, id: rest.id, language: rest.language)
        case let .send(message):
            if let message { draft = QuickAdd.text(typed: draft, dictated: message) }
            sendVoiceDraft()
        case let .dictate(text):
            draft = QuickAdd.text(typed: draft, dictated: text)
            if autoSend { sendVoiceDraft() }
        }
    }

    private func sendVoiceDraft() {
        if Self.canSend(mode: mode, draft: draft, connected: connected, promptShowing: promptShowing) {
            onSend()
        }
    }

    private func toggleDictation() {
        if dictation.isRunning {
            dictation.stop()
            return
        }
        dictationError = nil
        ReadAloud.shared.stop()
        typedBeforeDictation = draft
        Task {
            do {
                try await dictation.start()
            } catch {
                dictationError = (error as? Dictation.Failure)?.errorDescription ?? Dictation.Failure.unavailable.errorDescription
            }
        }
    }
}
#endif
