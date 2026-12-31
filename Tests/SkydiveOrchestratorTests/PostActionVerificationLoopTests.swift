import CoreGraphics
import Foundation
import SkydiveAudio
import SkydiveCore
import SkydiveMotor
import SkydiveOrchestrator
import SkydivePerception
import XCTest
import os

// MARK: - Deterministic Offline Test Doubles for M2 Closed-Loop Orchestration

private actor ConfigurablePerceptionDouble: MultimodalPerceptionCapturing {
    struct StepFixture: Sendable {
        var candidates: [CandidateElement]
        var isPartialSnapshot: Bool = false
        var windowBoundsQuartzPt: CGRect? = CGRect(x: 100, y: 80, width: 640, height: 480)
        var roiCrop: CropTransform? = nil
        var roiImagePNG: Data? = nil
        var ocrStandaloneCount: Int = 0
        var visionRecognitionErrorDescription: String? = nil
        var requiresVisualCanvasGrounding: Bool = false
        var lumaValue: UInt8 = 48
    }

    private var queuedSteps: [StepFixture]
    private var defaultStep: StepFixture
    private var postVerifyStepOverride: StepFixture?
    private var onMultimodalCaptureHook: (@Sendable () -> Void)?

    private(set) var samplingMode: CaptureStreamSamplingMode = .inactiveZeroFPS
    private(set) var samplingModeHistory: [CaptureStreamSamplingMode] = []
    private(set) var multimodalRequests: [MultimodalCaptureRequest] = []
    private(set) var axOnlyEpochs: [UInt64] = []

    init(
        steps: [StepFixture] = [],
        defaultStep: StepFixture = StepFixture(candidates: [])
    ) {
        self.queuedSteps = steps
        self.defaultStep = defaultStep
    }

    func setDefaultStep(_ step: StepFixture) {
        self.defaultStep = step
    }

    func setQueuedSteps(_ steps: [StepFixture]) {
        self.queuedSteps = steps
    }

    func setPostVerifyStepOverride(_ step: StepFixture?) {
        self.postVerifyStepOverride = step
    }

    func setOnMultimodalCaptureHook(_ hook: (@Sendable () -> Void)?) {
        self.onMultimodalCaptureHook = hook
    }

    func setSamplingMode(_ mode: CaptureStreamSamplingMode) async {
        samplingMode = mode
        samplingModeHistory.append(mode)
    }

    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        axOnlyEpochs.append(epoch)
        let fixture = nextFixture()
        return makeSnapshot(from: fixture, epoch: epoch, includePixels: false)
    }

    func captureMultimodalSnapshot(_ request: MultimodalCaptureRequest) async -> ObservationSnapshot {
        multimodalRequests.append(request)
        onMultimodalCaptureHook?()
        let fixture = nextFixture()
        return makeSnapshot(from: fixture, epoch: request.epoch, includePixels: request.backendAcceptsStillImages)
    }

    func captureVerificationDigestAndLuma(
        epoch: UInt64,
        targetWindowID: UInt32?,
        targetRectQuartzPt: CGRect?
    ) async -> (axDigest: AXSnapshotDigest, lumaGrid: LumaGrid64x36?) {
        let fixture = postVerifyStepOverride ?? defaultStep
        let snap = makeSnapshot(from: fixture, epoch: epoch, includePixels: false)
        let bounds = fixture.windowBoundsQuartzPt ?? CGRect(x: 100, y: 80, width: 640, height: 480)
        let grid = LumaGrid64x36(
            cellMeans: [UInt8](repeating: fixture.lumaValue, count: LumaGrid64x36.cellCount),
            sourceBoundsQuartzPt: bounds,
            computedAtContinuousTicks: epoch * 100
        )
        return (AXSnapshotDigest.compute(from: snap), grid)
    }

    private func nextFixture() -> StepFixture {
        if !queuedSteps.isEmpty {
            let next = queuedSteps.removeFirst()
            defaultStep = next
            return next
        }
        return defaultStep
    }

    private func makeSnapshot(
        from fixture: StepFixture,
        epoch: UInt64,
        includePixels: Bool
    ) -> ObservationSnapshot {
        let stamped = fixture.candidates.map { candidate -> CandidateElement in
            var copy = candidate
            copy.snapshotEpoch = epoch
            return copy
        }
        let bounds = fixture.windowBoundsQuartzPt ?? CGRect(x: 100, y: 80, width: 640, height: 480)
        let grid = LumaGrid64x36(
            cellMeans: [UInt8](repeating: fixture.lumaValue, count: LumaGrid64x36.cellCount),
            sourceBoundsQuartzPt: bounds,
            computedAtContinuousTicks: epoch * 100
        )
        return ObservationSnapshot(
            epoch: epoch,
            capturedAtContinuousTicks: epoch * 100,
            frontmostPID: 7100,
            frontmostBundleID: "app.skydive.m2-fixture",
            frontmostAppName: "SkydiveM2Fixture",
            windowID: 91,
            windowTitle: "M2 Target Window",
            isPartialSnapshot: fixture.isPartialSnapshot,
            candidates: stamped,
            roiCrop: includePixels ? fixture.roiCrop : nil,
            windowBoundsQuartzPt: fixture.windowBoundsQuartzPt,
            roiImagePNG: includePixels ? fixture.roiImagePNG : nil,
            lumaGridHash64x36: includePixels ? grid.quantizedHash : nil,
            ocrMergedIntoAXCount: 0,
            ocrStandaloneCount: fixture.ocrStandaloneCount,
            visionRecognitionErrorDescription: fixture.visionRecognitionErrorDescription,
            requiresVisualCanvasGrounding: fixture.requiresVisualCanvasGrounding
        )
    }
}

private actor PlainAXPerceptionDouble: PerceptionCapturing {
    var candidates: [CandidateElement]
    var isPartialSnapshot: Bool = false
    var ocrStandaloneCount: Int = 0
    var visionRecognitionErrorDescription: String? = nil
    var windowBoundsQuartzPt: CGRect? = CGRect(x: 100, y: 80, width: 640, height: 480)
    var roiCrop: CropTransform? = nil
    var roiImagePNG: Data? = nil
    private(set) var capturedEpochs: [UInt64] = []

    init(
        candidates: [CandidateElement] = [],
        ocrStandaloneCount: Int = 0,
        visionRecognitionErrorDescription: String? = nil
    ) {
        self.candidates = candidates
        self.ocrStandaloneCount = ocrStandaloneCount
        self.visionRecognitionErrorDescription = visionRecognitionErrorDescription
    }

    func update(
        candidates: [CandidateElement],
        ocrStandaloneCount: Int = 0,
        visionRecognitionErrorDescription: String? = nil,
        roiCrop: CropTransform? = nil,
        roiImagePNG: Data? = nil
    ) {
        self.candidates = candidates
        self.ocrStandaloneCount = ocrStandaloneCount
        self.visionRecognitionErrorDescription = visionRecognitionErrorDescription
        self.roiCrop = roiCrop
        self.roiImagePNG = roiImagePNG
    }

    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        capturedEpochs.append(epoch)
        let stamped = candidates.map { item -> CandidateElement in
            var copy = item
            copy.snapshotEpoch = epoch
            return copy
        }
        return ObservationSnapshot(
            epoch: epoch,
            capturedAtContinuousTicks: epoch * 100,
            frontmostPID: 7200,
            frontmostBundleID: "app.skydive.m2-plain",
            frontmostAppName: "PlainTarget",
            windowID: 92,
            windowTitle: "Plain Window",
            isPartialSnapshot: isPartialSnapshot,
            candidates: stamped,
            roiCrop: roiCrop,
            windowBoundsQuartzPt: windowBoundsQuartzPt,
            roiImagePNG: roiImagePNG,
            ocrStandaloneCount: ocrStandaloneCount,
            visionRecognitionErrorDescription: visionRecognitionErrorDescription
        )
    }
}

private actor ControllableScreenCapturerDouble: ScreenCapturing {
    private var mode: CaptureStreamSamplingMode = .inactiveZeroFPS
    private(set) var modeTransitions: [CaptureStreamSamplingMode] = []
    private(set) var requestedScopes: [ROICropScope] = []
    private var shouldReturnNilCapture: Bool = false
    private var onCaptureHook: (@Sendable () -> Void)?
    private var currentLumaValue: UInt8 = 40
    private var nextPNGTag: String = "DEFAULT_ROI"

    func setShouldReturnNilCapture(_ flag: Bool) {
        shouldReturnNilCapture = flag
    }

    func setOnCaptureHook(_ hook: (@Sendable () -> Void)?) {
        onCaptureHook = hook
    }

    func setNextPNGTag(_ tag: String, lumaValue: UInt8 = 40) {
        nextPNGTag = tag
        currentLumaValue = lumaValue
    }

    func setSamplingMode(_ mode: CaptureStreamSamplingMode) async {
        self.mode = mode
        modeTransitions.append(mode)
    }

    func currentSamplingMode() async -> CaptureStreamSamplingMode {
        mode
    }

    func latestStreamLumaGrid() async -> LumaGrid64x36? {
        LumaGrid64x36(
            cellMeans: [UInt8](repeating: currentLumaValue, count: LumaGrid64x36.cellCount),
            sourceBoundsQuartzPt: CGRect(x: 100, y: 80, width: 640, height: 480),
            computedAtContinuousTicks: 500
        )
    }

    func captureROIPNG(
        scope: ROICropScope,
        preferredWindowID: UInt32?,
        preferredWindowBoundsQuartzPt: CGRect?,
        cropID: String,
        pixelScaleOverride: Double?
    ) async -> (crop: CropTransform, pngData: Data, lumaGrid: LumaGrid64x36, metadata: CapturedFrameMetadata)? {
        requestedScopes.append(scope)
        onCaptureHook?()
        guard !shouldReturnNilCapture else {
            return nil
        }

        let bounds = preferredWindowBoundsQuartzPt ?? CGRect(x: 100, y: 80, width: 640, height: 480)
        let imageSizePx: CGSize
        let cropOriginPt: CGPoint
        let cropSizePt: CGSize

        switch scope {
        case .postVerifyRetryTightCrop(let rect, let maxSquarePx):
            imageSizePx = CGSize(width: maxSquarePx, height: maxSquarePx)
            cropSizePt = CGSize(width: CGFloat(maxSquarePx) / 2.0, height: CGFloat(maxSquarePx) / 2.0)
            cropOriginPt = CGPoint(
                x: rect.midX - cropSizePt.width / 2.0,
                y: rect.midY - cropSizePt.height / 2.0
            )
        case .denseTargetNativeCrop(let center, let maxSquarePx):
            imageSizePx = CGSize(width: maxSquarePx, height: maxSquarePx)
            cropSizePt = CGSize(width: CGFloat(maxSquarePx) / 2.0, height: CGFloat(maxSquarePx) / 2.0)
            cropOriginPt = CGPoint(
                x: center.x - cropSizePt.width / 2.0,
                y: center.y - cropSizePt.height / 2.0
            )
        case .focusedWindowOrDirtyROI, .omitted:
            cropOriginPt = bounds.origin
            cropSizePt = bounds.size
            imageSizePx = CGSize(width: 640, height: 480)
        }

        let crop = CropTransform(
            cropID: cropID,
            originPt: cropOriginPt,
            sizePt: cropSizePt,
            imageSizePx: imageSizePx
        )
        let pngData = makeTestPNGData(
            width: UInt32(imageSizePx.width),
            height: UInt32(imageSizePx.height),
            tag: nextPNGTag
        )
        let grid = LumaGrid64x36(
            cellMeans: [UInt8](repeating: currentLumaValue, count: LumaGrid64x36.cellCount),
            sourceBoundsQuartzPt: bounds,
            computedAtContinuousTicks: 600
        )
        let meta = CapturedFrameMetadata(
            frameSequence: UInt64(requestedScopes.count),
            displayID: 1,
            windowID: preferredWindowID,
            capturedAtContinuousTicks: 600,
            pixelWidth: Int(imageSizePx.width),
            pixelHeight: Int(imageSizePx.height),
            backingScaleFactor: 2.0,
            contentRectQuartzPt: bounds
        )
        return (crop, pngData, grid, meta)
    }
}

