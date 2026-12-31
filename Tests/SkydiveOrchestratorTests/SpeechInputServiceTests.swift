import AVFAudio
import Foundation
@testable import SkydiveAudio
import SkydiveCore
import XCTest
import os

// MARK: - Deterministic Simulated Audio Clock & Audio Test Doubles

private struct PendingSleepWaiter {
    let id: UUID
    let wakeAtNanoseconds: UInt64
    let continuation: CheckedContinuation<Void, Error>
}

private struct PendingWaiterCountObserver {
    let id: UUID
    let minimumCount: Int
    let continuation: CheckedContinuation<Bool, Never>
    var timeoutTask: Task<Void, Never>?
}

private struct SimulatedClockState {
    var currentNanoseconds: UInt64
    var sleepCallsNanoseconds: [UInt64] = []
    var autoAdvanceOnSleep: Bool
    var waiters: [PendingSleepWaiter] = []
    var waiterCountObservers: [PendingWaiterCountObserver] = []
}

private final class SimulatedAudioClock: AudioClock, @unchecked Sendable {
    private let baseTicks: UInt64
    private let lock: OSAllocatedUnfairLock<SimulatedClockState>

    init(initialTicks: UInt64 = 1_000_000, autoAdvanceOnSleep: Bool = true) {
        self.baseTicks = initialTicks
        self.lock = OSAllocatedUnfairLock(
            uncheckedState: SimulatedClockState(currentNanoseconds: 0, autoAdvanceOnSleep: autoAdvanceOnSleep)
        )
    }

    func nowTicks() -> UInt64 {
        baseTicks &+ MonotonicTime.nanosecondsToTicks(lock.withLockUnchecked { $0.currentNanoseconds })
    }
    func recordedSleepsNanoseconds() -> [UInt64] { lock.withLockUnchecked { $0.sleepCallsNanoseconds } }
    func pendingWaiterCount() -> Int { lock.withLockUnchecked { $0.waiters.count } }

    func waitUntilPendingWaiters(atLeast minimumCount: Int, timeout: Duration = .seconds(2)) async -> Bool {
        if lock.withLockUnchecked({ $0.waiters.count >= minimumCount }) {
            return true
        }
        let observerID = UUID()
        return await withCheckedContinuation { continuation in
            let satisfiedImmediately = lock.withLockUnchecked { state -> Bool in
                if state.waiters.count >= minimumCount {
                    return true
                }
                let timeoutTask = Task.detached { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled, let self else { return }
                    self.expireWaiterCountObserver(id: observerID)
                }
                state.waiterCountObservers.append(
                    PendingWaiterCountObserver(
                        id: observerID,
                        minimumCount: minimumCount,
                        continuation: continuation,
                        timeoutTask: timeoutTask
                    )
                )
                return false
            }
            if satisfiedImmediately {
                continuation.resume(returning: true)
            }
        }
    }

    private func expireWaiterCountObserver(id: UUID) {
        let expired = lock.withLockUnchecked { state -> CheckedContinuation<Bool, Never>? in
            guard let idx = state.waiterCountObservers.firstIndex(where: { $0.id == id }) else { return nil }
            let observer = state.waiterCountObservers.remove(at: idx)
            return observer.continuation
        }
        expired?.resume(returning: false)
    }

    func advance(byNanoseconds deltaNs: UInt64) {
        let dueContinuations: [CheckedContinuation<Void, Error>] = lock.withLockUnchecked { state in
            state.currentNanoseconds &+= deltaNs
            let nowNs = state.currentNanoseconds
            var ready: [CheckedContinuation<Void, Error>] = []
            state.waiters.removeAll { waiter in
                if waiter.wakeAtNanoseconds <= nowNs {
                    ready.append(waiter.continuation)
                    return true
                }
                return false
            }
            return ready
        }
        for cont in dueContinuations { cont.resume() }
    }

    func sleep(nanoseconds: UInt64) async throws {
        try Task.checkCancellation()
        let isImmediate: Bool = lock.withLockUnchecked { state in
            state.sleepCallsNanoseconds.append(nanoseconds)
            if state.autoAdvanceOnSleep || nanoseconds == 0 {
                state.currentNanoseconds &+= nanoseconds
                return true
            }
            return false
        }
        if isImmediate {
            try Task.checkCancellation()
            return
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let (cancelledImmediately, readyObservers) = lock.withLockUnchecked {
                    state -> (Bool, [PendingWaiterCountObserver]) in
                    if Task.isCancelled { return (true, []) }
                    let wakeNs = state.currentNanoseconds &+ nanoseconds
                    state.waiters.append(PendingSleepWaiter(id: waiterID, wakeAtNanoseconds: wakeNs, continuation: continuation))
                    let currentCount = state.waiters.count
                    var satisfied: [PendingWaiterCountObserver] = []
                    state.waiterCountObservers.removeAll { observer in
                        if observer.minimumCount <= currentCount {
                            satisfied.append(observer)
                            return true
                        }
                        return false
                    }
                    return (false, satisfied)
                }
                for observer in readyObservers {
                    observer.timeoutTask?.cancel()
                    observer.continuation.resume(returning: true)
                }
                if cancelledImmediately { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: { [lock] in
            let cancelledContinuation: CheckedContinuation<Void, Error>? = lock.withLockUnchecked { state in
                guard let idx = state.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return state.waiters.remove(at: idx).continuation
            }
            cancelledContinuation?.resume(throwing: CancellationError())
        }
    }
}

private actor StubInstalledSpeechAssetManager: SpeechAssetManaging {
    private let supported: Set<String>
    private let installed: Set<String>
    init(supported: Set<String> = ["ja_JP", "en_US"], installed: Set<String> = ["ja_JP", "en_US"]) {
        self.supported = supported
        self.installed = installed
    }
    func supportedLocales() async -> Set<String> { supported }
    func installedLocales() async -> Set<String> { installed }
    func requestInstall(locale: String) async throws {}
}

private struct SpyTapInstallerState: Sendable {
    var hardwareFormat: AudioHardwareInputFormat
    var tapInstallCallCount: Int = 0
    var removeTapCallCount: Int = 0
    var activeCallback: (@Sendable (CapturedPCMChunk) -> Void)?
}

private final class SpyAudioInputNodeTapInstaller: AudioInputNodeTapInstalling, Sendable {
    private let lock: OSAllocatedUnfairLock<SpyTapInstallerState>
    init(hardwareFormat: AudioHardwareInputFormat) {
        self.lock = OSAllocatedUnfairLock(initialState: SpyTapInstallerState(hardwareFormat: hardwareFormat))
    }
    func tapInstallCallCount() -> Int { lock.withLock { $0.tapInstallCallCount } }
    func latestTapCallback() -> (@Sendable (CapturedPCMChunk) -> Void)? { lock.withLock { $0.activeCallback } }
    func currentHardwareInputFormat() -> AudioHardwareInputFormat { lock.withLock { $0.hardwareFormat } }
    func installAudioTap(
        chunkDurationMs: Int,
        enableVoiceProcessingAEC: Bool,
        onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
    ) throws {
        lock.withLock { $0.tapInstallCallCount += 1; $0.activeCallback = onCapturedChunk }
    }
    func removeAudioTapAndStop() {
        lock.withLock { $0.removeTapCallCount += 1; $0.activeCallback = nil }
    }
}

private struct SpyMicrophoneDriverState: Sendable {
    var startCaptureCallCount: Int = 0
    var stopCaptureCallCount: Int = 0
    var onCapturedChunk: (@Sendable (CapturedPCMChunk) -> Void)?
}

private final class SpyMicrophoneDriver: AudioMicrophoneCapturing, Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: SpyMicrophoneDriverState())
    func startCaptureCallCount() -> Int { lock.withLock { $0.startCaptureCallCount } }
    func stopCaptureCallCount() -> Int { lock.withLock { $0.stopCaptureCallCount } }
    func emit(_ chunk: CapturedPCMChunk) { lock.withLock { $0.onCapturedChunk }?(chunk) }
    func startCapture(
        chunkDurationMs: Int,
        enableVoiceProcessingAEC: Bool,
        onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
    ) throws {
        lock.withLock { $0.startCaptureCallCount += 1; $0.onCapturedChunk = onCapturedChunk }
    }
    func stopCapture() {
        lock.withLock { $0.stopCaptureCallCount += 1; $0.onCapturedChunk = nil }
    }
}

private struct ScriptedSessionPlan: Sendable {
    var volatilesByChunkIndex: [Int: String]
    var finalTranscript: String
}

private actor FakePreparedTranscriberSession: PreparedSpeechTranscriberSession {
    nonisolated let localeIdentifier: String
    private let plan: ScriptedSessionPlan
    private var volatileCallback: (@Sendable (String) -> Void)?
    private(set) var appendedChunkFrameCounts: [Int] = []
    private(set) var finishCallCount: Int = 0
    private(set) var cancelCallCount: Int = 0

    init(localeIdentifier: String, plan: ScriptedSessionPlan) {
        self.localeIdentifier = localeIdentifier
        self.plan = plan
    }
    func beginStreaming(onVolatileTranscript: @escaping @Sendable (String) -> Void) async throws {
        self.volatileCallback = onVolatileTranscript
    }
    func appendMonoFloat32Samples(_ samples: ArraySlice<Float>, sampleRateHz: Double) async throws {
        let idx = appendedChunkFrameCounts.count
        appendedChunkFrameCounts.append(samples.count)
        if let hypothesis = plan.volatilesByChunkIndex[idx] { volatileCallback?(hypothesis) }
    }
    func finishAndAwaitFinalTranscript() async throws -> String {
        finishCallCount += 1
        return plan.finalTranscript
    }
    func cancel() async { cancelCallCount += 1 }
}

private struct FakeSessionDriverState: Sendable {
    var available: Bool = true
    var preparedLocales: [String] = []
    var sessions: [FakePreparedTranscriberSession] = []
    var plansByLocale: [String: [ScriptedSessionPlan]]
    var cursorByLocale: [String: Int] = [:]
}

private final class FakeSpeechTranscriberSessionDriver: SpeechTranscriberSessionDriving, Sendable {
    private let lock: OSAllocatedUnfairLock<FakeSessionDriverState>
    init(available: Bool = true, plansByLocale: [String: [ScriptedSessionPlan]]) {
        self.lock = OSAllocatedUnfairLock(
            initialState: FakeSessionDriverState(available: available, plansByLocale: plansByLocale)
        )
    }
    func preparedLocales() -> [String] { lock.withLock { $0.preparedLocales } }
    func createdSessions() -> [FakePreparedTranscriberSession] { lock.withLock { $0.sessions } }
    func isTranscriberAvailable() -> Bool { lock.withLock { $0.available } }
    func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
        lock.withLock { state in
            state.preparedLocales.append(localeIdentifier)
            let plans = state.plansByLocale[localeIdentifier] ?? [
                ScriptedSessionPlan(volatilesByChunkIndex: [0: "テスト"], finalTranscript: "テスト完了")
            ]
            let idx = state.cursorByLocale[localeIdentifier, default: 0]
            let chosenPlan = plans[min(idx, plans.count - 1)]
            state.cursorByLocale[localeIdentifier] = idx + 1
            let created = FakePreparedTranscriberSession(localeIdentifier: localeIdentifier, plan: chosenPlan)
            state.sessions.append(created)
            return created
        }
    }
}

private final class LockedEventCollector: Sendable {
    private struct EventWaiter {
        let id: UUID
        let predicate: @Sendable ([SpeechInputEvent]) -> Bool
        let continuation: CheckedContinuation<Bool, Never>
        var timeoutTask: Task<Void, Never>?
    }

    private struct CollectorState: Sendable {
        var events: [SpeechInputEvent] = []
        var waiters: [EventWaiter] = []
    }

    private let lock = OSAllocatedUnfairLock<CollectorState>(uncheckedState: CollectorState())

    func append(_ event: SpeechInputEvent) {
        let ready = lock.withLockUnchecked { state -> [EventWaiter] in
            state.events.append(event)
            var matched: [EventWaiter] = []
            state.waiters.removeAll { waiter in
                if waiter.predicate(state.events) {
                    matched.append(waiter)
                    return true
                }
                return false
            }
            return matched
        }
        for waiter in ready {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume(returning: true)
        }
    }

    func events() -> [SpeechInputEvent] {
        lock.withLockUnchecked { $0.events }
    }

    func waitUntil(
        timeout: Duration = .seconds(2),
        predicate: @escaping @Sendable ([SpeechInputEvent]) -> Bool
    ) async -> Bool {
        if lock.withLockUnchecked({ predicate($0.events) }) {
            return true
        }
        let waiterID = UUID()
        return await withCheckedContinuation { continuation in
            let alreadySatisfied = lock.withLockUnchecked { state -> Bool in
                if predicate(state.events) {
                    return true
                }
                let timeoutTask = Task.detached { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled, let self else { return }
                    self.expireWaiter(id: waiterID)
                }
                state.waiters.append(
                    EventWaiter(
                        id: waiterID,
                        predicate: predicate,
                        continuation: continuation,
                        timeoutTask: timeoutTask
                    )
                )
                return false
            }
            if alreadySatisfied {
                continuation.resume(returning: true)
            }
        }
    }

    private func expireWaiter(id: UUID) {
        let expired = lock.withLockUnchecked { state -> CheckedContinuation<Bool, Never>? in
            guard let idx = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return state.waiters.remove(at: idx).continuation
        }
        expired?.resume(returning: false)
    }
}

// MARK: - SpeechInputServiceTests

