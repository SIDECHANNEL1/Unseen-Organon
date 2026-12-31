import AVFAudio
import Foundation
import SkydiveCore
import os

// MARK: - Local TTS Voice Descriptor & Offline-Testable Driver Seam

public struct ResolvedLocalTTSVoice: Sendable, Equatable {
    public var identifier: String
    public var name: String
    public var languageBCP47: String

    public init(identifier: String, name: String, languageBCP47: String) {
        self.identifier = identifier
        self.name = name
        self.languageBCP47 = languageBCP47
    }
}

/// Offline-testable driver seam wrapping `AVSpeechSynthesizer` (`0` cloud endpoints, `100%` local macOS synthesis).
/// Production `LiveAVSpeechSynthesizerDriver` updates state under its `OSAllocatedUnfairLock` and releases the lock
/// BEFORE invoking `AVSpeechSynthesizer.stopSpeaking(at: .immediate)` or `speak(_:)` so synchronous delegate callbacks
/// can never self-deadlock on a non-recursive lock.
public protocol AVSpeechSynthesizingDriver: Sendable {
    func availableVoices() -> [ResolvedLocalTTSVoice]
    func isCurrentlySpeaking() -> Bool
    func startUtterance(
        text: String,
        voiceIdentifier: String?,
        languageBCP47: String,
        rate: Float,
        onDidStart: @escaping @Sendable () -> Void,
        onFinishedOrCancelled: @escaping @Sendable (_ didCancel: Bool) -> Void
    ) throws
    /// Stops active speech immediately (`AVSpeechSynthesizer.stopSpeaking(at: .immediate)`) and returns `true` iff an active utterance was stopped.
    @discardableResult
    func stopImmediately() -> Bool
}

// MARK: - Production On-Device AVSpeechSynthesizer Driver (Advisory #4 Lock-Release Discipline)

private struct LiveSynthesizerDriverState {
    var synthesizer: AVSpeechSynthesizer
    var activeUtteranceObjectID: ObjectIdentifier?
    var hasPendingOrActiveUtterance: Bool = false
    var didStartConfirmed: Bool = false
    var onDidStart: (@Sendable () -> Void)?
    var onFinishedOrCancelled: (@Sendable (Bool) -> Void)?
}

private final class SynthesizerDelegateProxy: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    weak var owner: LiveAVSpeechSynthesizerDriver?

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        owner?.handleDelegateDidStart(utteranceID: ObjectIdentifier(utterance))
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        owner?.handleDelegateDidTerminate(utteranceID: ObjectIdentifier(utterance), didCancel: false)
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        owner?.handleDelegateDidTerminate(utteranceID: ObjectIdentifier(utterance), didCancel: true)
    }
}

public final class LiveAVSpeechSynthesizerDriver: AVSpeechSynthesizingDriver, @unchecked Sendable {
    private let driverQueue = DispatchQueue(label: "app.skydive.audio.tts.driver", qos: .userInteractive)
    private let lock: OSAllocatedUnfairLock<LiveSynthesizerDriverState>
    private let delegateProxy: SynthesizerDelegateProxy

    public init() {
        let proxy = SynthesizerDelegateProxy()
        let synth = AVSpeechSynthesizer()
        synth.delegate = proxy
        self.delegateProxy = proxy
        self.lock = OSAllocatedUnfairLock(uncheckedState: LiveSynthesizerDriverState(synthesizer: synth))
        proxy.owner = self
    }

    public func availableVoices() -> [ResolvedLocalTTSVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { !$0.voiceTraits.contains(.isNoveltyVoice) }
            .map { ResolvedLocalTTSVoice(identifier: $0.identifier, name: $0.name, languageBCP47: $0.language) }
    }

    public func isCurrentlySpeaking() -> Bool {
        lock.withLockUnchecked { $0.didStartConfirmed }
    }

