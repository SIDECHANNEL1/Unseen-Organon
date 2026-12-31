import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import SkydiveCore

// MARK: - Internal @Generable Projections (Confined to AppleFMBackend.swift)

@Generable(description: "Non-destructive screen overlay annotation specification.")
struct FMAnnotationProjection: Sendable, Equatable {
    @Guide(description: "Unique annotation identifier such as 'a1'.")
    var id: String

    @Guide(
        description: "Overlay shape kind.",
        .anyOf(["circle", "arrow", "box", "label", "colorSwatch"])
    )
    var shape: String

    @Guide(description: "Optional grounded candidate ID such as '#e1' or '#o1'.")
    var targetCandidateID: String?

    @Guide(description: "Optional normalized ROI X coordinate in 0.0...1.0.")
    var normalizedX: Double?

    @Guide(description: "Optional normalized ROI Y coordinate in 0.0...1.0.")
    var normalizedY: Double?

    @Guide(description: "Optional normalized ROI width in 0.0...1.0.")
    var normalizedWidth: Double?

    @Guide(description: "Optional normalized ROI height in 0.0...1.0.")
    var normalizedHeight: Double?

    @Guide(description: "Optional foreground hex colour such as '#38d9f5'.")
    var colorHex: String?

    @Guide(description: "Optional background hex colour such as '#0d131a'.")
    var backgroundHex: String?

    @Guide(description: "Optional short callout label text.")
    var text: String?

    func toCoreAnnotationSpec() throws -> AnnotationSpec {
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw ProviderError.invalidStructuredOutput("Annotation id must not be empty.")
        }
        guard let parsedShape = AnnotationSpec.Shape(rawValue: shape) else {
            throw ProviderError.invalidStructuredOutput("Unsupported annotation shape: \(shape)")
        }

        let rect: CGRect?
        if let x = normalizedX, let y = normalizedY, let w = normalizedWidth, let h = normalizedHeight {
            guard x.isFinite, y.isFinite, w.isFinite, h.isFinite else {
                throw ProviderError.invalidStructuredOutput("Annotation normalizedRect contains non-finite numbers.")
            }
            rect = CGRect(x: x, y: y, width: w, height: h)
        } else {
            rect = nil
        }

        let cleanedTarget = targetCandidateID?.trimmingCharacters(in: .whitespacesAndNewlines)
        return AnnotationSpec(
            id: trimmedID,
            shape: parsedShape,
            targetCandidateID: (cleanedTarget?.isEmpty == false) ? cleanedTarget : nil,
            normalizedRect: rect,
            colorHex: nonEmptyTrimmed(colorHex),
            backgroundHex: nonEmptyTrimmed(backgroundHex),
            text: nonEmptyTrimmed(text)
        )
    }
}

@Generable(description: "Flat action parameters for desktop motor execution.")
struct FMActionParametersProjection: Sendable, Equatable {
    @Guide(description: "Text value to type or assign.")
    var text: String?

    @Guide(description: "Keyboard shortcut combo such as 'cmd+s'.")
    var keyCombo: String?

    @Guide(description: "Horizontal scroll delta in Quartz points.")
    var scrollDeltaXPt: Double?

    @Guide(description: "Vertical scroll delta in Quartz points.")
    var scrollDeltaYPt: Double?

    @Guide(description: "Destination candidate ID for drag operations.")
    var dragToCandidateID: String?

    @Guide(description: "Destination normalized X in 0.0...1.0 for ROI drags.")
    var dragToNormalizedX: Double?

    @Guide(description: "Destination normalized Y in 0.0...1.0 for ROI drags.")
    var dragToNormalizedY: Double?

    @Guide(description: "Target application bundle identifier for activateApp.")
    var bundleIdentifier: String?

