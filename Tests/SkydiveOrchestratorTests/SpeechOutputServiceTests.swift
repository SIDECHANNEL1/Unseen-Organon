import Foundation
import SkydiveAudio
import SkydiveCore
import XCTest
import os

// MARK: - Deterministic Offline AVSpeechSynthesizingDriver Test Double

private struct RecordedDriverUtterance: Sendable, Equatable {
    let text: String
    let voiceIdentifier: String?
    let languageBCP47: String
    let rate: Float
}

private enum MockDriverCompletionBehavior: Sendable {
    case autoFinishImmediately
    case cancelSynchronouslyOnStart
    case holdUntilStopped(reenterDelegateSynchronouslyOnStop: Bool)
    case deferredDidStart(reenterDelegateSynchronouslyOnStop: Bool)
    case throwOnStart(String)
}

private struct MockSynthesizerDriverState: Sendable {
    var voices: [ResolvedLocalTTSVoice]
    var behavior: MockDriverCompletionBehavior
    var isSpeaking: Bool = false
    var startedUtterances: [RecordedDriverUtterance] = []
    var stopCallCount: Int = 0
    var activeDidStartHandler: (@Sendable () -> Void)?
    var activeFinishHandler: (@Sendable (Bool) -> Void)?
    var onAvailableVoicesHook: (@Sendable () -> Void)?
    var onStopImmediatelyHook: (@Sendable () -> Void)?
}

private struct MockSynthesizerStartError: LocalizedError, Sendable {
    let detail: String
    var errorDescription: String? { detail }
}

private final class MockAVSpeechSynthesizingDriver: AVSpeechSynthesizingDriver, @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<MockSynthesizerDriverState>

    init(
        voices: [ResolvedLocalTTSVoice],
        behavior: MockDriverCompletionBehavior = .autoFinishImmediately
    ) {
        self.lock = OSAllocatedUnfairLock(
            initialState: MockSynthesizerDriverState(
                voices: voices,
                behavior: behavior
            )
        )
    }

    func setVoices(_ voices: [ResolvedLocalTTSVoice]) {
        lock.withLock { $0.voices = voices }
    }

    func setBehavior(_ behavior: MockDriverCompletionBehavior) {
        lock.withLock { $0.behavior = behavior }
    }

    func setOnAvailableVoicesHook(_ hook: (@Sendable () -> Void)?) {
        lock.withLock { $0.onAvailableVoicesHook = hook }
    }

    func setOnStopImmediatelyHook(_ hook: (@Sendable () -> Void)?) {
        lock.withLock { $0.onStopImmediatelyHook = hook }
    }

    func simulateExternalDriverCancel() {
        let finishHandler: (@Sendable (Bool) -> Void)? = lock.withLock { state in
            state.isSpeaking = false
            state.activeDidStartHandler = nil
            let cb = state.activeFinishHandler
            state.activeFinishHandler = nil
            return cb
        }
        finishHandler?(true)
    }

    func simulateNaturalCompletionWithoutDeliveringDelegate() {
        lock.withLock { state in
            state.isSpeaking = false
        }
    }

    func triggerDeferredDidStart() {
        let didStart: (@Sendable () -> Void)? = lock.withLock { state in
            let cb = state.activeDidStartHandler
            state.activeDidStartHandler = nil
            if cb != nil {
                state.isSpeaking = true
            }
            return cb
        }
        didStart?()
    }

    func startedUtterances() -> [RecordedDriverUtterance] {
        lock.withLock { $0.startedUtterances }
    }

    func stopCallCount() -> Int {
        lock.withLock { $0.stopCallCount }
    }

    func availableVoices() -> [ResolvedLocalTTSVoice] {
        let (voices, hook) = lock.withLock { state -> ([ResolvedLocalTTSVoice], (@Sendable () -> Void)?) in
            let h = state.onAvailableVoicesHook
            state.onAvailableVoicesHook = nil
            return (state.voices, h)
        }
        hook?()
        return voices
    }

    func isCurrentlySpeaking() -> Bool {
        lock.withLock { $0.isSpeaking }
    }

    func startUtterance(
        text: String,
        voiceIdentifier: String?,
        languageBCP47: String,
        rate: Float,
        onDidStart: @escaping @Sendable () -> Void,
        onFinishedOrCancelled: @escaping @Sendable (_ didCancel: Bool) -> Void
    ) throws {
        let behavior: MockDriverCompletionBehavior = try lock.withLock { state in
            if case .throwOnStart(let detail) = state.behavior {
                throw MockSynthesizerStartError(detail: detail)
            }
            state.startedUtterances.append(
                RecordedDriverUtterance(
                    text: text,
                    voiceIdentifier: voiceIdentifier,
                    languageBCP47: languageBCP47,
                    rate: rate
                )
            )
            if case .deferredDidStart = state.behavior {
                state.isSpeaking = false
                state.activeDidStartHandler = onDidStart
            } else {
                state.isSpeaking = true
                state.activeDidStartHandler = nil
            }
            state.activeFinishHandler = onFinishedOrCancelled
            return state.behavior
        }

        if case .deferredDidStart = behavior {
            return
        }

        onDidStart()

        if case .autoFinishImmediately = behavior {
            let drained: (@Sendable (Bool) -> Void)? = lock.withLock { state in
                state.isSpeaking = false
                let cb = state.activeFinishHandler
                state.activeFinishHandler = nil
                return cb
            }
            drained?(false)
        } else if case .cancelSynchronouslyOnStart = behavior {
            let drained: (@Sendable (Bool) -> Void)? = lock.withLock { state in
                state.isSpeaking = false
                let cb = state.activeFinishHandler
                state.activeFinishHandler = nil
                return cb
            }
            drained?(true)
        }
    }

    @discardableResult
    func stopImmediately() -> Bool {
        // Follow Advisory #4: drain state under lock, release lock, THEN optionally fire synchronous delegate callback.
        let (wasSpeaking, reenterSynchronously, finishHandler, stopHook): (
            Bool,
            Bool,
            (@Sendable (Bool) -> Void)?,
            (@Sendable () -> Void)?
        ) = lock.withLock { state in
            state.stopCallCount += 1
            let active = state.isSpeaking
            let cb = state.activeFinishHandler
            let hook = state.onStopImmediatelyHook
            state.onStopImmediatelyHook = nil
            state.isSpeaking = false
            state.activeDidStartHandler = nil
            state.activeFinishHandler = nil
            let shouldReenter: Bool
            switch state.behavior {
            case .holdUntilStopped(let syncReenter), .deferredDidStart(let syncReenter):
                shouldReenter = syncReenter
            default:
                shouldReenter = false
            }
            return (active, shouldReenter, cb, hook)
        }

        stopHook?()

        if wasSpeaking && reenterSynchronously {
            // Simulates AVSpeechSynthesizer synchronously invoking speechSynthesizer(_:didCancel:) on the calling thread!
            finishHandler?(true)
        }
        return wasSpeaking
    }
}

private final class SimulatedTickCounter: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: UInt64(5_000_000))
    private let stepNanoseconds: UInt64

    init(stepNanoseconds: UInt64 = 1_500_000) {
        self.stepNanoseconds = stepNanoseconds
    }

    func nextTicks() -> UInt64 {
        lock.withLock { ticks in
            let current = ticks
            ticks &+= MonotonicTime.nanosecondsToTicks(stepNanoseconds)
            return current
        }
    }
}

private final class SyncSignal: Sendable {
    private struct State: Sendable {
        var entered = false
        var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
        var timeoutTasks: [UUID: Task<Void, Never>] = [:]
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())

