import AVFAudio
import CoreMedia
import Foundation
import SkydiveCore
import Speech
import os

// MARK: - On-Device Progressive SpeechAnalyzer / SpeechTranscriber Session Seam

public protocol PreparedSpeechTranscriberSession: AnyObject, Sendable {
    var localeIdentifier: String { get }
    func beginStreaming(onVolatileTranscript: @escaping @Sendable (String) -> Void) async throws
    func appendMonoFloat32Samples(_ samples: ArraySlice<Float>, sampleRateHz: Double) async throws
    func finishAndAwaitFinalTranscript() async throws -> String
    func cancel() async
}

public protocol SpeechTranscriberSessionDriving: Sendable {
    func isTranscriberAvailable() -> Bool
    func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession
}

// MARK: - Production macOS 27 SpeechAnalyzer + SpeechTranscriber Session Driver

private actor SystemPreparedSpeechTranscriberSession: PreparedSpeechTranscriberSession {
    nonisolated let localeIdentifier: String
    private let analyzer: SpeechAnalyzer
    private let transcriber: SpeechTranscriber
    private let analyzerFormat: AVAudioFormat

    private var converter: AnalyzerInputConverter?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzeTask: Task<Void, Error>?
    private var resultsTask: Task<String, Error>?
    private var isStarted: Bool = false
    private var isTerminated: Bool = false

    init(localeIdentifier: String, analyzer: SpeechAnalyzer, transcriber: SpeechTranscriber, analyzerFormat: AVAudioFormat) {
        self.localeIdentifier = localeIdentifier
        self.analyzer = analyzer
        self.transcriber = transcriber
        self.analyzerFormat = analyzerFormat
    }

    func beginStreaming(onVolatileTranscript: @escaping @Sendable (String) -> Void) async throws {
        guard !isTerminated else {
            throw SpeechInputFailure.transcriberUnavailable("Prepared speech session was already terminated.")
        }
        guard !isStarted else { return }
        isStarted = true

        let inputConverter = AnalyzerInputConverter(analyzerFormat: analyzerFormat) { $0.primeMethod = .normal }
        let (inputStream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        self.converter = inputConverter
        self.inputContinuation = continuation

        let localAnalyzer = analyzer
        self.analyzeTask = Task {
            if let endTime = try await localAnalyzer.analyzeSequence(inputStream) {
                try await localAnalyzer.finalizeAndFinish(through: endTime)
            } else {
                try await localAnalyzer.finalizeAndFinishThroughEndOfInput()
            }
        }

        let localTranscriber = transcriber
        let localeID = localeIdentifier
        self.resultsTask = Task {
            var finalizedSegments: [String] = []
            var latestVolatile = ""
            var lastEmittedHypothesis = ""

            for try await result in localTranscriber.results {
                let piece = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !piece.isEmpty else { continue }
                if result.isFinal {
                    finalizedSegments.append(piece)
                    latestVolatile = ""
                } else {
                    latestVolatile = piece
                }
                let cumulative = Self.combineTranscriptPieces(
                    finalizedSegments: finalizedSegments,
                    trailingVolatile: latestVolatile,
                    localeIdentifier: localeID
                )
                if !cumulative.isEmpty && cumulative != lastEmittedHypothesis {
                    lastEmittedHypothesis = cumulative
                    onVolatileTranscript(cumulative)
                }
            }
            return SpeechInputService.resolveFinalizedTranscriptOnly(
                finalizedSegments: finalizedSegments,
                trailingVolatile: latestVolatile,
                localeIdentifier: localeID
            )
        }
    }

    func appendMonoFloat32Samples(_ samples: ArraySlice<Float>, sampleRateHz: Double) async throws {
        guard !isTerminated, !samples.isEmpty else { return }
        guard isStarted, let converter, let inputContinuation else {
            throw SpeechInputFailure.engineFailure("SpeechAnalyzer session received samples before beginStreaming.")
        }
        let sourceBuffer = try PCMBufferFormatConverter.makeMonoFloat32Buffer(samples: samples, sampleRateHz: sampleRateHz)
        let convertedBuffer = try PCMBufferFormatConverter.convert(sourceBuffer, to: analyzerFormat)
        let inputs: [AnalyzerInput]
        do {
            inputs = try converter.convert(convertedBuffer, at: nil)
        } catch {
            throw SpeechInputFailure.transcriberUnavailable(error.localizedDescription)
        }
        for item in inputs { inputContinuation.yield(item) }
    }

    func finishAndAwaitFinalTranscript() async throws -> String {
        guard !isTerminated else { return "" }
        isTerminated = true

        if let converter, let inputContinuation {
            let flushedInputs: [AnalyzerInput]
            do {
                flushedInputs = try converter.flush()
            } catch {
                inputContinuation.finish()
                self.inputContinuation = nil
                self.converter = nil
                await teardownTasksOnFailure()
                throw SpeechInputFailure.transcriberUnavailable(error.localizedDescription)
            }
            for item in flushedInputs { inputContinuation.yield(item) }
            inputContinuation.finish()
        }
        self.inputContinuation = nil
        self.converter = nil

        let activeAnalyzeTask = analyzeTask
        let activeResultsTask = resultsTask
        self.analyzeTask = nil
        self.resultsTask = nil

        do {
            try await activeAnalyzeTask?.value
            let transcript = try await activeResultsTask?.value ?? ""
            return transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            activeAnalyzeTask?.cancel()
            activeResultsTask?.cancel()
            await analyzer.cancelAndFinishNow()
            if let typed = error as? SpeechInputFailure { throw typed }
            throw SpeechInputFailure.transcriberUnavailable(error.localizedDescription)
        }
    }

    func cancel() async {
        guard !isTerminated else { return }
        isTerminated = true
        inputContinuation?.finish()
        inputContinuation = nil
        converter = nil
        await teardownTasksOnFailure()
    }

    private func teardownTasksOnFailure() async {
        analyzeTask?.cancel()
        resultsTask?.cancel()
        analyzeTask = nil
        resultsTask = nil
        await analyzer.cancelAndFinishNow()
    }

    private static func combineTranscriptPieces(
        finalizedSegments: [String],
        trailingVolatile: String,
        localeIdentifier: String
    ) -> String {
        var pieces = finalizedSegments.filter { !$0.isEmpty }
        let trimmedVolatile = trailingVolatile.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedVolatile.isEmpty { pieces.append(trimmedVolatile) }
        return SpeechInputService.combineTranscriptPieces(pieces, localeIdentifier: localeIdentifier)
    }
}

public struct SystemSpeechTranscriberSessionDriver: SpeechTranscriberSessionDriving, Sendable {
    public init() {}
    public func isTranscriberAvailable() -> Bool { SpeechTranscriber.isAvailable }

    public func prepareSession(localeIdentifier: String) async throws -> any PreparedSpeechTranscriberSession {
        guard SpeechTranscriber.isAvailable else {
            throw SpeechInputFailure.transcriberUnavailable("On-device SpeechTranscriber is not available on this Mac.")
        }
        let canonical = LiveSpeechAssetManager.canonicalLocaleIdentifier(localeIdentifier)
        let resolvedCanonical = canonical.isEmpty ? "ja_JP" : canonical
        let requestedLocale = Locale(identifier: resolvedCanonical)
        let resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale) ?? requestedLocale

        _ = try? await AssetInventory.reserve(locale: resolvedLocale)
        let transcriber = SpeechTranscriber(locale: resolvedLocale, preset: .progressiveTranscription)
        let referenceFormat = try PCMBufferFormatConverter.makeMonoFloat32Format(
            sampleRateHz: PCMChunkFeedRequest.canonicalSampleRateHz
        )
        let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: referenceFormat
        ) ?? referenceFormat

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        do {
            try await analyzer.prepareToAnalyze(in: analyzerFormat)
        } catch {
            await analyzer.cancelAndFinishNow()
            throw SpeechInputFailure.transcriberUnavailable(error.localizedDescription)
        }
        return SystemPreparedSpeechTranscriberSession(
            localeIdentifier: resolvedCanonical,
            analyzer: analyzer,
            transcriber: transcriber,
            analyzerFormat: analyzerFormat
        )
    }
}

// MARK: - SpeechInputService

private struct ActiveLiveMicrophoneUtterance {
    let utteranceID: UUID
    let generation: UInt64
    let controlGeneration: UInt64
    let listeningSessionID: UInt64
    let localeIdentifier: String
    let speechStartTicks: UInt64
    let session: any PreparedSpeechTranscriberSession
    var latestVolatileText: String = ""
    var trailingSilenceActive: Bool = false
}