    func toCoreActionParameters() -> ActionParameters {
        ActionParameters(
            text: text,
            keyCombo: nonEmptyTrimmed(keyCombo),
            scrollDeltaXPt: scrollDeltaXPt,
            scrollDeltaYPt: scrollDeltaYPt,
            dragToCandidateID: nonEmptyTrimmed(dragToCandidateID),
            dragToNormalizedX: dragToNormalizedX,
            dragToNormalizedY: dragToNormalizedY,
            bundleIdentifier: nonEmptyTrimmed(bundleIdentifier)
        )
    }
}

@Generable(description: "Single grounded desktop motor action.")
struct FMActionProjection: Sendable, Equatable {
    @Guide(description: "Target candidate ID such as '#e1' or '#o2' when targeting a discrete element.")
    var targetCandidateID: String?

    @Guide(description: "ROI crop identifier such as 'roi_current' when using normalized coordinates.")
    var roiCropID: String?

    @Guide(description: "Normalized X coordinate (0.0...1.0) inside roiCropID when no discrete candidate applies.")
    var roiNormalizedX: Double?

    @Guide(description: "Normalized Y coordinate (0.0...1.0) inside roiCropID when no discrete candidate applies.")
    var roiNormalizedY: Double?

    @Guide(
        description: "Motor action kind.",
        .anyOf([
            "click",
            "doubleClick",
            "rightClick",
            "setValue",
            "typeText",
            "shortcut",
            "scroll",
            "drag",
            "activateApp"
        ])
    )
    var kind: String

    @Guide(description: "Optional flat parameters matching the chosen action kind.")
    var parameters: FMActionParametersProjection?

    @Guide(
        description: "Additive consequence classification hint.",
        .anyOf(["none", "externalSend", "publicPublish", "permanentDelete"])
    )
    var modelConsequenceHint: String

    @Guide(description: "Short expected UI delta after executing this action.")
    var expectedDelta: String?

    func toCoreActionSpec() throws -> ActionSpec {
        guard let parsedKind = ActionKind(rawValue: kind) else {
            throw ProviderError.invalidStructuredOutput("Unsupported action kind: \(kind)")
        }
        guard let parsedHint = ConsequenceClass(rawValue: modelConsequenceHint) else {
            throw ProviderError.invalidStructuredOutput(
                "Unsupported modelConsequenceHint: \(modelConsequenceHint)"
            )
        }

        let resolvedTarget: ActionTarget?
        if let candidateID = nonEmptyTrimmed(targetCandidateID) {
            resolvedTarget = .candidateID(candidateID)
        } else if let nx = roiNormalizedX, let ny = roiNormalizedY {
            guard nx.isFinite, ny.isFinite, (0.0...1.0).contains(nx), (0.0...1.0).contains(ny) else {
                throw ProviderError.invalidStructuredOutput(
                    "ROI normalized coordinates must lie within 0.0...1.0."
                )
            }
            let cropID = nonEmptyTrimmed(roiCropID) ?? "roi_current"
            resolvedTarget = .roiPoint(cropID: cropID, nx: nx, ny: ny)
        } else {
            resolvedTarget = nil
        }

        return ActionSpec(
            target: resolvedTarget,
            kind: parsedKind,
            parameters: parameters?.toCoreActionParameters() ?? .empty,
            modelConsequenceHint: parsedHint,
            expectedDelta: nonEmptyTrimmed(expectedDelta)
        )
    }
}

@Generable(description: "Grounded single-step desktop assistant decision.")
struct FMStepDecisionProjection: Sendable, Equatable {
    @Guide(
        description: "Step execution mode.",
        .anyOf(["annotate", "act", "clarify", "done"])
    )
    var mode: String

    @Guide(description: "Concise user-facing reply (at most two sentences).")
    var replyText: String

    @Guide(description: "Optional non-destructive overlay annotations when mode is annotate.")
    var annotations: [FMAnnotationProjection]?

    @Guide(description: "Grounded motor action when mode is act.")
    var action: FMActionProjection?