private struct QueuedBackendState: Sendable {
    var acceptsStillImages: Bool
    var transmitsExternally: Bool
    var brainLabel: String
    var queuedDecisions: [StepDecision]
    var defaultDecision: StepDecision
    var receivedRequests: [DecisionRequest] = []
}

private final class QueuedDecisionBackend: ModelBackend, Sendable {
    let id: BackendID
    let latencyClass: BackendLatencyClass
    private let lock: OSAllocatedUnfairLock<QueuedBackendState>

    init(
        id: BackendID = .openAICompatible(endpointID: UUID()),
        acceptsStillImages: Bool = true,
        transmitsExternally: Bool = true,
        brainLabel: String = "OpenAI-Compatible -> api.example.test",
        decisions: [StepDecision] = [],
        defaultDecision: StepDecision = StepDecision(mode: .done, replyText: "完了しました。")
    ) {
        self.id = id
        self.latencyClass = transmitsExternally ? .classADirectAPI : .classBLocalOrFM
        self.lock = OSAllocatedUnfairLock(
            initialState: QueuedBackendState(
                acceptsStillImages: acceptsStillImages,
                transmitsExternally: transmitsExternally,
                brainLabel: brainLabel,
                queuedDecisions: decisions,
                defaultDecision: defaultDecision
            )
        )
    }

    func enqueueDecisions(_ decisions: [StepDecision]) {
        lock.withLock { state in
            state.queuedDecisions = decisions
        }
    }

    func setAcceptsStillImages(_ accepts: Bool) {
        lock.withLock { $0.acceptsStillImages = accepts }
    }

    func receivedRequests() -> [DecisionRequest] {
        lock.withLock { $0.receivedRequests }
    }

    func clearReceivedRequests() {
        lock.withLock { $0.receivedRequests.removeAll() }
    }

    func probeReadiness() async -> BackendReadiness {
        .ready
    }

    func capabilities() async -> CapabilityDescriptor {
        let accepts = lock.withLock { $0.acceptsStillImages }
        return CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: accepts,
            structuredOutput: (id == .appleFoundationModels) ? .generable : .jsonSchema,
            supportsStreaming: true,
            contextWindowTokens: 8_192,
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: true
        )
    }

    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        let (accepts, transmitsExt, brain) = lock.withLock {
            ($0.acceptsStillImages, $0.transmitsExternally, $0.brainLabel)
        }
        var modalities: Set<TransmittedModality> = [
            .systemPrompt,
            .userTranscript,
            .axOcrCandidates
        ]
        if activeCustomRuleCount > 0 {
            modalities.insert(.customInstructions)
        }
        if imageAttached && accepts {
            modalities.insert(.stillImageROI)
        }
        return ProvenanceBadge(
            brainLabel: brain,
            payerLabel: transmitsExt ? "User API Key" : "Local Hardware",
            transmittedModalities: modalities,
            transmitsExternally: transmitsExt,
            activeCustomRuleCount: activeCustomRuleCount
        )
    }

    func countTokens(for payload: PromptPayload) async -> Int {
        payload.roiImagePNG != nil ? 340 : 180
    }

    func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        let decision = lock.withLock { state -> StepDecision in
            state.receivedRequests.append(request)
            if !state.queuedDecisions.isEmpty {
                return state.queuedDecisions.removeFirst()
            }
            return state.defaultDecision
        }
        return AsyncThrowingStream { continuation in
            if abortToken.isAborted {
                continuation.finish(throwing: ProviderError.cancelled)
                return
            }
            continuation.yield(.completed(decision, promptTokens: request.payload.roiImagePNG != nil ? 340 : 180))
            continuation.finish()
        }
    }

    func cancelActiveTurn() async {}
}

private struct ResolvedMotorCallRecord: Sendable, Equatable {
    var action: ActionSpec
    var candidateID: String?
    var targetContext: MotorTargetContext
    var snapshotEpoch: UInt64
    var stepIndex: Int
}

private actor ScriptableResolvedMotorExecutor: MotorExecuting {
    private var queuedOutcomes: [MotorOutcome] = []
    private var alwaysReturnDrift: Bool = false
    private var onExecuteHook: (@Sendable (Int) async -> Void)?
    private(set) var resolvedCalls: [ResolvedMotorCallRecord] = []

    func setQueuedOutcomes(_ outcomes: [MotorOutcome]) {
        queuedOutcomes = outcomes
    }

    func setAlwaysReturnDrift(_ enabled: Bool) {
        alwaysReturnDrift = enabled
    }

    func setOnExecuteHook(_ hook: (@Sendable (Int) async -> Void)?) {
        onExecuteHook = hook
    }

    func execute(
        action: ActionSpec,
        candidate: CandidateElement?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        await executeResolved(
            action: action,
            candidate: candidate,
            targetContext: .empty,
            snapshotEpoch: snapshotEpoch,
            stepIndex: stepIndex,
            speedProfile: speedProfile,
            abortToken: abortToken
        )
    }

    func executeResolved(
        action: ActionSpec,
        candidate: CandidateElement?,
        targetContext: MotorTargetContext,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        if abortToken.isAborted {
            return .aborted(nil)
        }
        resolvedCalls.append(
            ResolvedMotorCallRecord(
                action: action,
                candidateID: candidate?.id,
                targetContext: targetContext,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex
            )
        )
        await onExecuteHook?(resolvedCalls.count)

        if alwaysReturnDrift {
            return .droppedStaleEpochOrDrift
        }
        if !queuedOutcomes.isEmpty {
            return queuedOutcomes.removeFirst()
        }
        return .executed(
            MotorDispatchRecord(
                stepIndex: stepIndex,
                kind: .cgMouseClick,
                emittedAtContinuousTicks: MonotonicTime.nowTicks()
            )
        )
    }

    func setComposerMotorHold(_ isHeld: Bool) async {}

    func runScriptedOpenLoopPlan(
        targetsQuartzPt: [CGPoint],
        candidates: [CandidateElement?],
        snapshotEpoch: UInt64,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken,
        onStepEmitted: @Sendable (MotorDispatchRecord) -> Void
    ) async -> [MotorDispatchRecord] {
        []
    }

    func drainDispatchLog() async -> [MotorDispatchRecord] {
        []
    }
}

private actor InspectablePostActionVerifier: PostActionVerifying {
    private(set) var recordedPriorStrikes: [Int] = []
    private var scriptedOutcomes: [PostActionVerificationOutcome] = []

    func setScriptedOutcomes(_ outcomes: [PostActionVerificationOutcome]) {
        scriptedOutcomes = outcomes
    }

    func verifyPostAction(
        preActionAXDigest: AXSnapshotDigest,
        preActionLumaGrid: LumaGrid64x36?,
        targetPID: Int32?,
        targetWindowID: UInt32?,
        targetRectQuartzPt: CGRect?,
        priorConsecutiveZeroDeltaStrikes: Int,
        abortToken: AbortToken,
        samplePostState: @escaping @Sendable () async -> (axDigest: AXSnapshotDigest, lumaGrid: LumaGrid64x36?)
    ) async -> PostActionVerificationOutcome {
        if abortToken.isAborted {
            return .aborted
        }
        recordedPriorStrikes.append(priorConsecutiveZeroDeltaStrikes)

        if !scriptedOutcomes.isEmpty {
            return scriptedOutcomes.removeFirst()
        }

        let post = await samplePostState()
        let axChanged = post.axDigest != preActionAXDigest
        let pixelChanged: Bool
        if let preLuma = preActionLumaGrid, let postLuma = post.lumaGrid {
            let verifyROI = targetRectQuartzPt?.insetBy(dx: -48.0, dy: -48.0)
            pixelChanged = LumaGrid64x36.diff(from: preLuma, to: postLuma, roiQuartzPt: verifyROI).hasMeaningfulDelta
        } else {
            pixelChanged = false
        }

        if axChanged || pixelChanged {
            return .verifiedDelta(
                axChanged: axChanged,
                pixelROIChanged: pixelChanged,
                observedAXNotifications: axChanged ? ["AXValueChanged"] : [],
                elapsedNanoseconds: 25_000_000
            )
        }

        if priorConsecutiveZeroDeltaStrikes == 0 {
            return .zeroDeltaAttempt1RetryWithTightROI(
                retryFocusRectQuartzPt: targetRectQuartzPt ?? CGRect(x: 200, y: 180, width: 64, height: 32),
                elapsedNanoseconds: 140_000_000
            )
        }
        return .stalledPauseAfterTwoStrikes(elapsedNanoseconds: 140_000_000)
    }
}

private final class ToggleablePermissionChecker: PermissionChecking, Sendable {
    private let lock: OSAllocatedUnfairLock<[PermissionKind: Bool]>

    init(
        grants: [PermissionKind: Bool] = [
            .screenRecording: true,
            .accessibility: true,
            .inputMonitoring: true,
            .microphone: true
        ]
    ) {
        self.lock = OSAllocatedUnfairLock(initialState: grants)
    }

    func setGranted(_ granted: Bool, for kind: PermissionKind) {
        lock.withLock { $0[kind] = granted }
    }

    func isGranted(_ kind: PermissionKind) -> Bool {
        lock.withLock { $0[kind] ?? false }
    }

    func hasAudioInputDevice() -> Bool {
        true
    }

