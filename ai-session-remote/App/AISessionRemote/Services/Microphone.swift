#if os(iOS)
import AVFoundation
import Foundation
import Observation
import os

/// When to start a microphone again that gives no sound, and when to give up.
struct MicrophoneWatch {
    enum Step: Equatable {
        case wait, restart
        /// Start again without echo cancellation, in case that is what keeps it silent.
        case restartPlain
        case giveUp
    }

    /// Sound comes several times a second; this long without any means it has stopped.
    static let patience = Duration.milliseconds(1200)
    /// Starts with echo cancellation before trying without it, and starts in all.
    static let processedTries = 3
    static let maxTries = 5

    /// Starts since sound last arrived.
    private(set) var tries = 0

    mutating func started() { tries += 1 }

    /// iOS stopped the engine: whether to start it again at once. Past the limit `next` decides.
    func restartsAtOnce(processed: Bool) -> Bool { tries < (processed ? Self.processedTries : Self.maxTries) }

    /// `sinceSound`: nil when none came since the last start.
    mutating func next(sinceSound: Duration?, sinceStart: Duration, processed: Bool) -> Step {
        if let sinceSound, sinceSound < Self.patience {
            tries = 0
            return .wait
        }
        if sinceStart < Self.patience { return .wait }
        if processed, tries >= Self.processedTries { return .restartPlain }
        return tries < Self.maxTries ? .restart : .giveUp
    }
}

/// How loud the microphone hears it right now, 0 to 1, for the bars in the composer. One
/// microphone is on at a time.
@MainActor
@Observable
final class MicrophoneLevel {
    static let shared = MicrophoneLevel()
    fileprivate(set) var value: Float = 0

    /// Speech peaks are far below full scale, so the scale is in decibels: -50 is empty, -10 full.
    nonisolated static func scaled(peak: Float) -> Float {
        guard peak > 0 else { return 0 }
        return min(1, max(0, (20 * log10(peak) + 50) / 40))
    }
}

/// The microphone for both speech engines. iOS stops an `AVAudioEngine` whenever the audio
/// hardware is set up anew, and switching on echo cancellation for Voice Mode does that right
/// after the start. So it starts the engine again, and `start` returns only once sound arrives.
@MainActor
final class Microphone {
    typealias Tap = @Sendable (AVAudioPCMBuffer) -> Void
    /// Makes the receiver of the sound for a format, which can change on a restart. Nil: that
    /// format can't be used.
    typealias MakeTap = @MainActor (AVAudioFormat) -> Tap?

    /// When sound last arrived and how loud it was; written on the audio thread.
    private final class Pulse: Sendable {
        private struct State {
            var last: ContinuousClock.Instant?
            var peak: Float = 0
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        func beat(peak: Float) {
            state.withLock {
                $0.last = .now
                $0.peak = max($0.peak, peak)
            }
        }
        func reset() { state.withLock { $0 = State() } }
        var time: ContinuousClock.Instant? { state.withLock { $0.last } }
        /// The loudest since the last call.
        func takePeak() -> Float {
            state.withLock {
                defer { $0.peak = 0 }
                return $0.peak
            }
        }
    }

    private static let log = Logger(subsystem: "com.aisessionremote.app", category: "microphone")

    private var engine = AVAudioEngine()
    private let pulse = Pulse()
    private var makeTap: MakeTap?
    private var tapInstalled = false
    private var observer: NSObjectProtocol?
    private var monitor: Task<Void, Never>?
    private var startedAt = ContinuousClock.now
    private var watch = MicrophoneWatch()
    /// Echo cancellation was given up to get any sound.
    private var wentPlain = false
    private var stopped = false

    /// Sets the engine up and gives its format; nil without an input (e.g. during a call).
    func open() -> AVAudioFormat? {
        VoiceAudio.prepare(engine)
        return format
    }

    private var format: AVAudioFormat? {
        let format = engine.inputNode.outputFormat(forBus: 0)
        return format.sampleRate > 0 && format.channelCount > 0 ? format : nil
    }

    /// Starts listening and waits for the first sound. Throws `Dictation.Failure.silent` when
    /// none comes. `onLost`: the sound stopped later and didn't come back.
    func start(makeTap: @escaping MakeTap, onLost: @escaping @MainActor () -> Void) async throws {
        self.makeTap = makeTap
        observe()
        run()
        while !stopped, pulse.time == nil {
            guard keepAlive() else {
                stop()
                throw Dictation.Failure.silent
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !stopped else { throw Dictation.Failure.unavailable }
        // The next phrases don't wait for it again.
        if wentPlain { VoiceAudio.echoCancellationFails = true }
        monitor = Task { [weak self] in
            while (try? await Task.sleep(for: .milliseconds(100))) != nil {
                guard let self, !self.stopped else { return }
                MicrophoneLevel.shared.value = MicrophoneLevel.scaled(peak: self.pulse.takePeak())
                guard self.keepAlive() else {
                    self.stop()
                    onLost()
                    return
                }
            }
        }
    }

    /// Microphone off. Safe to repeat.
    func stop() {
        stopped = true
        // Only its own: a late stop must not blank a newer microphone's level.
        if monitor != nil { MicrophoneLevel.shared.value = 0 }
        monitor?.cancel()
        monitor = nil
        makeTap = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        halt()
    }

    /// Starts again when the sound has stopped; false once that has failed too often.
    private func keepAlive() -> Bool {
        switch watch.next(sinceSound: pulse.time.map { .now - $0 }, sinceStart: .now - startedAt,
                          processed: engine.inputNode.isVoiceProcessingEnabled) {
        case .wait:
            break
        case .restart:
            run()
        case .restartPlain:
            Self.log.error("No sound with echo cancellation, trying without")
            halt()
            engine = AVAudioEngine()
            wentPlain = true
            observe()
            run()
        case .giveUp:
            Self.log.error("No sound after \(self.watch.tries) starts")
            return false
        }
        return true
    }

    private func observe() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.stopped, !self.engine.isRunning,
                      self.watch.restartsAtOnce(processed: self.engine.inputNode.isVoiceProcessingEnabled) else { return }
                Self.log.notice("The audio setup changed, starting again")
                self.run()
            }
        }
    }

    private func run() {
        halt()
        watch.started()
        startedAt = .now
        pulse.reset()
        guard let format, let tap = makeTap?(format) else { return }
        Self.installTap(on: engine.inputNode, format: format, pulse: pulse, tap: tap)
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            // `keepAlive` tries again.
            Self.log.error("Start failed: \(error.localizedDescription)")
        }
    }

    private func halt() {
        if engine.isRunning { engine.stop() }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
    }

    /// The tap runs on the audio thread; built outside the main actor.
    private nonisolated static func installTap(on node: AVAudioInputNode, format: AVAudioFormat, pulse: Pulse, tap: @escaping Tap) {
        node.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
            pulse.beat(peak: peak(of: buffer))
            tap(buffer)
        }
    }

    private nonisolated static func peak(of buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0] else { return 0 }
        var peak: Float = 0
        for index in 0..<Int(buffer.frameLength) { peak = max(peak, abs(samples[index * buffer.stride])) }
        return peak
    }
}
#endif