    func toCoreStepDecision() throws -> StepDecision {
        guard let parsedMode = StepDecision.Mode(rawValue: mode) else {
            throw ProviderError.invalidStructuredOutput("Unsupported StepDecision mode: \(mode)")
        }
        let mappedAnnotations = try annotations?.map { try $0.toCoreAnnotationSpec() }
        let mappedAction = try action?.toCoreActionSpec()

        if parsedMode == .act && mappedAction == nil {
            throw ProviderError.invalidStructuredOutput("StepDecision mode 'act' requires an action.")
        }

        return StepDecision(
            mode: parsedMode,
            replyText: replyText.trimmingCharacters(in: .whitespacesAndNewlines),
            annotations: mappedAnnotations,
            action: mappedAction
        )
    }
}

private func nonEmptyTrimmed(_ text: String?) -> String? {
    guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty else {
        return nil
    }
    return trimmed
}

// MARK: - Runtime Seam for Deterministic Offline Unit Testing

public enum AppleFMDriverEvent: Sendable, Equatable {
    case partialReplyText(String)
    case completed(StepDecision, inputTokens: Int)
}

public protocol AppleFMRuntimeDriving: Sendable {
    func currentAvailability() -> Result<Int?, ModelUnavailableReason>
    func supportsVision() -> Bool
    func countRuntimeTokens(
        systemInstructions: String,
        dynamicPromptText: String,
        roiImagePNG: Data?
    ) async throws -> Int
    func streamTurn(
        systemInstructions: String,
        dynamicPromptText: String,
        roiImagePNG: Data?,
        maxResponseTokens: Int
    ) -> AsyncThrowingStream<AppleFMDriverEvent, Error>
}

/// Production driver backed strictly by on-device `SystemLanguageModel.default` (zero Private Cloud Compute).
public struct SystemLanguageModelDriver: AppleFMRuntimeDriving, Sendable {
    private let availabilityOverride: (any AvailabilityProviding)?

    public init(availabilityOverride: (any AvailabilityProviding)? = nil) {
        self.availabilityOverride = availabilityOverride
    }