    func openSystemSettings(for target: SettingsNavigationTarget) {}
}

@MainActor
private final class SpyOverlayPresenter: OverlayPresenting {
    private(set) var activeAnnotations: [ResolvedAnnotationItem] = []
    var overlayWindowIDs: Set<UInt32> = [701, 702]
    var onUserDismissedAnnotation: ((String, [ResolvedAnnotationItem]) -> Void)?
    private(set) var clearAllCallCount: Int = 0

    func present(
        annotations: [AnnotationSpec],
        against snapshot: ObservationSnapshot,
        appearanceMode: AppearanceMode
    ) -> [ResolvedAnnotationItem] {
        activeAnnotations = annotations.enumerated().map { idx, spec in
            let anchor = CGRect(x: 120 + CGFloat(idx) * 90, y: 140, width: 72, height: 32)
            return ResolvedAnnotationItem(
                id: spec.id,
                badgeNumber: idx + 1,
                spec: spec,
                displayID: 1,
                anchorRectQuartzPt: anchor,
                highlightRectQuartzPt: anchor.insetBy(dx: -2, dy: -2),
                visualEnvelopeQuartzPt: anchor.insetBy(dx: -12, dy: -12),
                dismissRectQuartzPt: CGRect(x: anchor.minX - 12, y: anchor.minY - 12, width: 24, height: 24),
                resolvedForegroundHex: spec.colorHex ?? "#38d9f5",
                resolvedBackgroundHex: spec.backgroundHex
            )
        }
        return activeAnnotations
    }

    func dismissAnnotation(id: String) {
        activeAnnotations.removeAll { $0.id == id }
        onUserDismissedAnnotation?(id, activeAnnotations)
    }

    func simulateDirectHoverXClick(id: String) {
        activeAnnotations.removeAll { $0.id == id }
        onUserDismissedAnnotation?(id, activeAnnotations)
    }

    func clearAll() {
        clearAllCallCount += 1
        activeAnnotations.removeAll()
    }
}

// MARK: - PostActionVerificationLoopTests

final class PostActionVerificationLoopTests: XCTestCase {
    func testSparseAXAndSparseOrUnmatchedOCRAttachesROIImagePerSection5_4Row3Superset() async {
        // 1. Direct VisualTurnPolicy matrix across Rows 1–4.
        let row1RichAX = VisualTurnPolicy.evaluate(
            axActionableCount: 10,
            isPartialAXSnapshot: false,
            ocrStandaloneCount: 0,
            utteranceTermsMatchedInAXOrOCR: true,
            userUtterance: "保存ボタンを押して",
            retryTargetRectQuartzPt: nil
        )
        XCTAssertFalse(row1RichAX.wantsVisualAttachment)
        XCTAssertFalse(row1RichAX.requiresScreenPixels)
        XCTAssertFalse(row1RichAX.requiresVisualCanvasGrounding)
        XCTAssertEqual(row1RichAX.requestedCropScope, .omitted)

        let row1GroundedOCR = VisualTurnPolicy.evaluate(
            axActionableCount: 0,
            isPartialAXSnapshot: false,
            ocrStandaloneCount: 6,
            utteranceTermsMatchedInAXOrOCR: true,
            userUtterance: "Click Export",
            retryTargetRectQuartzPt: nil
        )
        XCTAssertFalse(row1GroundedOCR.wantsVisualAttachment)
        XCTAssertTrue(row1GroundedOCR.requiresScreenPixels, "Sparse AX requires screen pixels for Vision OCR")
        XCTAssertFalse(row1GroundedOCR.requiresVisualCanvasGrounding)
        XCTAssertEqual(row1GroundedOCR.requestedCropScope, .omitted)

        let row2VisualQuestion = VisualTurnPolicy.evaluate(
            axActionableCount: 12,
            isPartialAXSnapshot: false,
            ocrStandaloneCount: 0,
            utteranceTermsMatchedInAXOrOCR: true,
            userUtterance: "グラフの種類をどこで変える？",
            retryTargetRectQuartzPt: nil
        )
        XCTAssertTrue(row2VisualQuestion.wantsVisualAttachment)
        XCTAssertTrue(row2VisualQuestion.requiresScreenPixels)
        XCTAssertEqual(
            row2VisualQuestion.requestedCropScope,
            .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024)
        )