private struct ActiveFeedGateState: Sendable {
    var controlGen: UInt64 = 0
    var sessionID: UInt64 = 0
    var utteranceGen: UInt64 = 0
}

private struct VolatileFeedState: Sendable {
    var speechStartTicks: UInt64
    var firstVolatileTicks: UInt64?
    var volatileCount: Int = 0
    var lastVolatileText: String = ""
}

private final class VolatileFeedTracker: Sendable {
    private let lock: OSAllocatedUnfairLock<VolatileFeedState>

    init(initialSpeechStartTicks: UInt64) {
        self.lock = OSAllocatedUnfairLock(initialState: VolatileFeedState(speechStartTicks: initialSpeechStartTicks))
    }

    func updateSpeechStartTicks(_ ticks: UInt64) { lock.withLock { $0.speechStartTicks = ticks } }

    func recordVolatile(text: String, emittedTicks: UInt64) -> UInt64 {
        lock.withLock { state in
            if state.firstVolatileTicks == nil { state.firstVolatileTicks = emittedTicks }
            state.volatileCount += 1
            state.lastVolatileText = text
            return state.speechStartTicks
        }
    }

    func snapshot() -> (firstVolatileTicks: UInt64?, volatileCount: Int, lastVolatileText: String) {
        lock.withLock { ($0.firstVolatileTicks, $0.volatileCount, $0.lastVolatileText) }
    }
}

private struct HardwareCaptureSessionIdentity: Sendable, Equatable {
    let listeningSessionID: UInt64
    let isExplicit: Bool
    let anonymousFloor: UInt64?
}

/// Serializes hardware microphone capture lifecycle transitions and synchronous session invalidation.
///
/// `AudioMicrophoneCapturing` driver concurrency contract:
/// - `startCapture` and `stopCapture` are invoked while holding `NSRecursiveLock`.
/// - Internal state (`isDriverRunning`, `runningSession`, `inProgressStartSession`) is cleared **before**
///   invoking `driver.stopCapture()`, so same-thread re-entrant callbacks into `HardwareCaptureGate`
///   never observe stale running state or trigger duplicate `stopCapture()` calls.
/// - Drivers must never synchronously block waiting on a different thread that calls back into
///   `HardwareCaptureGate`.
private final class HardwareCaptureGate: @unchecked Sendable {
    enum TryStartResult {
        case cancelled
        case alreadyRunning
        case started
    }

    private let lock = NSRecursiveLock()
    private var cancelledWatermark: UInt64 = 0
    private var activeStopWatermark: UInt64 = 0
    private var highestAcceptedExplicitID: UInt64 = 0
    private var cancelledExactExplicitSessionIDs: Set<UInt64> = []
    private var isDriverRunning: Bool = false
    private var runningSession: HardwareCaptureSessionIdentity? = nil
    private var inProgressStartSession: HardwareCaptureSessionIdentity? = nil
    private var cancelledDuringInProgressStart: Bool = false

    func currentCancelledWatermark() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return cancelledWatermark
    }

    func currentActiveStopWatermark() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return activeStopWatermark
    }

    func recordAcceptedExplicitSessionID(_ sessionID: UInt64) {
        guard sessionID > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if sessionID > highestAcceptedExplicitID {
            highestAcceptedExplicitID = sessionID
        }
    }

    func pruneCancelledExactExplicitSessionID(_ sessionID: UInt64) {
        guard sessionID > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        cancelledExactExplicitSessionIDs.remove(sessionID)
    }

    func cancelledExactExplicitSessionIDCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return cancelledExactExplicitSessionIDs.count
    }

    func isNewStartCancelled(_ session: HardwareCaptureSessionIdentity) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isNewStartCancelledLocked(session)
    }

    func isActiveSessionStopped(_ session: HardwareCaptureSessionIdentity) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isActiveSessionStoppedLocked(session)
    }

    func invalidateUpToWatermark(
        upTo maxSessionID: UInt64,
        driver: any AudioMicrophoneCapturing
    ) {
        lock.lock()
        defer { lock.unlock() }
        if maxSessionID > cancelledWatermark {
            cancelledWatermark = maxSessionID
        }
        if maxSessionID > activeStopWatermark {
            activeStopWatermark = maxSessionID
            cancelledExactExplicitSessionIDs = cancelledExactExplicitSessionIDs.filter { $0 > activeStopWatermark }
        }
        if let inProgress = inProgressStartSession, isActiveSessionStoppedLocked(inProgress) {
            cancelledDuringInProgressStart = true
        } else if isDriverRunning, let running = runningSession, isActiveSessionStoppedLocked(running) {
            isDriverRunning = false
            runningSession = nil
            driver.stopCapture()
        }
    }

    @discardableResult
    func cancelFutureStartsUpToAndStopIfMatching(
        sessionID: UInt64,
        matchesActiveOrPending: Bool,
        driver: any AudioMicrophoneCapturing
    ) -> Bool {
        guard sessionID > 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        if sessionID > cancelledWatermark {
            cancelledWatermark = sessionID
        }
        var didStopRunningDriver = false
        if let inProgress = inProgressStartSession,
           inProgress.isExplicit,
           inProgress.listeningSessionID == sessionID {
            cancelledDuringInProgressStart = true
            if sessionID > activeStopWatermark && sessionID <= highestAcceptedExplicitID {
                cancelledExactExplicitSessionIDs.insert(sessionID)
            }
        } else if isDriverRunning,
                  let running = runningSession,
                  running.isExplicit,
                  running.listeningSessionID == sessionID {
            isDriverRunning = false
            runningSession = nil
            cancelledExactExplicitSessionIDs.remove(sessionID)
            driver.stopCapture()
            didStopRunningDriver = true
        } else if matchesActiveOrPending && sessionID > activeStopWatermark && sessionID <= highestAcceptedExplicitID {
            cancelledExactExplicitSessionIDs.insert(sessionID)
        }
        return didStopRunningDriver
    }

    func tryStartCapture(
        session: HardwareCaptureSessionIdentity,
        isNewStart: Bool,
        driver: any AudioMicrophoneCapturing,
        chunkDurationMs: Int,
        enableVoiceProcessingAEC: Bool,
        onCapturedChunk: @escaping @Sendable (CapturedPCMChunk) -> Void
    ) throws -> TryStartResult {
        lock.lock()
        defer { lock.unlock() }
        let isRejectedBeforeStart = isNewStart
            ? isNewStartCancelledLocked(session)
            : isActiveSessionStoppedLocked(session)
        if isRejectedBeforeStart {
            return .cancelled
        }
        if isDriverRunning {
            runningSession = session
            return .alreadyRunning
        }
        inProgressStartSession = session
        cancelledDuringInProgressStart = false
        defer {
            inProgressStartSession = nil
            cancelledDuringInProgressStart = false
        }
        try driver.startCapture(
            chunkDurationMs: chunkDurationMs,
            enableVoiceProcessingAEC: enableVoiceProcessingAEC,
            onCapturedChunk: onCapturedChunk
        )
        let isRejectedAfterStart = cancelledDuringInProgressStart
            || (isNewStart ? isNewStartCancelledLocked(session) : isActiveSessionStoppedLocked(session))
        if isRejectedAfterStart {
            inProgressStartSession = nil
            cancelledDuringInProgressStart = false
            isDriverRunning = false
            runningSession = nil
            if session.isExplicit || session.listeningSessionID > 0 {
                cancelledExactExplicitSessionIDs.remove(session.listeningSessionID)
            }
            driver.stopCapture()
            return .cancelled
        }
        isDriverRunning = true
        runningSession = session
        return .started
    }

    func stopCapture(driver: any AudioMicrophoneCapturing, skipIfAlreadyIdle: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        let wasRunning = isDriverRunning
        let hadInProgress = (inProgressStartSession != nil)
        isDriverRunning = false
        runningSession = nil
        if hadInProgress {
            cancelledDuringInProgressStart = true
        }
        if skipIfAlreadyIdle && !wasRunning && !hadInProgress {
            return
        }
        driver.stopCapture()
    }

    private func isNewStartCancelledLocked(_ session: HardwareCaptureSessionIdentity) -> Bool {
        if session.isExplicit || session.listeningSessionID > 0 {
            return session.listeningSessionID <= cancelledWatermark
                || cancelledExactExplicitSessionIDs.contains(session.listeningSessionID)
        }
        if let floor = session.anonymousFloor {
            return activeStopWatermark > floor
        }
        return false
    }

    private func isActiveSessionStoppedLocked(_ session: HardwareCaptureSessionIdentity) -> Bool {
        if session.isExplicit || session.listeningSessionID > 0 {
            return session.listeningSessionID <= activeStopWatermark
                || cancelledExactExplicitSessionIDs.contains(session.listeningSessionID)
        }
        if let floor = session.anonymousFloor {
            return activeStopWatermark > floor
        }
        return false
    }
}