    public func currentAvailability() -> Result<Int?, ModelUnavailableReason> {
        if let availabilityOverride {
            switch availabilityOverride.currentAppleFMAvailability() {
            case .success(let rawWindow):
                return .success(ContextBudgeter.normalizedContextWindowTokens(rawWindow))
            case .failure(let reason):
                return .failure(reason)
            }
        }

        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            let normalized = ContextBudgeter.normalizedContextWindowTokens(model.contextSize)
            return .success(normalized)
        case .unavailable(let reason):
            return .failure(Self.mapUnavailableReason(reason))
        }
    }

    public func supportsVision() -> Bool {
        let model = SystemLanguageModel.default
        if case .available = model.availability {
            return model.capabilities.contains(.vision)
        }
        return true
    }

    public func countRuntimeTokens(
        systemInstructions: String,
        dynamicPromptText: String,
        roiImagePNG: Data?
    ) async throws -> Int {
        let model = SystemLanguageModel.default
        let roiCGImage = try AppleFMBackend.decodeInMemoryCGImage(from: roiImagePNG)
        let instructionsTokens = try await model.tokenCount(for: Instructions(systemInstructions))
        let schemaTokens = try await model.tokenCount(for: FMStepDecisionProjection.generationSchema)
        let prompt = Self.makePrompt(dynamicText: dynamicPromptText, roiCGImage: roiCGImage)
        let promptTokens = try await model.tokenCount(for: prompt)
        return instructionsTokens + schemaTokens + promptTokens
    }

    public func streamTurn(
        systemInstructions: String,
        dynamicPromptText: String,
        roiImagePNG: Data?,
        maxResponseTokens: Int
    ) -> AsyncThrowingStream<AppleFMDriverEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let model = SystemLanguageModel.default
                    if case .unavailable(let reason) = model.availability {
                        throw ProviderError.modelUnavailable(Self.mapUnavailableReason(reason))
                    }

                    let roiCGImage = try AppleFMBackend.decodeInMemoryCGImage(from: roiImagePNG)
                    let session = LanguageModelSession(
                        model: model,
                        tools: [],
                        instructions: Instructions(systemInstructions)
                    )
                    let options = GenerationOptions(
                        samplingMode: .greedy,
                        temperature: nil,
                        maximumResponseTokens: max(32, maxResponseTokens),
                        toolCallingMode: .disallowed
                    )
                    let contextOptions = ContextOptions(includeSchemaInPrompt: true)
                    let prompt = Self.makePrompt(dynamicText: dynamicPromptText, roiCGImage: roiCGImage)

                    let stream = session.streamResponse(
                        to: prompt,
                        generating: FMStepDecisionProjection.self,
                        options: options,
                        contextOptions: contextOptions
                    )

                    var lastRawContent: GeneratedContent?
                    var lastInputTokenCount = 0

                    for try await snapshot in stream {
                        try Task.checkCancellation()
                        lastRawContent = snapshot.rawContent
                        lastInputTokenCount = snapshot.usage.input.totalTokenCount
                        if let partialReply = snapshot.content.replyText, !partialReply.isEmpty {
                            continuation.yield(.partialReplyText(partialReply))
                        }
                    }

                    try Task.checkCancellation()
                    guard let finalRawContent = lastRawContent else {
                        throw ProviderError.invalidStructuredOutput(
                            "On-device SystemLanguageModel stream completed without content."
                        )
                    }

                    let finalProjection = try FMStepDecisionProjection(finalRawContent)
                    let decision = try finalProjection.toCoreStepDecision()
                    continuation.yield(.completed(decision, inputTokens: lastInputTokenCount))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.mapFoundationModelsError(error))
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    static func mapUnavailableReason(
        _ reason: SystemLanguageModel.Availability.UnavailableReason
    ) -> ModelUnavailableReason {
        switch reason {
        case .modelNotReady:
            return .modelNotReady
        case .appleIntelligenceNotEnabled:
            return .appleIntelligenceNotEnabled
        case .deviceNotEligible:
            return .deviceNotEligible
        @unknown default:
            return .runtimeMissingOrInvalid
        }
    }

    static func mapFoundationModelsError(_ error: any Error) -> ProviderError {
        if let providerError = error as? ProviderError {
            return providerError
        }
        if error is CancellationError {
            return .cancelled
        }
        if let modelError = error as? SystemLanguageModel.Error {
            switch modelError {
            case .assetsUnavailable:
                return .modelUnavailable(.modelNotReady)
            @unknown default:
                return .modelUnavailable(.modelNotReady)
            }
        }
        if let lmError = error as? LanguageModelError {
            switch lmError {
            case .rateLimited(let info):
                let retryAfter = info.resetDate.map { max(0, $0.timeIntervalSinceNow) }
                return .quotaOrRateLimited(retryAfterSeconds: retryAfter)
            case .contextSizeExceeded(let info):
                return .invalidStructuredOutput(
                    "Apple FM context size exceeded (\(info.tokenCount) > \(info.contextSize))."
                )
            case .guardrailViolation(let info):
                return .invalidStructuredOutput("Apple FM guardrail violation: \(info.debugDescription)")
            case .refusal(let info):
                return .invalidStructuredOutput("Apple FM refusal: \(info.debugDescription)")
            case .unsupportedCapability(let info):
                return .invalidStructuredOutput("Apple FM unsupported capability: \(info.debugDescription)")
            case .unsupportedLanguageOrLocale(let info):
                return .invalidStructuredOutput("Apple FM unsupported locale: \(info.debugDescription)")
            case .unsupportedTranscriptContent(let info):
                return .invalidStructuredOutput("Apple FM unsupported content: \(info.debugDescription)")
            case .unsupportedGenerationGuide(let info):
                return .invalidStructuredOutput("Apple FM unsupported schema guide: \(info.debugDescription)")
            case .timeout(let info):
                return .networkError("Apple FM local inference timed out: \(info.debugDescription)")
            @unknown default:
                return .invalidStructuredOutput(String(describing: lmError))
            }
        }
        if let sessionError = error as? LanguageModelSession.Error {
            return .invalidStructuredOutput("Apple FM session error: \(sessionError.debugDescription)")
        }
        if let parsingError = error as? GeneratedContent.ParsingError {
            return .invalidStructuredOutput("Apple FM structured output parse failed: \(parsingError.debugDescription)")
        }
        return .invalidStructuredOutput(String(describing: error))
    }

    private static func makePrompt(dynamicText: String, roiCGImage: CGImage?) -> Prompt {
        if let roiCGImage {
            let attachment = Attachment(roiCGImage, orientation: .up).label("roi_current")
            return Prompt {
                dynamicText
                attachment
            }
        }
        return Prompt(dynamicText)
    }
}