        // Row 3a: Sparse AX (< 8) + Sparse OCR (< 4) -> attaches image even when terms matched.
        let row3SparseOCR = VisualTurnPolicy.evaluate(
            axActionableCount: 2,
            isPartialAXSnapshot: false,
            ocrStandaloneCount: 3,
            utteranceTermsMatchedInAXOrOCR: true,
            userUtterance: "保存を押して",
            retryTargetRectQuartzPt: nil
        )
        XCTAssertTrue(row3SparseOCR.wantsVisualAttachment)
        XCTAssertEqual(row3SparseOCR.requestedCropScope, .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024))

        // Row 3b (§4.3(b) Superset): Sparse AX (< 8) + >= 4 incidental toolbar OCR boxes + unmatched target terms -> attaches ROI image!
        let row3UnmatchedSuperset = VisualTurnPolicy.evaluate(
            axActionableCount: 0,
            isPartialAXSnapshot: false,
            ocrStandaloneCount: 6,
            utteranceTermsMatchedInAXOrOCR: false,
            userUtterance: "Click the cyan Q4 bar",
            retryTargetRectQuartzPt: nil
        )
        XCTAssertTrue(row3UnmatchedSuperset.wantsVisualAttachment)
        XCTAssertTrue(row3UnmatchedSuperset.requiresVisualCanvasGrounding)
        XCTAssertEqual(
            row3UnmatchedSuperset.requestedCropScope,
            .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024)
        )

        // 2. Verify end-to-end through SessionCoordinator: Row 3b attaches roi_current PNG, whereas Row 1 omits it.
        let toolbarOCRCandidates = ["File", "Edit", "View", "Grid", "Export", "Reset"].enumerated().map { idx, label in
            CandidateElement(
                id: "#o\(idx + 1)",
                snapshotEpoch: 1,
                pid: 7200,
                windowID: 92,
                role: "OCRText",
                title: label,
                enabled: true,
                focused: false,
                screenRectPt: CGRect(x: CGFloat(120 + idx * 70), y: 96, width: 58, height: 22)
            )
        }
        let perception = PlainAXPerceptionDouble(
            candidates: toolbarOCRCandidates,
            ocrStandaloneCount: 6
        )
        let screenCapturer = ControllableScreenCapturerDouble()
        await screenCapturer.setNextPNGTag("CANVAS_ROW3_SUP")
        let backend = QueuedDecisionBackend(
            decisions: [
                StepDecision(
                    mode: .act,
                    replyText: "水色のバーをクリックします。",
                    action: ActionSpec(
                        target: .roiPoint(cropID: "roi_current", nx: 0.45, ny: 0.62),
                        kind: .click
                    )
                ),
                StepDecision(mode: .done, replyText: "完了しました。")
            ]
        )
        let motor = ScriptableResolvedMotorExecutor()
        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: ToggleablePermissionChecker(),
            screenCapturer: screenCapturer
        )

        await coordinator.submitUserText("Click the cyan bar")
        let row3Requests = backend.receivedRequests()
        XCTAssertEqual(row3Requests.count, 1)
        XCTAssertNotNil(row3Requests.first?.payload.roiImagePNG)
        let resolvedCalls = await motor.resolvedCalls
        XCTAssertEqual(resolvedCalls.count, 1)
        XCTAssertEqual(resolvedCalls.first?.targetContext.roiCrop?.cropID, "roi_current")

        // Now populate 10 actionable AX buttons including "保存" -> Row 1 omits ROI image completely.
        backend.clearReceivedRequests()
        let richAXButtons = (1...10).map { idx in
            CandidateElement(
                id: "#e\(idx)",
                snapshotEpoch: 2,
                pid: 7200,
                windowID: 92,
                role: "AXButton",
                title: idx == 1 ? "保存" : "Item \(idx)",
                enabled: true,
                focused: false,
                screenRectPt: CGRect(x: CGFloat(100 + idx * 45), y: 160, width: 40, height: 24)
            )
        }
        await perception.update(candidates: richAXButtons, ocrStandaloneCount: 0)
        await coordinator.submitUserText("保存を押して")
        let row1Requests = backend.receivedRequests()
        XCTAssertEqual(row1Requests.count, 1)
        XCTAssertNil(row1Requests.first?.payload.roiImagePNG)
    }

    func testScreenRecordingDeniedOrRevokedOnVisualOrOCRTurnEntersPausedPermissionNeededWithZeroAXOnlyFallback() async {
        let permissions = ToggleablePermissionChecker(
            grants: [
                .screenRecording: false,
                .accessibility: true,
                .inputMonitoring: true,
                .microphone: true
            ]
        )
        let sparseButton = CandidateElement(
            id: "#e1",
            snapshotEpoch: 1,
            pid: 7100,
            windowID: 91,
            role: "AXButton",
            title: "保存",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 140, y: 180, width: 88, height: 28)
        )
        let crop = CropTransform(
            cropID: "roi_current",
            originPt: CGPoint(x: 100, y: 80),
            sizePt: CGSize(width: 640, height: 480),
            imageSizePx: CGSize(width: 1_280, height: 960)
        )
        let png = makeTestPNGData(width: 640, height: 480, tag: "POST_GRANT_ROI")
        let perception = ConfigurablePerceptionDouble(
            defaultStep: .init(
                candidates: [sparseButton],
                roiCrop: crop,
                roiImagePNG: png,
                ocrStandaloneCount: 0
            )
        )
        let backend = QueuedDecisionBackend(
            decisions: [
                StepDecision(
                    mode: .act,
                    replyText: "保存をクリックします。",
                    action: ActionSpec(target: .candidateID("#e1"), kind: .click)
                )
            ]
        )
        let motor = ScriptableResolvedMotorExecutor()

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: permissions
        )

        // 1. Denied at turn start on sparse-AX / OCR turn -> `.paused(.permissionRevoked(.screenRecording))`, 0 AX-only fallback.
        await coordinator.submitUserText("保存をクリック")
        let deniedState = await coordinator.currentState()
        XCTAssertEqual(deniedState, .paused(.permissionRevoked(.screenRecording)))
        let presentation = SessionStatePresentation.resolve(for: deniedState, modality: .text)
        XCTAssertEqual(presentation.hudPill, "Paused: Permission Needed")
        XCTAssertEqual(presentation.inlineBannerTitle, "Screen Recording Access Required")
        XCTAssertEqual(presentation.controlLabels, ["Open Privacy Settings", "Resume"])
        XCTAssertTrue(backend.receivedRequests().isEmpty)
        let motorCount1 = await motor.resolvedCalls.count
        XCTAssertEqual(motorCount1, 0)

        // 2. Denied on visual/chart inspection prompt even when 10 AX buttons exist -> 0 silent AX-only fallback.
        let tenButtons = (1...10).map { idx in
            CandidateElement(
                id: "#e\(idx)",
                snapshotEpoch: 1,
                pid: 7100,
                windowID: 91,
                role: "AXButton",
                title: "ボタン\(idx)",
                enabled: true,
                focused: false,
                screenRectPt: CGRect(x: CGFloat(100 + idx * 44), y: 180, width: 40, height: 24)
            )
        }
        await perception.setDefaultStep(.init(candidates: tenButtons, roiCrop: crop, roiImagePNG: png))
        await coordinator.submitUserText("グラフの種類をどこで変える？")
        let visualDeniedState = await coordinator.currentState()
        XCTAssertEqual(visualDeniedState, .paused(.permissionRevoked(.screenRecording)))
        XCTAssertTrue(backend.receivedRequests().isEmpty)

        // 3. Mid-capture Screen Recording revocation -> halts before model call.
        permissions.setGranted(true, for: .screenRecording)
        await perception.setOnMultimodalCaptureHook {
            permissions.setGranted(false, for: .screenRecording)
        }
        await coordinator.submitUserText("グラフの種類をどこで変える？")
        let midRevokedState = await coordinator.currentState()
        XCTAssertEqual(midRevokedState, .paused(.permissionRevoked(.screenRecording)))
        XCTAssertTrue(backend.receivedRequests().isEmpty)
        let samplingWhilePaused = await perception.samplingMode
        XCTAssertEqual(samplingWhilePaused, .inactiveZeroFPS)

        // 4. Re-grant Screen Recording and resume -> completes with ROI PNG attached.
        await perception.setOnMultimodalCaptureHook(nil)
        await perception.setDefaultStep(.init(candidates: [sparseButton], roiCrop: crop, roiImagePNG: png))
        permissions.setGranted(true, for: .screenRecording)
        await coordinator.resumeSession()

        let finalState = await coordinator.currentState()
        XCTAssertEqual(finalState, .idle)
        XCTAssertEqual(backend.receivedRequests().count, 1)
        XCTAssertEqual(backend.receivedRequests().first?.payload.roiImagePNG, png)
        let executedAfterGrant = await motor.resolvedCalls.count
        XCTAssertEqual(executedAfterGrant, 1)
    }

    func testCaptureROIPNGNilReChecksPermissionAndFailsClosedToStalledWhenTargetWindowVanished() async {
        let permissions = ToggleablePermissionChecker()
        let perception = PlainAXPerceptionDouble(candidates: [])
        let screenCapturer = ControllableScreenCapturerDouble()
        await screenCapturer.setShouldReturnNilCapture(true)
        let backend = QueuedDecisionBackend()
        let motor = ScriptableResolvedMotorExecutor()

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: permissions,
            screenCapturer: screenCapturer
        )

        // 1. Target window closed/minimized mid-capture while Screen Recording remains granted -> `.paused(.targetAmbiguousOrStalled)`.
        await coordinator.submitUserText("キャンバスのグラフをクリック")
        let vanishedState = await coordinator.currentState()
        XCTAssertEqual(vanishedState, .paused(.targetAmbiguousOrStalled))
        let stalledPresentation = SessionStatePresentation.resolve(for: vanishedState, modality: .text)
        XCTAssertEqual(stalledPresentation.hudPill, "Paused: Needs Guidance")
        XCTAssertEqual(stalledPresentation.inlineBannerTitle, "Target Ambiguous or Unchanged After Retry")
        XCTAssertEqual(stalledPresentation.controlLabels, ["Resume", "Select Model…", "Stop"])
        XCTAssertTrue(backend.receivedRequests().isEmpty)
        let motorCount1 = await motor.resolvedCalls.count
        XCTAssertEqual(motorCount1, 0)

        // 2. Screen Recording revoked mid-capture causing `captureROIPNG == nil` -> `.paused(.permissionRevoked(.screenRecording))`.
        await screenCapturer.setOnCaptureHook {
            permissions.setGranted(false, for: .screenRecording)
        }
        await coordinator.submitUserText("キャンバスのグラフをクリック")
        let revokedState = await coordinator.currentState()
        XCTAssertEqual(revokedState, .paused(.permissionRevoked(.screenRecording)))
        XCTAssertTrue(backend.receivedRequests().isEmpty)
    }

    func testVisionRecognizerThrowRoutesImagelessSparseAXToPausedVisionUnsupportedAndAttachesROIWhenVisionSupported() async {
        let sparseChromeButton = CandidateElement(
            id: "#e1",
            snapshotEpoch: 1,
            pid: 7200,
            windowID: 92,
            role: "AXButton",
            title: "Close",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 108, y: 88, width: 14, height: 14)
        )
        let perception = PlainAXPerceptionDouble(
            candidates: [sparseChromeButton],
            ocrStandaloneCount: 0,
            visionRecognitionErrorDescription: "VNRecognizeTextRequest failed: simulated ANE error"
        )
        let screenCapturer = ControllableScreenCapturerDouble()
        await screenCapturer.setNextPNGTag("FALLBACK_ROI_ON_OCR_THROW")
        let backend = QueuedDecisionBackend(
            acceptsStillImages: false,
            decisions: [
                StepDecision(
                    mode: .act,
                    replyText: "ROI上の保存ボタンを押します。",
                    action: ActionSpec(
                        target: .roiPoint(cropID: "roi_current", nx: 0.5, ny: 0.5),
                        kind: .click
                    )
                )
            ]
        )
        let motor = ScriptableResolvedMotorExecutor()

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: ToggleablePermissionChecker(),
            screenCapturer: screenCapturer
        )

        // 1. Per R2-B1: OCR throw on sparse AX + `acceptsStillImages == false` routes unambiguously to `.paused(.visionUnsupported)`
        //    (NEVER `.paused(.targetAmbiguousOrStalled)`).
        await coordinator.submitUserText("保存をクリック")
        let textOnlyState = await coordinator.currentState()
        XCTAssertEqual(textOnlyState, .paused(.visionUnsupported))
        XCTAssertNotEqual(textOnlyState, .paused(.targetAmbiguousOrStalled))
        XCTAssertTrue(backend.receivedRequests().isEmpty)
        let motorCountTextOnly = await motor.resolvedCalls.count
        XCTAssertEqual(motorCountTextOnly, 0)

        // 2. When `acceptsStillImages == true`, OCR throw (`ocrStandaloneCount == 0 < 4`) triggers Row 3 ROI attachment.
        backend.setAcceptsStillImages(true)
        await coordinator.submitUserText("保存をクリック")
        let visionState = await coordinator.currentState()
        XCTAssertEqual(visionState, .idle)
        XCTAssertEqual(backend.receivedRequests().count, 1)
        XCTAssertNotNil(backend.receivedRequests().first?.payload.roiImagePNG)
        let motorCountVision = await motor.resolvedCalls.count
        XCTAssertEqual(motorCountVision, 1)
    }

    func testPreFireDriftDropsAndReObservesWithoutStallBannerAnd12StepCapEndsCleanly() async {
        let initialButton = CandidateElement(
            id: "#e1",
            snapshotEpoch: 1,
            pid: 7100,
            windowID: 91,
            role: "AXButton",
            title: "実行",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 160, y: 200, width: 88, height: 30)
        )
        let shiftedButton = CandidateElement(
            id: "#e1",
            snapshotEpoch: 2,
            pid: 7100,
            windowID: 91,
            role: "AXButton",
            title: "実行",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 240, y: 260, width: 88, height: 30)
        )
        let doneButton = CandidateElement(
            id: "#e1",
            snapshotEpoch: 3,
            pid: 7100,
            windowID: 91,
            role: "AXButton",
            title: "実行済み",
            valuePreview: "done",
            enabled: true,
            focused: true,
            screenRectPt: CGRect(x: 240, y: 260, width: 88, height: 30)
        )

        let crop = CropTransform(
            cropID: "roi_current",
            originPt: CGPoint(x: 100, y: 80),
            sizePt: CGSize(width: 640, height: 480),
            imageSizePx: CGSize(width: 640, height: 480)
        )
        let png = makeTestPNGData(width: 640, height: 480, tag: "DRIFT_TEST")
        let perception = ConfigurablePerceptionDouble(
            steps: [
                .init(candidates: [initialButton], roiCrop: crop, roiImagePNG: png, lumaValue: 32),
                .init(candidates: [shiftedButton], roiCrop: crop, roiImagePNG: png, lumaValue: 32),
                .init(candidates: [doneButton], roiCrop: crop, roiImagePNG: png, lumaValue: 96)
            ]
        )
        await perception.setPostVerifyStepOverride(
            .init(candidates: [doneButton], roiCrop: crop, roiImagePNG: png, lumaValue: 96)
        )

        let clickAct = StepDecision(
            mode: .act,
            replyText: "実行ボタンを押します。",
            action: ActionSpec(target: .candidateID("#e1"), kind: .click)
        )
        let backend = QueuedDecisionBackend(
            decisions: [
                clickAct, // Epoch 1 -> dropped due to pre-fire drift
                clickAct, // Epoch 2 -> succeeds at shifted position
                StepDecision(mode: .done, replyText: "実行が完了しました。")
            ]
        )
        let motor = ScriptableResolvedMotorExecutor()
        await motor.setQueuedOutcomes([
            .droppedStaleEpochOrDrift,
            .executed(MotorDispatchRecord(stepIndex: 2, kind: .axPerformPress, emittedAtContinuousTicks: 200))
        ])
        let verifier = InspectablePostActionVerifier()

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: ToggleablePermissionChecker(),
            postActionVerifier: verifier
        )

        // 1. Single pre-fire drift drops stale click, re-observes fresh at epoch 2 without `.targetAmbiguousOrStalled`, and finishes `.done`.
        await coordinator.submitUserText("実行を押して")
        let stateAfterSingleDrift = await coordinator.currentState()
        XCTAssertEqual(stateAfterSingleDrift, .idle)
        let motorCallsAfterRecovery = await motor.resolvedCalls
        XCTAssertEqual(motorCallsAfterRecovery.map(\.snapshotEpoch), [1, 2])
        XCTAssertEqual(backend.receivedRequests().map(\.snapshotEpoch), [1, 2, 3])

        // 2. Continuous 3-strike pre-fire drift cap -> concludes cleanly into `.idle` with reply (NEVER `.paused(.targetAmbiguousOrStalled)`).
        let driftMotor = ScriptableResolvedMotorExecutor()
        await driftMotor.setAlwaysReturnDrift(true)
        let driftBackend = QueuedDecisionBackend(defaultDecision: clickAct)
        let driftPerception = ConfigurablePerceptionDouble(
            defaultStep: .init(candidates: [shiftedButton], roiCrop: crop, roiImagePNG: png)
        )
        let driftCoordinator = SessionCoordinator(
            perception: driftPerception,
            backend: driftBackend,
            motorExecutor: driftMotor,
            permissionChecker: ToggleablePermissionChecker(),
            postActionVerifier: verifier
        )
        await driftCoordinator.submitUserText("実行を押して")
        let stateAfter3Drifts = await driftCoordinator.currentState()
        XCTAssertEqual(stateAfter3Drifts, .idle)
        XCTAssertNotEqual(stateAfter3Drifts, .paused(.targetAmbiguousOrStalled))
        let driftAttempts = await driftMotor.resolvedCalls.count
        XCTAssertEqual(driftAttempts, SessionCoordinator.maxConsecutivePreFireDriftDrops)

        // 3. 12-step verified `.act` continuation cap without `.done` -> concludes cleanly into `.idle` (NEVER `.paused(.targetAmbiguousOrStalled)`).
        let loopMotor = ScriptableResolvedMotorExecutor()
        let loopBackend = QueuedDecisionBackend(defaultDecision: clickAct)
        let loopVerifier = InspectablePostActionVerifier()
        await loopVerifier.setScriptedOutcomes(
            Array(
                repeating: .verifiedDelta(
                    axChanged: true,
                    pixelROIChanged: true,
                    observedAXNotifications: ["AXValueChanged"],
                    elapsedNanoseconds: 25_000_000
                ),
                count: 15
            )
        )
        let loopPerception = ConfigurablePerceptionDouble(
            defaultStep: .init(candidates: [shiftedButton], roiCrop: crop, roiImagePNG: png)
        )
        let loopCoordinator = SessionCoordinator(
            perception: loopPerception,
            backend: loopBackend,
            motorExecutor: loopMotor,
            permissionChecker: ToggleablePermissionChecker(),
            postActionVerifier: loopVerifier
        )
        await loopCoordinator.submitUserText("12回以上連続操作して")
        let stateAt12Cap = await loopCoordinator.currentState()
        let executedStepCount = await loopMotor.resolvedCalls.count
        let samplingAfterCap = await loopPerception.samplingMode
        let lastReply = await loopCoordinator.currentTranscriptEntries().last

        XCTAssertEqual(stateAt12Cap, .idle)
        XCTAssertNotEqual(stateAt12Cap, .paused(.targetAmbiguousOrStalled))
        XCTAssertEqual(executedStepCount, 12)
        XCTAssertEqual(samplingAfterCap, .inactiveZeroFPS)
        XCTAssertEqual(lastReply?.role, .assistant)
        XCTAssertTrue(lastReply?.text.contains("12") == true)
    }

    func testExternalEndpointROIImageFormatsTextPlusAXOCRPlusROIImgAnd5TurnInspectorEvictsTurn1OnTurn6() async {
        let perception = PlainAXPerceptionDouble(candidates: [])
        let screenCapturer = ControllableScreenCapturerDouble()
        let externalBackend = QueuedDecisionBackend(
            acceptsStillImages: true,
            transmitsExternally: true,
            brainLabel: "OpenCode Vision -> api.opencode.example.test",
            defaultDecision: StepDecision(mode: .done, replyText: "画像を確認しました。")
        )
        let motor = ScriptableResolvedMotorExecutor()

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: externalBackend,
            motorExecutor: motor,
            permissionChecker: ToggleablePermissionChecker(),
            screenCapturer: screenCapturer
        )

        var expectedPNGByTurn: [Int: Data] = [:]
        for turnNumber in 1...6 {
            let tag = "ROI_TURN_\(turnNumber)"
            await screenCapturer.setNextPNGTag(tag)
            await coordinator.submitUserText("グラフの色を確認 Turn \(turnNumber)")
            let entries = await coordinator.currentTurnInspectorEntries()
            if let lastPNG = entries.last?.roiImagePNG {
                expectedPNGByTurn[turnNumber] = lastPNG
            }
        }

        let badge = await coordinator.currentProvenanceBadge()
        XCTAssertTrue(badge.transmitsExternally)
        XCTAssertTrue(badge.transmittedModalities.contains(.stillImageROI))
        XCTAssertEqual(badge.formattedSentSummary, "Text + AX/OCR (+ROI Img)")

        let inspectorEntries = await coordinator.currentTurnInspectorEntries()
        XCTAssertEqual(inspectorEntries.count, 5)
        XCTAssertEqual(
            inspectorEntries.map(\.userTranscript),
            [
                "グラフの色を確認 Turn 2",
                "グラフの色を確認 Turn 3",
                "グラフの色を確認 Turn 4",
                "グラフの色を確認 Turn 5",
                "グラフの色を確認 Turn 6"
            ]
        )
        for (offset, entry) in inspectorEntries.enumerated() {
            let turnNum = offset + 2
            XCTAssertTrue(entry.imageAttached)
            XCTAssertEqual(entry.roiImagePNG, expectedPNGByTurn[turnNum])
            XCTAssertNotEqual(entry.roiImagePNG, expectedPNGByTurn[1])
            XCTAssertEqual(entry.imageDimsPx, CGSize(width: 640, height: 480))
        }

        // Switching to a local backend formats `"0 bytes external"` even when ROI images are supported.
        let localBackend = QueuedDecisionBackend(
            id: .appleFoundationModels,
            acceptsStillImages: true,
            transmitsExternally: false,
            brainLabel: "Apple FM -> This Mac",
            defaultDecision: StepDecision(mode: .done, replyText: "ローカル確認完了。")
        )
        await coordinator.setModelBackend(localBackend)
        await screenCapturer.setNextPNGTag("LOCAL_TURN_7")
        await coordinator.submitUserText("グラフの色を確認 Turn 7")
        let localBadge = await coordinator.currentProvenanceBadge()
        XCTAssertFalse(localBadge.transmitsExternally)
        XCTAssertEqual(localBadge.formattedSentSummary, "0 bytes external")

        await coordinator.clearTurnInspector()
        let clearedEntries = await coordinator.currentTurnInspectorEntries()
        XCTAssertTrue(clearedEntries.isEmpty)
    }

    func testMultiStepActLoopContinuesUntilDoneAndPausesAfterTwoZeroDeltaStrikes() async {
        // Part A: T1b-style 2-step chart edit (`bar` -> `bottom` -> `.done`).
        let barButton = CandidateElement(
            id: "#e1",
            snapshotEpoch: 1,
            pid: 7200,
            windowID: 92,
            role: "AXRadioButton",
            title: "棒グラフ",
            valuePreview: "0",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 160, y: 140, width: 88, height: 28)
        )
        let bottomButton = CandidateElement(
            id: "#e2",
            snapshotEpoch: 1,
            pid: 7200,
            windowID: 92,
            role: "AXRadioButton",
            title: "下",
            valuePreview: "0",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 260, y: 180, width: 64, height: 28)
        )

        let perception = PlainAXPerceptionDouble(candidates: [barButton, bottomButton])
        let screenCapturer = ControllableScreenCapturerDouble()
        let backend = QueuedDecisionBackend(
            decisions: [
                StepDecision(
                    mode: .act,
                    replyText: "棒グラフを選択します。",
                    action: ActionSpec(target: .candidateID("#e1"), kind: .click)
                ),
                StepDecision(
                    mode: .act,
                    replyText: "凡例を下へ変更します。",
                    action: ActionSpec(target: .candidateID("#e2"), kind: .click)
                ),
                StepDecision(
                    mode: .done,
                    replyText: "棒グラフにして凡例を下へ配置しました。"
                )
            ]
        )
        let motor = ScriptableResolvedMotorExecutor()
        await motor.setOnExecuteHook { callNumber in
            if callNumber == 1 {
                var selectedBar = barButton
                selectedBar.valuePreview = "1"
                await perception.update(candidates: [selectedBar, bottomButton])
            } else if callNumber == 2 {
                var selectedBar = barButton
                selectedBar.valuePreview = "1"
                var selectedBottom = bottomButton
                selectedBottom.valuePreview = "1"
                await perception.update(candidates: [selectedBar, selectedBottom])
            }
        }
        let verifier = InspectablePostActionVerifier()

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: ToggleablePermissionChecker(),
            screenCapturer: screenCapturer,
            postActionVerifier: verifier
        )

        await coordinator.submitUserText("棒グラフにして凡例を下へ")
        let completedState = await coordinator.currentState()
        let multiStepCalls = await motor.resolvedCalls
        XCTAssertEqual(completedState, .idle)
        XCTAssertEqual(multiStepCalls.map(\.candidateID), ["#e1", "#e2"])
        XCTAssertEqual(backend.receivedRequests().count, 3)

        // Part B: Inert locked control (0 AX delta, 0 pixel delta):
        // Strike 1 triggers 512x512 px tight-ROI retry; Strike 2 pauses fail-closed in `.paused(.targetAmbiguousOrStalled)`.
        await motor.setOnExecuteHook(nil)
        let inertTargetRect = CGRect(x: 320, y: 240, width: 96, height: 32)
        let inertControl = CandidateElement(
            id: "#o1",
            snapshotEpoch: 10,
            pid: 7200,
            windowID: 92,
            role: "OCRText",
            title: "Locked Action",
            enabled: true,
            focused: false,
            screenRectPt: inertTargetRect
        )
        let stallPerception = PlainAXPerceptionDouble(
            candidates: [inertControl],
            ocrStandaloneCount: 1
        )
        let stallScreen = ControllableScreenCapturerDouble()
        await stallScreen.setNextPNGTag("INERT_LOCKED_CONTROL", lumaValue: 50)
        let clickInert = StepDecision(
            mode: .act,
            replyText: "Locked Action をクリックします。",
            action: ActionSpec(target: .candidateID("#o1"), kind: .click)
        )
        let stallBackend = QueuedDecisionBackend(decisions: [clickInert, clickInert])
        let stallMotor = ScriptableResolvedMotorExecutor()
        let stallVerifier = InspectablePostActionVerifier()

        let stallCoordinator = SessionCoordinator(
            perception: stallPerception,
            backend: stallBackend,
            motorExecutor: stallMotor,
            permissionChecker: ToggleablePermissionChecker(),
            screenCapturer: stallScreen,
            postActionVerifier: stallVerifier
        )

        await stallCoordinator.submitUserText("Click Locked Action")
        let stalledState = await stallCoordinator.currentState()
        let recordedStrikes = await stallVerifier.recordedPriorStrikes
        let requestedScopes = await stallScreen.requestedScopes
        let stallRequests = stallBackend.receivedRequests()

        XCTAssertEqual(stalledState, .paused(.targetAmbiguousOrStalled))
        XCTAssertEqual(recordedStrikes, [0, 1])
        XCTAssertEqual(
            requestedScopes,
            [
                .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
                .postVerifyRetryTightCrop(targetRectQuartzPt: inertTargetRect, maxSquarePx: 512)
            ]
        )
        XCTAssertEqual(stallRequests.count, 2)
        XCTAssertEqual(stallRequests.last?.payload.roiImageDimsPx, CGSize(width: 512, height: 512))
        let finalSampling = await stallScreen.currentSamplingMode()
        XCTAssertEqual(finalSampling, .inactiveZeroFPS)
    }

    @MainActor
    func testSCStreamLifecycleAndOverlayAnnotationPresentationDismissalAndJapaneseClearCommand() async {
        let anchorButton = CandidateElement(
            id: "#e1",
            snapshotEpoch: 1,
            pid: 7100,
            windowID: 91,
            role: "AXPopUpButton",
            title: "グラフの種類",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 180, y: 120, width: 120, height: 28)
        )
        let crop = CropTransform(
            cropID: "roi_current",
            originPt: CGPoint(x: 100, y: 80),
            sizePt: CGSize(width: 640, height: 480),
            imageSizePx: CGSize(width: 640, height: 480)
        )
        let png = makeTestPNGData(width: 640, height: 480, tag: "ANNOTATE_ROI")
        let perception = ConfigurablePerceptionDouble(
            defaultStep: .init(candidates: [anchorButton], roiCrop: crop, roiImagePNG: png)
        )
        let annotateDecision = StepDecision(
            mode: .annotate,
            replyText: "右上のポップアップでグラフの種類を変更できます。",
            annotations: [
                AnnotationSpec(id: "a1", shape: .circle, targetCandidateID: "#e1", colorHex: "#38d9f5"),
                AnnotationSpec(
                    id: "a2",
                    shape: .colorSwatch,
                    targetCandidateID: "#e1",
                    colorHex: "#38d9f5",
                    backgroundHex: "#151f2b"
                )
            ]
        )
        let backend = QueuedDecisionBackend(decisions: [annotateDecision])
        let motor = ScriptableResolvedMotorExecutor()
        let overlaySpy = SpyOverlayPresenter()
        let bridge = MainActorOverlayBridge(presenter: overlaySpy)

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: ToggleablePermissionChecker(),
            speechAssets: SpeechReadinessProbe(
                supportedLocalesReader: { ["ja_JP", "en_US"] },
                installedLocalesReader: { ["ja_JP", "en_US"] }
            ),
            overlayBridge: bridge
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        let existentialStore: any SessionCoordinating = uiStore

        // 1. Voice listening / mute / stop / thinking SCStream 0/2 fps transitions.
        let initialSampling = await perception.samplingMode
        XCTAssertEqual(initialSampling, .inactiveZeroFPS)

        uiStore.toggleInputModality()
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .listening)
        let listeningSampling = await perception.samplingMode
        XCTAssertEqual(listeningSampling, .activeTwoFPS)

        uiStore.setMicMuted(true)
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .muted)
        let mutedSampling = await perception.samplingMode
        XCTAssertEqual(mutedSampling, .inactiveZeroFPS)

        uiStore.toggleInputModality()
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, .idle)

        // 2. `.annotate` turn renders 2 overlays, executes 0 motor calls, and returns stream to 0 fps on `.idle`.
        uiStore.submitUserText("グラフの種類をどこで変える？")
        await uiStore.flushCommands()

        let modeHistory = await perception.samplingModeHistory
        XCTAssertTrue(modeHistory.contains(.activeTwoFPS))
        let restingSampling = await perception.samplingMode
        XCTAssertEqual(restingSampling, .inactiveZeroFPS)
        let annotateMotorCalls = await motor.resolvedCalls.count
        XCTAssertEqual(annotateMotorCalls, 0)
        XCTAssertTrue(existentialStore.hasActiveOverlays)
        XCTAssertEqual(existentialStore.activeAnnotations.map(\.id), ["a1", "a2"])

        // 3. Single-annotation dismissal through `any SessionCoordinating` existential dispatches dynamically.
        existentialStore.dismissAnnotation(id: "a1")
        await uiStore.flushCommands()
        XCTAssertEqual(existentialStore.activeAnnotations.map(\.id), ["a2"])
        XCTAssertEqual(overlaySpy.activeAnnotations.map(\.id), ["a2"])
        XCTAssertTrue(existentialStore.hasActiveOverlays)

        // 4. Japanese clear-annotations command ("注釈を消して") clears remaining overlays locally with 0 LLM/motor calls.
        let requestsBeforeClear = backend.receivedRequests().count
        uiStore.submitUserText("注釈を消して")
        await uiStore.flushCommands()

        XCTAssertFalse(existentialStore.hasActiveOverlays)
        XCTAssertTrue(existentialStore.activeAnnotations.isEmpty)
        XCTAssertTrue(overlaySpy.activeAnnotations.isEmpty)
        XCTAssertGreaterThanOrEqual(overlaySpy.clearAllCallCount, 1)
        XCTAssertEqual(backend.receivedRequests().count, requestsBeforeClear, "Clear command must make 0 LLM calls")
    }

    @MainActor
    func testCoordinatorNormalizesBareCandidateIDsForActionAndAnnotationAndRejectsUnknownIDsFailClosed() async {
        let chartPopup = CandidateElement(
            id: "#e12",
            snapshotEpoch: 1,
            pid: 7100,
            windowID: 91,
            role: "AXPopUpButton",
            title: "グラフの種類",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 180, y: 120, width: 120, height: 28)
        )
        let ocrBadge = CandidateElement(
            id: "#o3",
            snapshotEpoch: 1,
            pid: 7100,
            windowID: 91,
            role: "AXStaticText",
            title: "凡例",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 340, y: 220, width: 80, height: 24)
        )
        let crop = CropTransform(
            cropID: "roi_current",
            originPt: CGPoint(x: 100, y: 80),
            sizePt: CGSize(width: 640, height: 480),
            imageSizePx: CGSize(width: 640, height: 480)
        )
        let png = makeTestPNGData(width: 640, height: 480, tag: "NORMALIZE_ID_ROI")
        let perception = ConfigurablePerceptionDouble(
            defaultStep: .init(candidates: [chartPopup, ocrBadge], roiCrop: crop, roiImagePNG: png)
        )

        let bareAnnotate = StepDecision(
            mode: .annotate,
            replyText: "上部のポップアップで変更できます。",
            annotations: [
                AnnotationSpec(id: "a1", shape: .box, targetCandidateID: " e12 ", colorHex: "#38d9f5"),
                AnnotationSpec(id: "a2", shape: .circle, targetCandidateID: "#o3", colorHex: "#38d9f5")
            ]
        )
        let bareDragAct = StepDecision(
            mode: .act,
            replyText: "凡例へドラッグします。",
            action: ActionSpec(
                target: .candidateID(" e12 "),
                kind: .drag,
                parameters: ActionParameters(dragToCandidateID: "o3")
            )
        )
        let unknownBareAct = StepDecision(
            mode: .act,
            replyText: "存在しない要素をクリックします。",
            action: ActionSpec(
                target: .candidateID("e999"),
                kind: .click
            )
        )
        let unknownPrefixedAnnotate = StepDecision(
            mode: .annotate,
            replyText: "存在しない要素を注釈します。",
            annotations: [
                AnnotationSpec(id: "bad1", shape: .box, targetCandidateID: "#e999")
            ]
        )

        let backend = QueuedDecisionBackend(
            decisions: [bareAnnotate, bareDragAct, unknownBareAct, unknownPrefixedAnnotate]
        )
        let motor = ScriptableResolvedMotorExecutor()
        let overlaySpy = SpyOverlayPresenter()
        let bridge = MainActorOverlayBridge(presenter: overlaySpy)

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: ToggleablePermissionChecker(),
            speechAssets: SpeechReadinessProbe(
                supportedLocalesReader: { ["ja_JP", "en_US"] },
                installedLocalesReader: { ["ja_JP", "en_US"] }
            ),
            overlayBridge: bridge
        )

        // 1. Bare annotation ID " e12 " normalizes to "#e12"; prefixed "#o3" stays "#o3".
        await coordinator.submitUserText("グラフの種類をどこで変える？")
        let stateAfterAnnotate = await coordinator.currentState()
        XCTAssertEqual(stateAfterAnnotate, .idle)
        XCTAssertEqual(overlaySpy.activeAnnotations.map { $0.spec.targetCandidateID }, ["#e12", "#o3"])
        let motorAfterAnnotate = await motor.resolvedCalls.count
        XCTAssertEqual(motorAfterAnnotate, 0)

        // 2. Bare action target " e12 " and bare dragToCandidateID "o3" normalize to "#e12" and "#o3".
        await coordinator.submitUserText("凡例の位置へドラッグして")
        let stateAfterAct = await coordinator.currentState()
        XCTAssertEqual(stateAfterAct, .idle)
        let callsAfterAct = await motor.resolvedCalls
        XCTAssertEqual(callsAfterAct.count, 1)
        XCTAssertEqual(callsAfterAct.first?.candidateID, "#e12")
        XCTAssertEqual(callsAfterAct.first?.action.target, .candidateID("#e12"))
        XCTAssertEqual(callsAfterAct.first?.action.parameters.dragToCandidateID, "#o3")
        XCTAssertEqual(callsAfterAct.first?.targetContext.dragDestinationCandidate?.id, "#o3")

        // 3. Unknown bare ID "e999" fails closed with 0 additional motor dispatches.
        await coordinator.submitUserText("不明ボタンをクリック")
        let stateAfterUnknownBare = await coordinator.currentState()
        XCTAssertEqual(stateAfterUnknownBare, .paused(.targetAmbiguousOrStalled))
        let callsAfterUnknownBare = await motor.resolvedCalls.count
        XCTAssertEqual(callsAfterUnknownBare, 1)

        // 4. Unknown prefixed annotation ID "#e999" (with no fallback rect) also fails closed.
        await coordinator.submitUserText("不明要素を注釈")
        let stateAfterUnknownAnnotate = await coordinator.currentState()
        XCTAssertEqual(stateAfterUnknownAnnotate, .paused(.targetAmbiguousOrStalled))
        let callsAfterUnknownAnnotate = await motor.resolvedCalls.count
        XCTAssertEqual(callsAfterUnknownAnnotate, 1)
    }

    @MainActor
    func testSlowTurnWithInterleavedEpochCapturesExecutesWithinRetentionAndDropsWhenEvictedOrGone() async {
        // 1. End-to-end SessionCoordinator + ActionExecutor + default AXElementRegistry (`maxRetainedEpochs == 32`):
        //    capturing newer epochs while a slow external model turn is in flight no longer evicts the decision epoch.
        let perceptionClock = RetentionTestPerceptionClock()
        let driver = RetentionTestAXDriver(buttonCount: 8)
        let registry = AXElementRegistry(testDriver: driver, clock: perceptionClock)
        let snapshotter = AXSnapshotter(registry: registry)
        let motorClock = InstantRetentionMotorClock()
        let actionExecutor = ActionExecutor(
            axPerformer: registry,
            clock: motorClock,
            cgEventSink: { _ in },
            initialCursorLocationProvider: { .zero }
        )
        let interleavedBackend = InterleavedCaptureDecisionBackend(
            snapshotter: snapshotter,
            interleavedEpochs: [501, 502, 503],
            decision: StepDecision(
                mode: .act,
                replyText: "Step 1 をクリックします。",
                action: ActionSpec(
                    target: .candidateID("#e1"),
                    kind: .click
                )
            )
        )

        let coordinator = SessionCoordinator(
            perception: snapshotter,
            backend: interleavedBackend,
            motorExecutor: actionExecutor,
            permissionChecker: ToggleablePermissionChecker(),
            speechAssets: SpeechReadinessProbe(
                supportedLocalesReader: { ["ja_JP", "en_US"] },
                installedLocalesReader: { ["ja_JP", "en_US"] }
            )
        )

        await coordinator.submitUserText("Click Step 1")
        let stateAfterSlowTurn = await coordinator.currentState()
        XCTAssertEqual(stateAfterSlowTurn, .idle)
        XCTAssertEqual(driver.pressedNodeIDs(), ["btn-1"])
        let retainedInDefault = await registry.retainedEpochs()
        XCTAssertTrue(retainedInDefault.contains(1))
        XCTAssertTrue(retainedInDefault.isSuperset(of: [501, 502, 503]))

        // 2. Bounded ring (`maxRetainedEpochs: 2`) still fails closed with `.droppedStaleEpochOrDrift`
        //    once a decision epoch expires past retention OR when the live target disappears / drifts > 8 pt.
        let boundedDriver = RetentionTestAXDriver(buttonCount: 8)
        let boundedRegistry = AXElementRegistry(
            testDriver: boundedDriver,
            clock: perceptionClock,
            maxRetainedEpochs: 2
        )
        let boundedSnapshotter = AXSnapshotter(registry: boundedRegistry)
        let boundedExecutor = ActionExecutor(
            axPerformer: boundedRegistry,
            clock: motorClock,
            cgEventSink: { _ in },
            initialCursorLocationProvider: { .zero }
        )

        let snap20 = await boundedSnapshotter.captureSnapshot(epoch: 20)
        let candidateEpoch20 = snap20.candidates[0]
        _ = await boundedSnapshotter.captureSnapshot(epoch: 21) // Epoch 20 still retained (2-slot window: [20, 21]).

        let withinRetentionOutcome = await boundedExecutor.executeResolved(
            action: ActionSpec(target: .candidateID("#e1"), kind: .click),
            candidate: candidateEpoch20,
            targetContext: MotorTargetContext(
                snapshotWindowID: snap20.windowID,
                snapshotWindowOwnerPID: snap20.frontmostPID,
                snapshotWindowBoundsQuartzPt: snap20.windowBoundsQuartzPt
            ),
            snapshotEpoch: 20,
            stepIndex: 1,
            speedProfile: .fast,
            abortToken: .never
        )
        if case .executed = withinRetentionOutcome {
            // Expected: decision epoch 20 is still within retention and passes live pre-fire guard.
        } else {
            XCTFail("Expected .executed within retention, got \(withinRetentionOutcome)")
        }

        // Epoch 22 evicts epoch 20 from the 2-slot window ([21, 22]) -> epoch 20 must drop fail-closed.
        let snap22 = await boundedSnapshotter.captureSnapshot(epoch: 22)
        let evictedOutcome = await boundedExecutor.executeResolved(
            action: ActionSpec(target: .candidateID("#e1"), kind: .click),
            candidate: candidateEpoch20,
            targetContext: MotorTargetContext(
                snapshotWindowID: snap20.windowID,
                snapshotWindowOwnerPID: snap20.frontmostPID,
                snapshotWindowBoundsQuartzPt: snap20.windowBoundsQuartzPt
            ),
            snapshotEpoch: 20,
            stepIndex: 2,
            speedProfile: .fast,
            abortToken: .never
        )
        XCTAssertEqual(evictedOutcome, .droppedStaleEpochOrDrift)

        // Even for active retained epoch 22, a vanished or > 8 pt drifted target still drops fail-closed.
        boundedDriver.removeNode(id: "btn-1")
        let vanishedOutcome = await boundedExecutor.executeResolved(
            action: ActionSpec(target: .candidateID("#e1"), kind: .click),
            candidate: snap22.candidates[0],
            targetContext: MotorTargetContext(
                snapshotWindowID: snap22.windowID,
                snapshotWindowOwnerPID: snap22.frontmostPID,
                snapshotWindowBoundsQuartzPt: snap22.windowBoundsQuartzPt
            ),
            snapshotEpoch: 22,
            stepIndex: 3,
            speedProfile: .fast,
            abortToken: .never
        )
        XCTAssertEqual(vanishedOutcome, .droppedStaleEpochOrDrift)
    }

    func testStepHistoryDistinguishesPriorTurnEntriesFromCurrentTurnVerifiedAndRetrySteps() async {
        let saveButton = CandidateElement(
            id: "#e1",
            snapshotEpoch: 1,
            pid: 7400,
            windowID: 94,
            role: "AXButton",
            title: "保存",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 160, y: 140, width: 88, height: 28)
        )
        let searchButton = CandidateElement(
            id: "#e2",
            snapshotEpoch: 1,
            pid: 7400,
            windowID: 94,
            role: "AXButton",
            title: "検索",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 268, y: 140, width: 88, height: 28)
        )

        let perception = PlainAXPerceptionDouble(candidates: [saveButton, searchButton])
        let screenCapturer = ControllableScreenCapturerDouble()
        let verifier = InspectablePostActionVerifier()
        await verifier.setScriptedOutcomes([
            // Turn 1 Step 1: verified delta -> Step 2 sees [current-turn act:... (verified)] and returns done.
            .verifiedDelta(
                axChanged: true,
                pixelROIChanged: true,
                observedAXNotifications: ["AXValueChanged"],
                elapsedNanoseconds: 20_000_000
            ),
            // Turn 2 Step 1: zero-delta Strike 1 -> Step 2 sees [current-turn act-retry:...] alongside [prior-turn].
            .zeroDeltaAttempt1RetryWithTightROI(
                retryFocusRectQuartzPt: searchButton.screenRectPt,
                elapsedNanoseconds: 140_000_000
            ),
            // Turn 2 Step 2: zero-delta Strike 2 -> pauses fail-closed.
            .stalledPauseAfterTwoStrikes(elapsedNanoseconds: 140_000_000)
        ])

        let backend = QueuedDecisionBackend(
            decisions: [
                StepDecision(
                    mode: .act,
                    replyText: "保存をクリックします。",
                    action: ActionSpec(target: .candidateID("#e1"), kind: .click)
                ),
                StepDecision(
                    mode: .done,
                    replyText: "保存をクリックしました。"
                ),
                StepDecision(
                    mode: .act,
                    replyText: "検索をクリックします。",
                    action: ActionSpec(target: .candidateID("#e2"), kind: .click)
                ),
                StepDecision(
                    mode: .act,
                    replyText: "検索を再試行します。",
                    action: ActionSpec(target: .candidateID("#e2"), kind: .click)
                )
            ]
        )
        let motor = ScriptableResolvedMotorExecutor()

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: ToggleablePermissionChecker(),
            screenCapturer: screenCapturer,
            postActionVerifier: verifier
        )

        // Turn 1: single verified action followed by done.
        await coordinator.submitUserText("保存ボタンを押して")
        let stateAfterTurn1 = await coordinator.currentState()
        XCTAssertEqual(stateAfterTurn1, .idle)

        let turn1Requests = backend.receivedRequests()
        XCTAssertEqual(turn1Requests.count, 2)
        XCTAssertTrue(turn1Requests[0].payload.stepHistorySummary.isEmpty)
        let turn1Step2History = turn1Requests[1].payload.stepHistorySummary
        XCTAssertEqual(turn1Step2History.count, 1)
        XCTAssertTrue(turn1Step2History[0].hasPrefix("[current-turn act:"))
        XCTAssertTrue(turn1Step2History[0].contains("#e1 \"保存\""))
        XCTAssertTrue(turn1Step2History[0].hasSuffix("(verified)"))

        // Turn 2: prior turn entries carry `[prior-turn]` prefix; Strike-1 retry carries `[current-turn act-retry:...]`.
        backend.clearReceivedRequests()
        await coordinator.submitUserText("検索ボタンを押して")
        let stateAfterTurn2 = await coordinator.currentState()
        XCTAssertEqual(stateAfterTurn2, .paused(.targetAmbiguousOrStalled))

        let turn2Requests = backend.receivedRequests()
        XCTAssertEqual(turn2Requests.count, 2)
        let turn2Step1History = turn2Requests[0].payload.stepHistorySummary
        XCTAssertFalse(turn2Step1History.isEmpty)
        XCTAssertTrue(turn2Step1History.allSatisfy { $0.hasPrefix("[prior-turn] ") })
        XCTAssertFalse(turn2Step1History.contains { $0.contains("[current-turn ") })

        let turn2Step2History = turn2Requests[1].payload.stepHistorySummary
        XCTAssertTrue(turn2Step2History.contains { $0.hasPrefix("[prior-turn] ") })
        XCTAssertTrue(
            turn2Step2History.contains {
                $0.hasPrefix("[current-turn act-retry:")
                    && $0.contains("#e2 \"検索\"")
                    && $0.contains("(zero delta -> 512x512 ROI retry")
                    && $0.contains("unverified — MUST emit one retry act on target)")
            }
        )
    }

    func testActivateAppStepHistoryRecordsTargetBundleIdentifierRatherThanPriorAppResolvedCandidate() async {
        let priorAppCandidate = CandidateElement(
            id: "#e2",
            snapshotEpoch: 1,
            pid: 8101,
            bundleID: "app.skydive.note-fixture-a",
            windowID: 201,
            role: "AXStaticText",
            title: "SkydiveNoteFixtureA",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 120, y: 120, width: 220, height: 28)
        )
        let targetAppTitleField = CandidateElement(
            id: "#e1",
            snapshotEpoch: 2,
            pid: 8102,
            bundleID: "app.skydive.note-fixture-b",
            windowID: 202,
            role: "AXTextField",
            title: "Note Title",
            valuePreview: "Draft B",
            enabled: true,
            focused: true,
            screenRectPt: CGRect(x: 720, y: 260, width: 280, height: 32)
        )

        let perception = ConfigurablePerceptionDouble(
            steps: [
                .init(candidates: [priorAppCandidate]),
                .init(candidates: [targetAppTitleField])
            ],
            defaultStep: .init(candidates: [targetAppTitleField])
        )
        let screenCapturer = ControllableScreenCapturerDouble()
        let verifier = InspectablePostActionVerifier()
        await verifier.setScriptedOutcomes([
            .verifiedDelta(
                axChanged: true,
                pixelROIChanged: true,
                observedAXNotifications: ["AXApplicationActivated"],
                elapsedNanoseconds: 18_000_000
            )
        ])

        let backend = QueuedDecisionBackend(
            decisions: [
                StepDecision(
                    mode: .act,
                    replyText: "Note Fixture B を前面に切り替えます。",
                    action: ActionSpec(
                        target: .candidateID("#e2"),
                        kind: .activateApp,
                        parameters: ActionParameters(bundleIdentifier: " app.skydive.note-fixture-b ")
                    )
                ),
                StepDecision(
                    mode: .done,
                    replyText: "Note Fixture B をアクティブにしました。"
                )
            ]
        )
        let motor = ScriptableResolvedMotorExecutor()
        await motor.setQueuedOutcomes([
            .executed(
                MotorDispatchRecord(
                    stepIndex: 1,
                    kind: .activateApp,
                    emittedAtContinuousTicks: MonotonicTime.nowTicks()
                )
            )
        ])

        struct StubRunningAppResolver: RunningApplicationResolving, Sendable {
            let apps: [RunningApplicationDescriptor]
            func runningRegularApplications() -> [RunningApplicationDescriptor] { apps }
        }

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: ToggleablePermissionChecker(),
            screenCapturer: screenCapturer,
            postActionVerifier: verifier,
            runningAppResolver: StubRunningAppResolver(
                apps: [
                    RunningApplicationDescriptor(
                        pid: 8101,
                        bundleIdentifier: "app.skydive.note-fixture-a",
                        localizedName: "SkydiveNoteFixtureA"
                    ),
                    RunningApplicationDescriptor(
                        pid: 8102,
                        bundleIdentifier: "app.skydive.note-fixture-b",
                        localizedName: "SkydiveNoteFixtureB"
                    )
                ]
            )
        )

        await coordinator.submitUserText("Note Fixture B を前面に出して")
        let finalState = await coordinator.currentState()
        XCTAssertEqual(finalState, .idle)

        let requests = backend.receivedRequests()
        guard requests.count == 2 else {
            return XCTFail("Expected 2 backend requests, got \(requests.count)")
        }
        let step2History = requests[1].payload.stepHistorySummary
        XCTAssertEqual(
            step2History,
            ["[current-turn act:activateApp] app.skydive.note-fixture-b (verified)"]
        )
        XCTAssertFalse(step2History.contains { $0.contains("#e2") || $0.contains("SkydiveNoteFixtureA") })
    }
}

