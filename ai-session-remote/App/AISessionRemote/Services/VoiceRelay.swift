#if os(iOS)
import AISessionCore
import Foundation
import Observation

/// How a message for another chat went.
enum RelayResult: Equatable {
    /// It is in that chat's transcript.
    case sent
    /// Typed there, but the transcript doesn't show it.
    case unconfirmed
    /// A question is on its screen, where Return would pick an answer. Nothing was sent.
    case question
    case notRunning
    /// That computer's helper can't check for a question yet. Nothing was sent.
    case oldHelper(computer: String)
    case failed
}

/// A message on its way from Voice Mode to a chat that isn't on screen. The wrong agent getting
/// it is the danger, so the chat is named first and there is time to say "stop"; when two chats
/// fit the name it asks, and when none does nothing is sent.
@MainActor
@Observable
final class VoiceRelay {
    /// The composer's side: speech, microphone and message box.
    struct Surroundings {
        var speak: (String) -> Void = { _ in }
        /// The relay's own words are being read.
        var isSpeaking: () -> Bool = { false }
        /// Something else is being read.
        var isReadingElse: () -> Bool = { false }
        /// Words have been heard that aren't dealt with yet.
        var isHearing: () -> Bool = { false }
        /// The microphone is on: "stop" would be heard.
        var isListening: () -> Bool = { false }
        var deliver: (VoiceChat, String) async -> RelayResult = { _, _ in .failed }
        /// Puts words that weren't sent in the message box.
        var keep: (String) -> Void = { _ in }
        /// It is in the other chat.
        var arrived: () -> Void = {}
    }

    private enum State: Equatable {
        case idle
        case choosing(message: String, among: [VoiceChat])
        case waiting(chat: VoiceChat, message: String)
    }

    @ObservationIgnored var surroundings = Surroundings()
    private var state = State.idle
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var handedOverAt: ContinuousClock.Instant?
    @ObservationIgnored private let tick: Duration
    /// Quiet time to say "stop" in, and how long to wait for an answer or for a microphone.
    @ObservationIgnored private let grace: Duration
    @ObservationIgnored private let patience: Duration

    init(tick: Duration = .milliseconds(100), grace: Duration = .seconds(2), patience: Duration = .seconds(20)) {
        self.tick = tick
        self.grace = grace
        self.patience = patience
    }

    var isPending: Bool { state != .idle }

    var status: String? {
        switch state {
        case .idle: nil
        case .choosing: "Which chat? Say its name, or “cancel”."
        case let .waiting(chat, _): "Sending to \(chat.spokenName). Say “stop” to cancel."
        }
    }

    // MARK: - What is heard

    /// False when the words aren't for another chat after all.
    func start(_ command: ChatVoice.Command, among chats: [VoiceChat], here: (String) -> Void) -> Bool {
        let match = ChatVoice.find(command.name, among: chats)
        if match == .none, !command.isExplicit { return false }
        // Naming the next one means the last was right.
        if case let .waiting(chat, message) = state { handOver(message, to: chat) }
        reset()
        if command.isStop {
            surroundings.speak("I can only stop the agent of the chat on screen.")
            return true
        }
        switch match {
        case let .one(chat) where chat.isCurrent: here(command.message)
        case let .one(chat): wait(toSend: command.message, to: chat)
        case let .several(chats): ask(command.message, among: chats, again: false)
        case .none:
            surroundings.keep(command.message)
            surroundings.speak("I don’t know a \(command.name) chat. Your message is in the message box.")
        }
        return true
    }

    /// A phrase while a message waits. True when it was about that. `confirmed`: the recognizer
    /// stands by the words; others can only cancel. `working`: what is said may be for
    /// something else, talk in the room while the agent works or the answer to its question.
    func hears(_ phrase: String, confirmed: Bool, working: Bool, here: (String) -> Void) -> Bool {
        guard !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch state {
        case .idle:
            // "Stop", a moment too late, isn't a message for the chat on screen.
            guard let handedOverAt, ContinuousClock.now - handedOverAt < .seconds(5),
                  ChatVoice.cancels(phrase), phrase.split(separator: " ").count <= 3 else { return false }
            self.handedOverAt = nil
            surroundings.speak("Too late, it’s already on its way.")
            return true
        case let .choosing(message, chats):
            if ChatVoice.cancels(phrase) {
                cancel()
            } else if confirmed, let chat = ChatVoice.choice(phrase, from: chats) {
                reset()
                if chat.isCurrent { here(message) } else { wait(toSend: message, to: chat) }
            } else if working {
                return false
            } else {
                ask(message, among: chats, again: true)
            }
            return true
        case let .waiting(chat, message):
            if ChatVoice.cancels(phrase) {
                cancel()
                return true
            }
            guard confirmed, !working else { return false }
            // The rest of the message, after a pause for breath.
            wait(toSend: message + " " + phrase, to: chat)
            return true
        }
    }

    /// Voice Mode ended: what hasn't been sent goes to the message box.
    func stop() {
        giveUp(saying: nil)
        handedOverAt = nil
    }

    // MARK: - Steps

    private func cancel() {
        reset()
        surroundings.speak("Not sent.")
    }

    private func reset() {
        task?.cancel()
        task = nil
        state = .idle
    }

    private func giveUp(saying words: String?) {
        switch state {
        case .idle: return
        case let .choosing(message, _): surroundings.keep(message)
        case let .waiting(chat, message): surroundings.keep(Self.kept(message, for: chat))
        }
        reset()
        if let words { surroundings.speak(words) }
    }