// MARK: - AppleFMBackend Actor

public actor AppleFMBackend: ModelBackend {
    public static let minimumInterTurnFloorNanoseconds: UInt64 = 250_000_000 // 250 ms

    public nonisolated let id: BackendID = .appleFoundationModels
    public nonisolated let latencyClass: BackendLatencyClass = .classBLocalOrFM

    private let driver: any AppleFMRuntimeDriving
    private let interTurnFloorNs: UInt64
    private let monotonicNowNs: @Sendable () -> UInt64
    private let sleepNs: @Sendable (UInt64) async throws -> Void

    private var tailTurnTask: Task<Void, Never>?
    private var activeTurnTask: Task<Void, Never>?
    private var lastTurnCompletedAtNs: UInt64?

    public init() {
        self.driver = SystemLanguageModelDriver()
        self.interTurnFloorNs = Self.minimumInterTurnFloorNanoseconds
        self.monotonicNowNs = { MonotonicTime.nowNanoseconds() }
        self.sleepNs = { nanoseconds in
            if nanoseconds > 0 {
                try await Task.sleep(for: .nanoseconds(nanoseconds))
            }
        }
    }

    public init(availabilityProvider: any AvailabilityProviding) {
        self.driver = SystemLanguageModelDriver(availabilityOverride: availabilityProvider)
        self.interTurnFloorNs = Self.minimumInterTurnFloorNanoseconds
        self.monotonicNowNs = { MonotonicTime.nowNanoseconds() }
        self.sleepNs = { nanoseconds in
            if nanoseconds > 0 {
                try await Task.sleep(for: .nanoseconds(nanoseconds))
            }
        }
    }

    public init(
        driver: any AppleFMRuntimeDriving,
        interTurnFloorNanoseconds: UInt64 = AppleFMBackend.minimumInterTurnFloorNanoseconds,
        monotonicNowNs: @escaping @Sendable () -> UInt64 = { MonotonicTime.nowNanoseconds() },
        sleepNs: @escaping @Sendable (UInt64) async throws -> Void = { nanoseconds in
            if nanoseconds > 0 {
                try await Task.sleep(for: .nanoseconds(nanoseconds))
            }
        }
    ) {
        self.driver = driver
        self.interTurnFloorNs = interTurnFloorNanoseconds
        self.monotonicNowNs = monotonicNowNs
        self.sleepNs = sleepNs
    }

    public func probeReadiness() async -> BackendReadiness {
        switch driver.currentAvailability() {
        case .success:
            return .ready
        case .failure(let reason):
            return .unavailable(reason)
        }
    }

    public func capabilities() async -> CapabilityDescriptor {
        let contextWindow: Int?
        switch driver.currentAvailability() {
        case .success(let normalizedSize):
            contextWindow = ContextBudgeter.normalizedContextWindowTokens(normalizedSize)
        case .failure:
            contextWindow = nil
        }

        return CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: driver.supportsVision(),
            acceptsLiveAudio: false,
            acceptsLiveVideo: false,
            supportsModelSpeedTiers: [],
            structuredOutput: .generable,
            supportsStreaming: true,
            contextWindowTokens: contextWindow,
            tokenCounter: .exactRuntime,
            allowsConcurrentTurns: false
        )
    }

    public func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        var modalities: Set<TransmittedModality> = [
            .systemPrompt,
            .userTranscript,
            .axOcrCandidates
        ]
        if activeCustomRuleCount > 0 {
            modalities.insert(.customInstructions)
        }
        if imageAttached {
            modalities.insert(.stillImageROI)
        }

        return ProvenanceBadge(
            brainLabel: "Apple FM -> This Mac",
            payerLabel: "Local Hardware",
            transmittedModalities: modalities,
            transmitsExternally: false,
            activeCustomRuleCount: activeCustomRuleCount
        )
    }

    public func countTokens(for payload: PromptPayload) async -> Int {
        guard case .success = driver.currentAvailability() else {
            return ContextBudgeter.estimateTokensHeuristically(for: payload)
        }

        let rendered = PromptRenderer.render(payload: payload, includeSchemaGuidance: false)
        do {
            let exact = try await driver.countRuntimeTokens(
                systemInstructions: rendered.stablePrefix,
                dynamicPromptText: rendered.dynamicObservationSection,
                roiImagePNG: payload.roiImagePNG
            )
            return max(1, exact)
        } catch {
            return ContextBudgeter.estimateTokensHeuristically(for: payload)
        }
    }

    public nonisolated func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let enqueueTask = Task {
                await self.enqueueSingleFlightTurn(
                    request: request,
                    abortToken: abortToken,
                    continuation: continuation
                )
            }
            abortToken.onAbort {
                enqueueTask.cancel()
            }
            continuation.onTermination = { _ in
                enqueueTask.cancel()
            }
        }
    }

    public func cancelActiveTurn() async {
        let active = activeTurnTask
        let tail = tailTurnTask
        active?.cancel()
        tail?.cancel()
        await active?.value
        await tail?.value
    }

    // MARK: - Single-Flight Queue & >= 250 ms Inter-Turn Floor

    private func enqueueSingleFlightTurn(
        request: DecisionRequest,
        abortToken: AbortToken,
        continuation: AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation
    ) async {
        if abortToken.isAborted || Task.isCancelled {
            continuation.finish(throwing: ProviderError.cancelled)
            return
        }

        let previousTail = tailTurnTask
        let turnTask = Task { [self] in
            _ = await previousTail?.value
            await self.runExclusiveTurn(
                request: request,
                abortToken: abortToken,
                continuation: continuation
            )
        }

        tailTurnTask = turnTask
        abortToken.onAbort {
            turnTask.cancel()
        }
        continuation.onTermination = { _ in
            turnTask.cancel()
        }

        await turnTask.value
    }

    private func runExclusiveTurn(
        request: DecisionRequest,
        abortToken: AbortToken,
        continuation: AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation
    ) async {
        if abortToken.isAborted || Task.isCancelled {
            continuation.finish(throwing: ProviderError.cancelled)
            return
        }

        switch driver.currentAvailability() {
        case .failure(let reason):
            continuation.finish(throwing: ProviderError.modelUnavailable(reason))
            return
        case .success:
            break
        }

        let worker = Task { [self] in
            var didEnterModelStream = false
            defer {
                if didEnterModelStream {
                    self.lastTurnCompletedAtNs = self.monotonicNowNs()
                }
            }

            do {
                try abortToken.throwIfAborted()
                try Task.checkCancellation()

                try await self.enforceInterTurnFloorIfNeeded(abortToken: abortToken)

                try abortToken.throwIfAborted()
                try Task.checkCancellation()

                if request.payload.roiImagePNG != nil {
                    _ = try Self.decodeInMemoryCGImage(from: request.payload.roiImagePNG)
                    if !self.driver.supportsVision() {
                        throw ProviderError.invalidStructuredOutput("Apple FM runtime reports vision unsupported.")
                    }
                }

                let rendered = PromptRenderer.render(
                    payload: request.payload,
                    includeSchemaGuidance: false,
                    activeLanguageCode: request.activeLanguageCode
                )

                didEnterModelStream = true
                let stream = self.driver.streamTurn(
                    systemInstructions: rendered.stablePrefix,
                    dynamicPromptText: rendered.dynamicObservationSection,
                    roiImagePNG: request.payload.roiImagePNG,
                    maxResponseTokens: request.maxResponseTokens
                )

                var emittedReplyText = ""
                var completedDecision: StepDecision?
                var reportedInputTokens = 0

                for try await event in stream {
                    if abortToken.isAborted || Task.isCancelled {
                        throw ProviderError.cancelled
                    }
                    switch event {
                    case .partialReplyText(let partial):
                        if partial.count > emittedReplyText.count,
                           partial.hasPrefix(emittedReplyText) {
                            let delta = String(partial.dropFirst(emittedReplyText.count))
                            emittedReplyText = partial
                            if !delta.isEmpty {
                                continuation.yield(.replyPreviewDelta(delta))
                            }
                        } else if emittedReplyText.isEmpty && !partial.isEmpty {
                            emittedReplyText = partial
                            continuation.yield(.replyPreviewDelta(partial))
                        }
                    case .completed(let decision, let inputTokens):
                        completedDecision = decision
                        reportedInputTokens = inputTokens
                    }
                }

                if abortToken.isAborted || Task.isCancelled {
                    throw ProviderError.cancelled
                }
                guard let decision = completedDecision else {
                    throw ProviderError.invalidStructuredOutput("Apple FM turn ended without a final StepDecision.")
                }

                let resolvedTokens: Int
                if reportedInputTokens > 0 {
                    resolvedTokens = reportedInputTokens
                } else {
                    resolvedTokens = await self.countTokens(for: request.payload)
                }

                continuation.yield(.completed(decision, promptTokens: resolvedTokens))
                continuation.finish()
            } catch let providerError as ProviderError {
                if abortToken.isAborted || Task.isCancelled {
                    continuation.finish(throwing: ProviderError.cancelled)
                } else {
                    continuation.finish(throwing: providerError)
                }
            } catch is CancellationError {
                continuation.finish(throwing: ProviderError.cancelled)
            } catch {
                if abortToken.isAborted || Task.isCancelled {
                    continuation.finish(throwing: ProviderError.cancelled)
                } else {
                    continuation.finish(throwing: SystemLanguageModelDriver.mapFoundationModelsError(error))
                }
            }
        }

        activeTurnTask = worker
        abortToken.onAbort {
            worker.cancel()
        }
        await worker.value
        if activeTurnTask == worker {
            activeTurnTask = nil
        }
    }

    private func enforceInterTurnFloorIfNeeded(abortToken: AbortToken) async throws {
        guard interTurnFloorNs > 0, let lastCompleted = lastTurnCompletedAtNs else {
            return
        }
        let now = monotonicNowNs()
        let elapsed = (now >= lastCompleted) ? (now - lastCompleted) : 0
        guard elapsed < interTurnFloorNs else {
            return
        }
        let remainingNs = interTurnFloorNs - elapsed
        try await sleepNs(remainingNs)
        try abortToken.throwIfAborted()
        try Task.checkCancellation()
    }

    static func decodeInMemoryCGImage(from pngData: Data?) throws -> CGImage? {
        guard let pngData else {
            return nil
        }
        guard !pngData.isEmpty,
              let imageSource = CGImageSourceCreateWithData(pngData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
            throw ProviderError.invalidStructuredOutput("Failed to decode in-memory ROI PNG data.")
        }
        return cgImage
    }
}