public actor SpeechInputService: SpeechInputControlling {
    public static let liveChunkDurationMs: Int = 100
    public static let speechOnsetThresholdDBFS: Float = -42.0
    public static let silenceEndpointThresholdDBFS: Float = -45.0
    /// [M3 Plan Operationalization] Live-mic end-of-utterance trailing silence window (650 ms), scheduled strictly through
    /// injected `AudioClock`: bridges Japanese mid-clause hesitation pauses (250–450 ms) before clause-final negation ("削除…しないで").
    public static let liveEndpointSilenceDurationNanoseconds: UInt64 = 650_000_000

    /// Returns a finalized transcript only when at least one segment is finalized AND no unfinalized trailing volatile fragment remains.
    public static func resolveFinalizedTranscriptOnly(
        finalizedSegments: [String],
        trailingVolatile: String,
        localeIdentifier: String
    ) -> String {
        guard trailingVolatile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ""
        }
        let finalized = finalizedSegments
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !finalized.isEmpty else {
            return ""
        }
        return combineTranscriptPieces(finalized, localeIdentifier: localeIdentifier)
    }

    fileprivate static func combineTranscriptPieces(_ pieces: [String], localeIdentifier: String) -> String {
        guard !pieces.isEmpty else { return "" }

        let prefersWordSpacing = localeIdentifier.lowercased().hasPrefix("en")
        var combined = pieces[0]
        for piece in pieces.dropFirst() {
            if let prevLast = combined.last, let nextFirst = piece.first,
               !prevLast.isWhitespace && !nextFirst.isWhitespace,
               (prefersWordSpacing || (prevLast.isASCII && nextFirst.isASCII)) {
                combined.append(" ")
            }
            combined.append(piece)
        }
        return combined.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public nonisolated let events: AsyncStream<SpeechInputEvent>
    private let eventContinuation: AsyncStream<SpeechInputEvent>.Continuation

    private let assetManager: any SpeechAssetManaging
    private let microphoneDriver: any AudioMicrophoneCapturing
    private let sessionDriver: any SpeechTranscriberSessionDriving
    private let clock: any AudioClock
    private let endpointSilenceDurationNs: UInt64

    private var currentCaptureMode: SpeechInputCaptureMode
    private var activeLocaleIdentifier: String = "ja_JP"
    private var listening: Bool = false
    private var microphoneMuted: Bool = false
    private var liveMicChunkCounter: UInt64 = 0

    private var prewarmedSession: (any PreparedSpeechTranscriberSession)?
    private var activeLiveUtterance: ActiveLiveMicrophoneUtterance?
    private var liveUtteranceGeneration: UInt64 = 0
    private var listeningControlGeneration: UInt64 = 0
    private var activeListeningSessionID: UInt64 = 0
    private var pendingStartingListeningSessionID: UInt64 = 0
    private var highestCancelledListeningSessionIDWatermark: UInt64 = 0
    private var highestActiveStopListeningSessionIDWatermark: UInt64 = 0
    private let hardwareCaptureGate = HardwareCaptureGate()
    private var highestAcceptedExplicitListeningSessionID: UInt64 = 0
    private var activeSessionIsExplicit: Bool = false
    private var activeAnonymousCutoffFloor: UInt64? = nil
    private var pendingSessionIsExplicit: Bool = false
    private var pendingAnonymousCutoffFloor: UInt64? = nil
    private let activeFeedGateLock = OSAllocatedUnfairLock<ActiveFeedGateState>(initialState: ActiveFeedGateState())
    private var silenceTimerGeneration: UInt64 = 0
    private var silenceEndpointTask: Task<Void, Never>?
    private var liveChunkContinuation: AsyncStream<CapturedPCMChunk>.Continuation?
    private var liveChunkConsumerTask: Task<Void, Never>?
    private var beforeVolatileYieldForTesting: (@Sendable () -> Void)?
    private var beforeSpeechStartedYieldForTesting: (@Sendable () async -> Void)?

    internal func setBeforeVolatileYieldForTesting(_ hook: (@Sendable () -> Void)?) {
        beforeVolatileYieldForTesting = hook
    }

    internal func setBeforeSpeechStartedYieldForTesting(_ hook: (@Sendable () async -> Void)?) {
        beforeSpeechStartedYieldForTesting = hook
    }

    internal func cancelledExactExplicitSessionIDCountForTesting() -> Int {
        hardwareCaptureGate.cancelledExactExplicitSessionIDCount()
    }

    public init(
        assetManager: any SpeechAssetManaging = LiveSpeechAssetManager(),
        microphoneDriver: (any AudioMicrophoneCapturing)? = nil,
        initialCaptureMode: SpeechInputCaptureMode = .liveMicrophone,
        clock: any AudioClock = LiveAudioClock(),
        endpointSilenceDurationNs: UInt64 = SpeechInputService.liveEndpointSilenceDurationNanoseconds
    ) {
        let (stream, continuation) = AsyncStream.makeStream(of: SpeechInputEvent.self)
        self.events = stream
        self.eventContinuation = continuation
        self.assetManager = assetManager
        self.microphoneDriver = microphoneDriver ?? (
            initialCaptureMode == .pcmEvaluationOnly ? DisabledEvalMicrophoneDriver() : AVAudioEngineMicrophoneDriver()
        )
        self.sessionDriver = SystemSpeechTranscriberSessionDriver()
        self.clock = clock
        self.endpointSilenceDurationNs = endpointSilenceDurationNs
        self.currentCaptureMode = initialCaptureMode
    }

    public init(
        assetManager: any SpeechAssetManaging = LiveSpeechAssetManager(),
        microphoneDriver: (any AudioMicrophoneCapturing)? = nil,
        initialCaptureMode: SpeechInputCaptureMode = .liveMicrophone,
        clock: any AudioClock = LiveAudioClock(),
        endpointSilenceDurationNs: UInt64 = SpeechInputService.liveEndpointSilenceDurationNanoseconds,
        sessionDriver: any SpeechTranscriberSessionDriving
    ) {
        let (stream, continuation) = AsyncStream.makeStream(of: SpeechInputEvent.self)
        self.events = stream
        self.eventContinuation = continuation
        self.assetManager = assetManager
        self.microphoneDriver = microphoneDriver ?? (
            initialCaptureMode == .pcmEvaluationOnly ? DisabledEvalMicrophoneDriver() : AVAudioEngineMicrophoneDriver()
        )
        self.sessionDriver = sessionDriver
        self.clock = clock
        self.endpointSilenceDurationNs = endpointSilenceDurationNs
        self.currentCaptureMode = initialCaptureMode
    }

    deinit {
        silenceEndpointTask?.cancel()
        liveChunkConsumerTask?.cancel()
        liveChunkContinuation?.finish()
        eventContinuation.finish()
    }

    // MARK: - SpeechInputControlling

    public func captureMode() async -> SpeechInputCaptureMode { currentCaptureMode }
    public func liveMicrophoneChunkCount() async -> UInt64 { liveMicChunkCounter }
    public func isListening() async -> Bool { listening && !microphoneMuted }

    public func setCaptureMode(_ mode: SpeechInputCaptureMode) async {
        guard mode != currentCaptureMode else {
            if mode == .pcmEvaluationOnly { stopHardwareMicrophoneCapture() }
            return
        }
        listeningControlGeneration &+= 1
        pendingSessionIsExplicit = false
        pendingStartingListeningSessionID = 0
        pendingAnonymousCutoffFloor = nil
        let myControlGen = listeningControlGeneration
        let failureSessionID = activeListeningSessionID
        syncActiveFeedGateLock()
        currentCaptureMode = mode
        switch mode {
        case .pcmEvaluationOnly:
            stopHardwareMicrophoneCapture()
            await cancelActiveLiveUtterance()
            guard listeningControlGeneration == myControlGen else { return }
            if listening && !microphoneMuted {
                try? await ensurePrewarmedSession(
                    for: activeLocaleIdentifier,
                    expectedControlGeneration: myControlGen
                )
                guard listeningControlGeneration == myControlGen else { return }
            }
        case .liveMicrophone:
            if listening && !microphoneMuted {
                let entrySessionID = activeListeningSessionID
                let entryIsExplicit = activeSessionIsExplicit
                let entryAnonymousFloor = activeAnonymousCutoffFloor
                let clearCancelledSessionState = {
                    self.listening = false
                    self.activeListeningSessionID = 0
                    self.activeSessionIsExplicit = false
                    self.activeAnonymousCutoffFloor = nil
                    self.syncActiveFeedGateLock()
                    self.stopHardwareMicrophoneCapture()
                }
                guard !isActiveSessionStoppedSynchronously(
                    listeningSessionID: entrySessionID,
                    isExplicit: entryIsExplicit,
                    anonymousFloor: entryAnonymousFloor
                ) else {
                    clearCancelledSessionState()
                    return
                }
                do {
                    try await ensurePrewarmedSession(
                        for: activeLocaleIdentifier,
                        expectedControlGeneration: myControlGen
                    )
                    guard listeningControlGeneration == myControlGen,
                          listening,
                          !microphoneMuted,
                          currentCaptureMode == .liveMicrophone else {
                        return
                    }
                    guard !isActiveSessionStoppedSynchronously(
                        listeningSessionID: entrySessionID,
                        isExplicit: entryIsExplicit,
                        anonymousFloor: entryAnonymousFloor
                    ) else {
                        clearCancelledSessionState()
                        return
                    }
                    let didStart = try startHardwareMicrophoneCaptureIfNotCancelled(
                        controlGeneration: myControlGen,
                        sessionID: entrySessionID,
                        isExplicit: entryIsExplicit,
                        anonymousFloor: entryAnonymousFloor,
                        isNewStart: false
                    )
                    guard didStart,
                          listeningControlGeneration == myControlGen,
                          listening,
                          !microphoneMuted,
                          currentCaptureMode == .liveMicrophone,
                          !isActiveSessionStoppedSynchronously(
                              listeningSessionID: entrySessionID,
                              isExplicit: entryIsExplicit,
                              anonymousFloor: entryAnonymousFloor
                          ) else {
                        if listeningControlGeneration == myControlGen {
                            clearCancelledSessionState()
                        }
                        return
                    }
                } catch {
                    guard listeningControlGeneration == myControlGen else { return }
                    let cancelledSynchronously = isActiveSessionStoppedSynchronously(
                        listeningSessionID: entrySessionID,
                        isExplicit: entryIsExplicit,
                        anonymousFloor: entryAnonymousFloor
                    )
                    clearCancelledSessionState()
                    if cancelledSynchronously {
                        return
                    }
                    eventContinuation.yield(
                        .failure(
                            Self.mapToSpeechInputFailure(error),
                            listeningSessionID: failureSessionID
                        )
                    )
                }
            }
        }
    }

    public func startListening(localeIdentifier: String) async throws {
        _ = try await startListening(localeIdentifier: localeIdentifier, listeningSessionID: 0)
    }

    public nonisolated func invalidateListeningSessionsSynchronously(upTo maxSessionID: UInt64) {
        hardwareCaptureGate.invalidateUpToWatermark(upTo: maxSessionID, driver: microphoneDriver)
    }

    private func syncCancellationWatermarkFromLock() {
        let syncCancelledWatermark = hardwareCaptureGate.currentCancelledWatermark()
        if syncCancelledWatermark > highestCancelledListeningSessionIDWatermark {
            highestCancelledListeningSessionIDWatermark = syncCancelledWatermark
        }
        let syncActiveStopWatermark = hardwareCaptureGate.currentActiveStopWatermark()
        if syncActiveStopWatermark > highestActiveStopListeningSessionIDWatermark {
            highestActiveStopListeningSessionIDWatermark = syncActiveStopWatermark
        }
    }

    private func isSessionCancelledSynchronously(
        listeningSessionID: UInt64,
        isExplicit: Bool = false,
        anonymousFloor: UInt64?
    ) -> Bool {
        syncCancellationWatermarkFromLock()
        let session = HardwareCaptureSessionIdentity(
            listeningSessionID: listeningSessionID,
            isExplicit: isExplicit,
            anonymousFloor: anonymousFloor
        )
        return hardwareCaptureGate.isNewStartCancelled(session)
    }

    private func isActiveSessionStoppedSynchronously(
        listeningSessionID: UInt64,
        isExplicit: Bool = false,
        anonymousFloor: UInt64?
    ) -> Bool {
        syncCancellationWatermarkFromLock()
        let session = HardwareCaptureSessionIdentity(
            listeningSessionID: listeningSessionID,
            isExplicit: isExplicit,
            anonymousFloor: anonymousFloor
        )
        return hardwareCaptureGate.isActiveSessionStopped(session)
    }

    @discardableResult
    public func startListening(localeIdentifier: String, listeningSessionID: UInt64) async throws -> Bool {
        syncCancellationWatermarkFromLock()
        let isExplicitStart = (listeningSessionID > 0)
        let anonymousFloor: UInt64?
        if isExplicitStart {
            guard listeningSessionID > highestCancelledListeningSessionIDWatermark,
                  listeningSessionID > highestAcceptedExplicitListeningSessionID else {
                return false
            }
            highestAcceptedExplicitListeningSessionID = listeningSessionID
            hardwareCaptureGate.recordAcceptedExplicitSessionID(listeningSessionID)
            anonymousFloor = nil
        } else {
            anonymousFloor = highestActiveStopListeningSessionIDWatermark
        }
        // R9-B4 / R10-B3: synchronously stop hardware mic capture and invalidate prior
        // control/utterance generations, silence timer, and activeLiveUtterance BEFORE the first await.
        listening = false
        stopHardwareMicrophoneCapture()
        activeListeningSessionID = 0
        activeSessionIsExplicit = false
        activeAnonymousCutoffFloor = nil
        listeningControlGeneration &+= 1
        let myControlGen = listeningControlGeneration
        let resolvedSessionID: UInt64 = isExplicitStart ? listeningSessionID : 0
        pendingSessionIsExplicit = isExplicitStart
        pendingStartingListeningSessionID = isExplicitStart ? listeningSessionID : 0
        pendingAnonymousCutoffFloor = anonymousFloor
        defer {
            if listeningControlGeneration == myControlGen {
                pendingSessionIsExplicit = false
                pendingStartingListeningSessionID = 0
                pendingAnonymousCutoffFloor = nil
            }
        }
        liveUtteranceGeneration &+= 1
        invalidateSilenceEndpointTimer()
        let staleUtterance = activeLiveUtterance
        activeLiveUtterance = nil
        syncActiveFeedGateLock()
        let canonical = Self.resolveCanonicalLocale(localeIdentifier, fallback: activeLocaleIdentifier)
        do {
            if let staleUtterance {
                await staleUtterance.session.cancel()
                guard listeningControlGeneration == myControlGen,
                      !isSessionCancelledSynchronously(
                          listeningSessionID: listeningSessionID,
                          isExplicit: isExplicitStart,
                          anonymousFloor: anonymousFloor
                      ) else { return false }
            }
            try await validateTranscriberAndLocaleInstalled(localeIdentifier: canonical)
            guard listeningControlGeneration == myControlGen,
                  !isSessionCancelledSynchronously(
                      listeningSessionID: listeningSessionID,
                      isExplicit: isExplicitStart,
                      anonymousFloor: anonymousFloor
                  ) else { return false }
            await cancelActiveLiveUtterance()
            guard listeningControlGeneration == myControlGen,
                  !isSessionCancelledSynchronously(
                      listeningSessionID: listeningSessionID,
                      isExplicit: isExplicitStart,
                      anonymousFloor: anonymousFloor
                  ) else { return false }
            try await ensurePrewarmedSession(
                for: canonical,
                expectedControlGeneration: myControlGen
            )
            guard listeningControlGeneration == myControlGen,
                  !isSessionCancelledSynchronously(
                      listeningSessionID: listeningSessionID,
                      isExplicit: isExplicitStart,
                      anonymousFloor: anonymousFloor
                  ) else { return false }

            if currentCaptureMode == .pcmEvaluationOnly {
                await cancelActiveLiveUtterance()
                guard listeningControlGeneration == myControlGen,
                      !isSessionCancelledSynchronously(
                          listeningSessionID: listeningSessionID,
                          isExplicit: isExplicitStart,
                          anonymousFloor: anonymousFloor
                      ) else { return false }
                stopHardwareMicrophoneCapture()
            }
            guard listeningControlGeneration == myControlGen,
                  !isSessionCancelledSynchronously(
                      listeningSessionID: listeningSessionID,
                      isExplicit: isExplicitStart,
                      anonymousFloor: anonymousFloor
                  ) else {
                return false
            }
            if currentCaptureMode == .liveMicrophone {
                let didStart = try startHardwareMicrophoneCaptureIfNotCancelled(
                    controlGeneration: myControlGen,
                    sessionID: listeningSessionID,
                    isExplicit: isExplicitStart,
                    anonymousFloor: anonymousFloor,
                    isNewStart: true
                )
                guard didStart,
                      listeningControlGeneration == myControlGen,
                      !isSessionCancelledSynchronously(
                          listeningSessionID: listeningSessionID,
                          isExplicit: isExplicitStart,
                          anonymousFloor: anonymousFloor
                      ) else {
                    if didStart && listeningControlGeneration == myControlGen {
                        stopHardwareMicrophoneCapture()
                    }
                    return false
                }
            }
            activeLocaleIdentifier = canonical
            microphoneMuted = false
            listening = true
            pendingSessionIsExplicit = false
            pendingStartingListeningSessionID = 0
            pendingAnonymousCutoffFloor = nil
            activeSessionIsExplicit = isExplicitStart
            activeAnonymousCutoffFloor = anonymousFloor
            activeListeningSessionID = resolvedSessionID
            syncActiveFeedGateLock()
            return true
        } catch {
            guard listeningControlGeneration == myControlGen else { return false }
            let cancelledSynchronously = isSessionCancelledSynchronously(
                listeningSessionID: listeningSessionID,
                isExplicit: isExplicitStart,
                anonymousFloor: anonymousFloor
            )
            let failure = Self.mapToSpeechInputFailure(error)
            listening = false
            activeListeningSessionID = 0
            activeSessionIsExplicit = false
            activeAnonymousCutoffFloor = nil
            syncActiveFeedGateLock()
            stopHardwareMicrophoneCapture()
            if cancelledSynchronously {
                return false
            }
            await teardownPrewarmedSession()
            if listeningControlGeneration == myControlGen {
                activeListeningSessionID = 0
                activeSessionIsExplicit = false
                activeAnonymousCutoffFloor = nil
                syncActiveFeedGateLock()
            }
            guard listeningControlGeneration == myControlGen,
                  !isSessionCancelledSynchronously(
                      listeningSessionID: listeningSessionID,
                      isExplicit: isExplicitStart,
                      anonymousFloor: anonymousFloor
                  ) else {
                return false
            }
            throw failure
        }
    }

    public func stopListening() async {
        await stopListeningInternal(skipDriverStopIfAlreadyIdle: false)
    }

    private func stopListeningInternal(
        skipDriverStopIfAlreadyIdle: Bool,
        prunedExactExplicitSessionID: UInt64? = nil
    ) async {
        listeningControlGeneration &+= 1
        pendingSessionIsExplicit = false
        pendingStartingListeningSessionID = 0
        pendingAnonymousCutoffFloor = nil
        listening = false
        activeListeningSessionID = 0
        activeSessionIsExplicit = false
        activeAnonymousCutoffFloor = nil
        liveUtteranceGeneration &+= 1
        syncActiveFeedGateLock()
        invalidateSilenceEndpointTimer()
        stopHardwareMicrophoneCapture(skipDriverStopIfAlreadyIdle: skipDriverStopIfAlreadyIdle)
        if let prunedExactExplicitSessionID {
            hardwareCaptureGate.pruneCancelledExactExplicitSessionID(prunedExactExplicitSessionID)
        }
        let prewarmedToCancel = prewarmedSession
        prewarmedSession = nil
        await cancelActiveLiveUtterance()
        await prewarmedToCancel?.cancel()
    }

    public func stopListening(cancellingSessionIDsUpTo maxSessionID: UInt64) async {
        invalidateListeningSessionsSynchronously(upTo: maxSessionID)
        syncCancellationWatermarkFromLock()
        let activeProtected: Bool
        if activeSessionIsExplicit {
            activeProtected = (activeListeningSessionID > maxSessionID)
        } else if let floor = activeAnonymousCutoffFloor {
            activeProtected = (floor >= maxSessionID)
        } else {
            activeProtected = false
        }
        let pendingProtected: Bool
        if pendingSessionIsExplicit {
            pendingProtected = (pendingStartingListeningSessionID > maxSessionID)
        } else if let floor = pendingAnonymousCutoffFloor {
            pendingProtected = (floor >= maxSessionID)
        } else {
            pendingProtected = false
        }
        guard !activeProtected && !pendingProtected else {
            return
        }
        let hasAnythingToStop = listening
            || activeListeningSessionID > 0
            || pendingStartingListeningSessionID > 0
            || activeAnonymousCutoffFloor != nil
            || pendingAnonymousCutoffFloor != nil
        guard hasAnythingToStop else {
            return
        }
        await stopListening()
    }

    public func stopListening(ifMatchingSessionID sessionID: UInt64) async {
        guard sessionID > 0 else { return }
        let matchesActive = (activeSessionIsExplicit && activeListeningSessionID == sessionID)
        let matchesPending = (pendingSessionIsExplicit && pendingStartingListeningSessionID == sessionID)
        let didStopRunningDriver = hardwareCaptureGate.cancelFutureStartsUpToAndStopIfMatching(
            sessionID: sessionID,
            matchesActiveOrPending: matchesActive || matchesPending,
            driver: microphoneDriver
        )
        syncCancellationWatermarkFromLock()
        guard matchesActive || matchesPending else {
            return
        }
        await stopListeningInternal(
            skipDriverStopIfAlreadyIdle: didStopRunningDriver,
            prunedExactExplicitSessionID: sessionID
        )
    }

    public func setMicrophoneMuted(_ isMuted: Bool) async {
        if isMuted {
            listeningControlGeneration &+= 1
            pendingSessionIsExplicit = false
            pendingStartingListeningSessionID = 0
            pendingAnonymousCutoffFloor = nil
            microphoneMuted = true
            liveUtteranceGeneration &+= 1
            syncActiveFeedGateLock()
            invalidateSilenceEndpointTimer()
            stopHardwareMicrophoneCapture()
            await cancelActiveLiveUtterance()
            return
        }
        guard microphoneMuted else { return }
        listeningControlGeneration &+= 1
        pendingSessionIsExplicit = false
        pendingStartingListeningSessionID = 0
        pendingAnonymousCutoffFloor = nil
        let myControlGen = listeningControlGeneration
        let failureSessionID = activeListeningSessionID
        syncActiveFeedGateLock()
        guard listening else {
            microphoneMuted = false
            return
        }
        let targetLocale = activeLocaleIdentifier
        let entrySessionID = activeListeningSessionID
        let entryIsExplicit = activeSessionIsExplicit
        let entryAnonymousFloor = activeAnonymousCutoffFloor
        let clearCancelledSessionState = {
            self.listening = false
            self.activeListeningSessionID = 0
            self.activeSessionIsExplicit = false
            self.activeAnonymousCutoffFloor = nil
            self.syncActiveFeedGateLock()
            self.stopHardwareMicrophoneCapture()
        }
        guard !isActiveSessionStoppedSynchronously(
            listeningSessionID: entrySessionID,
            isExplicit: entryIsExplicit,
            anonymousFloor: entryAnonymousFloor
        ) else {
            clearCancelledSessionState()
            return
        }
        do {
            try await validateTranscriberAndLocaleInstalled(localeIdentifier: targetLocale)
            guard listeningControlGeneration == myControlGen, listening else { return }
            guard !isActiveSessionStoppedSynchronously(
                listeningSessionID: entrySessionID,
                isExplicit: entryIsExplicit,
                anonymousFloor: entryAnonymousFloor
            ) else {
                clearCancelledSessionState()
                return
            }
            try await ensurePrewarmedSession(
                for: targetLocale,
                expectedControlGeneration: myControlGen
            )
            guard listeningControlGeneration == myControlGen, listening else { return }
            guard !isActiveSessionStoppedSynchronously(
                listeningSessionID: entrySessionID,
                isExplicit: entryIsExplicit,
                anonymousFloor: entryAnonymousFloor
            ) else {
                clearCancelledSessionState()
                return
            }
            if currentCaptureMode == .liveMicrophone {
                let didStart = try startHardwareMicrophoneCaptureIfNotCancelled(
                    controlGeneration: myControlGen,
                    sessionID: entrySessionID,
                    isExplicit: entryIsExplicit,
                    anonymousFloor: entryAnonymousFloor,
                    isNewStart: false
                )
                guard didStart,
                      listeningControlGeneration == myControlGen,
                      listening,
                      !isActiveSessionStoppedSynchronously(
                          listeningSessionID: entrySessionID,
                          isExplicit: entryIsExplicit,
                          anonymousFloor: entryAnonymousFloor
                      ) else {
                    if listeningControlGeneration == myControlGen {
                        clearCancelledSessionState()
                    }
                    return
                }
            }
            guard listeningControlGeneration == myControlGen,
                  listening,
                  !isActiveSessionStoppedSynchronously(
                      listeningSessionID: entrySessionID,
                      isExplicit: entryIsExplicit,
                      anonymousFloor: entryAnonymousFloor
                  ) else {
                if listeningControlGeneration == myControlGen {
                    clearCancelledSessionState()
                }
                return
            }
            microphoneMuted = false
        } catch {
            guard listeningControlGeneration == myControlGen else { return }
            let cancelledSynchronously = isActiveSessionStoppedSynchronously(
                listeningSessionID: entrySessionID,
                isExplicit: entryIsExplicit,
                anonymousFloor: entryAnonymousFloor
            )
            clearCancelledSessionState()
            if cancelledSynchronously {
                return
            }
            eventContinuation.yield(
                .failure(
                    Self.mapToSpeechInputFailure(error),
                    listeningSessionID: failureSessionID
                )
            )
        }
    }

    public func feedPCMChunks(_ request: PCMChunkFeedRequest) async throws -> SpeechFeedSummary {
        let startControlGen = listeningControlGeneration
        let failureSessionID = activeListeningSessionID
        let eventSessionID: UInt64? = failureSessionID
        liveUtteranceGeneration &+= 1
        let feedUtteranceGen = liveUtteranceGeneration
        syncActiveFeedGateLock()
        invalidateSilenceEndpointTimer()
        let requestedLocale = Self.resolveCanonicalLocale(request.localeIdentifier, fallback: activeLocaleIdentifier)
        let staleUtterance = activeLiveUtterance
        activeLiveUtterance = nil
        if currentCaptureMode == .pcmEvaluationOnly {
            stopHardwareMicrophoneCapture()
        }
        if let staleUtterance {
            await staleUtterance.session.cancel()
        }

        let isFeedCurrent: () -> Bool = {
            self.listeningControlGeneration == startControlGen
                && self.activeListeningSessionID == failureSessionID
                && self.liveUtteranceGeneration == feedUtteranceGen
        }
        let gateLock = activeFeedGateLock
        let localContinuation = eventContinuation
        let isGateCurrent: @Sendable () -> Bool = {
            gateLock.withLock { gate in
                gate.controlGen == startControlGen
                    && gate.sessionID == failureSessionID
                    && gate.utteranceGen == feedUtteranceGen
            }
        }
        let yieldIfGateCurrent: @Sendable (SpeechInputEvent) -> Bool = { event in
            gateLock.withLock { gate in
                guard gate.controlGen == startControlGen,
                      gate.sessionID == failureSessionID,
                      gate.utteranceGen == feedUtteranceGen else {
                    return false
                }
                localContinuation.yield(event)
                return true
            }
        }

        let feeder = PCMChunkFeeder(clock: clock)
        let samples16kHz: [Float]
        let session: any PreparedSpeechTranscriberSession
        do {
            guard isFeedCurrent() else {
                throw CancellationError()
            }
            try await validateTranscriberAndLocaleInstalled(localeIdentifier: requestedLocale)
            guard isFeedCurrent() else {
                throw CancellationError()
            }
            samples16kHz = try feeder.loadMonoFloat32Samples16kHz(from: request)
            guard isFeedCurrent() else {
                throw CancellationError()
            }
            session = try await takeOrRotatePrewarmedSession(
                for: requestedLocale,
                expectedControlGeneration: startControlGen,
                expectedListeningSessionID: failureSessionID,
                expectedUtteranceGeneration: feedUtteranceGen
            )
            guard isFeedCurrent() else {
                await session.cancel()
                throw CancellationError()
            }
            activeLocaleIdentifier = requestedLocale
        } catch is CancellationError where !isFeedCurrent() {
            throw CancellationError()
        } catch {
            let failure = Self.mapToSpeechInputFailure(error)
            if isFeedCurrent() {
                _ = yieldIfGateCurrent(
                    .failure(
                        failure,
                        listeningSessionID: eventSessionID
                    )
                )
            }
            throw failure
        }

        let utteranceID = request.utteranceID
        let tracker = VolatileFeedTracker(initialSpeechStartTicks: clock.nowTicks())
        let localClock = clock
        let beforeVolatileYieldHook = beforeVolatileYieldForTesting
        let beforeSpeechStartedYieldHook = beforeSpeechStartedYieldForTesting

        do {
            try await session.beginStreaming { volatileText in
                guard isGateCurrent() else { return }
                let trimmed = volatileText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                let emittedTicks = localClock.nowTicks()
                let onsetTicks = tracker.recordVolatile(text: trimmed, emittedTicks: emittedTicks)
                let event = SpeechInputEvent.transcript(
                    SpeechTranscriptSegment(
                        utteranceID: utteranceID, text: trimmed, isFinal: false,
                        localeIdentifier: requestedLocale, speechStartContinuousTicks: onsetTicks,
                        emittedAtContinuousTicks: emittedTicks,
                        listeningSessionID: eventSessionID
                    )
                )
                beforeVolatileYieldHook?()
                _ = yieldIfGateCurrent(event)
            }
            guard isFeedCurrent() else {
                throw CancellationError()
            }

            let timing = try await feeder.streamChunks(
                samples16kHz: samples16kHz,
                chunkDurationMs: request.chunkDurationMs,
                realTimePaced: request.realTimePaced,
                clause1EndOffsetMs: request.clause1EndOffsetMs
            ) { chunkSlice, chunkIndex, emittedTicks in
                guard isGateCurrent() else {
                    throw CancellationError()
                }
                if chunkIndex == 0 {
                    tracker.updateSpeechStartTicks(emittedTicks)
                    let event = SpeechInputEvent.speechStarted(
                        utteranceID: utteranceID,
                        localeIdentifier: requestedLocale,
                        atContinuousTicks: emittedTicks,
                        listeningSessionID: eventSessionID
                    )
                    await beforeSpeechStartedYieldHook?()
                    guard yieldIfGateCurrent(event) else {
                        throw CancellationError()
                    }
                }
                guard isGateCurrent() else {
                    throw CancellationError()
                }
                try await session.appendMonoFloat32Samples(chunkSlice, sampleRateHz: PCMChunkFeedRequest.canonicalSampleRateHz)
            }

            guard isFeedCurrent() else {
                throw CancellationError()
            }
            let rawFinal = try await session.finishAndAwaitFinalTranscript()
            guard isFeedCurrent() else {
                throw CancellationError()
            }
            let finalResultTicks = clock.nowTicks()
            let volatileSnapshot = tracker.snapshot()
            let resolvedFinal = rawFinal.trimmingCharacters(in: .whitespacesAndNewlines)

            if !resolvedFinal.isEmpty {
                guard yieldIfGateCurrent(
                    .transcript(
                        SpeechTranscriptSegment(
                            utteranceID: utteranceID, text: resolvedFinal, isFinal: true,
                            localeIdentifier: requestedLocale, speechStartContinuousTicks: timing.speechStartTicks,
                            emittedAtContinuousTicks: finalResultTicks, audioEndContinuousTicks: timing.feedCompletedTicks,
                            listeningSessionID: eventSessionID
                        )
                    )
                ) else {
                    throw CancellationError()
                }
            }
            guard yieldIfGateCurrent(
                .utteranceEnded(
                    utteranceID: utteranceID,
                    atContinuousTicks: finalResultTicks,
                    listeningSessionID: eventSessionID
                )
            ) else {
                throw CancellationError()
            }

            if listening && !microphoneMuted && isFeedCurrent() {
                try? await ensurePrewarmedSession(
                    for: requestedLocale,
                    expectedControlGeneration: startControlGen
                )
            }

            return SpeechFeedSummary(
                utteranceID: utteranceID, localeIdentifier: requestedLocale,
                speechStartContinuousTicks: timing.speechStartTicks,
                clause1EndContinuousTicks: timing.clause1EndTicks,
                feedCompletedContinuousTicks: timing.feedCompletedTicks,
                firstVolatileContinuousTicks: volatileSnapshot.firstVolatileTicks,
                finalResultContinuousTicks: finalResultTicks,
                volatileEmissionCount: volatileSnapshot.volatileCount,
                finalTranscript: resolvedFinal
            )
        } catch is CancellationError where !isFeedCurrent() {
            await session.cancel()
            throw CancellationError()
        } catch {
            await session.cancel()
            let failure = Self.mapToSpeechInputFailure(error)
            if isFeedCurrent() {
                let yielded = yieldIfGateCurrent(
                    .failure(
                        failure,
                        listeningSessionID: eventSessionID
                    )
                )
                if yielded && listening {
                    stopHardwareMicrophoneCapture()
                    listening = false
                    activeListeningSessionID = 0
                    activeSessionIsExplicit = false
                    activeAnonymousCutoffFloor = nil
                    syncActiveFeedGateLock()
                }
            }
            throw failure
        }
    }

    // MARK: - Live Hardware Microphone Pipeline & 650 ms Silence Endpointer

    private func startHardwareMicrophoneCaptureIfNotCancelled(
        controlGeneration: UInt64,
        sessionID: UInt64,
        isExplicit: Bool,
        anonymousFloor: UInt64?,
        isNewStart: Bool
    ) throws -> Bool {
        let session = HardwareCaptureSessionIdentity(
            listeningSessionID: sessionID,
            isExplicit: isExplicit,
            anonymousFloor: anonymousFloor
        )
        let (chunkStream, chunkContinuation) = AsyncStream.makeStream(of: CapturedPCMChunk.self)
        let consumerTask = Task { [weak self] in
            for await chunk in chunkStream {
                guard let self, !Task.isCancelled else { break }
                await self.processLiveMicrophoneChunk(chunk, expectedControlGeneration: controlGeneration)
            }
        }

        do {
            let result = try hardwareCaptureGate.tryStartCapture(
                session: session,
                isNewStart: isNewStart,
                driver: microphoneDriver,
                chunkDurationMs: Self.liveChunkDurationMs,
                enableVoiceProcessingAEC: true
            ) { chunk in
                chunkContinuation.yield(chunk)
            }
            switch result {
            case .cancelled:
                consumerTask.cancel()
                chunkContinuation.finish()
                return false
            case .alreadyRunning:
                consumerTask.cancel()
                chunkContinuation.finish()
                return true
            case .started:
                liveChunkConsumerTask?.cancel()
                liveChunkContinuation?.finish()
                self.liveChunkContinuation = chunkContinuation
                self.liveChunkConsumerTask = consumerTask
                return true
            }
        } catch {
            consumerTask.cancel()
            chunkContinuation.finish()
            throw error
        }
    }

    private func stopHardwareMicrophoneCapture(skipDriverStopIfAlreadyIdle: Bool = false) {
        hardwareCaptureGate.stopCapture(
            driver: microphoneDriver,
            skipIfAlreadyIdle: skipDriverStopIfAlreadyIdle
        )
        liveChunkConsumerTask?.cancel()
        liveChunkConsumerTask = nil
        liveChunkContinuation?.finish()
        liveChunkContinuation = nil
    }

    private func processLiveMicrophoneChunk(_ chunk: CapturedPCMChunk, expectedControlGeneration: UInt64) async {
        guard listeningControlGeneration == expectedControlGeneration,
              currentCaptureMode == .liveMicrophone else { return }
        liveMicChunkCounter &+= 1
        guard listening, !microphoneMuted, !chunk.monoFloat32Samples.isEmpty else { return }

        var activeCallGeneration: UInt64?
        var errorControlGen: UInt64?
        var errorSessionID: UInt64?
        do {
            if activeLiveUtterance == nil {
                guard chunk.rmsDBFS >= Self.speechOnsetThresholdDBFS else { return }
                let myControlGen = listeningControlGeneration
                let sessionID = activeListeningSessionID
                errorControlGen = myControlGen
                errorSessionID = sessionID
                let locale = activeLocaleIdentifier
                liveUtteranceGeneration &+= 1
                syncActiveFeedGateLock()
                invalidateSilenceEndpointTimer()
                let myGeneration = liveUtteranceGeneration
                activeCallGeneration = myGeneration
                let session = try await takeOrRotatePrewarmedSession(
                    for: locale,
                    expectedControlGeneration: myControlGen,
                    expectedListeningSessionID: sessionID,
                    expectedUtteranceGeneration: myGeneration
                )
                guard liveUtteranceGeneration == myGeneration,
                      listeningControlGeneration == myControlGen,
                      activeListeningSessionID == sessionID,
                      currentCaptureMode == .liveMicrophone,
                      listening,
                      !microphoneMuted,
                      activeLiveUtterance == nil else {
                    await session.cancel()
                    return
                }
                let utteranceID = UUID()
                let onsetTicks = chunk.capturedAtContinuousTicks

                activeLiveUtterance = ActiveLiveMicrophoneUtterance(
                    utteranceID: utteranceID,
                    generation: myGeneration,
                    controlGeneration: myControlGen,
                    listeningSessionID: sessionID,
                    localeIdentifier: locale,
                    speechStartTicks: onsetTicks,
                    session: session
                )
                eventContinuation.yield(
                    .speechStarted(
                        utteranceID: utteranceID,
                        localeIdentifier: locale,
                        atContinuousTicks: onsetTicks,
                        listeningSessionID: sessionID
                    )
                )

                try await session.beginStreaming { [weak self] volatileText in
                    guard let self else { return }
                    Task {
                        await self.handleLiveVolatileTranscript(
                            utteranceID: utteranceID,
                            generation: myGeneration,
                            volatileText: volatileText
                        )
                    }
                }
                guard liveUtteranceGeneration == myGeneration,
                      listeningControlGeneration == myControlGen,
                      activeListeningSessionID == sessionID,
                      currentCaptureMode == .liveMicrophone,
                      listening,
                      !microphoneMuted,
                      activeLiveUtterance?.utteranceID == utteranceID,
                      activeLiveUtterance?.generation == myGeneration else {
                    await session.cancel()
                    return
                }
                try await session.appendMonoFloat32Samples(chunk.monoFloat32Samples[...], sampleRateHz: chunk.sampleRateHz)
                return
            }

            guard var initialLive = activeLiveUtterance else { return }
            let myGeneration = initialLive.generation
            let myUtteranceID = initialLive.utteranceID
            let myControlGen = initialLive.controlGeneration
            let sessionID = initialLive.listeningSessionID
            activeCallGeneration = myGeneration
            errorControlGen = myControlGen
            errorSessionID = sessionID
            guard liveUtteranceGeneration == myGeneration,
                  listeningControlGeneration == myControlGen,
                  activeListeningSessionID == sessionID else { return }

            let isLoudSpeech = chunk.rmsDBFS >= Self.silenceEndpointThresholdDBFS
            if isLoudSpeech {
                initialLive.trailingSilenceActive = false
                activeLiveUtterance = initialLive
                invalidateSilenceEndpointTimer()
            }
            let timerGenAtAppend = silenceTimerGeneration
            try await initialLive.session.appendMonoFloat32Samples(chunk.monoFloat32Samples[...], sampleRateHz: chunk.sampleRateHz)

            guard liveUtteranceGeneration == myGeneration,
                  listeningControlGeneration == myControlGen,
                  activeListeningSessionID == sessionID,
                  listening,
                  !microphoneMuted,
                  var live = activeLiveUtterance,
                  live.utteranceID == myUtteranceID,
                  live.generation == myGeneration else {
                return
            }
            if isLoudSpeech {
                if silenceTimerGeneration == timerGenAtAppend {
                    live.trailingSilenceActive = false
                    activeLiveUtterance = live
                    if silenceEndpointTask != nil {
                        invalidateSilenceEndpointTimer()
                    }
                }
            } else if silenceTimerGeneration == timerGenAtAppend {
                live.trailingSilenceActive = true
                activeLiveUtterance = live
                armSilenceEndpointTimerIfNeeded(for: live.utteranceID, generation: live.generation)
            }
        } catch is CancellationError where activeCallGeneration != nil && liveUtteranceGeneration != activeCallGeneration {
            return
        } catch {
            if let activeCallGeneration, liveUtteranceGeneration != activeCallGeneration {
                return
            }
            guard let myControlGen = errorControlGen,
                  let sessionID = errorSessionID,
                  listeningControlGeneration == myControlGen,
                  activeListeningSessionID == sessionID else {
                return
            }
            await handleLiveStreamAnalyzerError(
                error,
                sessionID: sessionID,
                expectedControlGeneration: myControlGen
            )
        }
    }

    private func handleLiveVolatileTranscript(
        utteranceID: UUID,
        generation: UInt64,
        volatileText: String
    ) async {
        let trimmed = volatileText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              liveUtteranceGeneration == generation,
              listening,
              !microphoneMuted,
              var live = activeLiveUtterance,
              live.utteranceID == utteranceID,
              live.generation == generation,
              live.controlGeneration == listeningControlGeneration,
              live.listeningSessionID == activeListeningSessionID else {
            return
        }

        let isNewText = (live.latestVolatileText != trimmed)
        live.latestVolatileText = trimmed
        let shouldArmSilence = live.trailingSilenceActive
        activeLiveUtterance = live

        if isNewText {
            eventContinuation.yield(
                .transcript(
                    SpeechTranscriptSegment(
                        utteranceID: utteranceID, text: trimmed, isFinal: false,
                        localeIdentifier: live.localeIdentifier, speechStartContinuousTicks: live.speechStartTicks,
                        emittedAtContinuousTicks: clock.nowTicks(),
                        listeningSessionID: live.listeningSessionID
                    )
                )
            )
        }
        if shouldArmSilence {
            armSilenceEndpointTimerIfNeeded(for: utteranceID, generation: generation)
        }
    }

    private func invalidateSilenceEndpointTimer() {
        silenceTimerGeneration &+= 1
        silenceEndpointTask?.cancel()
        silenceEndpointTask = nil
    }

    private func armSilenceEndpointTimerIfNeeded(for utteranceID: UUID, generation: UInt64) {
        guard silenceEndpointTask == nil else { return }
        let timerGen = silenceTimerGeneration
        let localClock = clock
        let silenceDurationNs = endpointSilenceDurationNs
        silenceEndpointTask = Task { [weak self] in
            do {
                try await localClock.sleep(nanoseconds: silenceDurationNs)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            await self.finalizeLiveUtteranceOnSilenceTimeout(
                utteranceID: utteranceID,
                generation: generation,
                timerGeneration: timerGen
            )
        }
    }

    private func finalizeLiveUtteranceOnSilenceTimeout(
        utteranceID: UUID,
        generation: UInt64,
        timerGeneration: UInt64
    ) async {
        guard liveUtteranceGeneration == generation,
              silenceTimerGeneration == timerGeneration,
              let live = activeLiveUtterance,
              live.utteranceID == utteranceID,
              live.generation == generation,
              live.controlGeneration == listeningControlGeneration,
              live.listeningSessionID == activeListeningSessionID,
              live.trailingSilenceActive else {
            return
        }
        let myGeneration = live.generation
        let myControlGen = live.controlGeneration
        let sessionID = live.listeningSessionID
        activeLiveUtterance = nil
        silenceTimerGeneration &+= 1
        silenceEndpointTask = nil
        let audioEndTicks = clock.nowTicks()

        do {
            let rawFinal = try await live.session.finishAndAwaitFinalTranscript()
            guard liveUtteranceGeneration == myGeneration,
                  listeningControlGeneration == myControlGen,
                  activeListeningSessionID == sessionID,
                  listening,
                  !microphoneMuted else {
                return
            }
            let resolvedFinal = rawFinal.trimmingCharacters(in: .whitespacesAndNewlines)
            let emittedTicks = clock.nowTicks()

            if !resolvedFinal.isEmpty {
                eventContinuation.yield(
                    .transcript(
                        SpeechTranscriptSegment(
                            utteranceID: live.utteranceID, text: resolvedFinal, isFinal: true,
                            localeIdentifier: live.localeIdentifier, speechStartContinuousTicks: live.speechStartTicks,
                            emittedAtContinuousTicks: emittedTicks, audioEndContinuousTicks: audioEndTicks,
                            listeningSessionID: sessionID
                        )
                    )
                )
            }
            eventContinuation.yield(
                .utteranceEnded(
                    utteranceID: live.utteranceID,
                    atContinuousTicks: emittedTicks,
                    listeningSessionID: sessionID
                )
            )

            if liveUtteranceGeneration == myGeneration,
               listeningControlGeneration == myControlGen,
               activeListeningSessionID == sessionID,
               listening,
               !microphoneMuted {
                try await ensurePrewarmedSession(
                    for: activeLocaleIdentifier,
                    expectedControlGeneration: myControlGen
                )
            }
        } catch {
            guard liveUtteranceGeneration == myGeneration,
                  listeningControlGeneration == myControlGen,
                  activeListeningSessionID == sessionID else {
                return
            }
            await handleLiveStreamAnalyzerError(
                error,
                sessionID: sessionID,
                expectedControlGeneration: myControlGen
            )
        }
    }

    private func handleLiveStreamAnalyzerError(
        _ error: Error,
        sessionID: UInt64,
        expectedControlGeneration: UInt64
    ) async {
        guard listeningControlGeneration == expectedControlGeneration,
              activeListeningSessionID == sessionID else {
            return
        }
        listeningControlGeneration &+= 1
        pendingSessionIsExplicit = false
        pendingStartingListeningSessionID = 0
        pendingAnonymousCutoffFloor = nil
        let myControlGen = listeningControlGeneration
        listening = false
        activeListeningSessionID = 0
        activeSessionIsExplicit = false
        activeAnonymousCutoffFloor = nil
        syncActiveFeedGateLock()
        stopHardwareMicrophoneCapture()
        let prewarmedToCancel = prewarmedSession
        prewarmedSession = nil
        await cancelActiveLiveUtterance()
        await prewarmedToCancel?.cancel()
        guard listeningControlGeneration == myControlGen else { return }
        eventContinuation.yield(
            .failure(
                Self.mapToSpeechInputFailure(error),
                listeningSessionID: sessionID
            )
        )
    }

    private func cancelActiveLiveUtterance() async {
        liveUtteranceGeneration &+= 1
        syncActiveFeedGateLock()
        invalidateSilenceEndpointTimer()
        if let active = activeLiveUtterance {
            activeLiveUtterance = nil
            await active.session.cancel()
        }
    }

    private func syncActiveFeedGateLock() {
        let controlGen = listeningControlGeneration
        let sessionID = activeListeningSessionID
        let utteranceGen = liveUtteranceGeneration
        activeFeedGateLock.withLock { gate in
            gate.controlGen = controlGen
            gate.sessionID = sessionID
            gate.utteranceGen = utteranceGen
        }
    }

    // MARK: - Pre-Warmed Analyzer Management & Locale Rotation

    private func validateTranscriberAndLocaleInstalled(localeIdentifier: String) async throws {
        guard sessionDriver.isTranscriberAvailable() else {
            throw SpeechInputFailure.transcriberUnavailable("On-device SpeechTranscriber is unavailable on this Mac.")
        }
        let installed = await assetManager.installedLocales()
        guard LiveSpeechAssetManager.containsLocale(localeIdentifier, in: installed) else {
            throw SpeechInputFailure.speechPackMissing(localeIdentifier: localeIdentifier)
        }
    }

    private func ensurePrewarmedSession(
        for localeIdentifier: String,
        expectedControlGeneration: UInt64? = nil
    ) async throws {
        if let existing = prewarmedSession {
            if existing.localeIdentifier == localeIdentifier { return }
            prewarmedSession = nil
            await existing.cancel()
            if let expectedControlGeneration, listeningControlGeneration != expectedControlGeneration {
                return
            }
        }
        let prepared = try await sessionDriver.prepareSession(localeIdentifier: localeIdentifier)
        if let expectedControlGeneration, listeningControlGeneration != expectedControlGeneration {
            await prepared.cancel()
            return
        }
        if let newerExisting = prewarmedSession {
            if newerExisting.localeIdentifier == localeIdentifier {
                await prepared.cancel()
                return
            }
            prewarmedSession = prepared
            await newerExisting.cancel()
            return
        }
        prewarmedSession = prepared
    }

    private func takeOrRotatePrewarmedSession(
        for localeIdentifier: String,
        expectedControlGeneration: UInt64,
        expectedListeningSessionID: UInt64,
        expectedUtteranceGeneration: UInt64
    ) async throws -> any PreparedSpeechTranscriberSession {
        func isCurrent() -> Bool {
            listeningControlGeneration == expectedControlGeneration
                && activeListeningSessionID == expectedListeningSessionID
                && liveUtteranceGeneration == expectedUtteranceGeneration
        }
        guard isCurrent() else {
            throw CancellationError()
        }
        if let existing = prewarmedSession {
            prewarmedSession = nil
            if existing.localeIdentifier == localeIdentifier {
                return existing
            }
            await existing.cancel()
            guard isCurrent() else {
                throw CancellationError()
            }
        }
        let prepared = try await sessionDriver.prepareSession(localeIdentifier: localeIdentifier)
        guard isCurrent() else {
            await prepared.cancel()
            throw CancellationError()
        }
        return prepared
    }

    private func teardownPrewarmedSession() async {
        if let existing = prewarmedSession {
            prewarmedSession = nil
            await existing.cancel()
        }
    }

    private static func resolveCanonicalLocale(_ raw: String, fallback: String) -> String {
        let canonical = LiveSpeechAssetManager.canonicalLocaleIdentifier(raw)
        if !canonical.isEmpty { return canonical }
        let fallbackCanonical = LiveSpeechAssetManager.canonicalLocaleIdentifier(fallback)
        return fallbackCanonical.isEmpty ? "ja_JP" : fallbackCanonical
    }

    private static func mapToSpeechInputFailure(_ error: Error) -> SpeechInputFailure {
        if let typed = error as? SpeechInputFailure { return typed }
        let detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return .transcriberUnavailable(detail.isEmpty ? String(describing: error) : detail)
    }
}