final class SpeechInputServiceTests: XCTestCase {
    func testPCMChunkFeederStreamsExact100MsSlicesAndFlushesFinalTranscript() async throws {
        let clock = SimulatedAudioClock(autoAdvanceOnSleep: true)
        let feeder = PCMChunkFeeder(clock: clock)

        // 16,800 samples at 16 kHz = 1,050 ms -> 10 x 1,600-frame (100 ms) slices + 1 x 800-frame (50 ms) tail.
        let syntheticSamples = (0..<16_800).map { Float(sin(Double($0) * 0.08) * 0.25) }
        let sliceCountsLock = OSAllocatedUnfairLock(initialState: [Int]())
        let timing = try await feeder.streamChunks(
            samples16kHz: syntheticSamples, chunkDurationMs: 100, realTimePaced: true, clause1EndOffsetMs: 950
        ) { chunkSamples, _, _ in
            sliceCountsLock.withLock { $0.append(chunkSamples.count) }
        }

        XCTAssertEqual(sliceCountsLock.withLock { $0 }, Array(repeating: 1_600, count: 10) + [800])
        XCTAssertEqual(clock.recordedSleepsNanoseconds(), Array(repeating: 100_000_000, count: 10))
        let clause1OffsetMs = MonotonicTime.elapsedMilliseconds(
            from: timing.speechStartTicks, to: try XCTUnwrap(timing.clause1EndTicks)
        )
        XCTAssertEqual(clause1OffsetMs, 950.0, accuracy: 0.5)

        // Verify WAV loading + 48 kHz stereo -> 16 kHz mono AVAudioConverter resampling via PCMChunkFeeder.
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-feeder-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let stereo48kFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000.0, channels: 2, interleaved: false)
        )
        let stereoFrames: AVAudioFrameCount = 24_000 // 500 ms at 48 kHz -> 8,000 samples at 16 kHz
        let stereoBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereo48kFormat, frameCapacity: stereoFrames))
        stereoBuf.frameLength = stereoFrames
        if let ch0 = stereoBuf.floatChannelData?[0], let ch1 = stereoBuf.floatChannelData?[1] {
            for i in 0..<Int(stereoFrames) {
                let s = Float(sin(Double(i) * 0.05) * 0.2)
                ch0[i] = s
                ch1[i] = s
            }
        }
        try autoreleasepool {
            var fileSettings = stereo48kFormat.settings
            fileSettings[AVLinearPCMIsNonInterleaved] = false
            let outAudioFile = try AVAudioFile(
                forWriting: tempURL,
                settings: fileSettings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try outAudioFile.write(from: stereoBuf)
        }

        let loaded16k = try feeder.loadMonoFloat32Samples16kHz(from: PCMChunkFeedRequest(wavFileURL: tempURL))
        XCTAssertTrue((7_900...8_100).contains(loaded16k.count))

        let sessionDriver = FakeSpeechTranscriberSessionDriver(
            plansByLocale: [
                "ja_JP": [
                    ScriptedSessionPlan(
                        volatilesByChunkIndex: [1: "グラフの種類", 3: "グラフの種類をどこで変える"],
                        finalTranscript: "グラフの種類をどこで変える？"
                    )
                ]
            ]
        )
        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: DisabledEvalMicrophoneDriver(),
            initialCaptureMode: .pcmEvaluationOnly,
            clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
            sessionDriver: sessionDriver
        )

        let collector = LockedEventCollector()
        let streamTask = Task {
            for await ev in service.events {
                collector.append(ev)
                if case .utteranceEnded = ev { break }
            }
        }

        try await service.startListening(localeIdentifier: "ja_JP")
        let summary = try await service.feedPCMChunks(
            PCMChunkFeedRequest(
                localeIdentifier: "ja_JP",
                monoFloat32Samples16kHz: Array(syntheticSamples.prefix(8_000)),
                chunkDurationMs: 100,
                realTimePaced: true,
                clause1EndOffsetMs: 300
            )
        )
        await streamTask.value

        XCTAssertEqual(summary.finalTranscript, "グラフの種類をどこで変える？")
        XCTAssertEqual(summary.volatileEmissionCount, 2)
        XCTAssertNotNil(summary.s1FirstVolatileNanoseconds)
        XCTAssertNotNil(summary.postAudioFlushNanoseconds)

        let emittedEvents = collector.events()
        XCTAssertEqual(emittedEvents.count, 5)
        if case .speechStarted(_, let loc, _, _) = emittedEvents[0] {
            XCTAssertEqual(loc, "ja_JP")
        } else {
            XCTFail("Expected .speechStarted first")
        }
        if case .transcript(let v1) = emittedEvents[1],
           case .transcript(let v2) = emittedEvents[2],
           case .transcript(let finalSeg) = emittedEvents[3] {
            XCTAssertFalse(v1.isFinal)
            XCTAssertFalse(v2.isFinal)
            XCTAssertTrue(finalSeg.isFinal)
            XCTAssertEqual(finalSeg.text, "グラフの種類をどこで変える？")
            XCTAssertNotNil(finalSeg.audioEndContinuousTicks)
        } else {
            XCTFail("Expected 2 volatile + 1 final transcript segments")
        }
    }

    func testPCMEvaluationOnlyModePrewarmsAnalyzerWithZeroMicrophoneDriverStartCalls() async throws {
        let spyMic = SpyMicrophoneDriver()
        let sessionDriver = FakeSpeechTranscriberSessionDriver(
            plansByLocale: ["ja_JP": [ScriptedSessionPlan(volatilesByChunkIndex: [0: "棒グラフ"], finalTranscript: "棒グラフにして")]]
        )
        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: spyMic,
            initialCaptureMode: .pcmEvaluationOnly,
            clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
            sessionDriver: sessionDriver
        )

        let mode = await service.captureMode()
        XCTAssertEqual(mode, .pcmEvaluationOnly)
        try await service.startListening(localeIdentifier: "ja_JP")
        let listening = await service.isListening()
        XCTAssertTrue(listening)
        XCTAssertEqual(spyMic.startCaptureCallCount(), 0)
        XCTAssertEqual(sessionDriver.preparedLocales(), ["ja_JP"])

        let summary = try await service.feedPCMChunks(
            PCMChunkFeedRequest(
                localeIdentifier: "ja_JP", monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 3_200),
                chunkDurationMs: 100, realTimePaced: false
            )
        )
        XCTAssertEqual(summary.finalTranscript, "棒グラフにして")
        XCTAssertEqual(spyMic.startCaptureCallCount(), 0)
        let liveMicChunks = await service.liveMicrophoneChunkCount()
        XCTAssertEqual(liveMicChunks, 0)

        await service.stopListening()
        let postStopListening = await service.isListening()
        XCTAssertFalse(postStopListening)
    }

    func testDisabledEvalMicrophoneDriverThrowsOnStartCaptureAndPerRequestLocaleRotationSwitchesJaJPToEnUS() async throws {
        let disabledDriver = DisabledEvalMicrophoneDriver()
        XCTAssertThrowsError(try disabledDriver.startCapture(chunkDurationMs: 100, enableVoiceProcessingAEC: false) { _ in }) { error in
            guard case SpeechInputFailure.engineFailure = error else {
                XCTFail("Expected SpeechInputFailure.engineFailure, got \(error)")
                return
            }
        }
        disabledDriver.stopCapture()

        let sessionDriver = FakeSpeechTranscriberSessionDriver(
            plansByLocale: [
                "ja_JP": [ScriptedSessionPlan(volatilesByChunkIndex: [0: "注釈を消して"], finalTranscript: "注釈を消して")],
                "en_US": [ScriptedSessionPlan(volatilesByChunkIndex: [0: "Clear all"], finalTranscript: "Clear all annotations on screen")]
            ]
        )
        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: disabledDriver,
            initialCaptureMode: .pcmEvaluationOnly,
            clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
            sessionDriver: sessionDriver
        )

        try await service.startListening(localeIdentifier: "ja_JP")
        XCTAssertEqual(sessionDriver.preparedLocales(), ["ja_JP"])

        let jaSummary = try await service.feedPCMChunks(
            PCMChunkFeedRequest(localeIdentifier: "ja_JP", monoFloat32Samples16kHz: [Float](repeating: 0.12, count: 1_600), realTimePaced: false)
        )
        XCTAssertEqual(jaSummary.localeIdentifier, "ja_JP")
        XCTAssertEqual(jaSummary.finalTranscript, "注釈を消して")

        let enSummary = try await service.feedPCMChunks(
            PCMChunkFeedRequest(localeIdentifier: "en-US", monoFloat32Samples16kHz: [Float](repeating: 0.12, count: 1_600), realTimePaced: false)
        )
        XCTAssertEqual(enSummary.localeIdentifier, "en_US")
        XCTAssertEqual(enSummary.finalTranscript, "Clear all annotations on screen")
        XCTAssertTrue(sessionDriver.preparedLocales().contains("en_US"))
        let micChunkCount = await service.liveMicrophoneChunkCount()
        XCTAssertEqual(micChunkCount, 0)
    }

    func testZeroChannelHardwareInputThrowsNoAudioInputDeviceBeforeInstallTap() async {
        let zeroChannelSpy = SpyAudioInputNodeTapInstaller(
            hardwareFormat: AudioHardwareInputFormat(sampleRateHz: 48_000.0, channelCount: 0)
        )
        let zeroChannelDriver = AVAudioEngineMicrophoneDriver(tapInstaller: zeroChannelSpy)
        XCTAssertThrowsError(try zeroChannelDriver.startCapture(chunkDurationMs: 100, enableVoiceProcessingAEC: true) { _ in }) { error in
            XCTAssertEqual(error as? SpeechInputFailure, .noAudioInputDevice)
        }
        XCTAssertEqual(zeroChannelSpy.tapInstallCallCount(), 0)

        let zeroRateSpy = SpyAudioInputNodeTapInstaller(
            hardwareFormat: AudioHardwareInputFormat(sampleRateHz: 0.0, channelCount: 1)
        )
        let zeroRateDriver = AVAudioEngineMicrophoneDriver(tapInstaller: zeroRateSpy)
        XCTAssertThrowsError(try zeroRateDriver.startCapture(chunkDurationMs: 100, enableVoiceProcessingAEC: true) { _ in }) { error in
            XCTAssertEqual(error as? SpeechInputFailure, .noAudioInputDevice)
        }
        XCTAssertEqual(zeroRateSpy.tapInstallCallCount(), 0)

        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: zeroChannelDriver,
            initialCaptureMode: .liveMicrophone,
            clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
            sessionDriver: FakeSpeechTranscriberSessionDriver(plansByLocale: [:])
        )
        do {
            try await service.startListening(localeIdentifier: "ja_JP")
            XCTFail("Expected 0-channel live microphone startListening to throw .noAudioInputDevice")
        } catch let failure as SpeechInputFailure {
            XCTAssertEqual(failure, .noAudioInputDevice)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(zeroChannelSpy.tapInstallCallCount(), 0)
        let listening = await service.isListening()
        XCTAssertFalse(listening)
    }

    func testConcurrentMicrophoneDriverStartStopAndTapCallbacksAreRaceFree() async throws {
        let validTapSpy = SpyAudioInputNodeTapInstaller(
            hardwareFormat: AudioHardwareInputFormat(sampleRateHz: 48_000.0, channelCount: 1)
        )
        let driver = AVAudioEngineMicrophoneDriver(tapInstaller: validTapSpy)
        let deliveredCountLock = OSAllocatedUnfairLock(initialState: 0)
        let syntheticChunk = CapturedPCMChunk(
            monoFloat32Samples: [Float](repeating: 0.08, count: 480),
            sampleRateHz: 48_000.0, rmsDBFS: -22.0, capturedAtContinuousTicks: 10_000
        )

        await withTaskGroup(of: Void.self) { group in
            for iteration in 0..<40 {
                group.addTask {
                    if iteration.isMultiple(of: 2) {
                        try? driver.startCapture(chunkDurationMs: 100, enableVoiceProcessingAEC: true) { _ in
                            deliveredCountLock.withLock { $0 += 1 }
                        }
                    } else {
                        driver.stopCapture()
                    }
                }
                group.addTask { validTapSpy.latestTapCallback()?(syntheticChunk) }
            }
        }

        let postRaceCountLock = OSAllocatedUnfairLock(initialState: 0)
        try driver.startCapture(chunkDurationMs: 100, enableVoiceProcessingAEC: false) { _ in
            postRaceCountLock.withLock { $0 += 1 }
        }
        let staleTapCallback = try XCTUnwrap(validTapSpy.latestTapCallback())
        staleTapCallback(syntheticChunk)
        XCTAssertEqual(postRaceCountLock.withLock { $0 }, 1)

        driver.stopCapture()
        staleTapCallback(syntheticChunk)
        XCTAssertEqual(postRaceCountLock.withLock { $0 }, 1, "Stale pre-stop tap callback must drop all frames")
    }

    func testLiveSilenceEndpointerWaits650MsViaAudioClockBridgingMidClauseHesitationPauses() async throws {
        let manualClock = SimulatedAudioClock(autoAdvanceOnSleep: false)
        let spyMic = SpyMicrophoneDriver()
        let sessionDriver = FakeSpeechTranscriberSessionDriver(
            plansByLocale: [
                "ja_JP": [
                    ScriptedSessionPlan(
                        volatilesByChunkIndex: [0: "テストメモを削除", 2: "テストメモを削除しないで"],
                        finalTranscript: "テストメモを削除しないで"
                    )
                ]
            ]
        )
        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: spyMic,
            initialCaptureMode: .liveMicrophone,
            clock: manualClock,
            endpointSilenceDurationNs: 650_000_000,
            sessionDriver: sessionDriver
        )

        let collector = LockedEventCollector()
        let eventReader = Task {
            for await event in service.events {
                collector.append(event)
                if case .utteranceEnded = event { break }
            }
        }

        try await service.startListening(localeIdentifier: "ja_JP")
        XCTAssertEqual(spyMic.startCaptureCallCount(), 1)

        let loudSamples = [Float](repeating: 0.10, count: 1_600)
        let silentSamples = [Float](repeating: 0.0005, count: 1_600)
        let makeChunk: ([Float]) -> CapturedPCMChunk = { samples in
            CapturedPCMChunk(
                monoFloat32Samples: samples, sampleRateHz: 16_000.0,
                rmsDBFS: CapturedPCMChunk.computeRMSDBFS(samples), capturedAtContinuousTicks: manualClock.nowTicks()
            )
        }

        spyMic.emit(makeChunk(loudSamples))
        manualClock.advance(byNanoseconds: 100_000_000)
        spyMic.emit(makeChunk(silentSamples))

        for _ in 0..<50 where manualClock.pendingWaiterCount() == 0 {
            await Task.yield()
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(manualClock.pendingWaiterCount(), 1)

        // 350 ms hesitation pause (< 650 ms) must NOT finalize the utterance.
        manualClock.advance(byNanoseconds: 350_000_000)
        await Task.yield()
        XCTAssertFalse(
            collector.events().contains {
                if case .utteranceEnded = $0 { return true }
                if case .transcript(let seg) = $0 { return seg.isFinal }
                return false
            }
        )

        // Clause 2 negation speech cancels the pending 650 ms silence timer.
        spyMic.emit(makeChunk(loudSamples))
        for _ in 0..<50 where manualClock.pendingWaiterCount() > 0 {
            await Task.yield()
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(manualClock.pendingWaiterCount(), 0)

        // Trailing silence re-arms a fresh 650 ms timer.
        manualClock.advance(byNanoseconds: 100_000_000)
        spyMic.emit(makeChunk(silentSamples))
        for _ in 0..<50 where manualClock.pendingWaiterCount() == 0 {
            await Task.yield()
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(manualClock.pendingWaiterCount(), 1)

        manualClock.advance(byNanoseconds: 600_000_000)
        await Task.yield()
        XCTAssertEqual(manualClock.pendingWaiterCount(), 1)

        manualClock.advance(byNanoseconds: 50_000_000)
        await eventReader.value

        let allEvents = collector.events()
        let finalSegments = allEvents.compactMap { event -> SpeechTranscriptSegment? in
            if case .transcript(let seg) = event, seg.isFinal { return seg }
            return nil
        }
        XCTAssertEqual(finalSegments.count, 1)
        XCTAssertEqual(finalSegments.first?.text, "テストメモを削除しないで")
        XCTAssertNotNil(finalSegments.first?.audioEndContinuousTicks)

        let startedIDs = allEvents.compactMap { event -> UUID? in
            if case .speechStarted(let id, _, _, _) = event { return id }
            return nil
        }
        XCTAssertEqual(startedIDs.count, 1)
        XCTAssertEqual(finalSegments.first?.utteranceID, startedIDs.first)
        let micChunks = await service.liveMicrophoneChunkCount()
        XCTAssertEqual(micChunks, 4)
        await service.stopListening()
    }

    func testPreWarmedAnalyzerRotatesCleanlyAcrossConsecutiveUtterances() async throws {
        let sessionDriver = FakeSpeechTranscriberSessionDriver(
            plansByLocale: [
                "ja_JP": [
                    ScriptedSessionPlan(volatilesByChunkIndex: [0: "棒グラフ"], finalTranscript: "棒グラフにして凡例を下へ"),
                    ScriptedSessionPlan(volatilesByChunkIndex: [0: "やっぱり"], finalTranscript: "やっぱり右"),
                    ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "")
                ]
            ]
        )
        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: DisabledEvalMicrophoneDriver(),
            initialCaptureMode: .pcmEvaluationOnly,
            clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
            sessionDriver: sessionDriver
        )

        try await service.startListening(localeIdentifier: "ja_JP")
        XCTAssertEqual(sessionDriver.preparedLocales().count, 1)

        let u1ID = UUID()
        let summary1 = try await service.feedPCMChunks(
            PCMChunkFeedRequest(utteranceID: u1ID, localeIdentifier: "ja_JP", monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 1_600), realTimePaced: false)
        )
        XCTAssertEqual(summary1.utteranceID, u1ID)
        XCTAssertEqual(summary1.finalTranscript, "棒グラフにして凡例を下へ")
        XCTAssertEqual(sessionDriver.preparedLocales().count, 2)

        let u2ID = UUID()
        let summary2 = try await service.feedPCMChunks(
            PCMChunkFeedRequest(utteranceID: u2ID, localeIdentifier: "ja_JP", monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 1_600), realTimePaced: false)
        )
        XCTAssertEqual(summary2.utteranceID, u2ID)
        XCTAssertNotEqual(summary1.utteranceID, summary2.utteranceID)
        XCTAssertEqual(summary2.finalTranscript, "やっぱり右")
        XCTAssertEqual(sessionDriver.preparedLocales().count, 3)

        let created = sessionDriver.createdSessions()
        let s1Finishes = await created[0].finishCallCount
        let s2Finishes = await created[1].finishCallCount
        let s3Finishes = await created[2].finishCallCount
        XCTAssertEqual(s1Finishes, 1)
        XCTAssertEqual(s2Finishes, 1)
        XCTAssertEqual(s3Finishes, 0)

        await service.stopListening()
        let s3Cancels = await created[2].cancelCallCount
        XCTAssertEqual(s3Cancels, 1)
    }

    func testResolveFinalizedTranscriptOnlyRejectsTrailingVolatileAndEmptyFinalizedSegments() {
        XCTAssertEqual(
            SpeechInputService.resolveFinalizedTranscriptOnly(
                finalizedSegments: ["削除"],
                trailingVolatile: "しないで",
                localeIdentifier: "ja_JP"
            ),
            ""
        )
        XCTAssertEqual(
            SpeechInputService.resolveFinalizedTranscriptOnly(
                finalizedSegments: [],
                trailingVolatile: "",
                localeIdentifier: "ja_JP"
            ),
            ""
        )
        XCTAssertEqual(
            SpeechInputService.resolveFinalizedTranscriptOnly(
                finalizedSegments: ["  ", ""],
                trailingVolatile: "   ",
                localeIdentifier: "en_US"
            ),
            ""
        )
        XCTAssertEqual(
            SpeechInputService.resolveFinalizedTranscriptOnly(
                finalizedSegments: ["棒グラフにして", "凡例を右へ"],
                trailingVolatile: "   ",
                localeIdentifier: "ja_JP"
            ),
            "棒グラフにして凡例を右へ"
        )
        XCTAssertEqual(
            SpeechInputService.resolveFinalizedTranscriptOnly(
                finalizedSegments: ["Open", "Notes"],
                trailingVolatile: "",
                localeIdentifier: "en_US"
            ),
            "Open Notes"
        )
    }

    func testEmptyFinalTranscriptDoesNotPromoteVolatileSpeechInPCMFeedOrLiveSilenceFinalization() async throws {
        // 1. feedPCMChunks with non-empty volatile and empty final emits 0 `isFinal: true` events.
        let pcmDriver = FakeSpeechTranscriberSessionDriver(
            plansByLocale: [
                "ja_JP": [
                    ScriptedSessionPlan(volatilesByChunkIndex: [0: "テストメモを削除"], finalTranscript: "")
                ]
            ]
        )
        let pcmService = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: DisabledEvalMicrophoneDriver(),
            initialCaptureMode: .pcmEvaluationOnly,
            clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
            sessionDriver: pcmDriver
        )
        let pcmCollector = LockedEventCollector()
        let pcmReader = Task {
            for await ev in pcmService.events {
                pcmCollector.append(ev)
                if case .utteranceEnded = ev { break }
            }
        }
        try await pcmService.startListening(localeIdentifier: "ja_JP")
        let pcmSummary = try await pcmService.feedPCMChunks(
            PCMChunkFeedRequest(
                localeIdentifier: "ja_JP",
                monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 1_600),
                chunkDurationMs: 100,
                realTimePaced: false
            )
        )
        await pcmReader.value
        XCTAssertEqual(pcmSummary.finalTranscript, "")
        let pcmFinals = pcmCollector.events().compactMap { ev -> SpeechTranscriptSegment? in
            if case .transcript(let seg) = ev, seg.isFinal { return seg }
            return nil
        }
        XCTAssertEqual(pcmFinals.count, 0)
        await pcmService.stopListening()

        // 2. Live-mic silence finalization with non-empty volatile and whitespace final emits 0 `isFinal: true` events.
        let manualClock = SimulatedAudioClock(autoAdvanceOnSleep: false)
        let spyMic = SpyMicrophoneDriver()
        let liveDriver = FakeSpeechTranscriberSessionDriver(
            plansByLocale: [
                "ja_JP": [
                    ScriptedSessionPlan(volatilesByChunkIndex: [0: "テストメモを削除"], finalTranscript: "   ")
                ]
            ]
        )
        let liveService = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: spyMic,
            initialCaptureMode: .liveMicrophone,
            clock: manualClock,
            endpointSilenceDurationNs: 650_000_000,
            sessionDriver: liveDriver
        )
        let liveCollector = LockedEventCollector()
        let liveReader = Task {
            for await ev in liveService.events {
                liveCollector.append(ev)
                if case .utteranceEnded = ev { break }
            }
        }
        try await liveService.startListening(localeIdentifier: "ja_JP")
        let loud = [Float](repeating: 0.10, count: 1_600)
        let silent = [Float](repeating: 0.0005, count: 1_600)
        let makeChunk: ([Float]) -> CapturedPCMChunk = { samples in
            CapturedPCMChunk(
                monoFloat32Samples: samples,
                sampleRateHz: 16_000.0,
                rmsDBFS: CapturedPCMChunk.computeRMSDBFS(samples),
                capturedAtContinuousTicks: manualClock.nowTicks()
            )
        }
        spyMic.emit(makeChunk(loud))
        manualClock.advance(byNanoseconds: 100_000_000)
        spyMic.emit(makeChunk(silent))
        for _ in 0..<50 where manualClock.pendingWaiterCount() == 0 {
            await Task.yield()
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(manualClock.pendingWaiterCount(), 1)
        manualClock.advance(byNanoseconds: 650_000_000)
        await liveReader.value

        let liveFinals = liveCollector.events().compactMap { ev -> SpeechTranscriptSegment? in
            if case .transcript(let seg) = ev, seg.isFinal { return seg }
            return nil
        }
        XCTAssertEqual(liveFinals.count, 0)
        await liveService.stopListening()
    }

    func testLiveUtteranceGenerationDropsStaleUtteranceAHeldInFinishAfterUtteranceBStarts() async throws {
        actor GatedFinishSession: PreparedSpeechTranscriberSession {
            nonisolated let localeIdentifier: String
            private let volatileText: String
            private let gateFinish: Bool
            private let defaultFinalText: String
            private var volatileCallback: (@Sendable (String) -> Void)?
            private var finishEntered = false
            private var finishEnteredWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
            private var finishEnteredTimeoutTasks: [UUID: Task<Void, Never>] = [:]
            private var finishContinuation: CheckedContinuation<String, Error>?

            init(localeIdentifier: String, volatileText: String, gateFinish: Bool, defaultFinalText: String) {
                self.localeIdentifier = localeIdentifier
                self.volatileText = volatileText
                self.gateFinish = gateFinish
                self.defaultFinalText = defaultFinalText
            }

            func beginStreaming(onVolatileTranscript: @escaping @Sendable (String) -> Void) async throws {
                self.volatileCallback = onVolatileTranscript
            }

            func appendMonoFloat32Samples(_ samples: ArraySlice<Float>, sampleRateHz: Double) async throws {
                if !volatileText.isEmpty {
                    volatileCallback?(volatileText)
                }
            }

            func finishAndAwaitFinalTranscript() async throws -> String {
                finishEntered = true
                let waiters = Array(finishEnteredWaiters.values)
                let timeoutTasks = Array(finishEnteredTimeoutTasks.values)
                finishEnteredWaiters.removeAll()
                finishEnteredTimeoutTasks.removeAll()
                for timeoutTask in timeoutTasks { timeoutTask.cancel() }
                for waiter in waiters { waiter.resume(returning: true) }
                guard gateFinish else {
                    return defaultFinalText
                }
                return try await withCheckedThrowingContinuation { continuation in
                    finishContinuation = continuation
                }
            }

            func waitForFinishEntered(timeout: Duration = .seconds(2)) async -> Bool {
                if finishEntered { return true }
                let id = UUID()
                return await withCheckedContinuation { continuation in
                    if finishEntered {
                        continuation.resume(returning: true)
                    } else {
                        finishEnteredWaiters[id] = continuation
                        finishEnteredTimeoutTasks[id] = Task { [weak self] in
                            try? await Task.sleep(for: timeout)
                            guard !Task.isCancelled, let self else { return }
                            await self.expireFinishEnteredWaiter(id: id)
                        }
                    }
                }
            }

            private func expireFinishEnteredWaiter(id: UUID) {
                finishEnteredTimeoutTasks.removeValue(forKey: id)
                if let waiter = finishEnteredWaiters.removeValue(forKey: id) {
                    waiter.resume(returning: false)
                }
            }

            func releaseFinish(with text: String) {
                finishContinuation?.resume(returning: text)
                finishContinuation = nil
            }

            func cancel() async {
                finishContinuation?.resume(returning: "")
                finishContinuation = nil
            }
        }

        final class GatedSessionDriver: SpeechTranscriberSessionDriving, Sendable {
            private let sessionA: GatedFinishSession
            private let sessionB: GatedFinishSession
            private let sessionC: GatedFinishSession
            private let lock = OSAllocatedUnfairLock(initialState: 0)

            init(sessionA: GatedFinishSession, sessionB: GatedFinishSession, sessionC: GatedFinishSession) {
                self.sessionA = sessionA
                self.sessionB = sessionB
                self.sessionC = sessionC
            }

            func isTranscriberAvailable() -> Bool { true }

            func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                let idx = lock.withLock { count -> Int in
                    let current = count
                    count += 1
                    return current
                }
                if idx == 0 { return sessionA }
                if idx == 1 { return sessionB }
                return sessionC
            }
        }

        let sessionA = GatedFinishSession(localeIdentifier: "ja_JP", volatileText: "古い発話", gateFinish: true, defaultFinalText: "古い発話A")
        let sessionB = GatedFinishSession(localeIdentifier: "ja_JP", volatileText: "新しい発話", gateFinish: false, defaultFinalText: "新しい発話B")
        let sessionC = GatedFinishSession(localeIdentifier: "ja_JP", volatileText: "", gateFinish: false, defaultFinalText: "")
        let manualClock = SimulatedAudioClock(autoAdvanceOnSleep: false)
        let spyMic = SpyMicrophoneDriver()
        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: spyMic,
            initialCaptureMode: .liveMicrophone,
            clock: manualClock,
            endpointSilenceDurationNs: 650_000_000,
            sessionDriver: GatedSessionDriver(sessionA: sessionA, sessionB: sessionB, sessionC: sessionC)
        )

        let collector = LockedEventCollector()
        let reader = Task {
            for await ev in service.events {
                collector.append(ev)
                if case .utteranceEnded = ev {
                    break
                }
            }
        }

        try await service.startListening(localeIdentifier: "ja_JP")
        let loud = [Float](repeating: 0.10, count: 1_600)
        let silent = [Float](repeating: 0.0005, count: 1_600)
        let makeChunk: ([Float]) -> CapturedPCMChunk = { samples in
            CapturedPCMChunk(
                monoFloat32Samples: samples,
                sampleRateHz: 16_000.0,
                rmsDBFS: CapturedPCMChunk.computeRMSDBFS(samples),
                capturedAtContinuousTicks: manualClock.nowTicks()
            )
        }

        // Start Utterance A and trigger its silence finalization so A parks inside finishAndAwaitFinalTranscript().
        spyMic.emit(makeChunk(loud))
        manualClock.advance(byNanoseconds: 100_000_000)
        spyMic.emit(makeChunk(silent))
        let armedATimer = await manualClock.waitUntilPendingWaiters(atLeast: 1, timeout: .seconds(2))
        XCTAssertTrue(armedATimer)
        manualClock.advance(byNanoseconds: 650_000_000)
        let enteredAFinish = await sessionA.waitForFinishEntered(timeout: .seconds(2))
        XCTAssertTrue(enteredAFinish)

        // Start Utterance B while A is still parked in finishAndAwaitFinalTranscript().
        spyMic.emit(makeChunk(loud))
        let sawBStart = await collector.waitUntil(timeout: .seconds(2)) { events in
            events.filter {
                if case .speechStarted = $0 { return true }
                return false
            }.count >= 2
        }
        XCTAssertTrue(sawBStart)

        // Now release A: A MUST be dropped completely (0 final transcript, 0 utteranceEnded).
        await sessionA.releaseFinish(with: "古い発話A")
        try await Task.sleep(nanoseconds: 10_000_000)

        // Complete B cleanly via silence timeout.
        manualClock.advance(byNanoseconds: 100_000_000)
        spyMic.emit(makeChunk(silent))
        let armedBTimer = await manualClock.waitUntilPendingWaiters(atLeast: 1, timeout: .seconds(2))
        XCTAssertTrue(armedBTimer)
        manualClock.advance(byNanoseconds: 650_000_000)
        let sawUtteranceEnded = await collector.waitUntil(timeout: .seconds(2)) { events in
            events.contains {
                if case .utteranceEnded = $0 { return true }
                return false
            }
        }
        XCTAssertTrue(sawUtteranceEnded)
        reader.cancel()
        await reader.value

        let events = collector.events()
        let startedIDs = events.compactMap { ev -> UUID? in
            if case .speechStarted(let id, _, _, _) = ev { return id }
            return nil
        }
        XCTAssertEqual(startedIDs.count, 2)
        let idA = startedIDs[0]
        let idB = startedIDs[1]
        XCTAssertNotEqual(idA, idB)

        let finalSegs = events.compactMap { ev -> SpeechTranscriptSegment? in
            if case .transcript(let seg) = ev, seg.isFinal { return seg }
            return nil
        }
        let endedIDs = events.compactMap { ev -> UUID? in
            if case .utteranceEnded(let id, _, _) = ev { return id }
            return nil
        }
        XCTAssertFalse(finalSegs.contains { $0.utteranceID == idA }, "Stale Utterance A must emit 0 isFinal events")
        XCTAssertFalse(endedIDs.contains(idA), "Stale Utterance A must emit 0 utteranceEnded events")
        XCTAssertEqual(finalSegs.map(\.utteranceID), [idB])
        XCTAssertEqual(finalSegs.first?.text, "新しい発話B")
        XCTAssertEqual(endedIDs, [idB])
        await service.stopListening()
    }

    func testEmptySpeechOnsetArmsSilenceTimerAndAllowsSubsequentUtterance() async throws {
        let manualClock = SimulatedAudioClock(autoAdvanceOnSleep: false)
        let spyMic = SpyMicrophoneDriver()
        let sessionDriver = FakeSpeechTranscriberSessionDriver(
            plansByLocale: [
                "ja_JP": [
                    ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: ""),
                    ScriptedSessionPlan(volatilesByChunkIndex: [0: "棒グラフ"], finalTranscript: "棒グラフにして"),
                    ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "")
                ]
            ]
        )
        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: spyMic,
            initialCaptureMode: .liveMicrophone,
            clock: manualClock,
            endpointSilenceDurationNs: 650_000_000,
            sessionDriver: sessionDriver
        )

        let collector = LockedEventCollector()
        let reader = Task {
            for await event in service.events {
                collector.append(event)
            }
        }
        defer { reader.cancel() }

        try await service.startListening(localeIdentifier: "ja_JP")

        let loud = [Float](repeating: 0.10, count: 1_600)
        let silent = [Float](repeating: 0.0005, count: 1_600)
        let makeChunk: ([Float]) -> CapturedPCMChunk = { samples in
            CapturedPCMChunk(
                monoFloat32Samples: samples,
                sampleRateHz: 16_000.0,
                rmsDBFS: CapturedPCMChunk.computeRMSDBFS(samples),
                capturedAtContinuousTicks: manualClock.nowTicks()
            )
        }

        // 1. Loud noise chunk produces 0 volatile and 0 final text -> .speechStarted(noiseID) emitted.
        spyMic.emit(makeChunk(loud))
        for _ in 0..<100 {
            if collector.events().contains(where: { if case .speechStarted = $0 { return true }; return false }) {
                break
            }
            await Task.yield()
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let noiseIDs = collector.events().compactMap { event -> UUID? in
            if case .speechStarted(let id, _, _, _) = event { return id }
            return nil
        }
        XCTAssertEqual(noiseIDs.count, 1)
        let noiseID = try XCTUnwrap(noiseIDs.first)
        XCTAssertFalse(
            collector.events().contains {
                if case .transcript = $0 { return true }
                return false
            },
            "Noise onset session must emit 0 transcript events"
        )

        // 2. Trailing silence arms the endpoint timer even though hasReceivedNonEmptySpeech == false.
        manualClock.advance(byNanoseconds: 100_000_000)
        spyMic.emit(makeChunk(silent))
        for _ in 0..<100 where manualClock.pendingWaiterCount() == 0 {
            await Task.yield()
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(manualClock.pendingWaiterCount(), 1)

        // 3. Advancing by endpointSilenceDurationNs ends noiseID with 0 final transcripts and prewarms the next session.
        manualClock.advance(byNanoseconds: 650_000_000)
        for _ in 0..<100 {
            let endedNoise = collector.events().contains {
                if case .utteranceEnded(let id, _, _) = $0 { return id == noiseID }
                return false
            }
            if endedNoise && sessionDriver.preparedLocales().count >= 2 { break }
            await Task.yield()
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(
            collector.events().contains {
                if case .utteranceEnded(let id, _, _) = $0 { return id == noiseID }
                return false
            },
            "Expected .utteranceEnded for empty-onset noiseID"
        )
        XCTAssertFalse(
            collector.events().contains {
                if case .transcript(let seg) = $0, seg.isFinal, seg.utteranceID == noiseID { return true }
                return false
            },
            "Expected 0 isFinal transcripts for empty-onset noiseID"
        )
        XCTAssertGreaterThanOrEqual(sessionDriver.preparedLocales().count, 2)
        let firstSessionFinishes = await sessionDriver.createdSessions()[0].finishCallCount
        XCTAssertEqual(firstSessionFinishes, 1)

        // 4. Subsequent spoken utterance gets a distinct utteranceID and finalizes cleanly.
        spyMic.emit(makeChunk(loud))
        manualClock.advance(byNanoseconds: 100_000_000)
        spyMic.emit(makeChunk(silent))
        for _ in 0..<100 where manualClock.pendingWaiterCount() == 0 {
            await Task.yield()
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertEqual(manualClock.pendingWaiterCount(), 1)

        manualClock.advance(byNanoseconds: 650_000_000)
        for _ in 0..<100 {
            let endedCount = collector.events().reduce(0) { count, event in
                if case .utteranceEnded = event { return count + 1 }
                return count
            }
            if endedCount >= 2 { break }
            await Task.yield()
            try await Task.sleep(nanoseconds: 1_000_000)
        }

        let events = collector.events()
        let startedIDs = events.compactMap { event -> UUID? in
            if case .speechStarted(let id, _, _, _) = event { return id }
            return nil
        }
        XCTAssertEqual(startedIDs.count, 2)
        let spokenID = try XCTUnwrap(startedIDs.last)
        XCTAssertNotEqual(spokenID, noiseID)

        let finalSegments = events.compactMap { event -> SpeechTranscriptSegment? in
            if case .transcript(let seg) = event, seg.isFinal { return seg }
            return nil
        }
        XCTAssertEqual(finalSegments.count, 1)
        XCTAssertEqual(finalSegments.first?.utteranceID, spokenID)
        XCTAssertEqual(finalSegments.first?.text, "棒グラフにして")

        let endedIDs = events.compactMap { event -> UUID? in
            if case .utteranceEnded(let id, _, _) = event { return id }
            return nil
        }
        XCTAssertEqual(endedIDs, [noiseID, spokenID])

        let secondSessionFinishes = await sessionDriver.createdSessions()[1].finishCallCount
        XCTAssertEqual(secondSessionFinishes, 1)
        await service.stopListening()
    }

    func testResumedSpeechChunkInvalidatesSilenceTimerSynchronouslyBeforeAppendAwait() async throws {
        actor GatedAppendSession: PreparedSpeechTranscriberSession {
            nonisolated let localeIdentifier: String
            private let pauseOnAppendIndex: Int
            private let volatileOnPausedAppend: String
            private let finalTranscript: String
            private var volatileCallback: (@Sendable (String) -> Void)?
            private(set) var appendCount: Int = 0
            private(set) var finishCallCount: Int = 0
            private(set) var cancelCallCount: Int = 0
            private var appendPaused = false
            private var appendReleased = false
            private var appendPausedWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
            private var appendPausedTimeoutTasks: [UUID: Task<Void, Never>] = [:]
            private var appendResumeContinuation: CheckedContinuation<Void, Never>?

            init(
                localeIdentifier: String,
                pauseOnAppendIndex: Int,
                volatileOnPausedAppend: String,
                finalTranscript: String
            ) {
                self.localeIdentifier = localeIdentifier
                self.pauseOnAppendIndex = pauseOnAppendIndex
                self.volatileOnPausedAppend = volatileOnPausedAppend
                self.finalTranscript = finalTranscript
            }

            func beginStreaming(onVolatileTranscript: @escaping @Sendable (String) -> Void) async throws {
                self.volatileCallback = onVolatileTranscript
            }

            func appendMonoFloat32Samples(_ samples: ArraySlice<Float>, sampleRateHz: Double) async throws {
                let idx = appendCount
                appendCount += 1
                if idx == pauseOnAppendIndex {
                    appendPaused = true
                    let waiters = Array(appendPausedWaiters.values)
                    let timeouts = Array(appendPausedTimeoutTasks.values)
                    appendPausedWaiters.removeAll()
                    appendPausedTimeoutTasks.removeAll()
                    for timeout in timeouts { timeout.cancel() }
                    for waiter in waiters { waiter.resume(returning: true) }
                    if !appendReleased {
                        await withCheckedContinuation { continuation in
                            if appendReleased {
                                continuation.resume()
                            } else {
                                appendResumeContinuation = continuation
                            }
                        }
                    }
                    if !volatileOnPausedAppend.isEmpty {
                        volatileCallback?(volatileOnPausedAppend)
                    }
                }
            }

            func waitUntilAppendPaused(timeout: Duration = .seconds(2)) async -> Bool {
                if appendPaused { return true }
                let id = UUID()
                return await withCheckedContinuation { continuation in
                    if appendPaused {
                        continuation.resume(returning: true)
                    } else {
                        appendPausedWaiters[id] = continuation
                        appendPausedTimeoutTasks[id] = Task { [weak self] in
                            try? await Task.sleep(for: timeout)
                            guard !Task.isCancelled, let self else { return }
                            await self.expireAppendPausedWaiter(id: id)
                        }
                    }
                }
            }

            private func expireAppendPausedWaiter(id: UUID) {
                appendPausedTimeoutTasks.removeValue(forKey: id)
                if let waiter = appendPausedWaiters.removeValue(forKey: id) {
                    waiter.resume(returning: false)
                }
            }

            func releasePausedAppend() {
                appendReleased = true
                let cont = appendResumeContinuation
                appendResumeContinuation = nil
                cont?.resume()
            }

            func finishAndAwaitFinalTranscript() async throws -> String {
                finishCallCount += 1
                return finalTranscript
            }

            func cancel() async {
                cancelCallCount += 1
                appendReleased = true
                let cont = appendResumeContinuation
                appendResumeContinuation = nil
                cont?.resume()
            }
        }

        final class GatedAppendDriver: SpeechTranscriberSessionDriving, Sendable {
            private let sessions: [GatedAppendSession]
            private let lock = OSAllocatedUnfairLock(initialState: 0)

            init(sessions: [GatedAppendSession]) {
                self.sessions = sessions
            }

            func isTranscriberAvailable() -> Bool { true }

            func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                let idx = lock.withLock { count -> Int in
                    let current = count
                    count += 1
                    return current
                }
                return sessions[min(idx, sessions.count - 1)]
            }
        }

        let session1 = GatedAppendSession(
            localeIdentifier: "ja_JP",
            pauseOnAppendIndex: 2,
            volatileOnPausedAppend: "やっぱり削除しないで",
            finalTranscript: "やっぱり削除しないで"
        )
        let session2 = GatedAppendSession(
            localeIdentifier: "ja_JP",
            pauseOnAppendIndex: -1,
            volatileOnPausedAppend: "",
            finalTranscript: ""
        )
        let manualClock = SimulatedAudioClock(autoAdvanceOnSleep: false)
        let spyMic = SpyMicrophoneDriver()
        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: spyMic,
            initialCaptureMode: .liveMicrophone,
            clock: manualClock,
            endpointSilenceDurationNs: 650_000_000,
            sessionDriver: GatedAppendDriver(sessions: [session1, session2])
        )

        let collector = LockedEventCollector()
        let eventReader = Task {
            for await event in service.events {
                collector.append(event)
                if case .utteranceEnded = event { break }
            }
        }
        defer { eventReader.cancel() }

        try await service.startListening(localeIdentifier: "ja_JP")
        let loud = [Float](repeating: 0.10, count: 1_600)
        let silent = [Float](repeating: 0.0005, count: 1_600)
        let makeChunk: ([Float]) -> CapturedPCMChunk = { samples in
            CapturedPCMChunk(
                monoFloat32Samples: samples,
                sampleRateHz: 16_000.0,
                rmsDBFS: CapturedPCMChunk.computeRMSDBFS(samples),
                capturedAtContinuousTicks: manualClock.nowTicks()
            )
        }

        // Chunk 0 (noise onset, 0 volatiles) + Chunk 1 (silent) arms the 650 ms silence timer.
        spyMic.emit(makeChunk(loud))
        manualClock.advance(byNanoseconds: 100_000_000)
        spyMic.emit(makeChunk(silent))
        let armedInitialTimer = await manualClock.waitUntilPendingWaiters(atLeast: 1, timeout: .seconds(2))
        XCTAssertTrue(armedInitialTimer, "Expected initial 650 ms silence timer waiter within timeout")
        XCTAssertEqual(manualClock.pendingWaiterCount(), 1)

        // Chunk 2 (loud speech resumes) pauses inside appendMonoFloat32Samples.
        manualClock.advance(byNanoseconds: 300_000_000)
        spyMic.emit(makeChunk(loud))
        let appendPaused = await session1.waitUntilAppendPaused(timeout: .seconds(2))
        XCTAssertTrue(appendPaused, "Expected resumed speech chunk to pause inside appendMonoFloat32Samples within timeout")
        guard appendPaused else {
            await session1.releasePausedAppend()
            await service.stopListening()
            return
        }
        XCTAssertEqual(manualClock.pendingWaiterCount(), 0, "Resumed speech chunk must cancel silence timer synchronously BEFORE awaiting appendMonoFloat32Samples")

        // Advance past 650 ms while appendMonoFloat32Samples is still suspended: 0 premature finalizations.
        manualClock.advance(byNanoseconds: 700_000_000)
        await Task.yield()
        _ = await service.isListening()
        let finishesWhilePaused = await session1.finishCallCount
        XCTAssertEqual(finishesWhilePaused, 0)
        XCTAssertFalse(
            collector.events().contains {
                if case .utteranceEnded = $0 { return true }
                return false
            },
            "Advancing clock past 650 ms while resumed speech append is suspended must not emit .utteranceEnded"
        )

        // Release appendMonoFloat32Samples: wait deterministically for volatile emission, still 0 premature finalizations.
        await session1.releasePausedAppend()
        let sawVolatile = await collector.waitUntil(timeout: .seconds(2)) { events in
            events.contains {
                if case .transcript(let seg) = $0 { return !seg.isFinal && seg.text == "やっぱり削除しないで" }
                return false
            }
        }
        XCTAssertTrue(sawVolatile, "Expected resumed speech volatile transcript after releasing paused append")
        let finishesAfterRelease = await session1.finishCallCount
        XCTAssertEqual(finishesAfterRelease, 0)
        XCTAssertFalse(
            collector.events().contains {
                if case .utteranceEnded = $0 { return true }
                if case .transcript(let seg) = $0 { return seg.isFinal }
                return false
            }
        )

        // Chunk 3 (trailing silence) + 650 ms finalizes cleanly.
        manualClock.advance(byNanoseconds: 100_000_000)
        spyMic.emit(makeChunk(silent))
        let armedTrailingTimer = await manualClock.waitUntilPendingWaiters(atLeast: 1, timeout: .seconds(2))
        XCTAssertTrue(armedTrailingTimer, "Expected trailing 650 ms silence timer waiter within timeout")
        XCTAssertEqual(manualClock.pendingWaiterCount(), 1)
        manualClock.advance(byNanoseconds: 650_000_000)
        let observedEnd = await awaitTaskCompletion(eventReader, timeout: .seconds(2))
        XCTAssertTrue(observedEnd, "Expected .utteranceEnded within timeout")

        let finalFinishes = await session1.finishCallCount
        XCTAssertEqual(finalFinishes, 1)
        let events = collector.events()
        let startedIDs = events.compactMap { ev -> UUID? in
            if case .speechStarted(let id, _, _, _) = ev { return id }
            return nil
        }
        let finalSegs = events.compactMap { ev -> SpeechTranscriptSegment? in
            if case .transcript(let seg) = ev, seg.isFinal { return seg }
            return nil
        }
        let endedIDs = events.compactMap { ev -> UUID? in
            if case .utteranceEnded(let id, _, _) = ev { return id }
            return nil
        }
        XCTAssertEqual(startedIDs.count, 1)
        XCTAssertEqual(finalSegs.count, 1)
        XCTAssertEqual(finalSegs.first?.text, "やっぱり削除しないで")
        XCTAssertEqual(endedIDs, startedIDs)
        await service.stopListening()
    }

    func testStopListeningAndMuteWhileStartListeningIsPausedInPrepareSessionPreventHardwareMicStart() async throws {
        actor PreparePauseGate {
            private var shouldPause = false
            private var paused = false
            private var released = false
            private var pausedWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
            private var pausedTimeoutTasks: [UUID: Task<Void, Never>] = [:]
            private var resumeContinuation: CheckedContinuation<Void, Never>?

            func arm() {
                shouldPause = true
                paused = false
                released = false
            }

            func pauseIfArmed() async {
                guard shouldPause else { return }
                shouldPause = false
                paused = true
                let waiters = Array(pausedWaiters.values)
                let timeouts = Array(pausedTimeoutTasks.values)
                pausedWaiters.removeAll()
                pausedTimeoutTasks.removeAll()
                for timeout in timeouts { timeout.cancel() }
                for waiter in waiters { waiter.resume(returning: true) }
                if released { return }
                await withCheckedContinuation { continuation in
                    if released {
                        continuation.resume()
                    } else {
                        resumeContinuation = continuation
                    }
                }
            }

            func waitUntilPaused(timeout: Duration = .seconds(2)) async -> Bool {
                if paused { return true }
                let id = UUID()
                return await withCheckedContinuation { continuation in
                    if paused {
                        continuation.resume(returning: true)
                    } else {
                        pausedWaiters[id] = continuation
                        pausedTimeoutTasks[id] = Task { [weak self] in
                            try? await Task.sleep(for: timeout)
                            guard !Task.isCancelled, let self else { return }
                            await self.expirePausedWaiter(id: id)
                        }
                    }
                }
            }

            private func expirePausedWaiter(id: UUID) {
                pausedTimeoutTasks.removeValue(forKey: id)
                if let waiter = pausedWaiters.removeValue(forKey: id) {
                    waiter.resume(returning: false)
                }
            }

            func release() {
                released = true
                let cont = resumeContinuation
                resumeContinuation = nil
                cont?.resume()
            }
        }

        final class PausablePrepareSessionDriver: SpeechTranscriberSessionDriving, Sendable {
            let gate = PreparePauseGate()
            private let lock = OSAllocatedUnfairLock(initialState: [FakePreparedTranscriberSession]())

            func isTranscriberAvailable() -> Bool { true }
            func createdSessions() -> [FakePreparedTranscriberSession] { lock.withLock { $0 } }

            func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                await gate.pauseIfArmed()
                let session = FakePreparedTranscriberSession(
                    localeIdentifier: localeIdentifier,
                    plan: ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "")
                )
                lock.withLock { $0.append(session) }
                return session
            }
        }

        let spyMic = SpyMicrophoneDriver()
        let driver = PausablePrepareSessionDriver()
        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: spyMic,
            initialCaptureMode: .liveMicrophone,
            clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
            sessionDriver: driver
        )

        // 1. stopListening() while startListening() is paused inside prepareSession().
        await driver.gate.arm()
        let startTask1 = Task {
            try await service.startListening(localeIdentifier: "ja_JP")
        }
        let paused1 = await driver.gate.waitUntilPaused(timeout: .seconds(2))
        XCTAssertTrue(paused1, "Expected startTask1 to pause inside prepareSession() within timeout")
        guard paused1 else {
            await driver.gate.release()
            startTask1.cancel()
            return
        }
        await service.stopListening()
        await driver.gate.release()
        let finished1 = try await awaitThrowingTaskCompletion(startTask1, timeout: .seconds(2))
        XCTAssertTrue(finished1, "Expected startTask1 to complete within timeout")

        let listeningAfterStop = await service.isListening()
        XCTAssertFalse(listeningAfterStop)
        XCTAssertEqual(spyMic.startCaptureCallCount(), 0)
        XCTAssertEqual(driver.createdSessions().count, 1)
        let firstSessionCancels = await driver.createdSessions()[0].cancelCallCount
        XCTAssertEqual(firstSessionCancels, 1)

        // 2a. setMicrophoneMuted(true) while unmuted and startListening() is paused inside prepareSession().
        await driver.gate.arm()
        let startTask2 = Task {
            try await service.startListening(localeIdentifier: "ja_JP")
        }
        let paused2 = await driver.gate.waitUntilPaused(timeout: .seconds(2))
        XCTAssertTrue(paused2, "Expected startTask2 to pause inside prepareSession() within timeout")
        guard paused2 else {
            await driver.gate.release()
            startTask2.cancel()
            return
        }
        await service.setMicrophoneMuted(true)
        await driver.gate.release()
        let finished2 = try await awaitThrowingTaskCompletion(startTask2, timeout: .seconds(2))
        XCTAssertTrue(finished2, "Expected startTask2 to complete within timeout")

        let listeningAfterMute = await service.isListening()
        XCTAssertFalse(listeningAfterMute)
        XCTAssertEqual(spyMic.startCaptureCallCount(), 0)
        XCTAssertEqual(driver.createdSessions().count, 2)
        let secondSessionCancels = await driver.createdSessions()[1].cancelCallCount
        XCTAssertEqual(secondSessionCancels, 1)

        // 2b. Repeated setMicrophoneMuted(true) while ALREADY muted still invalidates an in-flight startListening().
        await driver.gate.arm()
        let startTask3 = Task {
            try await service.startListening(localeIdentifier: "ja_JP")
        }
        let paused3 = await driver.gate.waitUntilPaused(timeout: .seconds(2))
        XCTAssertTrue(paused3, "Expected startTask3 to pause inside prepareSession() within timeout")
        guard paused3 else {
            await driver.gate.release()
            startTask3.cancel()
            return
        }
        await service.setMicrophoneMuted(true)
        await driver.gate.release()
        let finished3 = try await awaitThrowingTaskCompletion(startTask3, timeout: .seconds(2))
        XCTAssertTrue(finished3, "Expected startTask3 to complete within timeout")

        let listeningAfterRepeatedMute = await service.isListening()
        XCTAssertFalse(listeningAfterRepeatedMute)
        XCTAssertEqual(spyMic.startCaptureCallCount(), 0)
        XCTAssertEqual(driver.createdSessions().count, 3)
        let thirdSessionCancels = await driver.createdSessions()[2].cancelCallCount
        XCTAssertEqual(thirdSessionCancels, 1)
    }

    func testSettingIdenticalCaptureModeDoesNotInvalidateInFlightStartListening() async throws {
        actor PreparePauseGate {
            private var shouldPause = false
            private var paused = false
            private var released = false
            private var pausedWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
            private var pausedTimeoutTasks: [UUID: Task<Void, Never>] = [:]
            private var resumeContinuation: CheckedContinuation<Void, Never>?

            func arm() {
                shouldPause = true
                paused = false
                released = false
            }

            func pauseIfArmed() async {
                guard shouldPause else { return }
                shouldPause = false
                paused = true
                let waiters = Array(pausedWaiters.values)
                let timeouts = Array(pausedTimeoutTasks.values)
                pausedWaiters.removeAll()
                pausedTimeoutTasks.removeAll()
                for timeout in timeouts { timeout.cancel() }
                for waiter in waiters { waiter.resume(returning: true) }
                if released { return }
                await withCheckedContinuation { continuation in
                    if released {
                        continuation.resume()
                    } else {
                        resumeContinuation = continuation
                    }
                }
            }

            func waitUntilPaused(timeout: Duration = .seconds(2)) async -> Bool {
                if paused { return true }
                let id = UUID()
                return await withCheckedContinuation { continuation in
                    if paused {
                        continuation.resume(returning: true)
                    } else {
                        pausedWaiters[id] = continuation
                        pausedTimeoutTasks[id] = Task { [weak self] in
                            try? await Task.sleep(for: timeout)
                            guard !Task.isCancelled, let self else { return }
                            await self.expirePausedWaiter(id: id)
                        }
                    }
                }
            }

            private func expirePausedWaiter(id: UUID) {
                pausedTimeoutTasks.removeValue(forKey: id)
                if let waiter = pausedWaiters.removeValue(forKey: id) {
                    waiter.resume(returning: false)
                }
            }

            func release() {
                released = true
                let cont = resumeContinuation
                resumeContinuation = nil
                cont?.resume()
            }
        }

        final class PausablePrepareSessionDriver: SpeechTranscriberSessionDriving, Sendable {
            let gate = PreparePauseGate()
            func isTranscriberAvailable() -> Bool { true }
            func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                await gate.pauseIfArmed()
                return FakePreparedTranscriberSession(
                    localeIdentifier: localeIdentifier,
                    plan: ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "")
                )
            }
        }

        let spyMic = SpyMicrophoneDriver()
        let driver = PausablePrepareSessionDriver()
        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: spyMic,
            initialCaptureMode: .liveMicrophone,
            clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
            sessionDriver: driver
        )

        await driver.gate.arm()
        let startTask = Task {
            try await service.startListening(localeIdentifier: "ja_JP")
        }
        let paused = await driver.gate.waitUntilPaused(timeout: .seconds(2))
        XCTAssertTrue(paused, "Expected startListening to pause inside prepareSession() within timeout")
        guard paused else {
            await driver.gate.release()
            startTask.cancel()
            return
        }

        // Setting the identical capture mode must be a true no-op that does not invalidate startListening.
        await service.setCaptureMode(.liveMicrophone)
        await driver.gate.release()
        let finished = try await awaitThrowingTaskCompletion(startTask, timeout: .seconds(2))
        XCTAssertTrue(finished, "Expected startListening to complete within timeout")

        let isListening = await service.isListening()
        XCTAssertTrue(isListening)
        XCTAssertEqual(spyMic.startCaptureCallCount(), 1)
        await service.stopListening()
    }

    func testStartListeningFailureThrowsWithoutEventDoubleEmitAndRuntimeFailureCarriesSessionID() async throws {
        actor FailingAppendSession: PreparedSpeechTranscriberSession {
            nonisolated let localeIdentifier: String
            init(localeIdentifier: String) { self.localeIdentifier = localeIdentifier }
            func beginStreaming(onVolatileTranscript: @escaping @Sendable (String) -> Void) async throws {}
            func appendMonoFloat32Samples(_ samples: ArraySlice<Float>, sampleRateHz: Double) async throws {
                throw SpeechInputFailure.engineFailure("Runtime analyzer failure")
            }
            func finishAndAwaitFinalTranscript() async throws -> String { "" }
            func cancel() async {}
        }

        final class PrepareThenFailDriver: SpeechTranscriberSessionDriving, Sendable {
            private let lock = OSAllocatedUnfairLock(initialState: 0)
            func isTranscriberAvailable() -> Bool { true }
            func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                let attempt = lock.withLock { value -> Int in
                    value += 1
                    return value
                }
                if attempt == 1 {
                    throw SpeechInputFailure.engineFailure("Prepare failed synchronously")
                }
                return FailingAppendSession(localeIdentifier: localeIdentifier)
            }
        }

        let spyMic = SpyMicrophoneDriver()
        let manualClock = SimulatedAudioClock(autoAdvanceOnSleep: false)
        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(supported: ["ja_JP", "en_US"], installed: ["ja_JP"]),
            microphoneDriver: spyMic,
            initialCaptureMode: .liveMicrophone,
            clock: manualClock,
            sessionDriver: PrepareThenFailDriver()
        )

        let collector = LockedEventCollector()
        let reader = Task {
            for await event in service.events {
                collector.append(event)
            }
        }
        defer { reader.cancel() }

        // 1. Uninstalled locale fails synchronously without emitting .failure on events.
        do {
            try await service.startListening(localeIdentifier: "fr_FR", listeningSessionID: 41)
            XCTFail("Expected uninstalled locale startListening to throw .speechPackMissing")
        } catch let failure as SpeechInputFailure {
            XCTAssertEqual(failure, .speechPackMissing(localeIdentifier: "fr_FR"))
        }
        let listeningAfterMissing = await service.isListening()
        XCTAssertFalse(listeningAfterMissing)

        // 2. prepareSession failure throws synchronously without emitting .failure on events.
        do {
            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 42)
            XCTFail("Expected prepareSession failure startListening to throw .engineFailure")
        } catch let failure as SpeechInputFailure {
            XCTAssertEqual(failure, .engineFailure("Prepare failed synchronously"))
        }
        let listeningAfterPrepareFailure = await service.isListening()
        XCTAssertFalse(listeningAfterPrepareFailure)

        // 3. Session 43 starts cleanly, then runtime append failure emits EXACTLY 1 .failure tagged with sessionID 43.
        try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 43)
        let loud = [Float](repeating: 0.12, count: 1_600)
        spyMic.emit(
            CapturedPCMChunk(
                monoFloat32Samples: loud,
                sampleRateHz: 16_000.0,
                rmsDBFS: CapturedPCMChunk.computeRMSDBFS(loud),
                capturedAtContinuousTicks: manualClock.nowTicks()
            )
        )

        let sawFailure = await collector.waitUntil(timeout: .seconds(2)) { events in
            events.contains {
                if case .failure = $0 { return true }
                return false
            }
        }
        XCTAssertTrue(sawFailure, "Expected async runtime .failure event within timeout")
        let failures = collector.events().compactMap { event -> (SpeechInputFailure, UInt64?)? in
            if case .failure(let failure, let sessionID) = event {
                return (failure, sessionID)
            }
            return nil
        }
        XCTAssertEqual(failures.count, 1, "startListening errors must not double-emit .failure events")
        XCTAssertEqual(failures.first?.0, .engineFailure("Runtime analyzer failure"))
        XCTAssertEqual(failures.first?.1, 43)
        let listeningAfterRuntimeFailure = await service.isListening()
        XCTAssertFalse(listeningAfterRuntimeFailure)
    }

    func testR8B3StaleFeedPCMChunksAndSameLocaleLiveErrorDoNotStopNewerSession() async throws {
        actor AsyncGate {
            private var armed = false
            private var entered = false
            private var released = false
            private var enteredWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
            private var enteredTimeouts: [UUID: Task<Void, Never>] = [:]
            private var resumeWaiter: CheckedContinuation<Void, Never>?

            func arm() {
                armed = true
                entered = false
                released = false
            }

            func enterAndWaitIfArmed() async {
                guard armed else { return }
                armed = false
                entered = true
                let waiters = Array(enteredWaiters.values)
                let timeouts = Array(enteredTimeouts.values)
                enteredWaiters.removeAll()
                enteredTimeouts.removeAll()
                for t in timeouts { t.cancel() }
                for w in waiters { w.resume(returning: true) }
                if released { return }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if released {
                        continuation.resume()
                    } else {
                        resumeWaiter = continuation
                    }
                }
            }

            func waitUntilEntered(timeout: Duration = .seconds(2)) async -> Bool {
                if entered { return true }
                let id = UUID()
                return await withCheckedContinuation { continuation in
                    if entered {
                        continuation.resume(returning: true)
                    } else {
                        enteredWaiters[id] = continuation
                        enteredTimeouts[id] = Task { [weak self] in
                            try? await Task.sleep(for: timeout)
                            guard !Task.isCancelled, let self else { return }
                            await self.expire(id: id)
                        }
                    }
                }
            }

            private func expire(id: UUID) {
                enteredTimeouts.removeValue(forKey: id)
                enteredWaiters.removeValue(forKey: id)?.resume(returning: false)
            }

            func release() {
                released = true
                let r = resumeWaiter
                resumeWaiter = nil
                r?.resume()
            }
        }

        // Part 1: Stale feedPCMChunks paused inside session.cancel() while Session B starts.
        do {
            actor CancelPausedFailingSession: PreparedSpeechTranscriberSession {
                nonisolated let localeIdentifier: String
                let shouldFailAndPauseCancel: Bool
                let cancelGate: AsyncGate
                init(localeIdentifier: String, shouldFailAndPauseCancel: Bool, cancelGate: AsyncGate) {
                    self.localeIdentifier = localeIdentifier
                    self.shouldFailAndPauseCancel = shouldFailAndPauseCancel
                    self.cancelGate = cancelGate
                }
                func beginStreaming(onVolatileTranscript: @escaping @Sendable (String) -> Void) async throws {}
                func appendMonoFloat32Samples(_ samples: ArraySlice<Float>, sampleRateHz: Double) async throws {
                    if shouldFailAndPauseCancel {
                        throw SpeechInputFailure.engineFailure("stale feed error")
                    }
                }
                func finishAndAwaitFinalTranscript() async throws -> String { "ok" }
                func cancel() async {
                    if shouldFailAndPauseCancel {
                        await cancelGate.enterAndWaitIfArmed()
                    }
                }
            }

            final class CancelPausedDriver: SpeechTranscriberSessionDriving, Sendable {
                let cancelGate = AsyncGate()
                private let lock = OSAllocatedUnfairLock(initialState: 0)
                func isTranscriberAvailable() -> Bool { true }
                func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                    let index = lock.withLock { value -> Int in
                        value += 1
                        return value
                    }
                    return CancelPausedFailingSession(
                        localeIdentifier: localeIdentifier,
                        shouldFailAndPauseCancel: index == 1,
                        cancelGate: cancelGate
                    )
                }
            }

            let spyMic = SpyMicrophoneDriver()
            let driver = CancelPausedDriver()
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: spyMic,
                initialCaptureMode: .liveMicrophone,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: driver
            )
            let collector = LockedEventCollector()
            let reader = Task {
                for await event in service.events {
                    collector.append(event)
                }
            }
            defer { reader.cancel() }

            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 101)
            await driver.cancelGate.arm()
            let feedTask = Task {
                _ = try await service.feedPCMChunks(
                    PCMChunkFeedRequest(
                        localeIdentifier: "ja_JP",
                        monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 1_600),
                        realTimePaced: false
                    )
                )
            }
            let pausedInCancel = await driver.cancelGate.waitUntilEntered(timeout: .seconds(2))
            XCTAssertTrue(pausedInCancel, "Expected stale feedPCMChunks to pause in session.cancel()")
            guard pausedInCancel else {
                await driver.cancelGate.release()
                feedTask.cancel()
                return
            }

            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 102)
            let stopCountWhenBStarted = spyMic.stopCaptureCallCount()
            await driver.cancelGate.release()

            do {
                try await feedTask.value
                XCTFail("Expected stale feedPCMChunks to throw to caller")
            } catch let failure as SpeechInputFailure {
                XCTAssertEqual(failure, .engineFailure("stale feed error"))
            }

            let bStillListening = await service.isListening()
            let stopCountAfterA = spyMic.stopCaptureCallCount()
            let emittedFailures = collector.events().filter {
                if case .failure = $0 { return true }
                return false
            }
            XCTAssertTrue(bStillListening, "Session B must stay listening when stale feedPCMChunks fails")
            XCTAssertEqual(stopCountAfterA, stopCountWhenBStarted, "Stale feedPCMChunks must not stop Session B's mic")
            XCTAssertTrue(emittedFailures.isEmpty, "Stale feedPCMChunks must emit 0 .failure events")
            await service.stopListening()
        }

        // Part 2: Same-locale live analyzer error paused inside appendMonoFloat32Samples while Session B restarts on "ja_JP".
        do {
            actor AppendPausedFailingSession: PreparedSpeechTranscriberSession {
                nonisolated let localeIdentifier: String
                let shouldPauseAndFail: Bool
                let appendGate: AsyncGate
                private(set) var receivedChunkCount: Int = 0
                init(localeIdentifier: String, shouldPauseAndFail: Bool, appendGate: AsyncGate) {
                    self.localeIdentifier = localeIdentifier
                    self.shouldPauseAndFail = shouldPauseAndFail
                    self.appendGate = appendGate
                }
                func beginStreaming(onVolatileTranscript: @escaping @Sendable (String) -> Void) async throws {}
                func appendMonoFloat32Samples(_ samples: ArraySlice<Float>, sampleRateHz: Double) async throws {
                    receivedChunkCount += 1
                    if shouldPauseAndFail {
                        await appendGate.enterAndWaitIfArmed()
                        throw SpeechInputFailure.engineFailure("stale same-locale live error")
                    }
                }
                func finishAndAwaitFinalTranscript() async throws -> String { "ok" }
                func cancel() async {}
            }

            final class SameLocaleDriver: SpeechTranscriberSessionDriving, Sendable {
                let appendGate = AsyncGate()
                private let lock = OSAllocatedUnfairLock(initialState: [AppendPausedFailingSession]())
                func isTranscriberAvailable() -> Bool { true }
                func sessions() -> [AppendPausedFailingSession] { lock.withLock { $0 } }
                func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                    lock.withLock { list in
                        let session = AppendPausedFailingSession(
                            localeIdentifier: localeIdentifier,
                            shouldPauseAndFail: list.isEmpty,
                            appendGate: appendGate
                        )
                        list.append(session)
                        return session
                    }
                }
            }

            let spyMic = SpyMicrophoneDriver()
            let manualClock = SimulatedAudioClock(autoAdvanceOnSleep: false)
            let driver = SameLocaleDriver()
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: spyMic,
                initialCaptureMode: .liveMicrophone,
                clock: manualClock,
                sessionDriver: driver
            )
            let collector = LockedEventCollector()
            let reader = Task {
                for await event in service.events {
                    collector.append(event)
                }
            }
            defer { reader.cancel() }

            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 201)
            await driver.appendGate.arm()
            let loud = [Float](repeating: 0.12, count: 1_600)
            let makeLoudChunk = {
                CapturedPCMChunk(
                    monoFloat32Samples: loud,
                    sampleRateHz: 16_000.0,
                    rmsDBFS: CapturedPCMChunk.computeRMSDBFS(loud),
                    capturedAtContinuousTicks: manualClock.nowTicks()
                )
            }
            spyMic.emit(makeLoudChunk())

            let pausedInAppend = await driver.appendGate.waitUntilEntered(timeout: .seconds(2))
            XCTAssertTrue(pausedInAppend, "Expected Session A live chunk to pause in appendMonoFloat32Samples")
            guard pausedInAppend else {
                await driver.appendGate.release()
                return
            }

            // Restart Session B on the SAME "ja_JP" locale.
            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 202)
            let stopCountWhenBStarted = spyMic.stopCaptureCallCount()
            await driver.appendGate.release()

            // Feed a fresh loud chunk into Session B and verify Session B handles it without interruption.
            spyMic.emit(makeLoudChunk())
            let bProcessed = await collector.waitUntil(timeout: .seconds(2)) { events in
                events.filter {
                    if case .speechStarted = $0 { return true }
                    return false
                }.count >= 2
            }
            XCTAssertTrue(bProcessed, "Expected Session B to receive and process a new utterance")

            let bStillListening = await service.isListening()
            let stopCountAfterA = spyMic.stopCaptureCallCount()
            let emittedFailures = collector.events().filter {
                if case .failure = $0 { return true }
                return false
            }
            XCTAssertTrue(bStillListening, "Session B must stay listening after stale same-locale Session A error")
            XCTAssertEqual(stopCountAfterA, stopCountWhenBStarted, "Stale same-locale error must not stop Session B's mic")
            XCTAssertTrue(emittedFailures.isEmpty, "Stale same-locale error must emit 0 .failure events")
            await service.stopListening()
        }
    }

    func testR9B3StaleFeedPCMChunksNeverStealsPrewarmedSessionOrInjectsEvents() async throws {
        actor R9AssetManagerGate: SpeechAssetManaging {
            private let supported: Set<String>
            private let installed: Set<String>
            private var armed = false
            private var entered = false
            private var released = false
            private var enteredWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
            private var enteredTimeouts: [UUID: Task<Void, Never>] = [:]
            private var resumeCont: CheckedContinuation<Void, Never>?

            init(supported: Set<String> = ["ja_JP", "en_US"], installed: Set<String> = ["ja_JP", "en_US"]) {
                self.supported = supported
                self.installed = installed
            }

            func armNextInstalledLocalesPause() {
                armed = true
                entered = false
                released = false
            }

            func waitUntilEntered(timeout: Duration = .seconds(2)) async -> Bool {
                if entered { return true }
                let id = UUID()
                return await withCheckedContinuation { continuation in
                    if entered {
                        continuation.resume(returning: true)
                    } else {
                        enteredWaiters[id] = continuation
                        enteredTimeouts[id] = Task { [weak self] in
                            try? await Task.sleep(for: timeout)
                            guard !Task.isCancelled, let self else { return }
                            await self.expire(id: id)
                        }
                    }
                }
            }

            private func expire(id: UUID) {
                enteredTimeouts.removeValue(forKey: id)
                enteredWaiters.removeValue(forKey: id)?.resume(returning: false)
            }

            func release() {
                released = true
                let cont = resumeCont
                resumeCont = nil
                cont?.resume()
            }

            func supportedLocales() async -> Set<String> { supported }

            func installedLocales() async -> Set<String> {
                if armed {
                    armed = false
                    entered = true
                    let waiters = Array(enteredWaiters.values)
                    let timeouts = Array(enteredTimeouts.values)
                    enteredWaiters.removeAll()
                    enteredTimeouts.removeAll()
                    for t in timeouts { t.cancel() }
                    for w in waiters { w.resume(returning: true) }
                    if !released {
                        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                            if released {
                                continuation.resume()
                            } else {
                                resumeCont = continuation
                            }
                        }
                    }
                }
                return installed
            }

            func requestInstall(locale: String) async throws {}
        }

        // Case 1: Stale feedPCMChunks A paused in validateTranscriberAndLocaleInstalled (installedLocales)
        // while Session B starts ("en_US", sessionID: 2) and prewarms its session.
        do {
            let spyMic = SpyMicrophoneDriver()
            let assets = R9AssetManagerGate()
            let driver = FakeSpeechTranscriberSessionDriver(
                plansByLocale: [
                    "ja_JP": [ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "stale-A")],
                    "en_US": [ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "fresh-B")]
                ]
            )
            let service = SpeechInputService(
                assetManager: assets,
                microphoneDriver: spyMic,
                initialCaptureMode: .pcmEvaluationOnly,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: driver
            )
            let collector = LockedEventCollector()
            let reader = Task {
                for await ev in service.events { collector.append(ev) }
            }
            defer { reader.cancel() }

            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
            await assets.armNextInstalledLocalesPause()
            let feedTaskA = Task {
                try await service.feedPCMChunks(
                    PCMChunkFeedRequest(
                        localeIdentifier: "ja_JP",
                        monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 1_600),
                        realTimePaced: false
                    )
                )
            }
            let pausedInValidate = await assets.waitUntilEntered(timeout: .seconds(2))
            XCTAssertTrue(pausedInValidate, "Expected stale feedPCMChunks A to pause inside installedLocales()")

            try await service.startListening(localeIdentifier: "en_US", listeningSessionID: 2)
            let sessionsAfterBStarted = driver.createdSessions()
            XCTAssertEqual(sessionsAfterBStarted.count, 2)
            let bPrewarmed = sessionsAfterBStarted[1]
            XCTAssertEqual(bPrewarmed.localeIdentifier, "en_US")

            await assets.release()
            do {
                _ = try await feedTaskA.value
                XCTFail("Expected stale feedPCMChunks A to throw CancellationError")
            } catch is CancellationError {
                // Expected.
            }

            let bCancelCountAfterA = await bPrewarmed.cancelCallCount
            XCTAssertEqual(bCancelCountAfterA, 0, "Stale feedPCMChunks A must not steal or cancel Session B's prewarmed session")
            XCTAssertTrue(collector.events().isEmpty, "Stale feedPCMChunks A must emit 0 events or failures")

            // Verify Session B's prewarmed session is still intact and reused by B.
            let summaryB = try await service.feedPCMChunks(
                PCMChunkFeedRequest(
                    localeIdentifier: "en_US",
                    monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 1_600),
                    realTimePaced: false
                )
            )
            XCTAssertEqual(summaryB.finalTranscript, "fresh-B")
            let bFinishCount = await bPrewarmed.finishCallCount
            XCTAssertEqual(bFinishCount, 1)
            await service.stopListening()
        }

        // Case 2: Stale feedPCMChunks A paused in finishAndAwaitFinalTranscript while Session B starts.
        do {
            actor GatedVolatileAndFinishSession: PreparedSpeechTranscriberSession {
                nonisolated let localeIdentifier: String
                private var volatileCallback: (@Sendable (String) -> Void)?
                private var finishEntered = false
                private var finishEnteredWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
                private var finishEnteredTimeouts: [UUID: Task<Void, Never>] = [:]
                private var finishCont: CheckedContinuation<String, Error>?
                private(set) var cancelCallCount = 0

                init(localeIdentifier: String) { self.localeIdentifier = localeIdentifier }

                func beginStreaming(onVolatileTranscript: @escaping @Sendable (String) -> Void) async throws {
                    self.volatileCallback = onVolatileTranscript
                }

                func appendMonoFloat32Samples(_ samples: ArraySlice<Float>, sampleRateHz: Double) async throws {}

                func finishAndAwaitFinalTranscript() async throws -> String {
                    finishEntered = true
                    let waiters = Array(finishEnteredWaiters.values)
                    let timeouts = Array(finishEnteredTimeouts.values)
                    finishEnteredWaiters.removeAll()
                    finishEnteredTimeouts.removeAll()
                    for t in timeouts { t.cancel() }
                    for w in waiters { w.resume(returning: true) }
                    return try await withCheckedThrowingContinuation { continuation in
                        finishCont = continuation
                    }
                }

                func waitForFinishEntered(timeout: Duration = .seconds(2)) async -> Bool {
                    if finishEntered { return true }
                    let id = UUID()
                    return await withCheckedContinuation { continuation in
                        if finishEntered {
                            continuation.resume(returning: true)
                        } else {
                            finishEnteredWaiters[id] = continuation
                            finishEnteredTimeouts[id] = Task { [weak self] in
                                try? await Task.sleep(for: timeout)
                                guard !Task.isCancelled, let self else { return }
                                await self.expireFinishWaiter(id: id)
                            }
                        }
                    }
                }

                private func expireFinishWaiter(id: UUID) {
                    finishEnteredTimeouts.removeValue(forKey: id)
                    finishEnteredWaiters.removeValue(forKey: id)?.resume(returning: false)
                }

                func emitLateVolatile(_ text: String) {
                    volatileCallback?(text)
                }

                func releaseFinish(returning text: String) {
                    let cont = finishCont
                    finishCont = nil
                    cont?.resume(returning: text)
                }

                func cancel() async {
                    cancelCallCount += 1
                    let cont = finishCont
                    finishCont = nil
                    cont?.resume(returning: "")
                }
            }

            final class SingleGatedDriver: SpeechTranscriberSessionDriving, Sendable {
                let sessionA = GatedVolatileAndFinishSession(localeIdentifier: "ja_JP")
                private let lock = OSAllocatedUnfairLock(initialState: 0)
                func isTranscriberAvailable() -> Bool { true }
                func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                    let idx = lock.withLock { count -> Int in
                        let c = count
                        count += 1
                        return c
                    }
                    if idx == 0 { return sessionA }
                    return FakePreparedTranscriberSession(
                        localeIdentifier: localeIdentifier,
                        plan: ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "B-ok")
                    )
                }
            }

            let spyMic = SpyMicrophoneDriver()
            let driver = SingleGatedDriver()
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: spyMic,
                initialCaptureMode: .pcmEvaluationOnly,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: driver
            )
            let collector = LockedEventCollector()
            let reader = Task {
                for await ev in service.events { collector.append(ev) }
            }
            defer { reader.cancel() }

            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
            let staleUtteranceID = UUID()
            let feedTaskA = Task {
                try await service.feedPCMChunks(
                    PCMChunkFeedRequest(
                        utteranceID: staleUtteranceID,
                        localeIdentifier: "ja_JP",
                        monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 1_600),
                        realTimePaced: false
                    )
                )
            }
            let finishEntered = await driver.sessionA.waitForFinishEntered(timeout: .seconds(2))
            XCTAssertTrue(finishEntered, "Expected Session A feedPCMChunks to enter finishAndAwaitFinalTranscript()")

            // Start Session B on the same locale while A is suspended inside finishAndAwaitFinalTranscript().
            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 2)
            // Fire a late volatile callback from A and release A's finishAndAwaitFinalTranscript().
            await driver.sessionA.emitLateVolatile("stale-volatile-after-B")
            await driver.sessionA.releaseFinish(returning: "stale-final-after-B")

            do {
                _ = try await feedTaskA.value
                XCTFail("Expected stale feedPCMChunks A to throw CancellationError")
            } catch is CancellationError {
                // Expected.
            }

            let aCancels = await driver.sessionA.cancelCallCount
            let bStillListening = await service.isListening()
            let events = collector.events()
            let leakedTranscripts = events.filter {
                if case .transcript(let seg) = $0 { return seg.utteranceID == staleUtteranceID }
                return false
            }
            let leakedEnded = events.filter {
                if case .utteranceEnded(let id, _, _) = $0 { return id == staleUtteranceID }
                return false
            }
            let leakedFailures = events.filter {
                if case .failure = $0 { return true }
                return false
            }
            XCTAssertEqual(aCancels, 1)
            XCTAssertTrue(bStillListening)
            XCTAssertTrue(leakedTranscripts.isEmpty, "Stale feedPCMChunks A must leak 0 volatile or final transcripts into Session B")
            XCTAssertTrue(leakedEnded.isEmpty, "Stale feedPCMChunks A must leak 0 .utteranceEnded events into Session B")
            XCTAssertTrue(leakedFailures.isEmpty, "Stale feedPCMChunks A must leak 0 .failure events into Session B")
            await service.stopListening()
        }
    }

    func testR9B4StartListeningSynchronouslyInvalidatesPriorUtteranceTimerAndPreventsStaleAnalyzerError() async throws {
        actor R9StartAssetGate: SpeechAssetManaging {
            private var armed = false
            private var entered = false
            private var released = false
            private var enteredWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
            private var enteredTimeouts: [UUID: Task<Void, Never>] = [:]
            private var resumeCont: CheckedContinuation<Void, Never>?

            func armNextInstalledLocalesPause() {
                armed = true
                entered = false
                released = false
            }

            func waitUntilEntered(timeout: Duration = .seconds(2)) async -> Bool {
                if entered { return true }
                let id = UUID()
                return await withCheckedContinuation { continuation in
                    if entered {
                        continuation.resume(returning: true)
                    } else {
                        enteredWaiters[id] = continuation
                        enteredTimeouts[id] = Task { [weak self] in
                            try? await Task.sleep(for: timeout)
                            guard !Task.isCancelled, let self else { return }
                            await self.expire(id: id)
                        }
                    }
                }
            }

            private func expire(id: UUID) {
                enteredTimeouts.removeValue(forKey: id)
                enteredWaiters.removeValue(forKey: id)?.resume(returning: false)
            }

            func release() {
                released = true
                let cont = resumeCont
                resumeCont = nil
                cont?.resume()
            }

            func supportedLocales() async -> Set<String> { ["ja_JP", "en_US"] }
            func installedLocales() async -> Set<String> {
                if armed {
                    armed = false
                    entered = true
                    let waiters = Array(enteredWaiters.values)
                    let timeouts = Array(enteredTimeouts.values)
                    enteredWaiters.removeAll()
                    enteredTimeouts.removeAll()
                    for t in timeouts { t.cancel() }
                    for w in waiters { w.resume(returning: true) }
                    if !released {
                        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                            if released {
                                continuation.resume()
                            } else {
                                resumeCont = continuation
                            }
                        }
                    }
                }
                return ["ja_JP", "en_US"]
            }
            func requestInstall(locale: String) async throws {}
        }

        // Case 1: Session A active utterance with 650 ms silence timer armed -> Session B starts pausing in installedLocales()
        // -> timer is already invalidated before B's first await; advancing clock past 650 ms never fires A.
        do {
            let manualClock = SimulatedAudioClock(autoAdvanceOnSleep: false)
            let spyMic = SpyMicrophoneDriver()
            let assets = R9StartAssetGate()
            let driver = FakeSpeechTranscriberSessionDriver(
                plansByLocale: [
                    "ja_JP": [
                        ScriptedSessionPlan(volatilesByChunkIndex: [0: "古い発話"], finalTranscript: "古い発話"),
                        ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "")
                    ]
                ]
            )
            let service = SpeechInputService(
                assetManager: assets,
                microphoneDriver: spyMic,
                initialCaptureMode: .liveMicrophone,
                clock: manualClock,
                endpointSilenceDurationNs: 650_000_000,
                sessionDriver: driver
            )
            let collector = LockedEventCollector()
            let reader = Task {
                for await ev in service.events { collector.append(ev) }
            }
            defer { reader.cancel() }

            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
            let loud = [Float](repeating: 0.12, count: 1_600)
            let silent = [Float](repeating: 0.0005, count: 1_600)
            let makeChunk: ([Float]) -> CapturedPCMChunk = { samples in
                CapturedPCMChunk(
                    monoFloat32Samples: samples,
                    sampleRateHz: 16_000.0,
                    rmsDBFS: CapturedPCMChunk.computeRMSDBFS(samples),
                    capturedAtContinuousTicks: manualClock.nowTicks()
                )
            }
            spyMic.emit(makeChunk(loud))
            manualClock.advance(byNanoseconds: 100_000_000)
            spyMic.emit(makeChunk(silent))
            let armedTimer = await manualClock.waitUntilPendingWaiters(atLeast: 1, timeout: .seconds(2))
            XCTAssertTrue(armedTimer)
            let eventsBeforeB = collector.events().count

            await assets.armNextInstalledLocalesPause()
            let startB = Task {
                try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 2)
            }
            let bPaused = await assets.waitUntilEntered(timeout: .seconds(2))
            XCTAssertTrue(bPaused, "Expected Session B startListening to pause inside installedLocales()")

            XCTAssertEqual(manualClock.pendingWaiterCount(), 0, "startListening must cancel prior silence timer synchronously before first await")
            manualClock.advance(byNanoseconds: 700_000_000)
            await Task.yield()
            _ = await service.isListening()
            let sessionAFinishes = await driver.createdSessions()[0].finishCallCount
            XCTAssertEqual(sessionAFinishes, 0)
            XCTAssertEqual(collector.events().count, eventsBeforeB, "Advancing clock past 650 ms while B is paused must emit 0 stale events")

            await assets.release()
            let bStarted = try await awaitThrowingTaskResult(startB, timeout: .seconds(2))
            XCTAssertEqual(bStarted, true)
            let bListening = await service.isListening()
            XCTAssertTrue(bListening)
            await service.stopListening()
        }

        // Case 2: Session A's in-flight appendMonoFloat32Samples throws analyzer error while Session B is paused in installedLocales().
        do {
            actor GatedErrorLiveSession: PreparedSpeechTranscriberSession {
                nonisolated let localeIdentifier: String
                private let failOnAppend: Bool
                private var entered = false
                private var released = false
                private var enteredWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
                private var enteredTimeouts: [UUID: Task<Void, Never>] = [:]
                private var releaseCont: CheckedContinuation<Void, Never>?

                init(localeIdentifier: String, failOnAppend: Bool) {
                    self.localeIdentifier = localeIdentifier
                    self.failOnAppend = failOnAppend
                }

                func beginStreaming(onVolatileTranscript: @escaping @Sendable (String) -> Void) async throws {}

                func appendMonoFloat32Samples(_ samples: ArraySlice<Float>, sampleRateHz: Double) async throws {
                    guard failOnAppend else { return }
                    entered = true
                    let waiters = Array(enteredWaiters.values)
                    let timeouts = Array(enteredTimeouts.values)
                    enteredWaiters.removeAll()
                    enteredTimeouts.removeAll()
                    for t in timeouts { t.cancel() }
                    for w in waiters { w.resume(returning: true) }
                    if !released {
                        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                            if released {
                                continuation.resume()
                            } else {
                                releaseCont = continuation
                            }
                        }
                    }
                    throw SpeechInputFailure.engineFailure("stale session A analyzer crash")
                }

                func waitForAppendEntered(timeout: Duration = .seconds(2)) async -> Bool {
                    if entered { return true }
                    let id = UUID()
                    return await withCheckedContinuation { continuation in
                        if entered {
                            continuation.resume(returning: true)
                        } else {
                            enteredWaiters[id] = continuation
                            enteredTimeouts[id] = Task { [weak self] in
                                try? await Task.sleep(for: timeout)
                                guard !Task.isCancelled, let self else { return }
                                await self.expireEnteredWaiter(id: id)
                            }
                        }
                    }
                }

                private func expireEnteredWaiter(id: UUID) {
                    enteredTimeouts.removeValue(forKey: id)
                    enteredWaiters.removeValue(forKey: id)?.resume(returning: false)
                }

                func releaseAppendToThrow() {
                    released = true
                    let cont = releaseCont
                    releaseCont = nil
                    cont?.resume()
                }

                func finishAndAwaitFinalTranscript() async throws -> String { "" }
                func cancel() async {
                    released = true
                    let cont = releaseCont
                    releaseCont = nil
                    cont?.resume()
                }
            }

            final class ErrorLiveDriver: SpeechTranscriberSessionDriving, Sendable {
                let sessionA = GatedErrorLiveSession(localeIdentifier: "ja_JP", failOnAppend: true)
                private let lock = OSAllocatedUnfairLock(initialState: 0)
                func isTranscriberAvailable() -> Bool { true }
                func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                    let idx = lock.withLock { c -> Int in
                        let v = c
                        c += 1
                        return v
                    }
                    if idx == 0 { return sessionA }
                    return GatedErrorLiveSession(localeIdentifier: localeIdentifier, failOnAppend: false)
                }
            }

            let manualClock = SimulatedAudioClock(autoAdvanceOnSleep: false)
            let spyMic = SpyMicrophoneDriver()
            let assets = R9StartAssetGate()
            let driver = ErrorLiveDriver()
            let service = SpeechInputService(
                assetManager: assets,
                microphoneDriver: spyMic,
                initialCaptureMode: .liveMicrophone,
                clock: manualClock,
                sessionDriver: driver
            )
            let collector = LockedEventCollector()
            let reader = Task {
                for await ev in service.events { collector.append(ev) }
            }
            defer { reader.cancel() }

            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
            let loud = [Float](repeating: 0.12, count: 1_600)
            spyMic.emit(
                CapturedPCMChunk(
                    monoFloat32Samples: loud,
                    sampleRateHz: 16_000.0,
                    rmsDBFS: CapturedPCMChunk.computeRMSDBFS(loud),
                    capturedAtContinuousTicks: manualClock.nowTicks()
                )
            )
            let appendEntered = await driver.sessionA.waitForAppendEntered(timeout: .seconds(2))
            XCTAssertTrue(appendEntered, "Expected Session A appendMonoFloat32Samples to be entered")

            await assets.armNextInstalledLocalesPause()
            let startB = Task {
                try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 2)
            }
            let bPaused = await assets.waitUntilEntered(timeout: .seconds(2))
            XCTAssertTrue(bPaused)

            await driver.sessionA.releaseAppendToThrow()
            await assets.release()
            let bStarted = try await awaitThrowingTaskResult(startB, timeout: .seconds(2))
            XCTAssertEqual(bStarted, true)

            let bListening = await service.isListening()
            let failures = collector.events().filter {
                if case .failure = $0 { return true }
                return false
            }
            XCTAssertTrue(bListening, "Stale Session A analyzer error must never stop Session B")
            XCTAssertTrue(failures.isEmpty, "Stale Session A analyzer error must emit 0 .failure events")
            await service.stopListening()
        }
    }

    func testR10B2FeedPCMChunksSerializesGateCheckAndYieldUnderLock() async throws {
        final class SyncHookBarrier: Sendable {
            private struct State: Sendable {
                var entered = false
                var released = false
                var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
                var timeouts: [UUID: Task<Void, Never>] = [:]
            }

            private let lock = OSAllocatedUnfairLock(initialState: State())
            private let releaseSemaphore = DispatchSemaphore(value: 0)

            func enterAndWait(timeout: DispatchTimeInterval = .seconds(2)) {
                let (waiters, timeouts, alreadyReleased) = lock.withLock { state -> ([CheckedContinuation<Bool, Never>], [Task<Void, Never>], Bool) in
                    state.entered = true
                    let w = Array(state.waiters.values)
                    let t = Array(state.timeouts.values)
                    state.waiters.removeAll()
                    state.timeouts.removeAll()
                    return (w, t, state.released)
                }
                for t in timeouts { t.cancel() }
                for w in waiters { w.resume(returning: true) }
                if !alreadyReleased {
                    _ = releaseSemaphore.wait(timeout: .now() + timeout)
                }
            }

            func waitUntilEntered(timeout: Duration = .seconds(2)) async -> Bool {
                let id = UUID()
                return await withCheckedContinuation { continuation in
                    let alreadyEntered = lock.withLock { state -> Bool in
                        if state.entered { return true }
                        state.waiters[id] = continuation
                        return false
                    }
                    if alreadyEntered {
                        continuation.resume(returning: true)
                        return
                    }
                    let timer = Task { [weak self] in
                        try? await Task.sleep(for: timeout)
                        guard !Task.isCancelled, let self else { return }
                        self.expire(id: id)
                    }
                    let shouldCancel = lock.withLock { state -> Bool in
                        guard state.waiters[id] != nil else { return true }
                        state.timeouts[id] = timer
                        return false
                    }
                    if shouldCancel { timer.cancel() }
                }
            }

            private func expire(id: UUID) {
                let waiter = lock.withLock { state -> CheckedContinuation<Bool, Never>? in
                    state.timeouts.removeValue(forKey: id)
                    return state.waiters.removeValue(forKey: id)
                }
                waiter?.resume(returning: false)
            }

            func release() {
                let shouldSignal = lock.withLock { state -> Bool in
                    if state.released { return false }
                    state.released = true
                    return true
                }
                if shouldSignal {
                    releaseSemaphore.signal()
                }
            }
        }

        actor AsyncHookGate {
            private var entered = false
            private var released = false
            private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
            private var timeouts: [UUID: Task<Void, Never>] = [:]
            private var resumeCont: CheckedContinuation<Void, Never>?

            func enterAndWait() async {
                entered = true
                let w = Array(waiters.values)
                let t = Array(timeouts.values)
                waiters.removeAll()
                timeouts.removeAll()
                for timer in t { timer.cancel() }
                for waiter in w { waiter.resume(returning: true) }
                guard !released else { return }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if released {
                        continuation.resume()
                    } else {
                        resumeCont = continuation
                    }
                }
            }

            func waitUntilEntered(timeout: Duration = .seconds(2)) async -> Bool {
                if entered { return true }
                let id = UUID()
                return await withCheckedContinuation { continuation in
                    if entered {
                        continuation.resume(returning: true)
                    } else {
                        waiters[id] = continuation
                        timeouts[id] = Task { [weak self] in
                            try? await Task.sleep(for: timeout)
                            guard !Task.isCancelled, let self else { return }
                            await self.expire(id: id)
                        }
                    }
                }
            }

            private func expire(id: UUID) {
                timeouts.removeValue(forKey: id)
                waiters.removeValue(forKey: id)?.resume(returning: false)
            }

            func release() {
                released = true
                let cont = resumeCont
                resumeCont = nil
                cont?.resume()
            }
        }

        actor HoldingVolatileSession: PreparedSpeechTranscriberSession {
            nonisolated let localeIdentifier: String
            private var volatileCallback: (@Sendable (String) -> Void)?
            private var finishEntered = false
            private var finishWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
            private var finishTimeouts: [UUID: Task<Void, Never>] = [:]
            private var finishCont: CheckedContinuation<String, Error>?

            init(localeIdentifier: String) { self.localeIdentifier = localeIdentifier }

            func beginStreaming(onVolatileTranscript: @escaping @Sendable (String) -> Void) async throws {
                self.volatileCallback = onVolatileTranscript
            }

            func appendMonoFloat32Samples(_ samples: ArraySlice<Float>, sampleRateHz: Double) async throws {}

            func currentVolatileCallback() -> (@Sendable (String) -> Void)? { volatileCallback }

            func finishAndAwaitFinalTranscript() async throws -> String {
                finishEntered = true
                let w = Array(finishWaiters.values)
                let t = Array(finishTimeouts.values)
                finishWaiters.removeAll()
                finishTimeouts.removeAll()
                for timer in t { timer.cancel() }
                for waiter in w { waiter.resume(returning: true) }
                return try await withCheckedThrowingContinuation { continuation in
                    finishCont = continuation
                }
            }

            func waitForFinishEntered(timeout: Duration = .seconds(2)) async -> Bool {
                if finishEntered { return true }
                let id = UUID()
                return await withCheckedContinuation { continuation in
                    if finishEntered {
                        continuation.resume(returning: true)
                    } else {
                        finishWaiters[id] = continuation
                        finishTimeouts[id] = Task { [weak self] in
                            try? await Task.sleep(for: timeout)
                            guard !Task.isCancelled, let self else { return }
                            await self.expire(id: id)
                        }
                    }
                }
            }

            private func expire(id: UUID) {
                finishTimeouts.removeValue(forKey: id)
                finishWaiters.removeValue(forKey: id)?.resume(returning: false)
            }

            func cancel() async {
                let cont = finishCont
                finishCont = nil
                cont?.resume(returning: "")
            }
        }

        // Case 1: volatile .transcript paused strictly between computing event and yieldIfGateCurrent.
        do {
            final class HoldingDriver: SpeechTranscriberSessionDriving, Sendable {
                let sessionA = HoldingVolatileSession(localeIdentifier: "ja_JP")
                private let lock = OSAllocatedUnfairLock(initialState: 0)
                func isTranscriberAvailable() -> Bool { true }
                func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                    let idx = lock.withLock { c -> Int in
                        let v = c
                        c += 1
                        return v
                    }
                    if idx == 0 { return sessionA }
                    return FakePreparedTranscriberSession(
                        localeIdentifier: localeIdentifier,
                        plan: ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "B-sentinel")
                    )
                }
            }

            let driver = HoldingDriver()
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: SpyMicrophoneDriver(),
                initialCaptureMode: .pcmEvaluationOnly,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: driver
            )
            let collector = LockedEventCollector()
            let reader = Task {
                for await ev in service.events { collector.append(ev) }
            }
            defer { reader.cancel() }

            let barrier = SyncHookBarrier()
            await service.setBeforeVolatileYieldForTesting {
                barrier.enterAndWait(timeout: .seconds(2))
            }

            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
            let staleID = UUID()
            let feedA = Task {
                try await service.feedPCMChunks(
                    PCMChunkFeedRequest(
                        utteranceID: staleID,
                        localeIdentifier: "ja_JP",
                        monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 1_600),
                        realTimePaced: false
                    )
                )
            }
            let enteredFinish = await driver.sessionA.waitForFinishEntered(timeout: .seconds(2))
            XCTAssertTrue(enteredFinish)

            let cb = await driver.sessionA.currentVolatileCallback()
            let volatileCB = try XCTUnwrap(cb)
            let cbDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                volatileCB("stale-volatile-mid-gate")
                cbDone.signal()
            }

            let pausedBeforeYield = await barrier.waitUntilEntered(timeout: .seconds(2))
            XCTAssertTrue(pausedBeforeYield, "Expected volatile callback to pause right before yieldIfGateCurrent")

            try await service.startListening(localeIdentifier: "en_US", listeningSessionID: 2)
            barrier.release()
            XCTAssertEqual(cbDone.wait(timeout: .now() + .seconds(2)), .success)
            await driver.sessionA.cancel()

            do {
                _ = try await feedA.value
                XCTFail("Expected stale feedPCMChunks A to throw CancellationError")
            } catch is CancellationError {
                // Expected.
            }

            // Flush event stream using a sentinel utterance on Session B.
            let bID = UUID()
            _ = try await service.feedPCMChunks(
                PCMChunkFeedRequest(
                    utteranceID: bID,
                    localeIdentifier: "en_US",
                    monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 1_600),
                    realTimePaced: false
                )
            )
            let sawBEnded = await waitForStreamEvent(collector: collector, timeout: .seconds(2)) { ev in
                if case .utteranceEnded(let id, _, _) = ev { return id == bID }
                return false
            }
            XCTAssertTrue(sawBEnded)

            let leakedA = collector.events().filter {
                if case .transcript(let seg) = $0 { return seg.utteranceID == staleID }
                return false
            }
            XCTAssertTrue(leakedA.isEmpty, "Stale Session A volatile .transcript must not yield after Session B starts")
            await service.stopListening()
        }

        // Case 2: .speechStarted paused strictly between computing event and yieldIfGateCurrent.
        do {
            let driver = FakeSpeechTranscriberSessionDriver(
                plansByLocale: [
                    "ja_JP": [ScriptedSessionPlan(volatilesByChunkIndex: [0: "古い発話"], finalTranscript: "古い発話")],
                    "en_US": [ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "B-sentinel-2")]
                ]
            )
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: SpyMicrophoneDriver(),
                initialCaptureMode: .pcmEvaluationOnly,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: driver
            )
            let collector = LockedEventCollector()
            let reader = Task {
                for await ev in service.events { collector.append(ev) }
            }
            defer { reader.cancel() }

            let gate = AsyncHookGate()
            await service.setBeforeSpeechStartedYieldForTesting {
                await gate.enterAndWait()
            }

            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
            let staleID = UUID()
            let feedA = Task {
                try await service.feedPCMChunks(
                    PCMChunkFeedRequest(
                        utteranceID: staleID,
                        localeIdentifier: "ja_JP",
                        monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 1_600),
                        realTimePaced: false
                    )
                )
            }
            let pausedBeforeYield = await gate.waitUntilEntered(timeout: .seconds(2))
            XCTAssertTrue(pausedBeforeYield, "Expected .speechStarted to pause right before yieldIfGateCurrent")

            await service.setBeforeSpeechStartedYieldForTesting(nil)
            try await service.startListening(localeIdentifier: "en_US", listeningSessionID: 2)
            await gate.release()

            do {
                _ = try await feedA.value
                XCTFail("Expected stale feedPCMChunks A to throw CancellationError after yieldIfGateCurrent returned false")
            } catch is CancellationError {
                // Expected.
            }

            let bID = UUID()
            _ = try await service.feedPCMChunks(
                PCMChunkFeedRequest(
                    utteranceID: bID,
                    localeIdentifier: "en_US",
                    monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 1_600),
                    realTimePaced: false
                )
            )
            let sawBEnded = await waitForStreamEvent(collector: collector, timeout: .seconds(2)) { ev in
                if case .utteranceEnded(let id, _, _) = ev { return id == bID }
                return false
            }
            XCTAssertTrue(sawBEnded)

            let leakedStarted = collector.events().filter {
                if case .speechStarted(let id, _, _, _) = $0 { return id == staleID }
                return false
            }
            let leakedTranscripts = collector.events().filter {
                if case .transcript(let seg) = $0 { return seg.utteranceID == staleID }
                return false
            }
            XCTAssertTrue(leakedStarted.isEmpty, "Stale Session A .speechStarted must not leak into Session B")
            XCTAssertTrue(leakedTranscripts.isEmpty, "Stale Session A .transcript must not leak into Session B")
            await service.stopListening()
        }
    }

    func testR10B3StartListeningSynchronouslyStopsPriorMicCaptureAndTagsConsumerControlGeneration() async throws {
        final class RetainingSpyMicrophoneDriver: AudioMicrophoneCapturing, Sendable {
            private struct State: Sendable {
                var startCount = 0
                var stopCount = 0
                var activeCallback: (@Sendable (CapturedPCMChunk) -> Void)?
                var allCallbacks: [@Sendable (CapturedPCMChunk) -> Void] = []
            }
            private let lock = OSAllocatedUnfairLock(initialState: State())
            func startCaptureCallCount() -> Int { lock.withLock { $0.startCount } }
            func stopCaptureCallCount() -> Int { lock.withLock { $0.stopCount } }
            func emit(_ chunk: CapturedPCMChunk) { lock.withLock { $0.activeCallback }?(chunk) }
            func capturedCallback(at index: Int) -> (@Sendable (CapturedPCMChunk) -> Void)? {
                lock.withLock { state in
                    guard index >= 0 && index < state.allCallbacks.count else { return nil }
                    return state.allCallbacks[index]
                }
            }
            func startCapture(
                chunkDurationMs: Int,
                enableVoiceProcessingAEC: Bool,
                onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
            ) throws {
                lock.withLock {
                    $0.startCount += 1
                    $0.activeCallback = onCapturedChunk
                    $0.allCallbacks.append(onCapturedChunk)
                }
            }
            func stopCapture() {
                lock.withLock {
                    $0.stopCount += 1
                    $0.activeCallback = nil
                }
            }
        }

        actor StartAssetPauseGate: SpeechAssetManaging {
            private var armed = false
            private var entered = false
            private var released = false
            private var enteredWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
            private var enteredTimeouts: [UUID: Task<Void, Never>] = [:]
            private var resumeCont: CheckedContinuation<Void, Never>?

            func arm() { armed = true; entered = false; released = false }
            func waitUntilEntered(timeout: Duration = .seconds(2)) async -> Bool {
                if entered { return true }
                let id = UUID()
                return await withCheckedContinuation { continuation in
                    if entered {
                        continuation.resume(returning: true)
                    } else {
                        enteredWaiters[id] = continuation
                        enteredTimeouts[id] = Task { [weak self] in
                            try? await Task.sleep(for: timeout)
                            guard !Task.isCancelled, let self else { return }
                            await self.expire(id: id)
                        }
                    }
                }
            }
            private func expire(id: UUID) {
                enteredTimeouts.removeValue(forKey: id)
                enteredWaiters.removeValue(forKey: id)?.resume(returning: false)
            }
            func release() {
                released = true
                let cont = resumeCont
                resumeCont = nil
                cont?.resume()
            }
            func supportedLocales() async -> Set<String> { ["ja_JP", "en_US"] }
            func installedLocales() async -> Set<String> {
                if armed {
                    armed = false
                    entered = true
                    let w = Array(enteredWaiters.values)
                    let t = Array(enteredTimeouts.values)
                    enteredWaiters.removeAll()
                    enteredTimeouts.removeAll()
                    for timer in t { timer.cancel() }
                    for waiter in w { waiter.resume(returning: true) }
                    if !released {
                        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                            if released {
                                continuation.resume()
                            } else {
                                resumeCont = continuation
                            }
                        }
                    }
                }
                return ["ja_JP", "en_US"]
            }
            func requestInstall(locale: String) async throws {}
        }

        let manualClock = SimulatedAudioClock(autoAdvanceOnSleep: false)
        let spyMic = RetainingSpyMicrophoneDriver()
        let assets = StartAssetPauseGate()
        let driver = FakeSpeechTranscriberSessionDriver(
            plansByLocale: [
                "ja_JP": [ScriptedSessionPlan(volatilesByChunkIndex: [0: "古い発話"], finalTranscript: "古い発話")],
                "en_US": [ScriptedSessionPlan(volatilesByChunkIndex: [0: "fresh english"], finalTranscript: "fresh english")]
            ]
        )
        let service = SpeechInputService(
            assetManager: assets,
            microphoneDriver: spyMic,
            initialCaptureMode: .liveMicrophone,
            clock: manualClock,
            endpointSilenceDurationNs: 650_000_000,
            sessionDriver: driver
        )
        let collector = LockedEventCollector()
        let reader = Task {
            for await ev in service.events { collector.append(ev) }
        }
        defer { reader.cancel() }

        // Session A live mic on ja_JP.
        try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
        let sessionACallback = try XCTUnwrap(spyMic.capturedCallback(at: 0))
        XCTAssertEqual(spyMic.startCaptureCallCount(), 1)
        let stopCountAfterA = spyMic.stopCaptureCallCount()

        // Start Session B on en_US, pausing inside validateTranscriberAndLocaleInstalled("en_US").
        await assets.arm()
        let startB = Task {
            try await service.startListening(localeIdentifier: "en_US", listeningSessionID: 2)
        }
        let bPaused = await assets.waitUntilEntered(timeout: .seconds(2))
        XCTAssertTrue(bPaused, "Expected Session B startListening to pause inside installedLocales()")

        // Synchronously before first await, mic capture must already be stopped and listening == false.
        let listeningWhilePaused = await service.isListening()
        XCTAssertFalse(listeningWhilePaused)
        XCTAssertEqual(spyMic.stopCaptureCallCount(), stopCountAfterA + 1)

        // Emit loud speech onset chunk via both spyMic.emit and the retained stale Session A callback.
        let loud = [Float](repeating: 0.12, count: 1_600)
        let silent = [Float](repeating: 0.0005, count: 1_600)
        let makeChunk: ([Float]) -> CapturedPCMChunk = { samples in
            CapturedPCMChunk(
                monoFloat32Samples: samples,
                sampleRateHz: 16_000.0,
                rmsDBFS: CapturedPCMChunk.computeRMSDBFS(samples),
                capturedAtContinuousTicks: manualClock.nowTicks()
            )
        }
        spyMic.emit(makeChunk(loud))
        sessionACallback(makeChunk(loud))
        await Task.yield()
        let chunkCountWhilePaused = await service.liveMicrophoneChunkCount()
        XCTAssertEqual(chunkCountWhilePaused, 0, "Stale Session A mic chunks must be dropped while Session B is starting")
        XCTAssertEqual(driver.preparedLocales(), ["ja_JP"], "No ja_JP utterance session may be rotated while B is paused")
        XCTAssertTrue(collector.events().isEmpty, "Zero events may be emitted while Session B is paused in startListening")

        // Release Session B and verify B cleanly listens on en_US.
        await assets.release()
        let bStarted = try await awaitThrowingTaskResult(startB, timeout: .seconds(2))
        XCTAssertEqual(bStarted, true)
        let bListening = await service.isListening()
        XCTAssertTrue(bListening)
        XCTAssertEqual(spyMic.startCaptureCallCount(), 2)

        // Retained stale Session A callback must remain dead even after B is actively listening.
        sessionACallback(makeChunk(loud))
        await Task.yield()
        let chunkCountAfterStaleA = await service.liveMicrophoneChunkCount()
        XCTAssertEqual(chunkCountAfterStaleA, 0)

        // Real Session B chunks transcribe on en_US.
        spyMic.emit(makeChunk(loud))
        manualClock.advance(byNanoseconds: 100_000_000)
        spyMic.emit(makeChunk(silent))
        let timerArmed = await manualClock.waitUntilPendingWaiters(atLeast: 1, timeout: .seconds(2))
        XCTAssertTrue(timerArmed)
        manualClock.advance(byNanoseconds: 700_000_000)

        let sawEnUSFinal = await waitForStreamEvent(collector: collector, timeout: .seconds(2)) { ev in
            if case .transcript(let seg) = ev {
                return seg.isFinal && seg.localeIdentifier == "en_US" && seg.text == "fresh english"
            }
            return false
        }
        XCTAssertTrue(sawEnUSFinal, "Expected Session B to cleanly transcribe en_US after resuming")
        let startedLocales = collector.events().compactMap { ev -> String? in
            if case .speechStarted(_, let locale, _, _) = ev { return locale }
            return nil
        }
        XCTAssertEqual(startedLocales, ["en_US"])
        await service.stopListening()
    }

    func testR14B3SpeechInputServiceStampsListeningSessionIDOnAllSpeechEvents() async throws {
        // 1. PCM evaluation path stamps listeningSessionID on speechStarted, volatile/final transcript, and utteranceEnded.
        do {
            let sessionDriver = FakeSpeechTranscriberSessionDriver(
                plansByLocale: [
                    "ja_JP": [
                        ScriptedSessionPlan(
                            volatilesByChunkIndex: [0: "テスト"],
                            finalTranscript: "テストです"
                        )
                    ]
                ]
            )
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: DisabledEvalMicrophoneDriver(),
                initialCaptureMode: .pcmEvaluationOnly,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: sessionDriver
            )
            let collector = LockedEventCollector()
            let reader = Task {
                for await ev in service.events {
                    collector.append(ev)
                    if case .utteranceEnded = ev { break }
                }
            }
            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 42)
            _ = try await service.feedPCMChunks(
                PCMChunkFeedRequest(
                    localeIdentifier: "ja_JP",
                    monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 3_200),
                    chunkDurationMs: 100,
                    realTimePaced: false
                )
            )
            await reader.value
            let events = collector.events()
            XCTAssertEqual(events.count, 4)
            var sawStart = false
            var sawVolatile = false
            var sawFinal = false
            var sawEnded = false
            for ev in events {
                switch ev {
                case .speechStarted(_, _, _, let sid):
                    XCTAssertEqual(sid, 42)
                    sawStart = true
                case .transcript(let seg):
                    XCTAssertEqual(seg.listeningSessionID, 42)
                    if seg.isFinal { sawFinal = true } else { sawVolatile = true }
                case .utteranceEnded(_, _, let sid):
                    XCTAssertEqual(sid, 42)
                    sawEnded = true
                case .failure:
                    XCTFail("Unexpected failure in PCM path")
                }
            }
            XCTAssertTrue(sawStart && sawVolatile && sawFinal && sawEnded)
            await service.stopListening()
        }

        // 2. Live microphone path stamps listeningSessionID on speechStarted, volatile/final transcript, and utteranceEnded.
        do {
            let manualClock = SimulatedAudioClock(autoAdvanceOnSleep: false)
            let spyMic = SpyMicrophoneDriver()
            let sessionDriver = FakeSpeechTranscriberSessionDriver(
                plansByLocale: [
                    "ja_JP": [
                        ScriptedSessionPlan(
                            volatilesByChunkIndex: [0: "おはよう"],
                            finalTranscript: "おはようございます"
                        ),
                        ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "")
                    ]
                ]
            )
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: spyMic,
                initialCaptureMode: .liveMicrophone,
                clock: manualClock,
                endpointSilenceDurationNs: 650_000_000,
                sessionDriver: sessionDriver
            )
            let collector = LockedEventCollector()
            let reader = Task {
                for await ev in service.events {
                    collector.append(ev)
                    if case .utteranceEnded = ev { break }
                }
            }
            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 77)
            let loud = [Float](repeating: 0.12, count: 1_600)
            let silent = [Float](repeating: 0.0005, count: 1_600)
            let makeChunk: ([Float]) -> CapturedPCMChunk = { samples in
                CapturedPCMChunk(
                    monoFloat32Samples: samples,
                    sampleRateHz: 16_000.0,
                    rmsDBFS: CapturedPCMChunk.computeRMSDBFS(samples),
                    capturedAtContinuousTicks: manualClock.nowTicks()
                )
            }
            spyMic.emit(makeChunk(loud))
            manualClock.advance(byNanoseconds: 100_000_000)
            spyMic.emit(makeChunk(silent))
            let armed = await manualClock.waitUntilPendingWaiters(atLeast: 1, timeout: .seconds(2))
            XCTAssertTrue(armed)
            manualClock.advance(byNanoseconds: 700_000_000)
            let sawEnd = await waitForStreamEvent(collector: collector, timeout: .seconds(2)) { ev in
                if case .utteranceEnded = ev { return true }
                return false
            }
            XCTAssertTrue(sawEnd)
            reader.cancel()
            await reader.value

            var sawStart = false
            var sawVolatile = false
            var sawFinal = false
            var sawEnded = false
            for ev in collector.events() {
                switch ev {
                case .speechStarted(_, _, _, let sid):
                    XCTAssertEqual(sid, 77)
                    sawStart = true
                case .transcript(let seg):
                    XCTAssertEqual(seg.listeningSessionID, 77)
                    if seg.isFinal { sawFinal = true } else { sawVolatile = true }
                case .utteranceEnded(_, _, let sid):
                    XCTAssertEqual(sid, 77)
                    sawEnded = true
                case .failure:
                    XCTFail("Unexpected failure in live mic path")
                }
            }
            XCTAssertTrue(sawStart && sawVolatile && sawFinal && sawEnded)
            await service.stopListening()
        }
    }

    func testR15A2UnstartedFeedPCMChunksStampsZeroListeningSessionID() async throws {
        let sessionDriver = FakeSpeechTranscriberSessionDriver(
            plansByLocale: [
                "ja_JP": [
                    ScriptedSessionPlan(
                        volatilesByChunkIndex: [0: "テスト"],
                        finalTranscript: "テストです"
                    )
                ]
            ]
        )
        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: DisabledEvalMicrophoneDriver(),
            initialCaptureMode: .pcmEvaluationOnly,
            clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
            sessionDriver: sessionDriver
        )
        let collector = LockedEventCollector()
        let reader = Task {
            for await ev in service.events {
                collector.append(ev)
                if case .utteranceEnded = ev { break }
            }
        }
        // Intentionally do NOT call startListening(...).
        let summary = try await service.feedPCMChunks(
            PCMChunkFeedRequest(
                localeIdentifier: "ja_JP",
                monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 3_200),
                chunkDurationMs: 100,
                realTimePaced: false
            )
        )
        await reader.value
        XCTAssertEqual(summary.finalTranscript, "テストです")

        let events = collector.events()
        XCTAssertEqual(events.count, 4)
        var sawStart = false
        var sawVolatile = false
        var sawFinal = false
        var sawEnded = false
        for ev in events {
            switch ev {
            case .speechStarted(_, _, _, let sid):
                XCTAssertEqual(sid, 0)
                sawStart = true
            case .transcript(let seg):
                XCTAssertEqual(seg.listeningSessionID, 0)
                if seg.isFinal { sawFinal = true } else { sawVolatile = true }
            case .utteranceEnded(_, _, let sid):
                XCTAssertEqual(sid, 0)
                sawEnded = true
            case .failure:
                XCTFail("Unexpected failure in unstarted PCM path")
            }
        }
        XCTAssertTrue(sawStart && sawVolatile && sawFinal && sawEnded)
    }

    func testR27B4SetCaptureModeAndUnmuteRespectSynchronousCancellationAndReentrantDriverCallback() async throws {
        final class R27CountingMicDriver: AudioMicrophoneCapturing, Sendable {
            private struct State: Sendable {
                var startCount = 0
                var stopCount = 0
            }
            private let lock = OSAllocatedUnfairLock(initialState: State())
            func startCaptureCallCount() -> Int { lock.withLock { $0.startCount } }
            func stopCaptureCallCount() -> Int { lock.withLock { $0.stopCount } }
            func startCapture(
                chunkDurationMs: Int,
                enableVoiceProcessingAEC: Bool,
                onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
            ) throws {
                lock.withLock { $0.startCount += 1 }
            }
            func stopCapture() {
                lock.withLock { $0.stopCount += 1 }
            }
        }

        final class R27ReentrantMicDriver: AudioMicrophoneCapturing, Sendable {
            private struct State: Sendable {
                var startCount = 0
                var stopCount = 0
                var isCurrentlyCapturing = false
                var events: [String] = []
                var onStart: (@Sendable () -> Void)?
            }
            private let lock = OSAllocatedUnfairLock(initialState: State())
            func setOnStart(_ hook: (@Sendable () -> Void)?) { lock.withLock { $0.onStart = hook } }
            func startCaptureCallCount() -> Int { lock.withLock { $0.startCount } }
            func stopCaptureCallCount() -> Int { lock.withLock { $0.stopCount } }
            func isCurrentlyCapturing() -> Bool { lock.withLock { $0.isCurrentlyCapturing } }
            func eventLog() -> [String] { lock.withLock { $0.events } }
            func startCapture(
                chunkDurationMs: Int,
                enableVoiceProcessingAEC: Bool,
                onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
            ) throws {
                let hook = lock.withLock { state -> (@Sendable () -> Void)? in
                    state.startCount += 1
                    state.isCurrentlyCapturing = true
                    state.events.append("start")
                    let h = state.onStart
                    state.onStart = nil
                    return h
                }
                hook?()
            }
            func stopCapture() {
                lock.withLock { state in
                    state.stopCount += 1
                    state.isCurrentlyCapturing = false
                    state.events.append("stop")
                }
            }
        }

        actor R27PauseGate {
            private var entered = false
            private var released = false
            private var enteredWaiters: [CheckedContinuation<Bool, Never>] = []
            private var resumeCont: CheckedContinuation<Void, Never>?

            func enterAndWait() async {
                entered = true
                let waiters = enteredWaiters
                enteredWaiters.removeAll()
                for w in waiters { w.resume(returning: true) }
                if !released {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        if released {
                            cont.resume()
                        } else {
                            resumeCont = cont
                        }
                    }
                }
            }

            func waitUntilEntered(timeout: Duration = .seconds(2)) async -> Bool {
                if entered { return true }
                return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                    if entered {
                        cont.resume(returning: true)
                    } else {
                        enteredWaiters.append(cont)
                        Task {
                            try? await Task.sleep(for: timeout)
                            await self.expireAll()
                        }
                    }
                }
            }

            private func expireAll() {
                let waiters = enteredWaiters
                enteredWaiters.removeAll()
                for w in waiters { w.resume(returning: false) }
            }

            func release() {
                released = true
                let cont = resumeCont
                resumeCont = nil
                cont?.resume()
            }
        }

        actor R27GatedAssetManager: SpeechAssetManaging {
            private var onInstalledHook: (@Sendable () async -> Void)?
            func setOnInstalledHook(_ hook: (@Sendable () async -> Void)?) { onInstalledHook = hook }
            func supportedLocales() async -> Set<String> { ["ja_JP", "en_US"] }
            func installedLocales() async -> Set<String> {
                if let hook = onInstalledHook {
                    onInstalledHook = nil
                    await hook()
                }
                return ["ja_JP", "en_US"]
            }
            func requestInstall(locale: String) async throws {}
        }

        final class R27GatedSessionDriver: SpeechTranscriberSessionDriving, Sendable {
            private struct State: Sendable {
                var throwOnCallIndex: Int? = nil
                var callCount: Int = 0
                var onPrepareHook: (@Sendable () async -> Void)? = nil
            }
            private let stateLock = OSAllocatedUnfairLock<State>(initialState: State())
            func setThrowOnCallIndex(_ idx: Int?) { stateLock.withLock { $0.throwOnCallIndex = idx } }
            func setOnPrepareHook(_ hook: (@Sendable () async -> Void)?) { stateLock.withLock { $0.onPrepareHook = hook } }
            func isTranscriberAvailable() -> Bool { true }
            func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                let (callIdx, shouldThrow, hook) = stateLock.withLock { state -> (Int, Bool, (@Sendable () async -> Void)?) in
                    state.callCount += 1
                    let idx = state.callCount
                    let willThrow = (state.throwOnCallIndex == idx)
                    let h = willThrow ? nil : state.onPrepareHook
                    if h != nil { state.onPrepareHook = nil }
                    return (idx, willThrow, h)
                }
                if shouldThrow {
                    throw SpeechInputFailure.transcriberUnavailable("transient-reprewarm-\(callIdx)")
                }
                if let hook {
                    await hook()
                }
                return FakePreparedTranscriberSession(
                    localeIdentifier: localeIdentifier,
                    plan: ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "")
                )
            }
        }

        // Sub-case A: setCaptureMode(.liveMicrophone) invalidated while paused inside ensurePrewarmedSession.
        do {
            let mic = R27CountingMicDriver()
            let driver = R27GatedSessionDriver()
            driver.setThrowOnCallIndex(2)
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: mic,
                initialCaptureMode: .pcmEvaluationOnly,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: driver
            )
            let collector = LockedEventCollector()
            let reader = Task { for await ev in service.events { collector.append(ev) } }
            defer { reader.cancel() }

            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 5)
            // Consume prewarmedSession; call #2 throws inside feedPCMChunks's `try? ensurePrewarmedSession` so prewarmedSession stays nil.
            _ = try await service.feedPCMChunks(
                PCMChunkFeedRequest(
                    localeIdentifier: "ja_JP",
                    monoFloat32Samples16kHz: [Float](repeating: 0.1, count: 1_600),
                    realTimePaced: false
                )
            )
            let gate = R27PauseGate()
            driver.setOnPrepareHook {
                await gate.enterAndWait()
            }
            let modeTask = Task {
                await service.setCaptureMode(.liveMicrophone)
            }
            let enteredPrepare = await gate.waitUntilEntered(timeout: .seconds(2))
            XCTAssertTrue(enteredPrepare)

            service.invalidateListeningSessionsSynchronously(upTo: 5)
            await gate.release()
            let modeDone = await awaitTaskCompletion(modeTask, timeout: .seconds(2))
            XCTAssertTrue(modeDone)

            let isListening = await service.isListening()
            XCTAssertEqual(mic.startCaptureCallCount(), 0)
            XCTAssertFalse(isListening)
            XCTAssertTrue(collector.events().filter {
                if case .failure = $0 { return true }
                return false
            }.isEmpty)
        }

        // Sub-case B: setMicrophoneMuted(false) invalidated while paused inside validateTranscriberAndLocaleInstalled.
        do {
            let mic = R27CountingMicDriver()
            let assets = R27GatedAssetManager()
            let service = SpeechInputService(
                assetManager: assets,
                microphoneDriver: mic,
                initialCaptureMode: .liveMicrophone,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: R27GatedSessionDriver()
            )
            let collector = LockedEventCollector()
            let reader = Task { for await ev in service.events { collector.append(ev) } }
            defer { reader.cancel() }

            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 10)
            await service.setMicrophoneMuted(true)
            let startsBefore = mic.startCaptureCallCount()
            XCTAssertEqual(startsBefore, 1)

            let gate = R27PauseGate()
            await assets.setOnInstalledHook {
                await gate.enterAndWait()
            }
            let unmuteTask = Task {
                await service.setMicrophoneMuted(false)
            }
            let entered = await gate.waitUntilEntered(timeout: .seconds(2))
            XCTAssertTrue(entered)

            service.invalidateListeningSessionsSynchronously(upTo: 10)
            await gate.release()
            let done = await awaitTaskCompletion(unmuteTask, timeout: .seconds(2))
            XCTAssertTrue(done)

            let isListening = await service.isListening()
            XCTAssertEqual(mic.startCaptureCallCount(), startsBefore)
            XCTAssertFalse(isListening)
            XCTAssertTrue(collector.events().filter {
                if case .failure = $0 { return true }
                return false
            }.isEmpty)
        }

        // Sub-case C: Same-thread re-entrant invalidateListeningSessionsSynchronously inside driver.startCapture.
        do {
            let mic = R27ReentrantMicDriver()
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: mic,
                initialCaptureMode: .liveMicrophone,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: R27GatedSessionDriver()
            )
            mic.setOnStart {
                service.invalidateListeningSessionsSynchronously(upTo: 20)
            }
            let started = try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 20)
            let isListening = await service.isListening()
            XCTAssertFalse(started)
            XCTAssertFalse(isListening)
            XCTAssertEqual(mic.startCaptureCallCount(), 1)
            XCTAssertGreaterThanOrEqual(mic.stopCaptureCallCount(), 1)
            XCTAssertFalse(mic.isCurrentlyCapturing())
            XCTAssertEqual(Array(mic.eventLog().suffix(2)), ["start", "stop"])
        }
    }

    func testR27A1StartListeningInvalidatedDuringTeardownPrewarmedSessionReturnsFalseWithoutThrowing() async throws {
        actor R27CancelGate {
            private var entered = false
            private var released = false
            private var waiters: [CheckedContinuation<Bool, Never>] = []
            private var resumeCont: CheckedContinuation<Void, Never>?

            func enterAndWait() async {
                entered = true
                let current = waiters
                waiters.removeAll()
                for w in current { w.resume(returning: true) }
                if !released {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        if released {
                            cont.resume()
                        } else {
                            resumeCont = cont
                        }
                    }
                }
            }

            func waitUntilEntered(timeout: Duration = .seconds(2)) async -> Bool {
                if entered { return true }
                return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                    if entered {
                        cont.resume(returning: true)
                    } else {
                        waiters.append(cont)
                        Task {
                            try? await Task.sleep(for: timeout)
                            await self.expire()
                        }
                    }
                }
            }

            private func expire() {
                let current = waiters
                waiters.removeAll()
                for w in current { w.resume(returning: false) }
            }

            func release() {
                released = true
                let c = resumeCont
                resumeCont = nil
                c?.resume()
            }
        }

        actor R27CancelGatedSession: PreparedSpeechTranscriberSession {
            nonisolated let localeIdentifier: String
            private var onCancelHook: (@Sendable () async -> Void)?
            init(localeIdentifier: String) { self.localeIdentifier = localeIdentifier }
            func setOnCancelHook(_ hook: (@Sendable () async -> Void)?) { onCancelHook = hook }
            func beginStreaming(onVolatileTranscript: @escaping @Sendable (String) -> Void) async throws {}
            func appendMonoFloat32Samples(_ samples: ArraySlice<Float>, sampleRateHz: Double) async throws {}
            func finishAndAwaitFinalTranscript() async throws -> String { "" }
            func cancel() async {
                if let hook = onCancelHook {
                    onCancelHook = nil
                    await hook()
                }
            }
        }

        final class R27SessionDriver: SpeechTranscriberSessionDriving, Sendable {
            private let lock = OSAllocatedUnfairLock<[R27CancelGatedSession]>(initialState: [])
            func createdSessions() -> [R27CancelGatedSession] { lock.withLock { $0 } }
            func isTranscriberAvailable() -> Bool { true }
            func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                let session = R27CancelGatedSession(localeIdentifier: localeIdentifier)
                lock.withLock { $0.append(session) }
                return session
            }
        }

        final class R27FailSecondStartMicDriver: AudioMicrophoneCapturing, Sendable {
            private let lock = OSAllocatedUnfairLock<Int>(initialState: 0)
            func startCapture(
                chunkDurationMs: Int,
                enableVoiceProcessingAEC: Bool,
                onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
            ) throws {
                let count = lock.withLock { state -> Int in
                    state += 1
                    return state
                }
                if count >= 2 {
                    throw SpeechInputFailure.noAudioInputDevice
                }
            }
            func stopCapture() {}
        }

        let driver = R27SessionDriver()
        let mic = R27FailSecondStartMicDriver()
        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: mic,
            initialCaptureMode: .liveMicrophone,
            clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
            sessionDriver: driver
        )

        // Session 1 succeeds and leaves a prewarmedSession for ja_JP.
        let started1 = try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
        XCTAssertTrue(started1)
        let prewarmed = try XCTUnwrap(driver.createdSessions().first)

        let cancelGate = R27CancelGate()
        await prewarmed.setOnCancelHook {
            await cancelGate.enterAndWait()
        }

        // Session 2 throws .noAudioInputDevice in startCapture and pauses in teardownPrewarmedSession().
        let start2Task = Task {
            try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 2)
        }
        let enteredCancel = await cancelGate.waitUntilEntered(timeout: .seconds(2))
        XCTAssertTrue(enteredCancel)

        service.invalidateListeningSessionsSynchronously(upTo: 2)
        await cancelGate.release()

        let started2 = try await start2Task.value
        let isListening = await service.isListening()
        XCTAssertFalse(started2)
        XCTAssertFalse(isListening)
    }

    func testR28B4IfMatchingSessionIDDoesNotStopUnmatchedExplicitOrAnonymousLiveDriver() async throws {
        final class R28TrackingMicDriver: AudioMicrophoneCapturing, Sendable {
            private struct State: Sendable {
                var startCount = 0
                var stopCount = 0
                var isCurrentlyCapturing = false
                var events: [String] = []
                var onStop: (@Sendable () -> Void)?
            }
            private let lock = OSAllocatedUnfairLock(initialState: State())
            func setOnStop(_ hook: (@Sendable () -> Void)?) { lock.withLock { $0.onStop = hook } }
            func startCaptureCallCount() -> Int { lock.withLock { $0.startCount } }
            func stopCaptureCallCount() -> Int { lock.withLock { $0.stopCount } }
            func isCurrentlyCapturing() -> Bool { lock.withLock { $0.isCurrentlyCapturing } }
            func eventLog() -> [String] { lock.withLock { $0.events } }
            func startCapture(
                chunkDurationMs: Int,
                enableVoiceProcessingAEC: Bool,
                onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
            ) throws {
                lock.withLock { state in
                    state.startCount += 1
                    state.isCurrentlyCapturing = true
                    state.events.append("start")
                }
            }
            func stopCapture() {
                let hook = lock.withLock { state -> (@Sendable () -> Void)? in
                    state.stopCount += 1
                    state.isCurrentlyCapturing = false
                    state.events.append("stop")
                    let h = state.onStop
                    state.onStop = nil
                    return h
                }
                hook?()
            }
        }

        final class R28SessionDriver: SpeechTranscriberSessionDriving, Sendable {
            func isTranscriberAvailable() -> Bool { true }
            func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                FakePreparedTranscriberSession(
                    localeIdentifier: localeIdentifier,
                    plan: ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "")
                )
            }
        }

        // Sub-case A: Explicit Session 1 live + unmatched ifMatchingSessionID(2) leaves Session 1 running
        // and resumable across mute/unmute and capture mode changes, while still rejecting future startListening(id: 2).
        do {
            let mic = R28TrackingMicDriver()
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: mic,
                initialCaptureMode: .liveMicrophone,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: R28SessionDriver()
            )
            let started1 = try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
            XCTAssertTrue(started1)
            XCTAssertTrue(mic.isCurrentlyCapturing())
            XCTAssertEqual(mic.startCaptureCallCount(), 1)
            let stopsAfterStart1 = mic.stopCaptureCallCount()

            await service.stopListening(ifMatchingSessionID: 2)
            let listeningAfterMismatch = await service.isListening()
            XCTAssertTrue(listeningAfterMismatch)
            XCTAssertTrue(mic.isCurrentlyCapturing())
            XCTAssertEqual(mic.stopCaptureCallCount(), stopsAfterStart1)

            let rejectedStart2 = try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 2)
            XCTAssertFalse(rejectedStart2)
            let stillListening = await service.isListening()
            XCTAssertTrue(stillListening)
            XCTAssertTrue(mic.isCurrentlyCapturing())

            // Mute/unmute resume of already-accepted Session 1 MUST succeed.
            await service.setMicrophoneMuted(true)
            let stopsAfterMute = mic.stopCaptureCallCount()
            XCTAssertEqual(stopsAfterMute, stopsAfterStart1 + 1)
            await service.setMicrophoneMuted(false)
            let listeningAfterUnmute = await service.isListening()
            XCTAssertTrue(listeningAfterUnmute)
            XCTAssertTrue(mic.isCurrentlyCapturing())
            XCTAssertEqual(mic.startCaptureCallCount(), 2)

            // Capture-mode round-trip of already-accepted Session 1 MUST succeed.
            await service.setCaptureMode(.pcmEvaluationOnly)
            let stopsAfterModeEval = mic.stopCaptureCallCount()
            XCTAssertEqual(stopsAfterModeEval, stopsAfterMute + 1)
            await service.setCaptureMode(.liveMicrophone)
            let listeningAfterModeRoundTrip = await service.isListening()
            XCTAssertTrue(listeningAfterModeRoundTrip)
            XCTAssertTrue(mic.isCurrentlyCapturing())
            XCTAssertEqual(mic.startCaptureCallCount(), 3)

            // Matched stopListening(ifMatchingSessionID: 1) stops Session 1 cleanly.
            await service.stopListening(ifMatchingSessionID: 1)
            let listeningAfterMatch = await service.isListening()
            XCTAssertFalse(listeningAfterMatch)
            XCTAssertFalse(mic.isCurrentlyCapturing())
            XCTAssertGreaterThan(mic.stopCaptureCallCount(), stopsAfterModeEval)
        }

        // Sub-case B: Anonymous Session 0 live + ifMatchingSessionID(5) leaves it running and resumable,
        // while cancellingSessionIDsUpTo(1) stops it cleanly.
        do {
            let mic = R28TrackingMicDriver()
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: mic,
                initialCaptureMode: .liveMicrophone,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: R28SessionDriver()
            )
            let startedAnon = try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 0)
            XCTAssertTrue(startedAnon)
            XCTAssertTrue(mic.isCurrentlyCapturing())
            let stopsAfterAnonStart = mic.stopCaptureCallCount()

            await service.stopListening(ifMatchingSessionID: 5)
            let listeningAfterMismatch = await service.isListening()
            XCTAssertTrue(listeningAfterMismatch)
            XCTAssertTrue(mic.isCurrentlyCapturing())
            XCTAssertEqual(mic.stopCaptureCallCount(), stopsAfterAnonStart)

            await service.setMicrophoneMuted(true)
            let stopsAfterAnonMute = mic.stopCaptureCallCount()
            await service.setMicrophoneMuted(false)
            let listeningAfterUnmute = await service.isListening()
            XCTAssertTrue(listeningAfterUnmute)
            XCTAssertTrue(mic.isCurrentlyCapturing())
            XCTAssertEqual(mic.startCaptureCallCount(), 2)

            await service.stopListening(cancellingSessionIDsUpTo: 1)
            let listeningAfterWatermarkStop = await service.isListening()
            XCTAssertFalse(listeningAfterWatermarkStop)
            XCTAssertFalse(mic.isCurrentlyCapturing())
            XCTAssertGreaterThan(mic.stopCaptureCallCount(), stopsAfterAnonMute)
        }

        // Sub-case C (R28-A4): Re-entrant invalidateListeningSessionsSynchronously inside driver.stopCapture()
        // invokes stopCapture() exactly once with zero recursion.
        do {
            let mic = R28TrackingMicDriver()
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: mic,
                initialCaptureMode: .liveMicrophone,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: R28SessionDriver()
            )
            let started30 = try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 30)
            XCTAssertTrue(started30)
            let stopsAfterStart30 = mic.stopCaptureCallCount()
            mic.setOnStop {
                service.invalidateListeningSessionsSynchronously(upTo: 30)
            }
            service.invalidateListeningSessionsSynchronously(upTo: 30)
            XCTAssertEqual(mic.stopCaptureCallCount(), stopsAfterStart30 + 1)
            XCTAssertFalse(mic.isCurrentlyCapturing())
            XCTAssertEqual(Array(mic.eventLog().suffix(2)), ["start", "stop"])
        }
    }

    func testR29A3ExactCancellationSetBoundedMatchedStopSingleDriverStopAndAnonymousFloorParity() async throws {
        final class R29TrackingMicDriver: AudioMicrophoneCapturing, Sendable {
            private struct State: Sendable {
                var startCount = 0
                var stopCount = 0
                var isCurrentlyCapturing = false
            }
            private let lock = OSAllocatedUnfairLock(initialState: State())
            func stopCaptureCallCount() -> Int { lock.withLock { $0.stopCount } }
            func isCurrentlyCapturing() -> Bool { lock.withLock { $0.isCurrentlyCapturing } }
            func startCapture(
                chunkDurationMs: Int,
                enableVoiceProcessingAEC: Bool,
                onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
            ) throws {
                lock.withLock { state in
                    state.startCount += 1
                    state.isCurrentlyCapturing = true
                }
            }
            func stopCapture() {
                lock.withLock { state in
                    state.stopCount += 1
                    state.isCurrentlyCapturing = false
                }
            }
        }

        final class R29SessionDriver: SpeechTranscriberSessionDriving, Sendable {
            func isTranscriberAvailable() -> Bool { true }
            func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                FakePreparedTranscriberSession(
                    localeIdentifier: localeIdentifier,
                    plan: ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "")
                )
            }
        }

        // 1. Matched stopListening(ifMatchingSessionID:) stops live driver EXACTLY ONCE.
        do {
            let mic = R29TrackingMicDriver()
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: mic,
                initialCaptureMode: .liveMicrophone,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: R29SessionDriver()
            )
            let started = try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
            XCTAssertTrue(started)
            XCTAssertTrue(mic.isCurrentlyCapturing())
            let stopsBeforeMatch = mic.stopCaptureCallCount()

            await service.stopListening(ifMatchingSessionID: 1)
            XCTAssertEqual(mic.stopCaptureCallCount(), stopsBeforeMatch + 1)
            XCTAssertFalse(mic.isCurrentlyCapturing())
            let isListening = await service.isListening()
            XCTAssertFalse(isListening)
            let exactCount = await service.cancelledExactExplicitSessionIDCountForTesting()
            XCTAssertEqual(exactCount, 0)
        }

        // 2. Unmatched future IDs do not bloat cancelledExactExplicitSessionIDs, and stopping an accepted muted session prunes it.
        do {
            let mic = R29TrackingMicDriver()
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: mic,
                initialCaptureMode: .liveMicrophone,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: R29SessionDriver()
            )
            let started1 = try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1)
            XCTAssertTrue(started1)
            for unmatchedID in UInt64(10)...UInt64(109) {
                await service.stopListening(ifMatchingSessionID: unmatchedID)
            }
            let countAfter100Unmatched = await service.cancelledExactExplicitSessionIDCountForTesting()
            XCTAssertEqual(countAfter100Unmatched, 0)

            await service.setMicrophoneMuted(true)
            await service.stopListening(ifMatchingSessionID: 1)
            let countAfterMutedStop = await service.cancelledExactExplicitSessionIDCountForTesting()
            XCTAssertEqual(countAfterMutedStop, 0)
            let stillListening = await service.isListening()
            XCTAssertFalse(stillListening)
        }

        // 3. Anonymous floor parity: ifMatchingSessionID(5) -> anonymous start (0) -> cancellingSessionIDsUpTo(1) stops anonymous.
        do {
            let mic = R29TrackingMicDriver()
            let service = SpeechInputService(
                assetManager: StubInstalledSpeechAssetManager(),
                microphoneDriver: mic,
                initialCaptureMode: .liveMicrophone,
                clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
                sessionDriver: R29SessionDriver()
            )
            await service.stopListening(ifMatchingSessionID: 5)
            let startedAnon = try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 0)
            XCTAssertTrue(startedAnon)
            let listeningAnon = await service.isListening()
            XCTAssertTrue(listeningAnon)

            let rejected5 = try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 5)
            XCTAssertFalse(rejected5)
            let stillListening = await service.isListening()
            XCTAssertTrue(stillListening)

            await service.stopListening(cancellingSessionIDsUpTo: 1)
            let listeningAfterCancel1 = await service.isListening()
            XCTAssertFalse(listeningAfterCancel1)
            XCTAssertFalse(mic.isCurrentlyCapturing())
        }
    }

    func testR30A1UnusedPastExplicitSessionIDsDoNotGrowCancelledExactSet() async throws {
        final class R30A1MicDriver: AudioMicrophoneCapturing, Sendable {
            private let capturing = OSAllocatedUnfairLock<Bool>(initialState: false)
            func isCurrentlyCapturing() -> Bool { capturing.withLock { $0 } }
            func startCapture(
                chunkDurationMs: Int,
                enableVoiceProcessingAEC: Bool,
                onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
            ) throws {
                capturing.withLock { $0 = true }
            }
            func stopCapture() {
                capturing.withLock { $0 = false }
            }
        }

        final class R30A1SessionDriver: SpeechTranscriberSessionDriving, Sendable {
            func isTranscriberAvailable() -> Bool { true }
            func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
                FakePreparedTranscriberSession(
                    localeIdentifier: localeIdentifier,
                    plan: ScriptedSessionPlan(volatilesByChunkIndex: [:], finalTranscript: "")
                )
            }
        }

        let mic = R30A1MicDriver()
        let service = SpeechInputService(
            assetManager: StubInstalledSpeechAssetManager(),
            microphoneDriver: mic,
            initialCaptureMode: .liveMicrophone,
            clock: SimulatedAudioClock(autoAdvanceOnSleep: true),
            sessionDriver: R30A1SessionDriver()
        )
        let started = try await service.startListening(localeIdentifier: "ja_JP", listeningSessionID: 1000)
        XCTAssertTrue(started)
        XCTAssertTrue(mic.isCurrentlyCapturing())

        for unusedPastID in UInt64(1)...UInt64(250) {
            await service.stopListening(ifMatchingSessionID: unusedPastID)
        }
        let countAfterUnused = await service.cancelledExactExplicitSessionIDCountForTesting()
        XCTAssertEqual(countAfterUnused, 0)
        let stillListening = await service.isListening()
        XCTAssertTrue(stillListening)

        await service.stopListening(ifMatchingSessionID: 1000)
        let countAfterActiveStop = await service.cancelledExactExplicitSessionIDCountForTesting()
        XCTAssertEqual(countAfterActiveStop, 0)
        XCTAssertFalse(mic.isCurrentlyCapturing())
        let finalListening = await service.isListening()
        XCTAssertFalse(finalListening)
    }
}

