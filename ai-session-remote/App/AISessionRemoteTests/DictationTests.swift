import AVFoundation
import XCTest
@testable import AISessionRemote

@MainActor
final class DictationTests: XCTestCase {
    func testVoiceRecognizesStandaloneAndCombinedSendCues() {
        XCTAssertEqual(ChatComposer.VoiceCommand(" Send message. "), .send(nil))
        XCTAssertEqual(ChatComposer.VoiceCommand("Discard message!"), .discard)
        XCTAssertEqual(ChatComposer.VoiceCommand("Stop voice mode."), .stop)
        XCTAssertEqual(ChatComposer.VoiceCommand("Run the tests, voice send now."), .send("Run the tests"))
        XCTAssertEqual(ChatComposer.VoiceCommand("Summarize the diff. Voice send now!"), .send("Summarize the diff."))
        XCTAssertEqual(ChatComposer.VoiceCommand("Send to agent."), .send(nil))
        XCTAssertEqual(ChatComposer.VoiceCommand("Use `git status`, voice send now."), .send("Use `git status`"))
        XCTAssertEqual(ChatComposer.VoiceCommand("# Heading, voice send now."), .send("# Heading"))
        let ending = "This is the text to send to agent."
        XCTAssertEqual(ChatComposer.VoiceCommand(ending), .dictate(ending))
        let ordinary = "Show how to send to agent instances."
        XCTAssertEqual(ChatComposer.VoiceCommand(ordinary), .dictate(ordinary))
        let prose = "Explain when I should send message events."
        XCTAssertEqual(ChatComposer.VoiceCommand(prose), .dictate(prose))
    }

    func testVoiceRecognizesReadMoreAndQuiet() {
        XCTAssertEqual(ChatComposer.VoiceCommand("Read more."), .readMore)
        XCTAssertEqual(ChatComposer.VoiceCommand("keep reading"), .readMore)
        XCTAssertEqual(ChatComposer.VoiceCommand("Stop.", interrupting: true), .quiet)
        XCTAssertEqual(ChatComposer.VoiceCommand("Okay, wait a second.", interrupting: true), .quiet)
        // Not over a reading, "Skip." answers the agent.
        XCTAssertEqual(ChatComposer.VoiceCommand("Skip."), .dictate("Skip."))
        XCTAssertEqual(ChatComposer.VoiceCommand("Stop the server.", interrupting: true), .dictate("Stop the server."))
    }

    func testBargeInIgnoresTheReplysOwnEcho() {
        let bargeIn = BargeIn(reading: "It’s fixed: the flaky test had 3 retries. The cause was a race in status dot py, so I open a P R.")
        XCTAssertNil(bargeIn.userStart(in: "It's fixed: the flaky test had three retries. The cause"))
        // Recognition slips scattered through the echo are not the user.
        XCTAssertNil(bargeIn.userStart(in: "It's fixed the flaky tent had three retries the clause was a race in status dot pie"))
        XCTAssertEqual(bargeIn.userStart(in: "It's fixed the flaky test. Wait"), 5)
        XCTAssertEqual(bargeIn.userStart(in: "It's fixed the flaky test now merge it instead"), 5)
    }

    func testAShortAnswerOverTheReadingsEndIsKept() {
        let bargeIn = BargeIn(reading: "Should I open the PR?")
        XCTAssertEqual(bargeIn.answerStart(in: "Should I open the PR? Yes"), 5)
        XCTAssertNil(bargeIn.answerStart(in: "Should I open the PR?"))
        let question = BargeIn(reading: "Do you want to proceed?\n1: Yes.\n2: No.\nSay yes, no, or a number.")
        XCTAssertEqual(question.answerStart(in: "Do you want to proceed 1 yes 2 no say yes no or a number. Yes."), 15)
        XCTAssertNil(question.answerStart(in: "Do you want to proceed 1 yes 2 no say yes no or a number."))
    }

    func testBargeInKeepsOnlyTheUsersWords() {
        let heard = "Fixed the flaky test. Now open a PR, please."
        XCTAssertEqual(BargeIn.suffix(of: heard, fromWord: 4), "Now open a PR, please.")
        XCTAssertEqual(BargeIn.suffix(of: heard, fromWord: 0), heard)
        XCTAssertEqual(BargeIn.suffix(of: heard, fromWord: 40), "")
        XCTAssertEqual(BargeIn.suffix(of: "It’s done. Don’t merge", fromWord: 2), "Don’t merge")
    }