private struct RetentionTestPerceptionClock: PerceptionClock, Sendable {
    func nowTicks() -> UInt64 { 100_000 }
    func nowNanoseconds() -> UInt64 { 100_000_000 }
}

private final class InstantRetentionMotorClock: MotorClock, Sendable {
    private let ticksLock = OSAllocatedUnfairLock<UInt64>(initialState: 1_000_000)

    func nowTicks() -> UInt64 {
        ticksLock.withLock { $0 }
    }

    func sleep(untilContinuousTicks targetTicks: UInt64, abortToken: AbortToken) async {
        if abortToken.isAborted || Task.isCancelled {
            return
        }
        ticksLock.withLock { current in
            if targetTicks > current {
                current = targetTicks
            }
        }
    }

    func withDeadline<T: Sendable>(
        nanoseconds: UInt64,
        abortToken: AbortToken,
        operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        if abortToken.isAborted || Task.isCancelled {
            return nil
        }
        let start = nowTicks()
        let result = await operation()
        let end = nowTicks()
        guard !abortToken.isAborted,
              MonotonicTime.elapsedNanoseconds(from: start, to: end) < nanoseconds else {
            return nil
        }
        return result
    }
}

private final class RetentionTestAXDriver: AXSnapshotTestDriving, Sendable {
    private struct State: Sendable {
        var nodes: [String: AXSimulatedNodeSnapshot]
        var pressed: [String] = []
    }

