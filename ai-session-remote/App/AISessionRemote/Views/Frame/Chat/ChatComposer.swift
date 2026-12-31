#if os(iOS)
import AISessionCore
import SwiftUI

/// How a voice answer to the agent's question went.
enum PromptAnswerResult: Equatable {
    case answered
    /// Another question took its place before the answer landed.
    case questionChanged
    case failed
}

/// How "stop the agent" went.
enum AgentInterruptResult: Equatable {
    case stopped(commandMayRun: Bool)
    /// Its screen doesn't show it working, so nothing was sent.
    case notWorking
    case unconfirmed
}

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
    /// Sends the draft for Voice Mode.
    let onVoiceSend: () -> Void
    let onQuickReply: (String) -> Void
    /// "Uploading photo…" or why the last one failed.
    var photoStatus: String?
    let voiceAvailable: Bool
    let voiceReady: Bool
    let latestReply: ConversationMessage?
    /// The agent's question on screen. Voice Mode reads it and takes the answer by voice.
    var prompt: TerminalPrompt?
    /// Answers `prompt` with an option, and the words for it when it takes them.
    var onAnswerPrompt: (TerminalPrompt, Int, String?) async -> PromptAnswerResult = { _, _, _ in .failed }
    /// The last send didn't go through; its words are still in the draft.
    var sendFailed = false
    /// The transcript right now, nil when it can't be loaded. A closure, because the progress
    /// loop outlives the view value it started from.
    var progressEntries: () -> [ConversationMessage]? = { nil }
    /// The agent is working and takes messages meanwhile, so Voice Mode listens for `BusyVoice`.
    var agentListens = false
    /// Sends words to the working agent; false when they weren't delivered.
    var onTell: (String) async -> Bool = { _ in false }
    var onInterrupt: () async -> AgentInterruptResult = { .notWorking }
    /// The running chats, for "tell the hotel chat to …".
    var voiceChats: () -> [VoiceChat] = { [] }
    /// Sends words to one of them.
    var onRelay: (VoiceChat, String) async -> RelayResult = { _, _ in .failed }
    /// How they are doing; nil while the hub can't be reached.
    var chatStates: () -> [ChatNews.Entry]? = { nil }

    /// This composer's claim on Voice Mode, which is one at a time across the app.
    @State private var voiceOwner = UUID()
    @State private var voiceCapture = Dictation()
    @State private var relay = VoiceRelay()
    @State private var voiceLease: UUID?
    @State private var lastSpokenReply: String?
    @State private var voicePreview = ""
    /// The part of the last reply not read yet, for "read more".
    @State private var voiceRest: VoiceRest?
    /// "Read more" was explained after a spoken summary: once is enough, every reply has more.
    @State private var explainedReadMore = false
    /// The question read out, so it is read once while it stays on screen.
    @State private var lastSpokenPrompt: String?
    /// The question answered by voice: further phrases don't answer it again (a second "yes"
    /// would type a stray "1" into the agent once the menu closes).
    @State private var answeredPrompt: String?
    /// Voice Mode sent the draft and its result hasn't been heard yet.
    @State private var voiceSending = false
    /// "Stop the agent" is under way: saying it again doesn't send more Escapes.
    @State private var stopping = false
    /// The agent finished or asked something while someone was talking. The rest of that
    /// sentence is neither a new message nor an answer.
    @State private var talkCutOffAt: ContinuousClock.Instant?
    /// The draft holds words Voice Mode couldn't send. What is said next isn't sent together
    /// with them unasked.
    @State private var unsentInDraft = false
    /// Those words, kept out of the draft while it takes the answer to a question.
    @State private var setAside: String?
    /// "What is it doing?" was asked; the progress loop answers.
    @State private var progressAsked = false
    /// "Stop the agent" worked: what it had written until then isn't read out as its reply.
    @State private var stoppedByVoice = false

    /// What the microphone is for. The listening loop starts afresh when this changes, so it
    /// never answers one question with the options of another.
    private enum Listening: Equatable {
        case off, turn, question(String)
        /// The agent works: only `BusyVoice` commands count.
        case busy
    }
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
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if voiceCapture.phase == .running { MicrophoneBars() }
                    Text(voicePreview.isEmpty ? voiceStatus : voicePreview)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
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
            restoreSetAside()
        }
        .onChange(of: voiceAvailable) { _, available in if !available { stopVoice() } }
        .onChange(of: connected) { _, connected in if !connected { stopVoice() } }
        .onChange(of: VoiceConversation.shared.isOn) { _, on in if !on { stopVoice() } }
        // The listening loop notices the reading start and listens on, for the user talking over it.
        .onChange(of: prompt?.signature) { _, signature in
            // Gone: the same question asked again later (the same command) is read again.
            if signature == nil { lastSpokenPrompt = nil }
            if signature != answeredPrompt { answeredPrompt = nil }
            speakPrompt()
        }
        .onChange(of: readyReply) { _, reply in
            // Working again: its next reply is read.
            if reply == nil { stoppedByVoice = false }
            guard voiceEnabled, let reply, reply.id != lastSpokenReply else { return }
            lastSpokenReply = reply.id
            guard !stoppedByVoice else { return }
            // A question on screen comes first; the reply before it is old news by then.
            guard prompt == nil else { return }
            let brief = SpokenSummary.brief(reply)
            let language = SpokenText.language(of: reply.text)
            voiceRest = brief.rest.map { VoiceRest(id: reply.id, text: $0, language: language) }
            var more = ""
            if brief.rest != nil {
                if reply.spoken == nil {
                    more = "\n\nThere’s more. Say “read more” to hear it."
                } else if !explainedReadMore {
                    explainedReadMore = true
                    more = "\n\nSay “read more” for the full reply."
                }
            }
            speak(brief.text + more, id: reply.id, language: reply.spoken.flatMap(SpokenText.language) ?? language)
        }
        .onChange(of: mode) { _, mode in
            if case .answering = mode {
                guard unsentInDraft, setAside == nil else { return }
                setAside = draft
                draft = ""
                unsentInDraft = false
            } else {
                restoreSetAside()
            }
        }
        .onChange(of: listening) { old, _ in
            if old == .busy { keepCutOffWords() }
        }
        .task(id: listening) {
            if listening != .off { await listenForVoice(busy: listening == .busy) }
        }
        .task(id: isWorking) {
            if isWorking { await reportProgress() }
        }
        .task(id: NewsTask(isOn: voiceEnabled, isTaken: isTaken)) {
            if voiceEnabled { await tellAboutOthers(isTaken: isTaken) }
        }
        .task(id: needsScreen) {
            // The hub's status lags behind an answer and ahead of the question on screen.
            guard needsScreen, (try? await Task.sleep(for: .seconds(4))) != nil else { return }
            speak("The agent is asking something I can’t read out. Answer it on screen.", id: Self.promptReadingID, language: nil)
        }
        .onChange(of: isSending) { _, sending in
            // The reply to what is sent now is read.
            if sending { stoppedByVoice = false }
            if !sending, draft.isEmpty { unsentInDraft = false }
            guard !sending, voiceSending else { return }
            voiceSending = false
            guard voiceEnabled else { return }
            if !sendFailed {
                VoiceSounds.play(.sent)
            } else if !ReadAloud.shared.isSpeaking {
                speak("That didn’t go through. Your words are in the message box.", id: Self.promptReadingID, language: nil)
            }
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

    /// A question the app can read is answered by voice; one it can't (only the terminal shows
    /// it) waits for the screen.
    private var listening: Listening {
        guard voiceEnabled, voiceAvailable, connected, !isSending, !attachmentsUploading, !focused else { return .off }
        if let prompt { return .question(prompt.signature) }
        if promptShowing { return .off }
        if voiceReady { return .turn }
        return agentListens ? .busy : .off
    }

    /// The agent has the turn, so Voice Mode is silent but for sounds and progress.
    private var isWorking: Bool {
        voiceEnabled && voiceAvailable && connected && !voiceReady && !promptShowing && !focused
    }

    /// A question only the terminal shows.
    private var needsScreen: Bool { voiceEnabled && connected && promptShowing && prompt == nil }

    private var voiceStatus: String {
        if let status = relay.status { return status }
        if focused { return "Voice Mode is paused while you type." }
        if prompt != nil {
            if case .answering = mode { return "Say what to tell it, then pause." }
            return ReadAloud.shared.isSpeaking ? "Reading the question…" : "Answer by voice: yes, no, or a number."
        }
        if promptShowing { return "Answer the prompt on screen to resume Voice Mode." }
        if listening == .busy { return "Working. Say “tell it…” or “stop the agent”." }
        if isWorking { return "Waiting for the agent…" }
        if ReadAloud.shared.isSpeaking { return "Reading the reply. Talk to interrupt." }
        if attachmentsUploading { return "Uploading attachments…" }
        if !voiceReady || isSending { return "Waiting for the agent…" }
        if voiceCapture.phase != .running { return "Starting the microphone…" }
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
                setUpRelay()
                lastSpokenPrompt = nil
                speakPrompt()
            } catch {
                dictationError = "Voice Mode couldn’t start: another app is using the microphone or speaker."
            }
        }
    }

    /// Ends Voice Mode if this composer has it, and anything it was hearing. Also tidies up
    /// after Voice Mode ended elsewhere (a call, another chat taking it).
    private func stopVoice() {
        if agentListens { keepTell() }
        relay.stop()
        voiceLease = nil
        voiceCapture.cancel()
        voicePreview = ""
        voiceRest = nil
        voiceSending = false
        talkCutOffAt = nil
        progressAsked = false
        stoppedByVoice = false
        explainedReadMore = false
        if voiceEnabled { VoiceConversation.shared.stop() }
    }

    private static let promptReadingID = "voice.prompt"
    private static let progressReadingID = "voice.progress"
    private static let relayReadingID = "voice.relay"
    private static let newsReadingID = "voice.news"

    private struct NewsTask: Equatable {
        let isOn: Bool, isTaken: Bool
    }

    /// Something in this chat comes before news of others.
    private var isTaken: Bool { focused || isSending || promptShowing || prompt != nil }

    /// Says when another chat finishes or has a question. Started anew when `isTaken` changes:
    /// a running task keeps the values this view had when it began.
    @MainActor
    private func tellAboutOthers(isTaken: Bool) async {
        let reading = ReadAloud.shared
        let room = VoiceNews.Room(
            speak: { speak($0, id: Self.newsReadingID, language: nil) },
            isSpeaking: { reading.speakingID == Self.newsReadingID },
            isReadingElse: { reading.isSpeaking && reading.speakingID != Self.newsReadingID },
            isTaken: { isTaken || relay.isPending || !voicePreview.isEmpty }
        )
        while !Task.isCancelled, voiceEnabled {
            VoiceNews.shared.step(chatStates(), scope: VoiceModeSettings.otherChats, in: room)
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    private func setUpRelay() {
        let reading = ReadAloud.shared
        relay.surroundings = VoiceRelay.Surroundings(
            speak: { if voiceEnabled { speak($0, id: Self.relayReadingID, language: nil) } },
            isSpeaking: { reading.speakingID == Self.relayReadingID },
            isReadingElse: { reading.isSpeaking && reading.speakingID != Self.relayReadingID },
            isHearing: { !voicePreview.isEmpty },
            isListening: { voiceCapture.phase == .running },
            deliver: onRelay,
            keep: keepUnsent,
            arrived: { if voiceEnabled { VoiceSounds.play(.sent) } }
        )
    }

    /// Words for another chat, or about a message waiting to go to one. `heard` is everything the
    /// recognizer confirmed, `phrase` the user's part of it.
    private func relayTakes(_ phrase: String, heard: String?, over reading: String?, confirmed: Bool, busy: Bool) -> Bool {
        var heard = heard
        if let said = heard, case let .send(message?) = VoiceCommand(said) { heard = message }
        if let heard, ChatNews.isAsked(heard, over: reading) {
            speak(VoiceNews.shared.answer(chatStates()), id: Self.relayReadingID, language: nil)
            return true
        }
        if let heard, let command = reading.map({ ChatVoice.command(in: heard, over: $0) }) ?? ChatVoice.command(heard),
           relay.start(command, among: voiceChats(), here: { sayHere($0, busy: busy) }) { return true }
        // These have their own meaning, also while a message waits.
        if VoiceCommand(phrase) == .stop { return false }
        if busy, let heard, (reading.map { BusyVoice.command(in: heard, over: $0) } ?? BusyVoice.command(heard)) != nil { return false }
        // With a question on screen, "yes" is its answer and not the rest of the message.
        return relay.hears(phrase, confirmed: confirmed, working: busy || prompt != nil, here: { sayHere($0, busy: busy) })
    }

    /// The chat named was the one on screen.
    private func sayHere(_ message: String, busy: Bool) {
        if prompt != nil || promptShowing || unsentInDraft {
            keepUnsent(message)
            speakWhenQuiet(Self.notSent)
        } else if busy {
            tellAgent(message)
        } else {
            draft = QuickAdd.text(typed: draft, dictated: message)
            sendVoiceDraft()
        }
    }

    private func speakPrompt() {
        guard voiceEnabled, let prompt, prompt.signature != lastSpokenPrompt else { return }
        lastSpokenPrompt = prompt.signature
        voiceRest = nil
        speak(PromptVoice.spoken(prompt), id: Self.promptReadingID, language: nil)
    }

    /// The answer to the question on screen. Only words the recognizer confirmed choose an
    /// option; the choice is said back, so a wrong one is heard at once.
    private func answerPrompt(_ phrase: String, _ prompt: TerminalPrompt, confirmed: Bool) {
        let answer = confirmed ? PromptVoice.answer(phrase, to: prompt) : .unknown
        switch answer {
        case .repeatQuestion:
            speak(PromptVoice.spoken(prompt), id: Self.promptReadingID, language: nil)
        case let .option(index, text):
            let option = prompt.options[index]
            let label = PromptVoice.label(option)
            let asksForWords = option.needsText && text == nil
            answeredPrompt = prompt.signature
            Task { @MainActor in
                // Said back once it went through, so what is heard is what happened.
                let result = await onAnswerPrompt(prompt, index, text)
                if result != .answered, answeredPrompt == prompt.signature { answeredPrompt = nil }
                switch result {
                case .answered:
                    speak(asksForWords ? "\(label). Say what to tell it." : "\(label).", id: Self.promptReadingID, language: nil)
                case .questionChanged:
                    // The new question is read out by itself.
                    break
                case .failed:
                    speak(text == nil ? "That didn’t go through. Try again."
                                      : "That didn’t go through. Your words are in the message box.",
                          id: Self.promptReadingID, language: nil)
                }
            }
        case .unknown:
            speak("Sorry, I didn’t catch that. Say yes, no, an option number, or repeat.", id: Self.promptReadingID, language: nil)
        }
    }

    private func speak(_ spoken: String, id: String, language: String?) {
        ReadAloud.shared.read(id: id, spoken: spoken, language: language)
    }

    /// While the agent works: a tick when it takes a step, and now and then what it is doing.
    @MainActor
    private func reportProgress() async {
        let clock = ContinuousClock()
        let start = clock.now
        var progress = VoiceProgress()
        progressAsked = false
        while !Task.isCancelled {
            let elapsed = (clock.now - start) / .seconds(1)
            if progressAsked {
                progressAsked = false
                speak(progress.answer(entries: progressEntries(), elapsed: elapsed), id: Self.progressReadingID, language: nil)
            } else if !ReadAloud.shared.isSpeaking, voicePreview.isEmpty {
                // Not over something being read, nor over the user; what is due is said afterwards.
                switch progress.update(entries: progressEntries(), elapsed: elapsed) {
                case .step: VoiceSounds.play(.step)
                case let .say(text) where VoiceModeSettings.progress: speak(text, id: Self.progressReadingID, language: nil)
                default: break
                }
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    /// Listens phrase after phrase until Voice Mode stops or listens for something else. `busy`:
    /// the agent is working, and only `BusyVoice` commands count. A phrase ends after a pause.
    /// While a reply is read the microphone stays on: the user talking over it stops the reading
    /// and is heard from their first word.
    @MainActor
    private func listenForVoice(busy: Bool) async {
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
        // The sound for the user's turn: once when listening begins, and after each reading.
        var turnSounded = false
        while !Task.isCancelled && voiceLease == lease {
            do {
                let reading = ReadAloud.shared.isSpeaking ? ReadAloud.shared.spokenText ?? "" : nil
                let bargeIn = reading.map(BargeIn.init(reading:))
                let pause = autoSend ? VoiceModeSettings.pause : VoiceModeSettings.phrasePause
                SpeechHints.names = ChatVoice.hints(for: voiceChats())
                try await capture.start()
                if bargeIn != nil {
                    turnSounded = false
                } else if !busy, !turnSounded {
                    turnSounded = true
                    VoiceSounds.play(.listening)
                }
                // The word where the user starts; nil while only the reply's echo is heard.
                var userFrom: Int? = bargeIn == nil ? 0 : nil
                var heard = ""
                var changedAt = clock.now
                var phraseBegan = clock.now
                var restart = false
                while capture.isRunning {
                    try await Task.sleep(for: .milliseconds(150))
                    guard voiceLease == lease else { return }
                    if let bargeIn, userFrom == nil {
                        if ReadAloud.shared.isSpeaking {
                            // The reply took over from a progress report: its echo has other words.
                            guard ReadAloud.shared.spokenText == reading else {
                                restart = true
                                break
                            }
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
                    } else if ReadAloud.shared.isSpeaking {
                        // A reply started being read: listen again, telling it apart from the user.
                        restart = true
                        break
                    }
                    let mine = BargeIn.suffix(of: capture.transcript, fromWord: userFrom ?? 0)
                    if mine != heard {
                        if heard.isEmpty { phraseBegan = clock.now }
                        heard = mine
                        voicePreview = mine
                        changedAt = clock.now
                    }
                    if !heard.isEmpty, clock.now - changedAt >= pause * pauseShare(after: heard, busy: busy) { break }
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
                if let cut = talkCutOffAt, !phrase.isEmpty {
                    talkCutOffAt = nil
                    if phraseBegan - cut < Self.cutOffTail {
                        phrase = ""
                        if !busy { speakWhenQuiet("Please say that again.") }
                    }
                }
                if !phrase.isEmpty, userFrom != nil,
                   relayTakes(phrase, heard: capture.finalTranscript, over: reading, confirmed: confirmed, busy: busy) {
                    capture.cancel()
                    voicePreview = ""
                    try await Task.sleep(for: .milliseconds(350))
                    continue
                }
                if busy {
                    let final = userFrom == nil ? nil : capture.finalTranscript
                    capture.cancel()
                    voicePreview = ""
                    // Talk in the room, or words the recognizer didn't confirm: nothing happens.
                    if let final { handleBusyVoice(final, over: reading) }
                    try await Task.sleep(for: .milliseconds(350))
                    continue
                }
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

    /// Half the pause after a complete command: nothing follows it. A little more in a long
    /// message, where people stop to think. An answer to a question keeps the full pause:
    /// "yes" may go on.
    private func pauseShare(after heard: String, busy: Bool) -> Double {
        var isCommand = ChatNews.isAsked(heard)
        switch VoiceCommand(heard) {
        case .send, .discard, .stop, .readMore: isCommand = true
        case .quiet, .dictate: break
        }
        if busy {
            switch BusyVoice.command(heard) {
            case .stopAgent, .progress, .stopVoiceMode: isCommand = true
            case .tell, nil: break
            }
        }
        if isCommand { return 0.5 }
        return heard.split(separator: " ").count > 20 ? 1.1 : 1
    }

    /// How long after such a cut a phrase may begin and still be the rest of it.
    private static let cutOffTail = Duration.seconds(4)

    /// The agent finished or asked something in the middle of a sentence. A "tell it …" is kept
    /// in the draft, as far as it was heard, and the user is told.
    private func keepCutOffWords() {
        guard voiceEnabled, !voicePreview.isEmpty else { return }
        talkCutOffAt = .now
        if keepTell() { speakWhenQuiet(Self.notSent) }
    }

    /// True in every state: over a question, "send message" says to answer that first.
    private static let notSent = "Your message wasn’t sent. It’s in the message box until you say “send message”."

    /// Puts a "tell it …" still being said in the draft.
    @discardableResult
    private func keepTell() -> Bool {
        guard case let .tell(message) = BusyVoice.command(voicePreview) else { return false }
        voicePreview = ""
        keepUnsent(message)
        return true
    }

    private func restoreSetAside() {
        guard let words = setAside else { return }
        setAside = nil
        draft = QuickAdd.text(typed: words, dictated: draft)
        unsentInDraft = true
    }

    private func keepUnsent(_ message: String) {
        // The draft takes an answer now; these words aren't part of it.
        if case .answering = mode {
            setAside = QuickAdd.text(typed: setAside ?? "", dictated: message)
            return
        }
        draft = QuickAdd.text(typed: draft, dictated: message)
        unsentInDraft = true
    }

    private func tellAgent(_ message: String) {
        stoppedByVoice = false
        Task { @MainActor in
            if await onTell(message) {
                guard voiceEnabled else { return }
                VoiceSounds.play(.sent)
                // Not over a question or reply that started meanwhile: it isn't read again.
                if !ReadAloud.shared.isSpeaking {
                    speak("Added. It will see it at its next step.", id: Self.progressReadingID, language: nil)
                }
            } else {
                // Kept even when Voice Mode ended meanwhile, e.g. with the connection.
                keepUnsent(message)
                speakWhenQuiet(Self.notSent)
            }
        }
    }

    /// After whatever is being read, or about to be: the reply or the question comes first.
    private func speakWhenQuiet(_ text: String) {
        Task { @MainActor in
            repeat { try? await Task.sleep(for: .milliseconds(500)) } while voiceEnabled && ReadAloud.shared.isSpeaking
            if voiceEnabled { speak(text, id: Self.progressReadingID, language: nil) }
        }
    }

    private func handleBusyVoice(_ heard: String, over reading: String?) {
        let command = reading.map { BusyVoice.command(in: heard, over: $0) } ?? BusyVoice.command(heard)
        switch command {
        case let .tell(message):
            tellAgent(message)
        case .stopVoiceMode:
            stopVoice()
        case .stopAgent:
            guard !stopping else { return }
            stopping = true
            // From now on: the status may say idle before the screen has settled.
            stoppedByVoice = true
            Task { @MainActor in
                let result = await onInterrupt()
                stopping = false
                if case .stopped = result {} else { stoppedByVoice = false }
                guard voiceEnabled else { return }
                switch result {
                case let .stopped(commandMayRun):
                    speak(commandMayRun ? "Stopped. A command may still be running." : "Stopped.", id: Self.progressReadingID, language: nil)
                case .notWorking:
                    speak("I can’t see it working, so I didn’t stop anything.", id: Self.progressReadingID, language: nil)
                case .unconfirmed:
                    // A question that came up meanwhile is being read out instead.
                    if !ReadAloud.shared.isSpeaking { speak("I couldn’t confirm that it stopped.", id: Self.progressReadingID, language: nil) }
                }
            }
        case .progress:
            progressAsked = true
        case nil:
            guard unsentInDraft, !draft.isEmpty else { return }
            switch VoiceCommand(heard) {
            case .send(nil):
                let message = draft
                draft = ""
                unsentInDraft = false
                tellAgent(message)
            case .discard:
                draft = ""
                unsentInDraft = false
            default: break
            }
        }
    }

    private func handleVoice(_ phrase: String, interrupting: Bool, confirmed: Bool) {
        let command = VoiceCommand(phrase, interrupting: interrupting)
        // A question on screen takes the phrase as its answer, unless it is words for an option.
        if let prompt, case .normal = mode {
            // Answered already: wait for the agent, not a second answer.
            if prompt.signature == answeredPrompt { return }
            switch command {
            case .stop: stopVoice()
            case .quiet: break
            // About the draft, never an answer.
            case .send(nil):
                speak("Answer the question first. Your message stays in the message box.", id: Self.promptReadingID, language: nil)
            case .discard:
                draft = ""
                unsentInDraft = false
            default: answerPrompt(phrase, prompt, confirmed: confirmed)
            }
            return
        }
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
            unsentInDraft = false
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
            let holdsUnsent = unsentInDraft && !draft.isEmpty
            draft = QuickAdd.text(typed: draft, dictated: text)
            if holdsUnsent {
                speak("Added to your unsent message. Say “send message” or “discard message”.", id: Self.promptReadingID, language: nil)
            } else if autoSend {
                sendVoiceDraft()
            }
        }
    }

    private func sendVoiceDraft() {
        if Self.canSend(mode: mode, draft: draft, connected: connected, promptShowing: promptShowing) {
            voiceSending = true
            onVoiceSend()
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

/// Moves with what the microphone hears, so silence and a dead microphone look different from
/// speech that isn't understood. Its own view: the level changes ten times a second.
private struct MicrophoneBars: View {
    private static let shares: [Float] = [0.6, 1, 0.75]

    var body: some View {
        let level = MicrophoneLevel.shared.value
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(Self.shares.indices, id: \.self) { index in
                Capsule()
                    .fill(DS.accentSolid)
                    .frame(width: 3, height: 3 + 9 * CGFloat(level * Self.shares[index]))
            }
        }
        .frame(height: 12, alignment: .bottom)
        .animation(.linear(duration: 0.1), value: level)
        .accessibilityHidden(true)
    }
}
#endif