    public func startUtterance(
        text: String,
        voiceIdentifier: String?,
        languageBCP47: String,
        rate: Float,
        onDidStart: @escaping @Sendable () -> Void,
        onFinishedOrCancelled: @escaping @Sendable (_ didCancel: Bool) -> Void
    ) throws {
        let resolvedVoice: AVSpeechSynthesisVoice?
        if let voiceIdentifier, !voiceIdentifier.isEmpty,
           let byID = AVSpeechSynthesisVoice(identifier: voiceIdentifier),
           !byID.voiceTraits.contains(.isNoveltyVoice) {
            resolvedVoice = byID
        } else if let byLanguage = AVSpeechSynthesisVoice(language: languageBCP47),
                  !byLanguage.voiceTraits.contains(.isNoveltyVoice) {
            resolvedVoice = byLanguage
        } else {
            resolvedVoice = AVSpeechSynthesisVoice.speechVoices().first { voice in
                !voice.voiceTraits.contains(.isNoveltyVoice)
                    && !SpeechOutputService.isNoveltyVoiceNameOrIdentifier(name: voice.name, identifier: voice.identifier)
            }
        }
        guard let voice = resolvedVoice else {
            throw SpeechInputFailure.engineFailure("No local non-novelty AVSpeechSynthesisVoice available.")
        }

        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, rate))
        utterance.preUtteranceDelay = 0.0
        utterance.postUtteranceDelay = 0.0
        let utteranceID = ObjectIdentifier(utterance)

        // Serialize speak/stop on driverQueue; always release lock BEFORE calling AVSpeechSynthesizer.
        let priorFinishCallback: (@Sendable (Bool) -> Void)? = driverQueue.sync {
            let (synthesizer, hadPriorActive, priorFinish) = lock.withLockUnchecked {
                state -> (AVSpeechSynthesizer, Bool, (@Sendable (Bool) -> Void)?) in
                let priorActive = state.hasPendingOrActiveUtterance
                let drained = state.onFinishedOrCancelled
                state.activeUtteranceObjectID = utteranceID
                state.hasPendingOrActiveUtterance = true
                state.didStartConfirmed = false
                state.onDidStart = onDidStart
                state.onFinishedOrCancelled = onFinishedOrCancelled
                return (state.synthesizer, priorActive, drained)
            }

            if hadPriorActive {
                _ = synthesizer.stopSpeaking(at: .immediate)
            }
            synthesizer.speak(utterance)
            return priorFinish
        }

        priorFinishCallback?(true)
    }

    @discardableResult
    public func stopImmediately() -> Bool {
        // CRITICAL (AUDIT_M3_PLAN Advisory #4): Serialize start/stop on driverQueue, drain state under lock, release lock,
        // THEN call `stopSpeaking(at: .immediate)` so synchronous `AVSpeechSynthesizerDelegate` callbacks (which only touch `lock`)
        // can never self-deadlock on either `lock` or `driverQueue`.
        let (didStopSpeech, drainedFinishCallback): (Bool, (@Sendable (Bool) -> Void)?) = driverQueue.sync {
            let (synthesizer, wasPendingOrActive, finish) = lock.withLockUnchecked {
                state -> (AVSpeechSynthesizer, Bool, (@Sendable (Bool) -> Void)?) in
                let active = state.hasPendingOrActiveUtterance
                let drained = state.onFinishedOrCancelled
                state.hasPendingOrActiveUtterance = false
                state.didStartConfirmed = false
                state.activeUtteranceObjectID = nil
                state.onDidStart = nil
                state.onFinishedOrCancelled = nil
                return (state.synthesizer, active, drained)
            }

            let stoppedSpeech = wasPendingOrActive ? synthesizer.stopSpeaking(at: .immediate) : false
            return (stoppedSpeech, finish)
        }

        drainedFinishCallback?(true)
        return didStopSpeech
    }

    fileprivate func handleDelegateDidStart(utteranceID: ObjectIdentifier) {
        let startCallback: (@Sendable () -> Void)? = lock.withLockUnchecked { state in
            guard state.activeUtteranceObjectID == utteranceID else { return nil }
            state.didStartConfirmed = true
            let cb = state.onDidStart
            state.onDidStart = nil
            return cb
        }
        startCallback?()
    }

    fileprivate func handleDelegateDidTerminate(utteranceID: ObjectIdentifier, didCancel: Bool) {
        let finishCallback: (@Sendable (Bool) -> Void)? = lock.withLockUnchecked { state in
            guard state.activeUtteranceObjectID == utteranceID else { return nil }
            state.hasPendingOrActiveUtterance = false
            state.didStartConfirmed = false
            state.activeUtteranceObjectID = nil
            state.onDidStart = nil
            let cb = state.onFinishedOrCancelled
            state.onFinishedOrCancelled = nil
            return cb
        }
        finishCallback?(didCancel)
    }
}

// MARK: - Terse Spoken Reply Formatter (<= 2 Sentences, <= 25 EN Words / <= 90 CJK Chars)

public enum SpeechOutputTextFormatter: Sendable {
    public static let maxEnglishWords: Int = TTSUtteranceRequest.maxEnglishWords       // 25 words (DESIGN.md §4.5)
    public static let maxCJKCharacters: Int = TTSUtteranceRequest.maxCJKCharacters     // 90 chars ([M3 Plan Operationalization])

    /// Applies `<= 2`-sentence clamping (`[M3 Plan Operationalization]`), strips markdown formatting noise (`#`, `` ` ``, `*`),
    /// and clamps spoken length to `<= 25` whitespace-delimited words (`DESIGN.md` §4.5; `<= 90` CJK characters for Japanese).
    public static func formatTerseSpokenReply(_ rawText: String, localeIdentifier: String) -> String {
        let collapsed = stripMarkdownNoise(from: rawText)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return "" }

        var clamped = clampSentences(in: collapsed, maxSentences: 2)
        let wordSlices = clamped.split(whereSeparator: \.isWhitespace)
        if wordSlices.count > maxEnglishWords {
            clamped = trimTrailingDanglingClausePunctuation(wordSlices.prefix(maxEnglishWords).joined(separator: " "))
        }