    func signal() {
        let (waiters, timeoutTasks) = lock.withLock { state -> ([CheckedContinuation<Bool, Never>], [Task<Void, Never>]) in
            state.entered = true
            let pendingWaiters = Array(state.waiters.values)
            let pendingTimeouts = Array(state.timeoutTasks.values)
            state.waiters.removeAll()
            state.timeoutTasks.removeAll()
            return (pendingWaiters, pendingTimeouts)
        }
        for timeoutTask in timeoutTasks { timeoutTask.cancel() }
        for waiter in waiters { waiter.resume(returning: true) }
    }

    func wait(timeout: Duration = .seconds(2)) async -> Bool {
        let id = UUID()
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let ready = lock.withLock { state -> Bool in
                if state.entered { return true }
                state.waiters[id] = continuation
                return false
            }
            if ready {
                continuation.resume(returning: true)
                return
            }

            let timeoutTask = Task.detached { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled, let self else { return }
                let waiter = self.lock.withLock { state -> CheckedContinuation<Bool, Never>? in
                    state.timeoutTasks.removeValue(forKey: id)
                    return state.waiters.removeValue(forKey: id)
                }
                waiter?.resume(returning: false)
            }
            let shouldCancelTimeout = lock.withLock { state -> Bool in
                guard state.waiters[id] != nil else { return true }
                state.timeoutTasks[id] = timeoutTask
                return false
            }
            if shouldCancelTimeout {
                timeoutTask.cancel()
            }
        }
        let leftoverTimeout = lock.withLock { state -> Task<Void, Never>? in
            state.timeoutTasks.removeValue(forKey: id)
        }
        leftoverTimeout?.cancel()
        return result
    }
}