    private let windowsList: [AXOnScreenWindowDescriptor]
    private let rootSnapshot: AXSimulatedRootSnapshot
    private let state: OSAllocatedUnfairLock<State>

    init(buttonCount: Int) {
        let winBounds = CGRect(x: 100, y: 80, width: 700, height: 500)
        self.windowsList = [
            AXOnScreenWindowDescriptor(
                windowID: 301,
                ownerPID: 6161,
                layer: 0,
                boundsQuartzPt: winBounds,
                title: "Retention Fixture"
            )
        ]
        let childIDs = (1...buttonCount).map { "btn-\($0)" }
        var map: [String: AXSimulatedNodeSnapshot] = [
            "win-1": AXSimulatedNodeSnapshot(
                role: "AXWindow",
                title: "Retention Fixture",
                screenRectPt: winBounds,
                windowNumber: 301,
                children: childIDs
            )
        ]
        for idx in 1...buttonCount {
            map["btn-\(idx)"] = AXSimulatedNodeSnapshot(
                role: "AXButton",
                title: "Step \(idx)",
                screenRectPt: CGRect(
                    x: 130,
                    y: CGFloat(110 + idx * 36),
                    width: 140,
                    height: 28
                ),
                windowNumber: 301
            )
        }
        self.rootSnapshot = AXSimulatedRootSnapshot(focusedWindow: "win-1", windows: ["win-1"])
        self.state = OSAllocatedUnfairLock(initialState: State(nodes: map))
    }