        let isJapaneseLocale = localeIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("ja")
        let cjkCount = countCJKScalars(in: clamped)
        if (isJapaneseLocale && clamped.count > maxCJKCharacters) || cjkCount > maxCJKCharacters {
            clamped = clampToCJKAndCharacterBudget(
                clamped,
                maxTotalCharactersForJapanese: isJapaneseLocale ? maxCJKCharacters : Int.max,
                maxCJKScalars: maxCJKCharacters
            )
            clamped = trimTrailingDanglingClausePunctuation(clamped)
        }
        return clamped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripMarkdownNoise(from text: String) -> String {
        var out = String()
        out.reserveCapacity(text.count)
        for ch in text where ch != "#" && ch != "`" && ch != "*" { out.append(ch) }
        return out
    }

    private static func clampSentences(in collapsed: String, maxSentences: Int) -> String {
        let limit = max(1, maxSentences)
        let characters = Array(collapsed)
        var sentenceCount = 0
        var index = 0

        while index < characters.count {
            let ch = characters[index]
            if ch == "。" || ch == "！" || ch == "？" {
                var endIndex = index
                while endIndex + 1 < characters.count && isClosingQuoteOrBracket(characters[endIndex + 1]) {
                    endIndex += 1
                }
                sentenceCount += 1
                if sentenceCount >= limit {
                    return String(characters[0...endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                index = endIndex + 1
                continue
            }
            if ch == "." || ch == "!" || ch == "?" {
                var endIndex = index
                while endIndex + 1 < characters.count
                    && (characters[endIndex + 1] == "." || characters[endIndex + 1] == "!" || characters[endIndex + 1] == "?") {
                    endIndex += 1
                }
                var afterQuotes = endIndex
                while afterQuotes + 1 < characters.count && isClosingQuoteOrBracket(characters[afterQuotes + 1]) {
                    afterQuotes += 1
                }
                let isAtEnd = (afterQuotes + 1 >= characters.count)
                if isAtEnd || characters[afterQuotes + 1].isWhitespace {
                    sentenceCount += 1
                    if sentenceCount >= limit {
                        return String(characters[0...afterQuotes]).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    index = afterQuotes + 1
                    continue
                }
            }
            index += 1
        }
        return collapsed
    }

    private static func isClosingQuoteOrBracket(_ ch: Character) -> Bool {
        switch ch {
        case "\"", "'", "”", "’", "」", "』", ")", "）", "]": return true
        default: return false
        }
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (0x3000...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v)
            || (0xFF00...0xFFEF).contains(v) || (0xAC00...0xD7AF).contains(v)
    }

    private static func countCJKScalars(in text: String) -> Int {
        text.unicodeScalars.reduce(0) { $0 + (isCJKScalar($1) ? 1 : 0) }
    }

    private static func clampToCJKAndCharacterBudget(
        _ text: String,
        maxTotalCharactersForJapanese: Int,
        maxCJKScalars: Int
    ) -> String {
        var out = String()
        out.reserveCapacity(min(text.count, maxCJKScalars))
        var charCount = 0
        var cjkCount = 0
        for ch in text {
            let chCJK = ch.unicodeScalars.reduce(0) { $0 + (isCJKScalar($1) ? 1 : 0) }
            if charCount + 1 > maxTotalCharactersForJapanese || cjkCount + chCJK > maxCJKScalars { break }
            out.append(ch)
            charCount += 1
            cjkCount += chCJK
        }
        return out
    }

    private static func trimTrailingDanglingClausePunctuation(_ text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = trimmed.last, last == "," || last == ";" || last == ":" || last == "、" || last == "・" {
            trimmed.removeLast()
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }
}

// MARK: - SpeechOutputService (< 30 ms Barge-In & Lock-Released AbortToken Hook)

private struct ActiveUtteranceContext: Sendable {
    let generation: UInt64
    let utteranceID: UUID
    let spokenText: String
    let startedAtTicks: UInt64
    let continuation: CheckedContinuation<TTSPlaybackOutcome, Never>
    var isDriverStartIssued: Bool = false
    var didStartConfirmed: Bool = false
    var didStartAtTicks: UInt64? = nil
}

private struct SpeechOutputServiceState: Sendable {
    static let maxRetainedCutoffRecords = 64
    static let maxRetainedCancelledUtteranceIDs = 64

    var configuredVoiceIdentifier: String?
    var configuredNormalizedRate: Float = 0.5
    var isMuted: Bool = false
    var nextGeneration: UInt64 = 0
    var stopEpoch: UInt64 = 0
    var activeUtterance: ActiveUtteranceContext?
    var startingGeneration: UInt64?
    var deferredSyncCompletion: (context: ActiveUtteranceContext, didCancel: Bool, finishedTicks: UInt64)?
    var lastCutoffLatencyNs: UInt64?
    var cutoffRecordsByPlaybackID: [UInt64: TTSPlaybackCutoffRecord] = [:]
    var cutoffRecordOrder: [UInt64] = []
    var cancelledUtteranceIDs: Set<UUID> = []
    var cancelledUtteranceIDOrder: [UUID] = []

    mutating func recordTargetedCancellation(for utteranceID: UUID) {
        if cancelledUtteranceIDs.insert(utteranceID).inserted {
            cancelledUtteranceIDOrder.append(utteranceID)
            while cancelledUtteranceIDOrder.count > Self.maxRetainedCancelledUtteranceIDs {
                let evicted = cancelledUtteranceIDOrder.removeFirst()
                cancelledUtteranceIDs.remove(evicted)
            }
        }
    }

    mutating func recordConfirmedCutoff(_ record: TTSPlaybackCutoffRecord) {
        guard record.didStartConfirmed else { return }
        lastCutoffLatencyNs = record.cutoffLatencyNanoseconds
        if cutoffRecordsByPlaybackID[record.playbackID] == nil {
            cutoffRecordOrder.append(record.playbackID)
        }
        cutoffRecordsByPlaybackID[record.playbackID] = record
        while cutoffRecordOrder.count > Self.maxRetainedCutoffRecords {
            let evicted = cutoffRecordOrder.removeFirst()
            cutoffRecordsByPlaybackID.removeValue(forKey: evicted)
        }
    }
}

private struct SpeakCancellationState: Sendable {
    var isCancelled: Bool
    var startedGeneration: UInt64?
}

public final class SpeechOutputService: SpeechOutputControlling, Sendable {
    /// Strict DESIGN.md §4.5 barge-in cutoff ceiling: `cutoffLatencyNanoseconds < 30_000_000` (`< 30.0 ms`).
    public static let hardCutoffBudgetNanoseconds: UInt64 = TTSUtteranceRequest.maxBargeInCutoffNanoseconds
    public static let preferredJapaneseVoiceOrder: [String] = ["com.apple.voice.compact.ja-JP.Kyoko", "Kyoko", "Otoya"]
    public static let preferredEnglishVoiceOrder: [String] = ["com.apple.voice.compact.en-US.Samantha", "Samantha", "Alex"]
    public static let excludedNoveltyVoiceBaseNames: Set<String> = [
        "albert", "bad news", "bahh", "bells", "boing", "bubbles", "cellos",
        "eddy", "flo", "fred", "good news", "grandma", "grandpa", "jester",
        "junior", "kathy", "organ", "ralph", "reed", "rocko", "sandy",
        "shelley", "superstar", "trinoids", "whisper", "wobble", "zarvox"
    ]

    private let lifecycleQueue = DispatchQueue(label: "app.skydive.audio.tts.lifecycle", qos: .userInteractive)
    private let driver: any AVSpeechSynthesizingDriver
    private let clock: @Sendable () -> UInt64
    private let stateLock = OSAllocatedUnfairLock(initialState: SpeechOutputServiceState())

    public init(
        driver: (any AVSpeechSynthesizingDriver)? = nil,
        clock: @escaping @Sendable () -> UInt64 = { MonotonicTime.nowTicks() }
    ) {
        self.driver = driver ?? LiveAVSpeechSynthesizerDriver()
        self.clock = clock
    }

    public func isSpeaking() async -> Bool {
        stateLock.withLock { $0.activeUtterance?.didStartConfirmed == true }
    }

    public func activeConfirmedPlaybackID() async -> UInt64? {
        stateLock.withLock { state in
            guard let active = state.activeUtterance, active.didStartConfirmed else { return nil }
            return active.generation
        }
    }

    public func cutoffRecord(forPlaybackID playbackID: UInt64) async -> TTSPlaybackCutoffRecord? {
        stateLock.withLock { $0.cutoffRecordsByPlaybackID[playbackID] }
    }

    public func configurePreferences(voiceIdentifier: String?, normalizedRate: Float, isMuted: Bool) async {
        let clampedRate = Self.clampNormalizedRate(normalizedRate)
        let trimmedVoice = voiceIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedVoice = (trimmedVoice?.isEmpty == false) ? trimmedVoice : nil

        stateLock.withLock { state in
            state.configuredVoiceIdentifier = normalizedVoice
            state.configuredNormalizedRate = clampedRate
            state.isMuted = isMuted
        }
        if isMuted {
            _ = stopSynchronouslyFromTrigger(atTicks: clock(), matchingGeneration: nil)
        }
    }

    @discardableResult
    public func speak(_ request: TTSUtteranceRequest, abortToken: AbortToken) async -> TTSPlaybackOutcome {
        let cancellationState = OSAllocatedUnfairLock(
            initialState: SpeakCancellationState(isCancelled: Task.isCancelled, startedGeneration: nil)
        )
        let isTaskCancelled: @Sendable () -> Bool = {
            Task.isCancelled || cancellationState.withLock { $0.isCancelled }
        }

        return await withTaskCancellationHandler {
            let (prefs, entryStopEpoch, isTargetedCancelled): ((voiceID: String?, rate: Float, isMuted: Bool), UInt64, Bool) = stateLock.withLock {
                (
                    ($0.configuredVoiceIdentifier, $0.configuredNormalizedRate, $0.isMuted),
                    $0.stopEpoch,
                    $0.cancelledUtteranceIDs.contains(request.utteranceID)
                )
            }
            guard !prefs.isMuted else { return .skippedEmptyOrMuted }

            let formattedText = SpeechOutputTextFormatter.formatTerseSpokenReply(
                request.rawReplyText,
                localeIdentifier: request.localeIdentifier
            )
            guard !formattedText.isEmpty else { return .skippedEmptyOrMuted }

            // Gate 1: check targeted cancellation and Task cancellation at entry before driver.availableVoices().
            if isTargetedCancelled || isTaskCancelled() {
                return .stoppedImmediately(spokenText: formattedText, cutoffLatencyNanoseconds: 0)
            }

            if abortToken.isAborted {
                let t0 = clock()
                let cutoffNs = MonotonicTime.elapsedNanoseconds(from: t0, to: clock())
                return .stoppedImmediately(spokenText: formattedText, cutoffLatencyNanoseconds: cutoffNs)
            }

            let targetBCP47 = Self.resolveBCP47Language(for: request.localeIdentifier)
            let availableVoices = driver.availableVoices()

            // Gate 2: check Task cancellation right after driver.availableVoices() returns.
            if isTaskCancelled() {
                return .stoppedImmediately(spokenText: formattedText, cutoffLatencyNanoseconds: 0)
            }

            let resolvedVoice = Self.resolveStandardLocalVoice(
                requestedVoiceIdentifier: request.voiceIdentifier ?? prefs.voiceID,
                localeIdentifier: request.localeIdentifier,
                availableVoices: availableVoices
            )
            guard availableVoices.contains(where: { !Self.isNoveltyVoice($0) }) else {
                return .failed("No local standard AVSpeechSynthesisVoice available for \(targetBCP47).")
            }

            let effectiveNormalizedRate = abs(request.normalizedRate - 0.5) > 0.0001
                ? Self.clampNormalizedRate(request.normalizedRate)
                : prefs.rate
            let avRate = Self.resolveAVSpeechRate(forNormalizedRate: effectiveNormalizedRate)

            enum StartGateOutcome: Sendable {
                case started(generation: UInt64)
                case alreadyDrained
                case skippedMuted
                case stoppedBeforeStart(UInt64)
                case failed(String)
            }

            let finalOutcome = await withCheckedContinuation { continuation in
                let (priorToResume, deferredCompletion, outcome): (
                    (context: ActiveUtteranceContext, cutoffNs: UInt64)?,
                    (context: ActiveUtteranceContext, didCancel: Bool, finishedTicks: UInt64)?,
                    StartGateOutcome
                ) = lifecycleQueue.sync {
                    // Gate 3: guard before draining or touching the driver so explicit stops/mutes/aborts/cancellations
                    //         during voice lookup cannot stop a newer utterance or start a stale one.
                    let preCheckOutcome: StartGateOutcome? = stateLock.withLock { state in
                        if state.isMuted {
                            return .skippedMuted
                        }
                        if state.stopEpoch != entryStopEpoch
                            || state.cancelledUtteranceIDs.contains(request.utteranceID)
                            || abortToken.isAborted
                            || isTaskCancelled() {
                            return .stoppedBeforeStart(0)
                        }
                        return nil
                    }
                    if let preCheckOutcome {
                        return (nil, nil, preCheckOutcome)
                    }

                    // 2. Drain and synchronously stop any prior utterance inside this single lifecycleQueue critical section.
                    let prior: ActiveUtteranceContext? = stateLock.withLock { state in
                        let drained = state.activeUtterance
                        state.activeUtterance = nil
                        return drained
                    }
                    var priorToResume: (context: ActiveUtteranceContext, cutoffNs: UInt64)?
                    if let prior {
                        let stopRequestedTicks = clock()
                        let driverDidStop = (prior.isDriverStartIssued || driver.isCurrentlySpeaking())
                            ? driver.stopImmediately()
                            : false
                        let stopCompletedTicks = clock()
                        let priorCutoffNs = MonotonicTime.elapsedNanoseconds(from: stopRequestedTicks, to: stopCompletedTicks)
                        if driverDidStop && prior.didStartConfirmed {
                            stateLock.withLock {
                                $0.recordConfirmedCutoff(
                                    TTSPlaybackCutoffRecord(
                                        playbackID: prior.generation,
                                        didStartConfirmed: true,
                                        didStartAtTicks: prior.didStartAtTicks,
                                        stopRequestedAtTicks: stopRequestedTicks,
                                        stopCompletedAtTicks: stopCompletedTicks,
                                        cutoffLatencyNanoseconds: priorCutoffNs
                                    )
                                )
                            }
                        }
                        priorToResume = (prior, priorCutoffNs)
                    }

                    // Gate 4: re-check stop/mute/abort/cancellation, allocate generation, register activeUtterance,
                    //         and invoke startUtterance atomically within the SAME lifecycleQueue.sync block.
                    let utteranceStartedTicks = clock()
                    enum RegistrationDecision {
                        case proceed(UInt64)
                        case skip(StartGateOutcome)
                    }
                    let registration: RegistrationDecision = stateLock.withLock { state in
                        if state.isMuted {
                            return .skip(.skippedMuted)
                        }
                        if state.stopEpoch != entryStopEpoch
                            || state.cancelledUtteranceIDs.contains(request.utteranceID)
                            || abortToken.isAborted
                            || isTaskCancelled() {
                            return .skip(.stoppedBeforeStart(0))
                        }
                        state.nextGeneration &+= 1
                        let gen = state.nextGeneration
                        state.startingGeneration = gen
                        state.deferredSyncCompletion = nil
                        state.activeUtterance = ActiveUtteranceContext(
                            generation: gen,
                            utteranceID: request.utteranceID,
                            spokenText: formattedText,
                            startedAtTicks: utteranceStartedTicks,
                            continuation: continuation,
                            isDriverStartIssued: true,
                            didStartConfirmed: false,
                            didStartAtTicks: nil
                        )
                        return .proceed(gen)
                    }

                    guard case .proceed(let gen) = registration else {
                        if case .skip(let skipOutcome) = registration {
                            return (priorToResume, nil, skipOutcome)
                        }
                        return (priorToResume, nil, .stoppedBeforeStart(0))
                    }

                    do {
                        try driver.startUtterance(
                            text: formattedText,
                            voiceIdentifier: resolvedVoice?.identifier,
                            languageBCP47: resolvedVoice?.languageBCP47 ?? targetBCP47,
                            rate: avRate,
                            onDidStart: { [weak self] in self?.handleDriverDidStart(generation: gen) },
                            onFinishedOrCancelled: { [weak self] didCancel in
                                self?.handleDriverDidFinishOrCancel(generation: gen, didCancel: didCancel)
                            }
                        )
                        let deferred: (context: ActiveUtteranceContext, didCancel: Bool, finishedTicks: UInt64)? = stateLock.withLock { state in
                            if state.startingGeneration == gen {
                                state.startingGeneration = nil
                            }
                            let stashed = state.deferredSyncCompletion
                            state.deferredSyncCompletion = nil
                            return stashed
                        }
                        if let deferred {
                            return (priorToResume, deferred, .alreadyDrained)
                        }
                        return (priorToResume, nil, .started(generation: gen))
                    } catch {
                        let (wasActive, deferred): (
                            Bool,
                            (context: ActiveUtteranceContext, didCancel: Bool, finishedTicks: UInt64)?
                        ) = stateLock.withLock { state in
                            if state.startingGeneration == gen {
                                state.startingGeneration = nil
                            }
                            let stashed = state.deferredSyncCompletion
                            state.deferredSyncCompletion = nil
                            guard state.activeUtterance?.generation == gen else {
                                return (false, stashed)
                            }
                            state.activeUtterance = nil
                            return (true, stashed)
                        }
                        if let deferred {
                            return (priorToResume, deferred, .alreadyDrained)
                        }
                        if wasActive {
                            let detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                            return (priorToResume, nil, .failed(detail.isEmpty ? String(describing: error) : detail))
                        }
                        return (priorToResume, nil, .alreadyDrained)
                    }
                }

                // Resume prior/deferred continuations and register abort/cancellation hooks strictly outside both stateLock and lifecycleQueue.
                if let priorToResume {
                    priorToResume.context.continuation.resume(
                        returning: .stoppedImmediately(
                            spokenText: priorToResume.context.spokenText,
                            cutoffLatencyNanoseconds: priorToResume.cutoffNs
                        )
                    )
                }
                if let deferredCompletion {
                    resumeCompletedOrCancelledContinuation(
                        context: deferredCompletion.context,
                        didCancel: deferredCompletion.didCancel,
                        finishedTicks: deferredCompletion.finishedTicks
                    )
                }

                switch outcome {
                case .started(let generation):
                    // Gate 5: record startedGeneration after lifecycleQueue exits; stop immediately if cancelled while starting.
                    let cancelledWhileStarting: Bool = cancellationState.withLock { state in
                        if state.isCancelled || Task.isCancelled {
                            state.isCancelled = true
                            return true
                        }
                        state.startedGeneration = generation
                        return false
                    }
                    if cancelledWhileStarting {
                        _ = self.stopSynchronouslyFromTrigger(atTicks: self.clock(), matchingGeneration: generation)
                    } else {
                        abortToken.onAbort { [weak self] in
                            guard let self else { return }
                            _ = self.stopSynchronouslyFromTrigger(atTicks: self.clock(), matchingGeneration: generation)
                        }
                    }
                case .alreadyDrained:
                    break
                case .skippedMuted:
                    continuation.resume(returning: .skippedEmptyOrMuted)
                case .stoppedBeforeStart(let cutoffNs):
                    continuation.resume(
                        returning: .stoppedImmediately(spokenText: formattedText, cutoffLatencyNanoseconds: cutoffNs)
                    )
                case .failed(let detail):
                    continuation.resume(returning: .failed(detail))
                }
            }

            cancellationState.withLock { $0.startedGeneration = nil }
            return finalOutcome
        } onCancel: { [weak self] in
            let generationToStop: UInt64? = cancellationState.withLock { state in
                state.isCancelled = true
                let gen = state.startedGeneration
                state.startedGeneration = nil
                return gen
            }
            if let gen = generationToStop, let self {
                _ = self.stopSynchronouslyFromTrigger(atTicks: self.clock(), matchingGeneration: gen)
            }
        }
    }

    @discardableResult
    public func stopSpeakingImmediately() async -> UInt64 {
        stopSynchronouslyFromTrigger(atTicks: clock(), matchingGeneration: nil, matchingUtteranceID: nil)
    }

    @discardableResult
    public func stopSpeakingImmediately(matchingUtteranceID utteranceID: UUID) async -> UInt64 {
        stopSynchronouslyFromTrigger(
            atTicks: clock(),
            matchingGeneration: nil,
            matchingUtteranceID: utteranceID
        )
    }

    public func lastCutoffLatencyNanoseconds() async -> UInt64? {
        stateLock.withLock { $0.lastCutoffLatencyNs }
    }

    // MARK: - Synchronous Lock-Released Immediate Stop (Advisory #4 Compliant)

    @discardableResult
    private func stopSynchronouslyFromTrigger(
        atTicks triggerTicks: UInt64,
        matchingGeneration: UInt64?,
        matchingUtteranceID: UUID? = nil
    ) -> UInt64 {
        let isTargetedStop = (matchingGeneration != nil || matchingUtteranceID != nil)
        // Serialize start/stop on lifecycleQueue; always release `stateLock` BEFORE touching `driver`
        // and resume continuations outside BOTH `stateLock` and `lifecycleQueue`.
        let result: (context: ActiveUtteranceContext?, cutoffNs: UInt64) = lifecycleQueue.sync {
            let drained: (context: ActiveUtteranceContext?, shouldStopDriver: Bool, rejectedMismatch: Bool) = stateLock.withLock { state in
                if let requiredUtteranceID = matchingUtteranceID {
                    state.recordTargetedCancellation(for: requiredUtteranceID)
                    guard let active = state.activeUtterance, active.utteranceID == requiredUtteranceID else {
                        return (nil, false, true)
                    }
                    if let requiredGen = matchingGeneration, active.generation != requiredGen {
                        return (nil, false, true)
                    }
                    state.activeUtterance = nil
                    return (active, active.isDriverStartIssued, false)
                }
                if let requiredGen = matchingGeneration {
                    guard let active = state.activeUtterance, active.generation == requiredGen else {
                        return (nil, false, true)
                    }
                    state.activeUtterance = nil
                    return (active, active.isDriverStartIssued, false)
                }
                state.stopEpoch &+= 1
                let active = state.activeUtterance
                state.activeUtterance = nil
                return (active, active?.isDriverStartIssued ?? false, false)
            }

            if drained.rejectedMismatch {
                return (nil, 0)
            }

            let needsDriverStop: Bool
            if isTargetedStop {
                needsDriverStop = drained.shouldStopDriver
            } else {
                needsDriverStop = drained.shouldStopDriver || driver.isCurrentlySpeaking()
            }

            guard needsDriverStop else {
                let elapsedNs = MonotonicTime.elapsedNanoseconds(from: triggerTicks, to: clock())
                return (drained.context, isTargetedStop ? 0 : elapsedNs)
            }

            let driverDidStop = driver.stopImmediately()
            let stopCompletedTicks = clock()
            let cutoffNs = MonotonicTime.elapsedNanoseconds(from: triggerTicks, to: stopCompletedTicks)

            if driverDidStop, let context = drained.context, context.didStartConfirmed {
                stateLock.withLock {
                    $0.recordConfirmedCutoff(
                        TTSPlaybackCutoffRecord(
                            playbackID: context.generation,
                            didStartConfirmed: true,
                            didStartAtTicks: context.didStartAtTicks,
                            stopRequestedAtTicks: triggerTicks,
                            stopCompletedAtTicks: stopCompletedTicks,
                            cutoffLatencyNanoseconds: cutoffNs
                        )
                    )
                }
            }
            return (drained.context, cutoffNs)
        }

        result.context?.continuation.resume(
            returning: .stoppedImmediately(
                spokenText: result.context?.spokenText ?? "",
                cutoffLatencyNanoseconds: result.cutoffNs
            )
        )
        return result.cutoffNs
    }

    private func handleDriverDidStart(generation: UInt64) {
        let didStartTicks = clock()
        stateLock.withLock { state in
            guard var active = state.activeUtterance, active.generation == generation else { return }
            active.didStartConfirmed = true
            active.didStartAtTicks = didStartTicks
            state.activeUtterance = active
        }
    }

    private func handleDriverDidFinishOrCancel(generation: UInt64, didCancel: Bool) {
        let finishedTicks = clock()
        let drainedContext: ActiveUtteranceContext? = stateLock.withLock { state in
            guard let active = state.activeUtterance, active.generation == generation else { return nil }
            state.activeUtterance = nil
            if state.startingGeneration == generation {
                state.deferredSyncCompletion = (active, didCancel, finishedTicks)
                return nil
            }
            return active
        }
        guard let drainedContext else { return }

        resumeCompletedOrCancelledContinuation(
            context: drainedContext,
            didCancel: didCancel,
            finishedTicks: finishedTicks
        )
    }

    private func resumeCompletedOrCancelledContinuation(
        context: ActiveUtteranceContext,
        didCancel: Bool,
        finishedTicks: UInt64
    ) {
        if didCancel {
            // Driver-originated cancel without stopSynchronouslyFromTrigger has no verified barge-in trigger timestamp.
            context.continuation.resume(
                returning: .stoppedImmediately(spokenText: context.spokenText, cutoffLatencyNanoseconds: 0)
            )
        } else {
            let durationNs = MonotonicTime.elapsedNanoseconds(from: context.startedAtTicks, to: finishedTicks)
            context.continuation.resume(
                returning: .completed(spokenText: context.spokenText, durationNanoseconds: durationNs)
            )
        }
    }

    // MARK: - Local Voice & Speech Rate Resolution

    public static func resolveStandardLocalVoice(
        requestedVoiceIdentifier: String?,
        localeIdentifier: String,
        availableVoices: [ResolvedLocalTTSVoice]
    ) -> ResolvedLocalTTSVoice? {
        let nonNovelty = availableVoices.filter { !isNoveltyVoice($0) }
        guard !nonNovelty.isEmpty else { return nil }

        let targetBCP47 = resolveBCP47Language(for: localeIdentifier)
        let primaryLanguage = targetBCP47.split(separator: "-").first.map { String($0).lowercased() } ?? "ja"

        if let rawRequested = requestedVoiceIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawRequested.isEmpty,
           !isNoveltyVoiceNameOrIdentifier(name: rawRequested, identifier: rawRequested) {
            if let exactByID = nonNovelty.first(where: {
                $0.identifier.caseInsensitiveCompare(rawRequested) == .orderedSame
                    && requestedVoiceMatchesLanguage($0, primaryLanguage: primaryLanguage)
            }) {
                return exactByID
            }
            let requestedBase = extractVoiceBaseName(rawRequested)
            if let byName = nonNovelty.first(where: {
                extractVoiceBaseName($0.name).caseInsensitiveCompare(requestedBase) == .orderedSame
                    && requestedVoiceMatchesLanguage($0, primaryLanguage: primaryLanguage)
            }) {
                return byName
            }
        }

        let exactRegionVoices = nonNovelty.filter {
            normalizeBCP47($0.languageBCP47).caseInsensitiveCompare(targetBCP47) == .orderedSame
        }
        let primaryLangVoices = nonNovelty.filter {
            requestedVoiceMatchesLanguage($0, primaryLanguage: primaryLanguage)
        }
        let candidatePool = exactRegionVoices.isEmpty ? primaryLangVoices : exactRegionVoices
        let preferredOrder: [String] = (primaryLanguage == "ja")
            ? preferredJapaneseVoiceOrder
            : ((primaryLanguage == "en") ? preferredEnglishVoiceOrder : [])

        for preferred in preferredOrder {
            if let byID = candidatePool.first(where: { $0.identifier.caseInsensitiveCompare(preferred) == .orderedSame }) {
                return byID
            }
            let preferredBase = extractVoiceBaseName(preferred)
            if let byName = candidatePool.first(where: {
                extractVoiceBaseName($0.name).caseInsensitiveCompare(preferredBase) == .orderedSame
            }) {
                return byName
            }
        }
        return candidatePool.first ?? primaryLangVoices.first ?? nonNovelty.first
    }

    public static func isNoveltyVoice(_ voice: ResolvedLocalTTSVoice) -> Bool {
        isNoveltyVoiceNameOrIdentifier(name: voice.name, identifier: voice.identifier)
    }

    public static func isNoveltyVoiceNameOrIdentifier(name: String, identifier: String) -> Bool {
        if excludedNoveltyVoiceBaseNames.contains(extractVoiceBaseName(name).lowercased()) { return true }
        if let trailingToken = identifier.split(separator: ".").last,
           excludedNoveltyVoiceBaseNames.contains(extractVoiceBaseName(String(trailingToken)).lowercased()) {
            return true
        }
        return false
    }

    public static func resolveAVSpeechRate(forNormalizedRate normalizedRate: Float) -> Float {
        let clamped = clampNormalizedRate(normalizedRate)
        let minRate = AVSpeechUtteranceMinimumSpeechRate
        let defaultRate = AVSpeechUtteranceDefaultSpeechRate
        let maxRate = AVSpeechUtteranceMaximumSpeechRate
        return clamped <= 0.5
            ? (minRate + (defaultRate - minRate) * (clamped / 0.5))
            : (defaultRate + (maxRate - defaultRate) * ((clamped - 0.5) / 0.5))
    }

    public static func resolveBCP47Language(for localeIdentifier: String) -> String {
        let canonical = LiveSpeechAssetManager.canonicalLocaleIdentifier(localeIdentifier)
        guard !canonical.isEmpty else { return "ja-JP" }
        let bcp47 = canonical.replacingOccurrences(of: "_", with: "-")
        if bcp47.lowercased() == "ja" { return "ja-JP" }
        if bcp47.lowercased() == "en" { return "en-US" }
        return bcp47
    }

    private static func clampNormalizedRate(_ raw: Float) -> Float { raw.isNaN ? 0.5 : min(1.0, max(0.0, raw)) }
    private static func normalizeBCP47(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "_", with: "-")
    }
    private static func requestedVoiceMatchesLanguage(_ voice: ResolvedLocalTTSVoice, primaryLanguage: String) -> Bool {
        let normalized = normalizeBCP47(voice.languageBCP47).lowercased()
        return normalized == primaryLanguage || normalized.hasPrefix("\(primaryLanguage)-")
    }
    private static func extractVoiceBaseName(_ rawName: String) -> String {
        rawName.split(separator: "(", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? rawName.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