private func awaitOutcome(
    _ task: Task<TTSPlaybackOutcome, Never>,
    timeout: Duration = .seconds(2)
) async -> TTSPlaybackOutcome? {
    struct WaitState: Sendable {
        var finished = false
        var continuation: CheckedContinuation<TTSPlaybackOutcome?, Never>?
        var timeoutTask: Task<Void, Never>?
    }
    let stateLock = OSAllocatedUnfairLock(initialState: WaitState())
    let resumeOnce: @Sendable (TTSPlaybackOutcome?) -> Void = { value in
        let (continuation, timeoutTask) = stateLock.withLock {
            state -> (CheckedContinuation<TTSPlaybackOutcome?, Never>?, Task<Void, Never>?) in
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
            let outcome = await task.value
            resumeOnce(outcome)
        }
        let timerTask = Task.detached {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            let timedOut = stateLock.withLock { state -> CheckedContinuation<TTSPlaybackOutcome?, Never>? in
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
            timedOut.resume(returning: nil)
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

// MARK: - SpeechOutputServiceTests

final class SpeechOutputServiceTests: XCTestCase {
    func testFormatterClampsRepliesToTwoSentencesAnd25WordsOr90CJKChars() {
        // 1. <= 2 sentences in Japanese + markdown noise stripping (#, `, *).
        let threeSentenceJa = "## **完了**: `棒グラフ` に変更しました。凡例も右へ移動しました。さらに追加の3文目は読み上げません。"
        let formattedJa = SpeechOutputTextFormatter.formatTerseSpokenReply(
            threeSentenceJa,
            localeIdentifier: "ja_JP"
        )
        XCTAssertEqual(formattedJa, "完了: 棒グラフ に変更しました。凡例も右へ移動しました。")
        XCTAssertFalse(formattedJa.contains("#"))
        XCTAssertFalse(formattedJa.contains("`"))
        XCTAssertFalse(formattedJa.contains("*"))
        XCTAssertFalse(formattedJa.contains("3文目"))

        // 2. <= 2 sentences in English while preserving decimals (3.14) and IPv4 (127.0.0.1).
        let englishWithDecimals = "Connected to 127.0.0.1 in 3.14s! Ready for your command. Third sentence should be dropped."
        let formattedDecimals = SpeechOutputTextFormatter.formatTerseSpokenReply(
            englishWithDecimals,
            localeIdentifier: "en_US"
        )
        XCTAssertEqual(formattedDecimals, "Connected to 127.0.0.1 in 3.14s! Ready for your command.")

        // 3. <= 25 English words clamp (even when single long sentence exceeds 90 ASCII characters).
        let thirtyTwoWords = (1...32).map { "word\($0)" }.joined(separator: " ")
        let formattedWords = SpeechOutputTextFormatter.formatTerseSpokenReply(
            thirtyTwoWords,
            localeIdentifier: "en_US"
        )
        let resultingWords = formattedWords.split(whereSeparator: \.isWhitespace)
        XCTAssertEqual(resultingWords.count, 25)
        XCTAssertEqual(resultingWords.first, "word1")
        XCTAssertEqual(resultingWords.last, "word25")
        XCTAssertGreaterThan(formattedWords.count, 90, "25 English words must not be prematurely truncated at 90 ASCII chars")

        // 4. <= 90 CJK characters clamp on overlong single-sentence Japanese reply.
        let longSingleSentenceJa = String(repeating: "グラフの種類と凡例の配置を確認しています", count: 6) // 120 chars
        XCTAssertEqual(longSingleSentenceJa.count, 120)
        let clampedCJK = SpeechOutputTextFormatter.formatTerseSpokenReply(
            longSingleSentenceJa,
            localeIdentifier: "ja_JP"
        )
        XCTAssertEqual(clampedCJK.count, 90)
        XCTAssertLessThanOrEqual(clampedCJK.count, SpeechOutputTextFormatter.maxCJKCharacters)

        // 5. Empty / markdown-only string collapses to empty.
        XCTAssertEqual(SpeechOutputTextFormatter.formatTerseSpokenReply("  ## ** ``  \n ", localeIdentifier: "ja_JP"), "")
    }

    func testResolvesStandardLocalKyokoAndSamanthaVoicesExcludingAllNoveltyVoicesAndConstructsResolvedLocalTTSVoiceExternally() async {
        // Verify explicit external construction via ResolvedLocalTTSVoice's public init.
        let kyoko = ResolvedLocalTTSVoice(
            identifier: "com.apple.voice.compact.ja-JP.Kyoko",
            name: "Kyoko",
            languageBCP47: "ja-JP"
        )
        let otoya = ResolvedLocalTTSVoice(
            identifier: "com.apple.voice.compact.ja-JP.Otoya",
            name: "Otoya",
            languageBCP47: "ja-JP"
        )
        let samantha = ResolvedLocalTTSVoice(
            identifier: "com.apple.voice.compact.en-US.Samantha",
            name: "Samantha",
            languageBCP47: "en-US"
        )
        let alex = ResolvedLocalTTSVoice(
            identifier: "com.apple.speech.synthesis.voice.Alex",
            name: "Alex",
            languageBCP47: "en-US"
        )

        var allSeededVoices: [ResolvedLocalTTSVoice] = []
        // Put novelty voices BEFORE Kyoko and Samantha to prove novelty filtering actively excludes every single one.
        for noveltyBase in SpeechOutputService.excludedNoveltyVoiceBaseNames.sorted() {
            let capitalized = noveltyBase.capitalized
            allSeededVoices.append(
                ResolvedLocalTTSVoice(
                    identifier: "com.apple.speech.synthesis.voice.\(capitalized.replacingOccurrences(of: " ", with: ""))",
                    name: "\(capitalized) (Enhanced)",
                    languageBCP47: "en-US"
                )
            )
            allSeededVoices.append(
                ResolvedLocalTTSVoice(
                    identifier: "com.apple.voice.novelty.ja-JP.\(capitalized.replacingOccurrences(of: " ", with: ""))",
                    name: capitalized,
                    languageBCP47: "ja-JP"
                )
            )
        }
        allSeededVoices.append(contentsOf: [otoya, kyoko, alex, samantha])

        for noveltyVoice in allSeededVoices.dropLast(4) {
            XCTAssertTrue(
                SpeechOutputService.isNoveltyVoice(noveltyVoice),
                "Expected \(noveltyVoice.name) to be excluded as a novelty voice"
            )
        }

        let driver = MockAVSpeechSynthesizingDriver(voices: allSeededVoices)
        let service = SpeechOutputService(driver: driver)

        // 1. Default ja_JP resolves Kyoko (preferring Kyoko over Otoya and excluding novelty voices) + Slow (0.35) rate.
        let jaOutcome = await service.speak(
            TTSUtteranceRequest(
                rawReplyText: "完了しました。",
                localeIdentifier: "ja_JP",
                voiceIdentifier: nil,
                normalizedRate: 0.35
            ),
            abortToken: .never
        )
        if case .completed(let spoken, _) = jaOutcome {
            XCTAssertEqual(spoken, "完了しました。")
        } else {
            XCTFail("Expected .completed for ja_JP utterance, got \(jaOutcome)")
        }

        // 2. Default en_US resolves Samantha + Default (0.50) rate.
        let enOutcome = await service.speak(
            TTSUtteranceRequest(
                rawReplyText: "Updated the legend placement.",
                localeIdentifier: "en_US",
                voiceIdentifier: nil,
                normalizedRate: 0.50
            ),
            abortToken: .never
        )
        if case .completed(let spoken, _) = enOutcome {
            XCTAssertEqual(spoken, "Updated the legend placement.")
        } else {
            XCTFail("Expected .completed for en_US utterance, got \(enOutcome)")
        }

        // 3. Explicit novelty voice request ("Zarvox") is rejected and falls back locally to Samantha + Brisk (0.62) rate.
        _ = await service.speak(
            TTSUtteranceRequest(
                rawReplyText: "Ready.",
                localeIdentifier: "en-US",
                voiceIdentifier: "com.apple.speech.synthesis.voice.Zarvox",
                normalizedRate: 0.62
            ),
            abortToken: .never
        )

        let started = driver.startedUtterances()
        XCTAssertEqual(started.count, 3)
        XCTAssertEqual(started[0].voiceIdentifier, kyoko.identifier)
        XCTAssertEqual(started[0].languageBCP47, "ja-JP")
        XCTAssertEqual(started[0].rate, SpeechOutputService.resolveAVSpeechRate(forNormalizedRate: 0.35), accuracy: 0.001)

        XCTAssertEqual(started[1].voiceIdentifier, samantha.identifier)
        XCTAssertEqual(started[1].languageBCP47, "en-US")
        XCTAssertEqual(started[1].rate, SpeechOutputService.resolveAVSpeechRate(forNormalizedRate: 0.50), accuracy: 0.001)

        XCTAssertEqual(started[2].voiceIdentifier, samantha.identifier)
        XCTAssertEqual(started[2].rate, SpeechOutputService.resolveAVSpeechRate(forNormalizedRate: 0.62), accuracy: 0.001)
    }

    func testMissingPreferredVoiceFallsBackToLocalLocaleVoiceAndUnavailableDriverFailsWithoutCloudFallback() async {
        let localJaFallback = ResolvedLocalTTSVoice(
            identifier: "com.apple.ttsbundle.siri_hattori_ja-JP_compact",
            name: "Hattori",
            languageBCP47: "ja-JP"
        )
        let localEnFallback = ResolvedLocalTTSVoice(
            identifier: "com.apple.voice.compact.en-US.Nicky",
            name: "Nicky",
            languageBCP47: "en-US"
        )

        let driver = MockAVSpeechSynthesizingDriver(voices: [localJaFallback, localEnFallback])
        let service = SpeechOutputService(driver: driver)

        // Missing explicit voice ID falls back cleanly to local standard locale voice.
        let jaFallbackOutcome = await service.speak(
            TTSUtteranceRequest(
                rawReplyText: "棒グラフに変更しました。",
                localeIdentifier: "ja_JP",
                voiceIdentifier: "com.apple.voice.compact.ja-JP.MissingVoice"
            ),
            abortToken: .never
        )
        if case .completed = jaFallbackOutcome {
            XCTAssertEqual(driver.startedUtterances().last?.voiceIdentifier, localJaFallback.identifier)
        } else {
            XCTFail("Expected local fallback voice completion, got \(jaFallbackOutcome)")
        }

        let enFallbackOutcome = await service.speak(
            TTSUtteranceRequest(
                rawReplyText: "Done.",
                localeIdentifier: "en_US",
                voiceIdentifier: "com.apple.voice.compact.en-US.MissingSamantha"
            ),
            abortToken: .never
        )
        if case .completed = enFallbackOutcome {
            XCTAssertEqual(driver.startedUtterances().last?.voiceIdentifier, localEnFallback.identifier)
        } else {
            XCTFail("Expected local English fallback voice completion, got \(enFallbackOutcome)")
        }

        // Driver with 0 non-novelty voices fails closed with .failed and 0 cloud fallback.
        driver.setVoices([
            ResolvedLocalTTSVoice(
                identifier: "com.apple.speech.synthesis.voice.Zarvox",
                name: "Zarvox",
                languageBCP47: "en-US"
            )
        ])
        let noStandardVoiceOutcome = await service.speak(
            TTSUtteranceRequest(rawReplyText: "Hello", localeIdentifier: "en_US"),
            abortToken: .never
        )
        if case .failed = noStandardVoiceOutcome {
            // Expected fail-closed result.
        } else {
            XCTFail("Expected .failed when only novelty voices exist, got \(noStandardVoiceOutcome)")
        }

        // Driver throwing on startUtterance fails closed with .failed and clears speaking flag.
        driver.setVoices([localJaFallback])
        driver.setBehavior(.throwOnStart("Audio output hardware unavailable"))
        let driverFailureOutcome = await service.speak(
            TTSUtteranceRequest(rawReplyText: "確認しました。", localeIdentifier: "ja_JP"),
            abortToken: .never
        )
        if case .failed(let detail) = driverFailureOutcome {
            XCTAssertTrue(detail.contains("Audio output hardware unavailable"))
        } else {
            XCTFail("Expected .failed on synthesizer start throw, got \(driverFailureOutcome)")
        }
        let stillSpeaking = await service.isSpeaking()
        XCTAssertFalse(stillSpeaking)
    }

    func testMuteSkipsPlaybackAndImmediateStopSatisfiesSub30MsBargeInAndSub10MsM5aAbortTokenHook() async {
        let kyoko = ResolvedLocalTTSVoice(
            identifier: "com.apple.voice.compact.ja-JP.Kyoko",
            name: "Kyoko",
            languageBCP47: "ja-JP"
        )
        // Enable synchronous delegate callback re-entry inside stopImmediately() to verify Advisory #4 deadlock immunity!
        let driver = MockAVSpeechSynthesizingDriver(
            voices: [kyoko],
            behavior: .holdUntilStopped(reenterDelegateSynchronouslyOnStop: true)
        )
        let tickCounter = SimulatedTickCounter(stepNanoseconds: 1_500_000) // 1.5 ms per clock sample
        let service = SpeechOutputService(
            driver: driver,
            clock: { tickCounter.nextTicks() }
        )

        // 1. Muted service skips playback with 0 driver calls.
        await service.configurePreferences(voiceIdentifier: nil, normalizedRate: 0.5, isMuted: true)
        let mutedOutcome = await service.speak(
            TTSUtteranceRequest(rawReplyText: "読み上げません。", localeIdentifier: "ja_JP"),
            abortToken: .never
        )
        XCTAssertEqual(mutedOutcome, .skippedEmptyOrMuted)
        XCTAssertEqual(driver.startedUtterances().count, 0)

        // Empty text also skips playback when unmuted.
        await service.configurePreferences(voiceIdentifier: nil, normalizedRate: 0.5, isMuted: false)
        let emptyOutcome = await service.speak(
            TTSUtteranceRequest(rawReplyText: "   ", localeIdentifier: "ja_JP"),
            abortToken: .never
        )
        XCTAssertEqual(emptyOutcome, .skippedEmptyOrMuted)
        XCTAssertEqual(driver.startedUtterances().count, 0)

        // 2. Active speech cut off via stopSpeakingImmediately() (< 30 ms DESIGN.md §4.5 barge-in budget, synchronous delegate re-entry).
        let bargeInTask = Task {
            await service.speak(
                TTSUtteranceRequest(
                    rawReplyText: "棒グラフに変更してから凡例を下へ移動します。",
                    localeIdentifier: "ja_JP"
                ),
                abortToken: .never
            )
        }

        for _ in 0..<200 {
            if await service.isSpeaking() { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let activeBeforeBargeIn = await service.isSpeaking()
        XCTAssertTrue(activeBeforeBargeIn)

        let cutoffNs = await service.stopSpeakingImmediately()
        XCTAssertLessThan(cutoffNs, SpeechOutputService.hardCutoffBudgetNanoseconds) // < 30_000_000 ns (< 30 ms)

        let bargeInOutcome = await awaitOutcome(bargeInTask, timeout: .seconds(2))
        if case .some(.stoppedImmediately(let spokenText, let outcomeCutoffNs)) = bargeInOutcome {
            XCTAssertEqual(spokenText, "棒グラフに変更してから凡例を下へ移動します。")
            XCTAssertEqual(outcomeCutoffNs, cutoffNs)
            XCTAssertLessThan(outcomeCutoffNs, 30_000_000)
        } else {
            XCTFail("Expected .stoppedImmediately on barge-in cutoff, got \(String(describing: bargeInOutcome))")
        }
        let recordedBargeInCutoff = await service.lastCutoffLatencyNanoseconds()
        XCTAssertEqual(recordedBargeInCutoff, cutoffNs)
        let activeAfterBargeIn = await service.isSpeaking()
        XCTAssertFalse(activeAfterBargeIn)

        // 3. Active speech cut off synchronously via AbortEpochSource.bumpEpoch() (< 10 ms M5a fast-stop budget).
        let epochSource = AbortEpochSource(initialEpoch: 10)
        let abortToken = epochSource.issueToken(isSessionActing: true)

        let abortSpeakTask = Task {
            await service.speak(
                TTSUtteranceRequest(
                    rawReplyText: "凡例の配置を調整しています。",
                    localeIdentifier: "ja_JP"
                ),
                abortToken: abortToken
            )
        }

        for _ in 0..<200 {
            if await service.isSpeaking() { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let activeBeforeEpochBump = await service.isSpeaking()
        XCTAssertTrue(activeBeforeEpochBump)

        // Bumping epoch invokes abortToken.onAbort synchronously on the caller's thread without awaiting actor turns.
        let triggerWallStart = MonotonicTime.nowTicks()
        epochSource.bumpEpoch()
        let wallElapsedNs = MonotonicTime.elapsedNanoseconds(from: triggerWallStart, to: MonotonicTime.nowTicks())
        XCTAssertLessThan(wallElapsedNs, 10_000_000, "Synchronous AbortToken TTS hook must finish well under M5a 10 ms")

        let abortOutcome = await awaitOutcome(abortSpeakTask, timeout: .seconds(2))
        if case .some(.stoppedImmediately(_, let abortCutoffNs)) = abortOutcome {
            XCTAssertLessThan(abortCutoffNs, 10_000_000)
            let lastCutoff = await service.lastCutoffLatencyNanoseconds()
            XCTAssertEqual(lastCutoff, abortCutoffNs)
        } else {
            XCTFail("Expected .stoppedImmediately from AbortToken hook, got \(String(describing: abortOutcome))")
        }
        let activeAfterAbort = await service.isSpeaking()
        XCTAssertFalse(activeAfterAbort)
    }

    func testStopOrAbortRacingBeforeDriverStartUtteranceLeavesZeroSpeechStarted() async {
        let kyoko = ResolvedLocalTTSVoice(
            identifier: "com.apple.voice.compact.ja-JP.Kyoko",
            name: "Kyoko",
            languageBCP47: "ja-JP"
        )
        let driver = MockAVSpeechSynthesizingDriver(
            voices: [kyoko],
            behavior: .holdUntilStopped(reenterDelegateSynchronouslyOnStop: true)
        )
        let epochSource = AbortEpochSource(initialEpoch: 1)
        let token = epochSource.issueToken(isSessionActing: true)
        driver.setOnAvailableVoicesHook {
            epochSource.bumpEpoch()
        }

        let service = SpeechOutputService(driver: driver)
        let outcome = await service.speak(
            TTSUtteranceRequest(rawReplyText: "開始前に中断される発話です。", localeIdentifier: "ja_JP"),
            abortToken: token
        )
        if case .stoppedImmediately = outcome {
            // Expected
        } else {
            XCTFail("Expected .stoppedImmediately when aborted before driver.startUtterance, got \(outcome)")
        }
        XCTAssertEqual(driver.startedUtterances().count, 0)
        let speaking = await service.isSpeaking()
        XCTAssertFalse(speaking)
        let lastCutoff = await service.lastCutoffLatencyNanoseconds()
        XCTAssertNil(lastCutoff)
        let record1 = await service.cutoffRecord(forPlaybackID: 1)
        XCTAssertNil(record1)
    }

    func testStaleGenerationAbortCallbackDoesNotStopNewerActiveUtterance() async {
        let kyoko = ResolvedLocalTTSVoice(
            identifier: "com.apple.voice.compact.ja-JP.Kyoko",
            name: "Kyoko",
            languageBCP47: "ja-JP"
        )
        let driver = MockAVSpeechSynthesizingDriver(
            voices: [kyoko],
            behavior: .deferredDidStart(reenterDelegateSynchronouslyOnStop: true)
        )
        let tickCounter = SimulatedTickCounter(stepNanoseconds: 1_000_000)
        let service = SpeechOutputService(driver: driver, clock: { tickCounter.nextTicks() })

        let epochSource1 = AbortEpochSource(initialEpoch: 1)
        let token1 = epochSource1.issueToken(isSessionActing: true)
        let task1 = Task {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "最初の発話です。", localeIdentifier: "ja_JP"),
                abortToken: token1
            )
        }
        for _ in 0..<200 where driver.startedUtterances().count < 1 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        driver.triggerDeferredDidStart()
        for _ in 0..<200 {
            if await service.activeConfirmedPlaybackID() != nil { break }
            try? await Task.sleep(for: .milliseconds(1))
        }

        let epochSource2 = AbortEpochSource(initialEpoch: 1)
        let token2 = epochSource2.issueToken(isSessionActing: true)
        let task2 = Task {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "新しい発話です。", localeIdentifier: "ja_JP"),
                abortToken: token2
            )
        }
        for _ in 0..<200 where driver.startedUtterances().count < 2 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        driver.triggerDeferredDidStart()
        var confirmedU2ID: UInt64?
        for _ in 0..<200 {
            if let pid = await service.activeConfirmedPlaybackID() {
                confirmedU2ID = pid
                break
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let u2ID = try! XCTUnwrap(confirmedU2ID)
        let outcome1 = await awaitOutcome(task1, timeout: .seconds(2))
        XCTAssertNotNil(outcome1, "Expected task1 to complete within timeout")

        let stopsBeforeStaleBump = driver.stopCallCount()
        epochSource1.bumpEpoch()

        XCTAssertEqual(driver.stopCallCount(), stopsBeforeStaleBump, "Stale generation abort callback must NOT stop newer utterance")
        let stillSpeakingU2 = await service.isSpeaking()
        XCTAssertTrue(stillSpeakingU2)
        let currentConfirmedID = await service.activeConfirmedPlaybackID()
        XCTAssertEqual(currentConfirmedID, u2ID)

        epochSource2.bumpEpoch()
        let outcome2 = await awaitOutcome(task2, timeout: .seconds(2))
        if case .some(.stoppedImmediately) = outcome2 {
            // Expected
        } else {
            XCTFail("Expected U2 to stop cleanly on token2 abort, got \(String(describing: outcome2))")
        }
        let speakingAfterU2Stop = await service.isSpeaking()
        XCTAssertFalse(speakingAfterU2Stop)
        let u2Record = await service.cutoffRecord(forPlaybackID: u2ID)
        XCTAssertEqual(u2Record?.playbackID, u2ID)
        XCTAssertEqual(u2Record?.didStartConfirmed, true)
    }

    func testDidStartConfirmationAndPlaybackIDBoundCutoffRecordsRejectIdleAndPreDidStartStops() async {
        let kyoko = ResolvedLocalTTSVoice(
            identifier: "com.apple.voice.compact.ja-JP.Kyoko",
            name: "Kyoko",
            languageBCP47: "ja-JP"
        )
        let driver = MockAVSpeechSynthesizingDriver(
            voices: [kyoko],
            behavior: .deferredDidStart(reenterDelegateSynchronouslyOnStop: true)
        )
        let tickCounter = SimulatedTickCounter(stepNanoseconds: 1_500_000)
        let service = SpeechOutputService(driver: driver, clock: { tickCounter.nextTicks() })

        // 1. Idle stop and pre-aborted speak() must NOT populate lastCutoffLatencyNanoseconds().
        _ = await service.stopSpeakingImmediately()
        let cutoffAfterIdle = await service.lastCutoffLatencyNanoseconds()
        XCTAssertNil(cutoffAfterIdle)

        _ = await service.speak(
            TTSUtteranceRequest(rawReplyText: "事前中断。", localeIdentifier: "ja_JP"),
            abortToken: .preAborted
        )
        let cutoffAfterPreAborted = await service.lastCutoffLatencyNanoseconds()
        XCTAssertNil(cutoffAfterPreAborted)

        // 2. Before didStart fires: isSpeaking() == false, activeConfirmedPlaybackID() == nil, stopping records no cutoff.
        let preDidStartTask = Task {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "まだ開始確認前の発話です。", localeIdentifier: "ja_JP"),
                abortToken: .never
            )
        }
        for _ in 0..<200 where driver.startedUtterances().count < 1 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        let speakingBeforeDidStart = await service.isSpeaking()
        let playbackIDBeforeDidStart = await service.activeConfirmedPlaybackID()
        XCTAssertFalse(speakingBeforeDidStart)
        XCTAssertNil(playbackIDBeforeDidStart)

        _ = await service.stopSpeakingImmediately()
        let preDidStartOutcome = await awaitOutcome(preDidStartTask, timeout: .seconds(2))
        XCTAssertNotNil(preDidStartOutcome, "Expected preDidStartTask to complete within timeout")
        let cutoffAfterPreDidStartStop = await service.lastCutoffLatencyNanoseconds()
        XCTAssertNil(cutoffAfterPreDidStartStop)
        let preDidStartRecord = await service.cutoffRecord(forPlaybackID: 1)
        XCTAssertNil(preDidStartRecord)

        // 3. After didStart fires: isSpeaking() == true, activeConfirmedPlaybackID() != nil, stop records exact playbackID-bound cutoff.
        let confirmedTask = Task {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "開始確認後の発話です。", localeIdentifier: "ja_JP"),
                abortToken: .never
            )
        }
        for _ in 0..<200 where driver.startedUtterances().count < 2 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        driver.triggerDeferredDidStart()

        var confirmedID: UInt64?
        for _ in 0..<200 {
            if let pid = await service.activeConfirmedPlaybackID() {
                confirmedID = pid
                break
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let boundID = try! XCTUnwrap(confirmedID)
        let speakingAfterDidStart = await service.isSpeaking()
        XCTAssertTrue(speakingAfterDidStart)

        let measuredCutoffNs = await service.stopSpeakingImmediately()
        let confirmedOutcome = await awaitOutcome(confirmedTask, timeout: .seconds(2))
        XCTAssertNotNil(confirmedOutcome, "Expected confirmedTask to complete within timeout")

        let record = await service.cutoffRecord(forPlaybackID: boundID)
        XCTAssertEqual(record?.playbackID, boundID)
        XCTAssertEqual(record?.didStartConfirmed, true)
        XCTAssertNotNil(record?.didStartAtTicks)
        XCTAssertEqual(record?.cutoffLatencyNanoseconds, measuredCutoffNs)
        XCTAssertGreaterThanOrEqual(record?.stopCompletedAtTicks ?? 0, record?.stopRequestedAtTicks ?? 1)
        let mismatched = await service.cutoffRecord(forPlaybackID: boundID + 999)
        XCTAssertNil(mismatched)
        let recordedLastCutoff = await service.lastCutoffLatencyNanoseconds()
        XCTAssertEqual(recordedLastCutoff, measuredCutoffNs)
    }

    func testThreeWayConcurrentSpeakRaceKeepsFinalStartedUtteranceActive() async {
        let kyoko = ResolvedLocalTTSVoice(
            identifier: "com.apple.voice.compact.ja-JP.Kyoko",
            name: "Kyoko",
            languageBCP47: "ja-JP"
        )
        let driver = MockAVSpeechSynthesizingDriver(
            voices: [kyoko],
            behavior: .holdUntilStopped(reenterDelegateSynchronouslyOnStop: true)
        )
        let tickCounter = SimulatedTickCounter(stepNanoseconds: 1_000_000)
        let service = SpeechOutputService(driver: driver, clock: { tickCounter.nextTicks() })

        // 1. Deterministic A/B/C race: B pauses inside driver.stopImmediately() while stopping A, and C races behind B.
        let taskA = Task.detached {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "Utterance A", localeIdentifier: "en_US"),
                abortToken: .never
            )
        }
        for _ in 0..<200 where driver.startedUtterances().count < 1 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        let idA = await service.activeConfirmedPlaybackID()
        XCTAssertEqual(idA, 1)

        let bEnteredStop = SyncSignal()
        let releaseBStop = DispatchSemaphore(value: 0)
        defer { releaseBStop.signal() }
        driver.setOnStopImmediatelyHook {
            bEnteredStop.signal()
            _ = releaseBStop.wait(timeout: .now() + .seconds(2))
        }

        let taskB = Task.detached {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "Utterance B", localeIdentifier: "en_US"),
                abortToken: .never
            )
        }
        let bArrived = await bEnteredStop.wait(timeout: .seconds(2))
        XCTAssertTrue(bArrived, "Utterance B must pause inside stopImmediately() before launching Utterance C")

        let cEnteredVoices = SyncSignal()
        driver.setOnAvailableVoicesHook {
            cEnteredVoices.signal()
        }
        let taskC = Task.detached {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "Utterance C", localeIdentifier: "en_US"),
                abortToken: .never
            )
        }
        let cArrived = await cEnteredVoices.wait(timeout: .seconds(2))
        XCTAssertTrue(cArrived, "Utterance C must enter availableVoices() before Utterance B is released")
        releaseBStop.signal()

        let outcomeA = await awaitOutcome(taskA)
        let outcomeB = await awaitOutcome(taskB)
        for _ in 0..<200 where driver.startedUtterances().count < 3 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        if case .some(.stoppedImmediately) = outcomeA {
            // Expected
        } else {
            XCTFail("Expected Utterance A to be stopped immediately, got \(String(describing: outcomeA))")
        }
        if case .some(.stoppedImmediately) = outcomeB {
            // Expected
        } else {
            XCTFail("Expected Utterance B to be stopped immediately, got \(String(describing: outcomeB))")
        }
        XCTAssertEqual(driver.startedUtterances().map(\.text), ["Utterance A", "Utterance B", "Utterance C"])
        XCTAssertTrue(driver.isCurrentlySpeaking(), "Final started utterance C must remain active in driver")
        let speakingC = await service.isSpeaking()
        XCTAssertTrue(speakingC, "Final started utterance C must remain active in SpeechOutputService")
        let confirmedC = await service.activeConfirmedPlaybackID()
        XCTAssertEqual(confirmedC, 3)

        _ = await service.stopSpeakingImmediately()
        let outcomeC = await awaitOutcome(taskC)
        if case .some(.stoppedImmediately) = outcomeC {
            // Expected
        } else {
            XCTFail("Expected Utterance C to stop on cleanup, got \(String(describing: outcomeC))")
        }

        // 2. Randomized 3-way concurrent burst: 2 stop immediately and the final started utterance stays active.
        for round in 1...5 {
            let baseCount = driver.startedUtterances().count
            let t1 = Task.detached {
                await service.speak(
                    TTSUtteranceRequest(rawReplyText: "Burst \(round) A", localeIdentifier: "en_US"),
                    abortToken: .never
                )
            }
            let t2 = Task.detached {
                await service.speak(
                    TTSUtteranceRequest(rawReplyText: "Burst \(round) B", localeIdentifier: "en_US"),
                    abortToken: .never
                )
            }
            let t3 = Task.detached {
                await service.speak(
                    TTSUtteranceRequest(rawReplyText: "Burst \(round) C", localeIdentifier: "en_US"),
                    abortToken: .never
                )
            }
            for _ in 0..<200 where driver.startedUtterances().count < baseCount + 3 {
                try? await Task.sleep(for: .milliseconds(1))
            }
            XCTAssertEqual(driver.startedUtterances().count, baseCount + 3)
            XCTAssertTrue(driver.isCurrentlySpeaking(), "Round \(round): final started utterance must remain active")
            let roundActive = await service.isSpeaking()
            XCTAssertTrue(roundActive, "Round \(round): service must still report speaking")
            _ = await service.stopSpeakingImmediately()
            for outcome in [await awaitOutcome(t1), await awaitOutcome(t2), await awaitOutcome(t3)] {
                if case .some(.stoppedImmediately) = outcome {
                    continue
                }
                XCTFail("Round \(round): expected all burst tasks to finish .stoppedImmediately, got \(String(describing: outcome))")
            }
        }
    }

    func testExplicitStopDuringAvailableVoicesPreventsUtteranceStartAndExternalDriverCancelRecordsNoCutoff() async {
        let kyoko = ResolvedLocalTTSVoice(
            identifier: "com.apple.voice.compact.ja-JP.Kyoko",
            name: "Kyoko",
            languageBCP47: "ja-JP"
        )
        let driver = MockAVSpeechSynthesizingDriver(
            voices: [kyoko],
            behavior: .holdUntilStopped(reenterDelegateSynchronouslyOnStop: true)
        )
        let service = SpeechOutputService(driver: driver)

        let enteredVoices = SyncSignal()
        let releaseVoices = DispatchSemaphore(value: 0)
        defer { releaseVoices.signal() }
        driver.setOnAvailableVoicesHook {
            enteredVoices.signal()
            _ = releaseVoices.wait(timeout: .now() + .seconds(2))
        }

        let blockedSpeakTask = Task.detached {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "Stop while looking up voices.", localeIdentifier: "en_US"),
                abortToken: .never
            )
        }
        let entered = await enteredVoices.wait(timeout: .seconds(2))
        XCTAssertTrue(entered, "Speak task must pause inside availableVoices()")

        // Explicit stop arrives while speak() is suspended inside driver.availableVoices().
        _ = await service.stopSpeakingImmediately()
        releaseVoices.signal()

        let blockedOutcome = await awaitOutcome(blockedSpeakTask, timeout: .seconds(2))
        if case .some(.stoppedImmediately(_, let cutoffNs)) = blockedOutcome {
            XCTAssertEqual(cutoffNs, 0)
        } else {
            XCTFail("Expected .stoppedImmediately(_, 0) when stopped during availableVoices(), got \(String(describing: blockedOutcome))")
        }
        XCTAssertEqual(driver.startedUtterances().count, 0, "0 utterances may start after explicit stop during availableVoices()")
        let speakingAfterStop = await service.isSpeaking()
        XCTAssertFalse(speakingAfterStop)
        let cutoffAfterStop = await service.lastCutoffLatencyNanoseconds()
        XCTAssertNil(cutoffAfterStop)

        // Follow-up utterance starts normally; direct driver-originated didCancel records no cutoff metric.
        let followUpTask = Task.detached {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "Follow up utterance.", localeIdentifier: "en_US"),
                abortToken: .never
            )
        }
        for _ in 0..<200 where driver.startedUtterances().count < 1 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        let rawFollowUpID = await service.activeConfirmedPlaybackID()
        let followUpID = try! XCTUnwrap(rawFollowUpID)
        driver.simulateExternalDriverCancel()

        let followUpOutcome = await awaitOutcome(followUpTask, timeout: .seconds(2))
        if case .some(.stoppedImmediately(_, let cancelCutoffNs)) = followUpOutcome {
            XCTAssertEqual(cancelCutoffNs, 0)
        } else {
            XCTFail("Expected .stoppedImmediately on external driver cancel, got \(String(describing: followUpOutcome))")
        }
        let speakingAfterCancel = await service.isSpeaking()
        XCTAssertFalse(speakingAfterCancel)
        let externalCancelCutoff = await service.lastCutoffLatencyNanoseconds()
        XCTAssertNil(externalCancelCutoff, "External driver didCancel without trigger timestamp must not update lastCutoffLatencyNs")
        let externalCancelRecord = await service.cutoffRecord(forPlaybackID: followUpID)
        XCTAssertNil(externalCancelRecord, "External driver didCancel without trigger timestamp must not record TTSPlaybackCutoffRecord")
    }

    func testStopAfterNaturalDriverCompletionRecordsNoCutoffOrLatency() async {
        let kyoko = ResolvedLocalTTSVoice(
            identifier: "com.apple.voice.compact.ja-JP.Kyoko",
            name: "Kyoko",
            languageBCP47: "ja-JP"
        )
        let driver = MockAVSpeechSynthesizingDriver(
            voices: [kyoko],
            behavior: .holdUntilStopped(reenterDelegateSynchronouslyOnStop: true)
        )
        let tickCounter = SimulatedTickCounter(stepNanoseconds: 1_500_000)
        let service = SpeechOutputService(driver: driver, clock: { tickCounter.nextTicks() })

        // 1. Direct stopSpeakingImmediately() after natural completion (driver.stopImmediately() returns false).
        let task1 = Task.detached {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "Naturally completed utterance one.", localeIdentifier: "en_US"),
                abortToken: .never
            )
        }
        for _ in 0..<200 where driver.startedUtterances().count < 1 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        let id1 = await service.activeConfirmedPlaybackID()
        XCTAssertEqual(id1, 1)

        driver.simulateNaturalCompletionWithoutDeliveringDelegate()
        _ = await service.stopSpeakingImmediately()
        let task1Outcome = await awaitOutcome(task1, timeout: .seconds(2))
        XCTAssertNotNil(task1Outcome, "Expected task1 to complete within timeout")

        let cutoffRecord1 = await service.cutoffRecord(forPlaybackID: 1)
        let lastCutoff1 = await service.lastCutoffLatencyNanoseconds()
        XCTAssertNil(cutoffRecord1, "Cutoff record must not be recorded when driver.stopImmediately() returns false")
        XCTAssertNil(lastCutoff1, "lastCutoffLatencyNanoseconds() must stay nil when driver.stopImmediately() returns false")

        // 2. Prior-utterance stop inside speak() after natural completion (driver.stopImmediately() returns false).
        let task2 = Task.detached {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "Naturally completed utterance two.", localeIdentifier: "en_US"),
                abortToken: .never
            )
        }
        for _ in 0..<200 where driver.startedUtterances().count < 2 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        let id2 = await service.activeConfirmedPlaybackID()
        XCTAssertEqual(id2, 2)

        driver.simulateNaturalCompletionWithoutDeliveringDelegate()
        let task3 = Task.detached {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "Replacement utterance three.", localeIdentifier: "en_US"),
                abortToken: .never
            )
        }
        let task2Outcome = await awaitOutcome(task2, timeout: .seconds(2))
        XCTAssertNotNil(task2Outcome, "Expected task2 to complete within timeout")
        for _ in 0..<200 where driver.startedUtterances().count < 3 {
            try? await Task.sleep(for: .milliseconds(1))
        }

        let cutoffRecord2 = await service.cutoffRecord(forPlaybackID: 2)
        let lastCutoff2 = await service.lastCutoffLatencyNanoseconds()
        XCTAssertNil(cutoffRecord2, "Prior-stop cutoff record must not be recorded when driver.stopImmediately() returns false")
        XCTAssertNil(lastCutoff2, "lastCutoffLatencyNanoseconds() must stay nil when prior stop returns false")

        _ = await service.stopSpeakingImmediately()
        let task3Outcome = await awaitOutcome(task3, timeout: .seconds(2))
        XCTAssertNotNil(task3Outcome, "Expected task3 to complete within timeout")
    }

    func testSynchronousCompletionDuringDriverStartUtteranceResumesOutsideLifecycleQueue() async {
        let kyoko = ResolvedLocalTTSVoice(
            identifier: "com.apple.voice.compact.ja-JP.Kyoko",
            name: "Kyoko",
            languageBCP47: "ja-JP"
        )
        let driver = MockAVSpeechSynthesizingDriver(
            voices: [kyoko],
            behavior: .autoFinishImmediately
        )
        let service = SpeechOutputService(driver: driver)

        let finishOutcome = await service.speak(
            TTSUtteranceRequest(rawReplyText: "Sync finish utterance.", localeIdentifier: "en_US"),
            abortToken: .never
        )
        if case .completed(let text, _) = finishOutcome {
            XCTAssertEqual(text, "Sync finish utterance.")
        } else {
            XCTFail("Expected .completed for synchronous didFinish during startUtterance, got \(finishOutcome)")
        }
        let speakingAfterFinish = await service.isSpeaking()
        XCTAssertFalse(speakingAfterFinish)

        driver.setBehavior(.cancelSynchronouslyOnStart)
        let cancelOutcome = await service.speak(
            TTSUtteranceRequest(rawReplyText: "Sync cancel utterance.", localeIdentifier: "en_US"),
            abortToken: .never
        )
        if case .stoppedImmediately(let text, let cutoffNs) = cancelOutcome {
            XCTAssertEqual(text, "Sync cancel utterance.")
            XCTAssertEqual(cutoffNs, 0)
        } else {
            XCTFail("Expected .stoppedImmediately(_, 0) for synchronous didCancel during startUtterance, got \(cancelOutcome)")
        }
        let speakingAfterCancel = await service.isSpeaking()
        let cutoffAfterSyncCancel = await service.lastCutoffLatencyNanoseconds()
        XCTAssertFalse(speakingAfterCancel)
        XCTAssertNil(cutoffAfterSyncCancel)

        // Confirm lifecycleQueue and stateLock remain completely unblocked afterwards.
        _ = await service.stopSpeakingImmediately()
    }

    func testCancelledSpeakDuringAvailableVoicesDoesNotStopActiveUtteranceOrStartDriver() async throws {
        let kyoko = ResolvedLocalTTSVoice(
            identifier: "com.apple.voice.compact.ja-JP.Kyoko",
            name: "Kyoko",
            languageBCP47: "ja-JP"
        )
        let driver = MockAVSpeechSynthesizingDriver(
            voices: [kyoko],
            behavior: .holdUntilStopped(reenterDelegateSynchronouslyOnStop: true)
        )
        let service = SpeechOutputService(driver: driver)

        let aEnteredVoices = SyncSignal()
        let releaseAVoices = DispatchSemaphore(value: 0)
        defer { releaseAVoices.signal() }
        driver.setOnAvailableVoicesHook {
            aEnteredVoices.signal()
            _ = releaseAVoices.wait(timeout: .now() + .seconds(2))
        }

        // 1. Start Task A and pause it inside availableVoices().
        let taskA = Task.detached {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "Utterance A", localeIdentifier: "en_US"),
                abortToken: .never
            )
        }
        let aArrived = await aEnteredVoices.wait(timeout: .seconds(2))
        XCTAssertTrue(aArrived, "Utterance A must pause inside availableVoices()")

        // 2. Cancel Task A while paused inside availableVoices().
        taskA.cancel()

        // 3. Remove/bypass hook and start Task B with the same abortToken (.never) so stopEpoch/abortToken do not change.
        driver.setOnAvailableVoicesHook(nil)
        let taskB = Task.detached {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "Utterance B", localeIdentifier: "en_US"),
                abortToken: .never
            )
        }
        for _ in 0..<200 {
            if await service.activeConfirmedPlaybackID() != nil { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let rawIDB = await service.activeConfirmedPlaybackID()
        let idB = try XCTUnwrap(rawIDB)
        let speakingBeforeRelease = await service.isSpeaking()
        XCTAssertTrue(speakingBeforeRelease)

        // 4. Release Task A; it must return .stoppedImmediately without starting A or stopping B.
        releaseAVoices.signal()
        let outcomeA = await awaitOutcome(taskA, timeout: .seconds(2))
        if case .some(.stoppedImmediately(let text, let cutoffNs)) = outcomeA {
            XCTAssertEqual(text, "Utterance A")
            XCTAssertEqual(cutoffNs, 0)
        } else {
            XCTFail("Expected Utterance A to return .stoppedImmediately(\"Utterance A\", 0), got \(String(describing: outcomeA))")
        }
        let speakingAfterRelease = await service.isSpeaking()
        let confirmedAfterRelease = await service.activeConfirmedPlaybackID()
        XCTAssertTrue(speakingAfterRelease)
        XCTAssertEqual(confirmedAfterRelease, idB)
        XCTAssertTrue(driver.isCurrentlySpeaking())
        XCTAssertEqual(driver.startedUtterances().map(\.text), ["Utterance B"])
        XCTAssertEqual(driver.stopCallCount(), 0)

        // Stop B cleanly at the end.
        _ = await service.stopSpeakingImmediately()
        let outcomeB = await awaitOutcome(taskB, timeout: .seconds(2))
        if case .some(.stoppedImmediately) = outcomeB {
            // Expected
        } else {
            XCTFail("Expected Utterance B to stop cleanly, got \(String(describing: outcomeB))")
        }
        let speakingAfterStopB = await service.isSpeaking()
        XCTAssertFalse(speakingAfterStopB)

        // Verify post-start onCancel performs a generation-matched stop.
        let taskC = Task.detached {
            await service.speak(
                TTSUtteranceRequest(rawReplyText: "Utterance C", localeIdentifier: "en_US"),
                abortToken: .never
            )
        }
        for _ in 0..<200 {
            if await service.activeConfirmedPlaybackID() != nil { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let rawIDC = await service.activeConfirmedPlaybackID()
        let idC = try XCTUnwrap(rawIDC)
        XCTAssertNotEqual(idC, idB)

        taskC.cancel()
        let outcomeC = await awaitOutcome(taskC, timeout: .seconds(2))
        if case .some(.stoppedImmediately) = outcomeC {
            // Expected
        } else {
            XCTFail("Expected Utterance C to stop on Task cancellation, got \(String(describing: outcomeC))")
        }
        let speakingAfterCancelC = await service.isSpeaking()
        XCTAssertFalse(speakingAfterCancelC)
    }

    func testR33A4TargetedUtteranceIDStopProtectsNewerUtteranceAndPreStartCancelsWithoutBumpingStopEpoch() async throws {
        let kyoko = ResolvedLocalTTSVoice(
            identifier: "com.apple.voice.compact.ja-JP.Kyoko",
            name: "Kyoko",
            languageBCP47: "ja-JP"
        )
        let driver = MockAVSpeechSynthesizingDriver(
            voices: [kyoko],
            behavior: .holdUntilStopped(reenterDelegateSynchronouslyOnStop: true)
        )
        let service = SpeechOutputService(driver: driver)

        let idA = UUID()
        let idB = UUID()
        let idC = UUID()
        let idD = UUID()

        let taskB = Task.detached {
            await service.speak(
                TTSUtteranceRequest(utteranceID: idB, rawReplyText: "Utterance B", localeIdentifier: "en_US"),
                abortToken: .never
            )
        }
        for _ in 0..<200 {
            if await service.activeConfirmedPlaybackID() != nil { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let speakingBeforeStale = await service.isSpeaking()
        XCTAssertTrue(speakingBeforeStale)
        let idBConfirmed = await service.activeConfirmedPlaybackID()
        XCTAssertNotNil(idBConfirmed)

        // 1. Stale utterance ID A must NOT stop active utterance B.
        let staleCutoff = await service.stopSpeakingImmediately(matchingUtteranceID: idA)
        XCTAssertEqual(staleCutoff, 0)
        XCTAssertEqual(driver.stopCallCount(), 0)
        let stillSpeakingAfterStale = await service.isSpeaking()
        let confirmedAfterStale = await service.activeConfirmedPlaybackID()
        XCTAssertTrue(stillSpeakingAfterStale)
        XCTAssertEqual(confirmedAfterStale, idBConfirmed)

        // 2. Pre-start targeted stop for utterance C paused in availableVoices() cancels C WITHOUT bumping stopEpoch or stopping B or D.
        let cEnteredVoices = SyncSignal()
        let releaseCVoices = DispatchSemaphore(value: 0)
        defer { releaseCVoices.signal() }
        driver.setOnAvailableVoicesHook {
            cEnteredVoices.signal()
            _ = releaseCVoices.wait(timeout: .now() + .seconds(2))
        }
        let taskC = Task.detached {
            await service.speak(
                TTSUtteranceRequest(utteranceID: idC, rawReplyText: "Utterance C", localeIdentifier: "en_US"),
                abortToken: .never
            )
        }
        let cArrived = await cEnteredVoices.wait(timeout: .seconds(2))
        XCTAssertTrue(cArrived)

        let dEnteredVoices = SyncSignal()
        let releaseDVoices = DispatchSemaphore(value: 0)
        defer { releaseDVoices.signal() }
        driver.setOnAvailableVoicesHook {
            dEnteredVoices.signal()
            _ = releaseDVoices.wait(timeout: .now() + .seconds(2))
        }
        let taskD = Task.detached {
            await service.speak(
                TTSUtteranceRequest(utteranceID: idD, rawReplyText: "Utterance D", localeIdentifier: "en_US"),
                abortToken: .never
            )
        }
        let dArrived = await dEnteredVoices.wait(timeout: .seconds(2))
        XCTAssertTrue(dArrived)

        let preStartCCutoff = await service.stopSpeakingImmediately(matchingUtteranceID: idC)
        XCTAssertEqual(preStartCCutoff, 0)
        XCTAssertEqual(driver.stopCallCount(), 0)
        let stillSpeakingAfterPreStartC = await service.isSpeaking()
        XCTAssertTrue(stillSpeakingAfterPreStartC)

        releaseCVoices.signal()
        let outcomeC = await awaitOutcome(taskC, timeout: .seconds(2))
        if case .some(.stoppedImmediately(let text, let cutoffNs)) = outcomeC {
            XCTAssertEqual(text, "Utterance C")
            XCTAssertEqual(cutoffNs, 0)
        } else {
            XCTFail("Expected Utterance C to be stopped before start, got \(String(describing: outcomeC))")
        }
        XCTAssertEqual(driver.startedUtterances().map(\.text), ["Utterance B"])
        XCTAssertEqual(driver.stopCallCount(), 0)
        let stillSpeakingAfterCExit = await service.isSpeaking()
        XCTAssertTrue(stillSpeakingAfterCExit)

        // 3. Matching utterance ID B stops B cleanly WITHOUT bumping stopEpoch so pre-start utterance D still starts and speaks.
        _ = await service.stopSpeakingImmediately(matchingUtteranceID: idB)
        let outcomeB = await awaitOutcome(taskB, timeout: .seconds(2))
        if case .some(.stoppedImmediately) = outcomeB {
            // Expected
        } else {
            XCTFail("Expected Utterance B to stop cleanly on matching utterance ID, got \(String(describing: outcomeB))")
        }
        XCTAssertEqual(driver.stopCallCount(), 1)
        let speakingAfterStopB = await service.isSpeaking()
        XCTAssertFalse(speakingAfterStopB)

        releaseDVoices.signal()
        for _ in 0..<200 {
            if await service.activeConfirmedPlaybackID() != nil { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let dConfirmed = await service.activeConfirmedPlaybackID()
        XCTAssertNotNil(dConfirmed)
        let dSpeaking = await service.isSpeaking()
        XCTAssertTrue(dSpeaking)
        XCTAssertEqual(driver.startedUtterances().map(\.text), ["Utterance B", "Utterance D"])
        XCTAssertEqual(driver.stopCallCount(), 1)

        // 4. Matching utterance ID D stops D cleanly.
        _ = await service.stopSpeakingImmediately(matchingUtteranceID: idD)
        let outcomeD = await awaitOutcome(taskD, timeout: .seconds(2))
        if case .some(.stoppedImmediately) = outcomeD {
            // Expected
        } else {
            XCTFail("Expected Utterance D to stop cleanly on matching utterance ID, got \(String(describing: outcomeD))")
        }
        XCTAssertEqual(driver.stopCallCount(), 2)
        let speakingAfterStopD = await service.isSpeaking()
        XCTAssertFalse(speakingAfterStopD)
    }
}