    func pressedNodeIDs() -> [String] {
        state.withLock { $0.pressed }
    }

    func removeNode(id: String) {
        state.withLock { _ = $0.nodes.removeValue(forKey: id) }
    }

    func currentProcessID() -> Int32 { 9999 }

    func frontmostApplication(excludePID: Int32?) -> AXFrontmostApplicationDescriptor? {
        AXFrontmostApplicationDescriptor(
            pid: 6161,
            bundleID: "app.skydive.retention-fixture",
            localizedName: "RetentionFixture"
        )
    }

    func onScreenWindows() -> [AXOnScreenWindowDescriptor] { windowsList }

    func createApplicationElement(pid: Int32) -> String? { "app-\(pid)" }

    func setMessagingTimeout(nodeID: String, timeoutSeconds: Float) -> Result<Void, AXIPCError> {
        .success(())
    }

    func copyRoots(appNodeID: String, pid: Int32, timeoutSeconds: Float) -> Result<AXSimulatedRootSnapshot, AXIPCError> {
        .success(rootSnapshot)
    }

    func inspectNode(nodeID: String, timeoutSeconds: Float) -> Result<AXSimulatedNodeSnapshot, AXIPCError> {
        guard let node = state.withLock({ $0.nodes[nodeID] }) else {
            return .failure(.invalidElement)
        }
        return .success(node)
    }