private func waitForStreamEvent(
    collector: LockedEventCollector,
    timeout: Duration = .seconds(2),
    predicate: (SpeechInputEvent) -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if collector.events().contains(where: predicate) {
            return true
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return collector.events().contains(where: predicate)
}

private func awaitTaskCompletion(
    _ task: Task<Void, Never>,
    timeout: Duration = .seconds(2)
) async -> Bool {
    struct WaitState: Sendable {
        var finished = false
        var continuation: CheckedContinuation<Bool, Never>?
        var timeoutTask: Task<Void, Never>?
    }
    let stateLock = OSAllocatedUnfairLock(initialState: WaitState())
    let resumeOnce: @Sendable (Bool) -> Void = { value in
        let (continuation, timeoutTask) = stateLock.withLock {
            state -> (CheckedContinuation<Bool, Never>?, Task<Void, Never>?) in
            guard !state.finished else { return (nil, nil) }
            state.finished = true
            let cont = state.continuation
            let timer = state.timeoutTask
            state.continuation = nil
            state.timeoutTask = nil
            return (cont, timer)
        }
        timeoutTask?.cancel()
        continuation?.resume(returning: value)
    }

    return await withCheckedContinuation { continuation in
        stateLock.withLock { state in
            state.continuation = continuation
        }
        let waiterTask = Task.detached {
            await task.value
            resumeOnce(true)
        }
        let timerTask = Task.detached {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            let timedOut = stateLock.withLock { state -> CheckedContinuation<Bool, Never>? in
                guard !state.finished else { return nil }
                state.finished = true
                let cont = state.continuation
                state.continuation = nil
                state.timeoutTask = nil
                return cont
            }
            guard let timedOut else { return }
            task.cancel()
            waiterTask.cancel()
            timedOut.resume(returning: false)
        }
        let shouldCancelTimer = stateLock.withLock { state -> Bool in
            guard !state.finished else { return true }
            state.timeoutTask = timerTask
            return false
        }
        if shouldCancelTimer {
            timerTask.cancel()
        }
    }
}

private func awaitThrowingTaskCompletion(
    _ task: Task<Void, Error>,
    timeout: Duration = .seconds(2)
) async throws -> Bool {
    struct WaitState: Sendable {
        var finished = false
        var continuation: CheckedContinuation<Result<Bool, Error>, Never>?
        var timeoutTask: Task<Void, Never>?
    }
    let stateLock = OSAllocatedUnfairLock(initialState: WaitState())
    let resumeOnce: @Sendable (Result<Bool, Error>) -> Void = { value in
        let (continuation, timeoutTask) = stateLock.withLock {
            state -> (CheckedContinuation<Result<Bool, Error>, Never>?, Task<Void, Never>?) in
            guard !state.finished else { return (nil, nil) }
            state.finished = true
            let cont = state.continuation
            let timer = state.timeoutTask
            state.continuation = nil
            state.timeoutTask = nil
            return (cont, timer)
        }
        timeoutTask?.cancel()
        continuation?.resume(returning: value)
    }

    let result = await withCheckedContinuation { continuation in
        stateLock.withLock { state in
            state.continuation = continuation
        }
        let waiterTask = Task.detached {
            do {
                try await task.value
                resumeOnce(.success(true))
            } catch {
                resumeOnce(.failure(error))
            }
        }
        let timerTask = Task.detached {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            let timedOut = stateLock.withLock { state -> CheckedContinuation<Result<Bool, Error>, Never>? in
                guard !state.finished else { return nil }
                state.finished = true
                let cont = state.continuation
                state.continuation = nil
                state.timeoutTask = nil
                return cont
            }
            guard let timedOut else { return }
            task.cancel()
            waiterTask.cancel()
            timedOut.resume(returning: .success(false))
        }
        let shouldCancelTimer = stateLock.withLock { state -> Bool in
            guard !state.finished else { return true }
            state.timeoutTask = timerTask
            return false
        }
        if shouldCancelTimer {
            timerTask.cancel()
        }
    }
    return try result.get()
}
