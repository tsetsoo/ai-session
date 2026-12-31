#if os(iOS)
import AVFoundation
import XCTest
@testable import AISessionRemote

/// Voice Mode's echo cancellation makes iOS stop the engine right after it starts; sound must
/// come in all the same. The tests that listen are skipped where the app may not use the microphone.
@MainActor
final class MicrophoneTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private nonisolated static func tap(_ counter: Counter) -> Microphone.Tap { { _ in counter.add() } }

    private func listen() async throws -> Int {
        let microphone = Microphone()
        let counter = Counter()
        guard microphone.open() != nil else { throw XCTSkip("No microphone") }
        try await microphone.start(makeTap: { _ in Self.tap(counter) }, onLost: { XCTFail("The sound stopped") })
        let first = counter.value
        XCTAssertGreaterThan(first, 0)
        try await Task.sleep(for: .seconds(2))
        microphone.stop()
        let heard = counter.value
        XCTAssertGreaterThan(heard, first)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(counter.value, heard, "Still listening after stop")
        return heard
    }

    private func requireMicrophone() throws {
        try XCTSkipUnless(AVAudioApplication.shared.recordPermission == .granted, "The app may not use the microphone")
    }

    func testASilentMicrophoneIsRestartedThenTriedPlainThenGivenUp() {
        var watch = MicrophoneWatch()
        var steps: [MicrophoneWatch.Step] = []
        var processed = true
        watch.started()
        XCTAssertEqual(watch.next(sinceSound: nil, sinceStart: .milliseconds(500), processed: true), .wait)
        repeat {
            steps.append(watch.next(sinceSound: nil, sinceStart: .seconds(2), processed: processed))
            if steps.last == .restartPlain { processed = false }
            watch.started()
        } while steps.last != .giveUp && steps.count < 20
        XCTAssertEqual(steps, [.restart, .restart, .restartPlain, .restart, .giveUp])
    }

    func testRepeatedStopsByIOSStillReachThePlainMicrophone() {
        var watch = MicrophoneWatch()
        watch.started()
        while watch.restartsAtOnce(processed: true) { watch.started() }
        XCTAssertEqual(watch.next(sinceSound: nil, sinceStart: .seconds(2), processed: true), .restartPlain)
    }

    func testSoundStartsTheCountAfresh() {
        var watch = MicrophoneWatch()
        for _ in 0..<4 { watch.started() }
        XCTAssertEqual(watch.next(sinceSound: .milliseconds(100), sinceStart: .seconds(9), processed: true), .wait)
        XCTAssertEqual(watch.tries, 0)
        // Sound that stopped a while ago: start again.
        XCTAssertEqual(watch.next(sinceSound: .seconds(3), sinceStart: .seconds(9), processed: true), .restart)
    }

    func testLevelScale() {
        XCTAssertEqual(MicrophoneLevel.scaled(peak: 0), 0)
        XCTAssertEqual(MicrophoneLevel.scaled(peak: 0.001), 0)
        XCTAssertEqual(MicrophoneLevel.scaled(peak: 0.0316), 0.5, accuracy: 0.01)
        XCTAssertEqual(MicrophoneLevel.scaled(peak: 1), 1)
    }

    func testDictationHearsSound() async throws {
        try requireMicrophone()
        try RecordingAudioSession.activate()
        defer { RecordingAudioSession.deactivate() }
        _ = try await listen()
    }

    func testVoiceModeHearsSoundPhraseAfterPhrase() async throws {
        try requireMicrophone()
        try VoiceAudio.hold()
        defer { VoiceAudio.release(after: .zero) }
        for _ in 0..<2 {
            _ = try await listen()
            VoiceSounds.play(.listening)
        }
    }
}
#endif