    func testFinalTranscriptIsSeparateFromTheLivePreview() async throws {
        let fake = FakeSession()
        let dictation = Dictation(makeSession: { fake })
        try await dictation.start()
        fake.emit("Send message")
        XCTAssertNil(dictation.finalTranscript)
        dictation.stop()
        XCTAssertFalse(dictation.didFinish)
        fake.emit("Send message events", final: true)
        XCTAssertEqual(dictation.finalTranscript, "Send message events")
        XCTAssertTrue(dictation.didFinish)
    }

    private struct BeginFailed: Error {}

    private final class FakeSession: SpeechSession {
        /// Answer authorization at once; nil holds it until `grant(_:)`.
        var immediateAnswer: Bool? = true
        var failBegin = false
        private(set) var pendingAuthorization: CheckedContinuation<Bool, Never>?
        private(set) var beginCount = 0
        private(set) var finishCount = 0
        private(set) var cancelCount = 0
        private var onResult: (@MainActor (String?, Bool) -> Void)?

        func authorize() async -> Bool {
            if let immediateAnswer { return immediateAnswer }
            return await withCheckedContinuation { pendingAuthorization = $0 }
        }

        func grant(_ allowed: Bool) {
            pendingAuthorization?.resume(returning: allowed)
            pendingAuthorization = nil
        }

        /// Hold `begin` (e.g. a model download) until `releaseBegin()`.
        var holdBegin = false
        private(set) var pendingBegin: CheckedContinuation<Void, Never>?

        func begin(onResult: @escaping @MainActor (String?, Bool) -> Void) async throws {
            beginCount += 1
            if holdBegin { await withCheckedContinuation { pendingBegin = $0 } }
            if failBegin { throw BeginFailed() }
            self.onResult = onResult
        }

        func releaseBegin() {
            pendingBegin?.resume()
            pendingBegin = nil
        }

        func finish() { finishCount += 1 }
        func cancel() { cancelCount += 1 }

        /// What the recognizer would deliver (it keeps delivering after finish or cancel).
        func emit(_ text: String, final: Bool = false) {
            onResult?(text, final)
        }
    }

    private final class Counter {
        var value = 0
    }

    private func makeDictation(_ fake: FakeSession, made: Counter = Counter()) -> Dictation {
        Dictation(makeSession: {
            made.value += 1
            return fake
        })
    }

    /// Lets a start that is waiting for permission reach that point.
    private func waitForAuthorization(_ fake: FakeSession) async {
        while fake.pendingAuthorization == nil { await Task.yield() }
    }

    func testStartListensAndCollectsTheTranscript() async throws {
        let fake = FakeSession()
        let dictation = makeDictation(fake)
        try await dictation.start()
        XCTAssertEqual(dictation.phase, .running)
        fake.emit("call the")
        fake.emit("call the Bansko hotel")
        XCTAssertEqual(dictation.transcript, "call the Bansko hotel")
    }

    func testSecondStartWhileWaitingForPermissionIsIgnored() async throws {
        let fake = FakeSession()
        fake.immediateAnswer = nil
        let made = Counter()
        let dictation = makeDictation(fake, made: made)
        let first = Task { try await dictation.start() }
        await waitForAuthorization(fake)
        XCTAssertTrue(dictation.isRunning, "starting counts as running")

        try await dictation.start()
        fake.grant(true)
        try await first.value

        XCTAssertEqual(made.value, 1)
        XCTAssertEqual(fake.beginCount, 1)
        XCTAssertEqual(dictation.phase, .running)
    }

    func testStopWhileWaitingForPermissionNeverTurnsTheMicOn() async throws {
        let fake = FakeSession()
        fake.immediateAnswer = nil
        let dictation = makeDictation(fake)
        let start = Task { try await dictation.start() }
        await waitForAuthorization(fake)

        dictation.stop()
        fake.grant(true)
        try await start.value

        XCTAssertEqual(fake.beginCount, 0)
        XCTAssertEqual(dictation.phase, .idle)
    }

    func testStopLetsTheFinalResultLand() async throws {
        let fake = FakeSession()
        let dictation = makeDictation(fake)
        try await dictation.start()
        fake.emit("call the bansko")

        dictation.stop()
        XCTAssertEqual(dictation.phase, .idle)
        XCTAssertEqual(fake.finishCount, 1)
        fake.emit("Call the Bansko hotel.", final: true)

        XCTAssertEqual(dictation.transcript, "Call the Bansko hotel.")
        XCTAssertEqual(fake.cancelCount, 1, "torn down after the final result")
    }