    static func kept(_ message: String, for chat: VoiceChat) -> String { "For the \(chat.spokenName) chat: \(message)" }

    private func ask(_ message: String, among chats: [VoiceChat], again: Bool) {
        task?.cancel()
        state = .choosing(message: message, among: chats)
        let names = chats.map(\.spokenName)
        // "Which one" ends it, so a name said over the last words isn't taken for the echo.
        let question = names.count > 3
            ? "\(names.count) chats fit. Say more of the name."
            : names.dropLast().joined(separator: ", ") + ", or \(names.last ?? ""). Which one?"
        task = Task { [weak self] in
            guard let self, await self.sayThenWait(again ? "Sorry. \(question)" : question, quiet: self.patience) != nil else { return }
            self.giveUp(saying: "I didn’t send it. Your message is in the message box.")
        }
    }

    private func wait(toSend message: String, to chat: VoiceChat) {
        task?.cancel()
        state = .waiting(chat: chat, message: message)
        task = Task { [weak self] in
            guard let self, let heardOut = await self.sayThenWait("Sending to \(chat.spokenName).", quiet: self.grace) else { return }
            guard heardOut else {
                return self.giveUp(saying: "I didn’t send it. Your message is in the message box.")
            }
            self.task = nil
            self.state = .idle
            self.handOver(message, to: chat)
        }
    }

    /// Says `words`, again if something else is read over them, and waits until it has been quiet
    /// for `quiet` with the microphone on. False when that takes too long, nil when cancelled.
    private func sayThenWait(_ words: String, quiet: Duration) async -> Bool? {
        var said = false
        var silence = Duration.zero
        var waited = Duration.zero
        while silence < quiet {
            // Cancelled before its first step: "Not sent." has been said already.
            if Task.isCancelled { return nil }
            if surroundings.isReadingElse() {
                said = false
                silence = .zero
            } else if !said {
                surroundings.speak(words)
                said = true
                silence = .zero
            } else if surroundings.isSpeaking() {
                silence = .zero
            } else {
                if surroundings.isHearing() {
                    silence = .zero
                } else if surroundings.isListening() {
                    silence += tick
                }
                waited += tick
                if waited > quiet + patience * 2 { return false }
            }
            do { try await Task.sleep(for: tick) } catch { return nil }
        }
        return Task.isCancelled ? nil : true
    }

    private func handOver(_ message: String, to chat: VoiceChat) {
        handedOverAt = .now
        let surroundings = surroundings
        Task { @MainActor in
            let result = await surroundings.deliver(chat, message)
            if result == .sent { surroundings.arrived() }
            // Unconfirmed: it may well be there, so it isn't offered for sending again.
            if result != .sent, result != .unconfirmed { surroundings.keep(Self.kept(message, for: chat)) }
            while surroundings.isReadingElse() || surroundings.isSpeaking() || surroundings.isHearing() {
                try? await Task.sleep(for: .milliseconds(300))
            }
            surroundings.speak(Self.report(result, chat: chat))
        }
    }

    static func report(_ result: RelayResult, chat: VoiceChat) -> String {
        let name = chat.spokenName
        let kept = " Your message is in the message box."
        return switch result {
        case .sent: "Sent to \(name)."
        case .unconfirmed: "I couldn’t confirm that \(name) got it."
        case .question: "\(name) has a question first, so I didn’t send it." + kept
        case .notRunning: "\(name) isn’t running." + kept
        case let .oldHelper(computer): "The helper scripts on \(computer) need an update before I can send there." + kept
        case .failed: "I couldn’t reach \(name)." + kept
        }
    }
}

/// Types a message into a chat that isn't open here, and watches its transcript for it.
@MainActor
struct ChatSender {
    var exec: (String) async throws -> SSHExecResult
    /// The transcript, continuing from the entries given.
    var transcript: ([ConversationMessage]) async throws -> [ConversationMessage]
    var interval: Duration = .seconds(1)
    var tries = 20

    func send(_ message: String, to conversation: Conversation) async -> RelayResult {
        guard conversation.status != .waiting else { return .question }
        var entries: [ConversationMessage] = []
        do {
            entries = try await transcript([])
        } catch is RemoteConversations.NoTranscript {
            // Nothing said there yet.
        } catch is RemoteConversations.OldHelper, is RemoteConversations.ScriptMissing {
            return .oldHelper(computer: conversation.computer.name)
        } catch {
            return .failed
        }
        let before = entries.count
        let asks = VoiceModeSettings.summaries && SpokenSummary.isSupported(tool: conversation.tool)
        let command = TmuxCommandBuilder.reviewSend(
            tmuxName: conversation.tmuxName, message: asks ? SpokenSummary.asking(message) : message, unlessQuestion: true
        )
        // The connection may break after the message was typed: only the transcript can tell.
        if let result = try? await exec(command) {
            switch result.exitCode {
            case 0: break
            case TmuxCommandBuilder.reviewQuestionExitCode: return .question
            case TmuxCommandBuilder.reviewNoSessionExitCode: return .notRunning
            case 64, TmuxCommandBuilder.scriptMissingExitCode: return .oldHelper(computer: conversation.computer.name)
            default: return .failed
            }
        }
        for _ in 0..<tries {
            try? await Task.sleep(for: interval)
            if let newer = try? await transcript(entries) { entries = newer }
            if entries.dropFirst(before).contains(where: { $0.role == .user && $0.text.contains(message) }) { return .sent }
        }
        return .unconfirmed
    }
}
#endif