    func copyLiveRectAndWindow(nodeID: String, timeoutSeconds: Float) -> Result<AXLiveRectAndWindow, AXIPCError> {
        guard let node = state.withLock({ $0.nodes[nodeID] }),
              let rect = node.screenRectPt else {
            return .failure(.invalidElement)
        }
        return .success(AXLiveRectAndWindow(screenRectPt: rect, windowNumber: node.windowNumber))
    }

    func performPress(nodeID: String, timeoutSeconds: Float) -> Bool {
        state.withLock { mutable in
            guard mutable.nodes[nodeID] != nil else {
                return false
            }
            mutable.pressed.append(nodeID)
            return true
        }
    }

    func setValue(nodeID: String, text: String, timeoutSeconds: Float) -> Bool { true }
    func setFocused(nodeID: String, focused: Bool, timeoutSeconds: Float) -> Bool { true }
}

private final class InterleavedCaptureDecisionBackend: ModelBackend, Sendable {
    let id: BackendID = .openAICompatible(endpointID: UUID())
    let latencyClass: BackendLatencyClass = .classADirectAPI

    private let snapshotter: AXSnapshotter
    private let interleavedEpochs: [UInt64]
    private let decision: StepDecision

    init(
        snapshotter: AXSnapshotter,
        interleavedEpochs: [UInt64],
        decision: StepDecision
    ) {
        self.snapshotter = snapshotter
        self.interleavedEpochs = interleavedEpochs
        self.decision = decision
    }

    func probeReadiness() async -> BackendReadiness { .ready }

    func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: true,
            structuredOutput: .jsonSchema,
            supportsStreaming: true,
            contextWindowTokens: 32_768,
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: true
        )
    }

    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        ProvenanceBadge(
            brainLabel: "OpenAI-Compatible -> api.example.test",
            payerLabel: "User API Key",
            transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
            transmitsExternally: true,
            activeCustomRuleCount: activeCustomRuleCount
        )
    }

    func countTokens(for payload: PromptPayload) async -> Int { 180 }

    func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        let capturedSnapshotter = snapshotter
        let epochsToCapture = interleavedEpochs
        let responseDecision = decision
        return AsyncThrowingStream { continuation in
            let task = Task {
                for extraEpoch in epochsToCapture {
                    if abortToken.isAborted || Task.isCancelled {
                        continuation.finish(throwing: ProviderError.cancelled)
                        return
                    }
                    _ = await capturedSnapshotter.captureSnapshot(epoch: extraEpoch)
                }
                if abortToken.isAborted || Task.isCancelled {
                    continuation.finish(throwing: ProviderError.cancelled)
                    return
                }
                continuation.yield(.completed(responseDecision, promptTokens: 180))
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    func cancelActiveTurn() async {}
}

private func makeTestPNGData(width: UInt32, height: UInt32, tag: String) -> Data {
    var bytes: [UInt8] = [
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D,
        0x49, 0x48, 0x44, 0x52,
        UInt8((width >> 24) & 0xFF),
        UInt8((width >> 16) & 0xFF),
        UInt8((width >> 8) & 0xFF),
        UInt8(width & 0xFF),
        UInt8((height >> 24) & 0xFF),
        UInt8((height >> 16) & 0xFF),
        UInt8((height >> 8) & 0xFF),
        UInt8(height & 0xFF),
        0x08, 0x06, 0x00, 0x00, 0x00
    ]
    bytes.append(contentsOf: tag.utf8)
    return Data(bytes)
}