    func testCancelDropsLateResults() async throws {
        let fake = FakeSession()
        let dictation = makeDictation(fake)
        try await dictation.start()
        fake.emit("call the bansko")

        dictation.cancel()
        fake.emit("Call the Bansko hotel.", final: true)

        XCTAssertEqual(dictation.transcript, "call the bansko")
        XCTAssertEqual(dictation.phase, .idle)
        XCTAssertEqual(fake.cancelCount, 1)
        XCTAssertEqual(fake.finishCount, 0)
    }

    func testFinalResultWhileListeningEndsTheRun() async throws {
        let fake = FakeSession()
        let dictation = makeDictation(fake)
        try await dictation.start()
        fake.emit("done", final: true)
        XCTAssertEqual(dictation.phase, .idle)
        XCTAssertEqual(fake.cancelCount, 1)
    }

    func testRefusedPermissionThrowsAndStaysOff() async {
        let fake = FakeSession()
        fake.immediateAnswer = false
        let dictation = makeDictation(fake)
        do {
            try await dictation.start()
            XCTFail("expected notAllowed")
        } catch {
            XCTAssertEqual(error as? Dictation.Failure, .notAllowed)
        }
        XCTAssertEqual(fake.beginCount, 0)
        XCTAssertEqual(dictation.phase, .idle)
    }

    func testUnavailableMicrophoneThrowsAndStaysOff() async {
        let fake = FakeSession()
        fake.failBegin = true
        let dictation = makeDictation(fake)
        do {
            try await dictation.start()
            XCTFail("expected unavailable")
        } catch {
            XCTAssertEqual(error as? Dictation.Failure, .unavailable)
        }
        XCTAssertEqual(dictation.phase, .idle)
    }

    func testStopWhileTheSessionIsStartingTurnsItOff() async throws {
        let fake = FakeSession()
        fake.holdBegin = true
        let dictation = makeDictation(fake)
        let start = Task { try await dictation.start() }
        while fake.pendingBegin == nil { await Task.yield() }

        dictation.stop()
        fake.releaseBegin()
        try await start.value

        XCTAssertEqual(dictation.phase, .idle)
        XCTAssertGreaterThanOrEqual(fake.cancelCount, 1, "the stop reaches the starting session")
        fake.emit("ghost")
        XCTAssertEqual(dictation.transcript, "")
    }

    func testStopReachesTheSessionBeforeItFinishesStarting() async throws {
        let fake = FakeSession()
        fake.holdBegin = true
        let dictation = makeDictation(fake)
        let start = Task { try await dictation.start() }
        while fake.pendingBegin == nil { await Task.yield() }

        dictation.cancel()
        XCTAssertEqual(fake.cancelCount, 1, "cancelled while still starting, e.g. mid-download")
        fake.releaseBegin()
        try await start.value
    }

    func testFailedStartAfterStopShowsNoError() async throws {
        let fake = FakeSession()
        fake.holdBegin = true
        fake.failBegin = true
        let dictation = makeDictation(fake)
        let start = Task { try await dictation.start() }
        while fake.pendingBegin == nil { await Task.yield() }

        dictation.stop()
        fake.releaseBegin()
        try await start.value // no throw: the user ended this run
        XCTAssertEqual(dictation.phase, .idle)
    }

    func testTranscriptKeepsFinalizedTextAndReplacesVolatileText() {
        var transcript = TranscriptAccumulator()
        transcript.receive("Call the", isFinal: false)
        transcript.receive("Call the Bansko", isFinal: false)
        XCTAssertEqual(transcript.text, "Call the Bansko")
        transcript.receive("Call the Bansko hotel.", isFinal: true)
        transcript.receive("Ask", isFinal: false)
        XCTAssertEqual(transcript.text, "Call the Bansko hotel. Ask")
        transcript.receive(" Ask about parking.", isFinal: true)
        XCTAssertEqual(transcript.text, "Call the Bansko hotel. Ask about parking.")
    }

    func testVoiceSoundsArePlayable() throws {
        for sound in VoiceSounds.Sound.allCases {
            let samples = VoiceSounds.samples(sound)
            XCTAssertEqual(samples.first, 0, "starts silent, so it doesn't click")
            XCTAssertEqual(samples.last, 0)
            let player = try AVAudioPlayer(data: VoiceSounds.wav(samples))
            XCTAssertEqual(player.duration, sound.length, accuracy: 0.01)
        }
    }
}
