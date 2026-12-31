import CoreGraphics
import Foundation
import SkydiveCore
import SkydiveOrchestrator
import XCTest
import os

// MARK: - Deterministic Test Doubles for Vision-Unsupported Pause & Fresh Recovery

private actor CanvasRecoveryPerceptionDouble: MultimodalPerceptionCapturing {
    private var toolbarOCRCandidates: [CandidateElement]
    private var currentCrop: CropTransform
    private var currentPNG: Data
    private var currentLuma: UInt8 = 44

    private(set) var samplingMode: CaptureStreamSamplingMode = .inactiveZeroFPS
    private(set) var capturedEpochs: [UInt64] = []
    private(set) var capturedRequests: [MultimodalCaptureRequest] = []

    init(
        toolbarOCRCandidates: [CandidateElement],
        initialCrop: CropTransform,
        initialPNG: Data
    ) {
        self.toolbarOCRCandidates = toolbarOCRCandidates
        self.currentCrop = initialCrop
        self.currentPNG = initialPNG
    }

    func updateCanvasGeometryAndPixels(
        newCrop: CropTransform,
        newPNG: Data,
        newLuma: UInt8 = 88
    ) {
        self.currentCrop = newCrop
        self.currentPNG = newPNG
        self.currentLuma = newLuma
    }

    func advancePostClickLuma(_ newLuma: UInt8) {
        self.currentLuma = newLuma
    }

    func setSamplingMode(_ mode: CaptureStreamSamplingMode) async {
        samplingMode = mode
    }

    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        capturedEpochs.append(epoch)
        return buildSnapshot(epoch: epoch, attachROIImage: false)
    }

    func captureMultimodalSnapshot(_ request: MultimodalCaptureRequest) async -> ObservationSnapshot {
        capturedEpochs.append(request.epoch)
        capturedRequests.append(request)
        return buildSnapshot(epoch: request.epoch, attachROIImage: request.backendAcceptsStillImages)
    }

    func captureVerificationDigestAndLuma(
        epoch: UInt64,
        targetWindowID: UInt32?,
        targetRectQuartzPt: CGRect?
    ) async -> (axDigest: AXSnapshotDigest, lumaGrid: LumaGrid64x36?) {
        let snap = buildSnapshot(epoch: epoch, attachROIImage: false)
        let grid = LumaGrid64x36(
            cellMeans: [UInt8](repeating: currentLuma, count: LumaGrid64x36.cellCount),
            sourceBoundsQuartzPt: currentCrop.boundsPt,
            computedAtContinuousTicks: epoch * 100
        )
        return (AXSnapshotDigest.compute(from: snap), grid)
    }

    private func buildSnapshot(epoch: UInt64, attachROIImage: Bool) -> ObservationSnapshot {
        let stamped = toolbarOCRCandidates.map { candidate -> CandidateElement in
            var copy = candidate
            copy.snapshotEpoch = epoch
            return copy
        }
        let grid = LumaGrid64x36(
            cellMeans: [UInt8](repeating: currentLuma, count: LumaGrid64x36.cellCount),
            sourceBoundsQuartzPt: currentCrop.boundsPt,
            computedAtContinuousTicks: epoch * 100
        )
        return ObservationSnapshot(
            epoch: epoch,
            capturedAtContinuousTicks: epoch * 100,
            frontmostPID: 8300,
            frontmostBundleID: "app.skydive.canvas-fixture",
            frontmostAppName: "SkydiveCanvasFixture",
            windowID: 105,
            windowTitle: "T7 Non-AX Canvas",
            isPartialSnapshot: false,
            candidates: stamped,
            roiCrop: attachROIImage ? currentCrop : nil,
            windowBoundsQuartzPt: currentCrop.boundsPt,
            roiImagePNG: attachROIImage ? currentPNG : nil,
            lumaGridHash64x36: grid.quantizedHash,
            ocrMergedIntoAXCount: 0,
            ocrStandaloneCount: stamped.count
        )
    }
}

private struct RecoveryBackendBox: Sendable {
    var acceptsStillImages: Bool
    var transmitsExternally: Bool
    var brainLabel: String
    var payerLabel: String
    var queuedDecisions: [StepDecision]
    var defaultDecision: StepDecision
    var receivedRequests: [DecisionRequest] = []
}

private final class RecoveryModelBackend: ModelBackend, Sendable {
    let id: BackendID
    let latencyClass: BackendLatencyClass
    private let lock: OSAllocatedUnfairLock<RecoveryBackendBox>

    init(
        id: BackendID,
        acceptsStillImages: Bool,
        transmitsExternally: Bool,
        brainLabel: String,
        payerLabel: String,
        decisions: [StepDecision] = [],
        defaultDecision: StepDecision = StepDecision(mode: .done, replyText: "完了しました。")
    ) {
        self.id = id
        self.latencyClass = transmitsExternally ? .classADirectAPI : .classBLocalOrFM
        self.lock = OSAllocatedUnfairLock(
            initialState: RecoveryBackendBox(
                acceptsStillImages: acceptsStillImages,
                transmitsExternally: transmitsExternally,
                brainLabel: brainLabel,
                payerLabel: payerLabel,
                queuedDecisions: decisions,
                defaultDecision: defaultDecision
            )
        )
    }

    func receivedRequests() -> [DecisionRequest] {
        lock.withLock { $0.receivedRequests }
    }

    func probeReadiness() async -> BackendReadiness {
        .ready
    }

    func capabilities() async -> CapabilityDescriptor {
        let accepts = lock.withLock { $0.acceptsStillImages }
        return CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: accepts,
            structuredOutput: .jsonSchema,
            supportsStreaming: true,
            contextWindowTokens: 8_192,
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: true
        )
    }

    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        let (accepts, transmitsExt, brain, payer) = lock.withLock {
            ($0.acceptsStillImages, $0.transmitsExternally, $0.brainLabel, $0.payerLabel)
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
            payerLabel: payer,
            transmittedModalities: modalities,
            transmitsExternally: transmitsExt,
            activeCustomRuleCount: activeCustomRuleCount
        )
    }

    func countTokens(for payload: PromptPayload) async -> Int {
        payload.roiImagePNG != nil ? 312 : 164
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
            continuation.yield(.completed(decision, promptTokens: request.payload.roiImagePNG != nil ? 312 : 164))
            continuation.finish()
        }
    }

    func cancelActiveTurn() async {}
}

private actor RecoveryConfigStore: ProviderConfigurationStoring {
    private var selection: SavedModelSelection?
    private var endpoints: [EndpointConfiguration]

    init(selection: SavedModelSelection?, endpoints: [EndpointConfiguration]) {
        self.selection = selection
        self.endpoints = endpoints
    }

    func loadSavedSelection() async -> SavedModelSelection? {
        selection
    }

    func loadSavedSelectionResult() async -> PersistedSelectionLoadResult {
        PersistedSelectionLoadResult(selection: selection, errorDescription: nil)
    }

    func saveSelection(_ selection: SavedModelSelection) async throws {
        self.selection = selection
    }

    func loadEndpoints() async -> [EndpointConfiguration] {
        endpoints
    }

    func loadEndpointsResult() async -> PersistedEndpointsLoadResult {
        PersistedEndpointsLoadResult(endpoints: endpoints, errorDescription: nil)
    }

    func saveEndpoints(_ endpoints: [EndpointConfiguration]) async throws {
        self.endpoints = endpoints
    }
}

private actor RecoveryBackendBuilder: ModelBackendBuilding {
    private let appleFM: any ModelBackend
    private let endpointBackends: [UUID: any ModelBackend]

    init(appleFM: any ModelBackend, endpointBackends: [UUID: any ModelBackend]) {
        self.appleFM = appleFM
        self.endpointBackends = endpointBackends
    }

    func makeBackend(
        for selection: SavedModelSelection,
        endpoints: [EndpointConfiguration]
    ) async throws -> any ModelBackend {
        switch selection {
        case .appleFoundationModels:
            return appleFM
        case .configuredEndpoint(let endpointID):
            guard endpoints.contains(where: { $0.id == endpointID }),
                  let backend = endpointBackends[endpointID] else {
                throw ProviderError.modelUnavailable(.runtimeMissingOrInvalid)
            }
            return backend
        }
    }

    func storeAPIKey(_ apiKey: String?, for originURL: URL) async throws -> KeychainPersistenceMode {
        .systemDataProtectionKeychain
    }

    func clearAPIKey(for originURL: URL) async throws {}

    func currentKeychainMode() async -> KeychainPersistenceMode {
        .systemDataProtectionKeychain
    }
}

private struct RecoveryExecutedAction: Sendable, Equatable {
    var action: ActionSpec
    var candidateID: String?
    var roiCrop: CropTransform?
    var snapshotEpoch: UInt64
}

private actor RecoveryMotorExecutor: MotorExecuting {
    private(set) var executedActions: [RecoveryExecutedAction] = []
    private var onExecuteHook: (@Sendable () async -> Void)?

    func setOnExecuteHook(_ hook: (@Sendable () async -> Void)?) {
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
        executedActions.append(
            RecoveryExecutedAction(
                action: action,
                candidateID: candidate?.id,
                roiCrop: targetContext.roiCrop,
                snapshotEpoch: snapshotEpoch
            )
        )
        await onExecuteHook?()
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

private struct PixelDeltaPostActionVerifier: PostActionVerifying {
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
        let post = await samplePostState()
        let axChanged = post.axDigest != preActionAXDigest
        let pixelChanged: Bool
        if let preLuma = preActionLumaGrid, let postLuma = post.lumaGrid {
            pixelChanged = LumaGrid64x36.diff(from: preLuma, to: postLuma).hasMeaningfulDelta
        } else {
            pixelChanged = false
        }
        if axChanged || pixelChanged {
            return .verifiedDelta(
                axChanged: axChanged,
                pixelROIChanged: pixelChanged,
                observedAXNotifications: [],
                elapsedNanoseconds: 40_000_000
            )
        }
        return priorConsecutiveZeroDeltaStrikes == 0
            ? .zeroDeltaAttempt1RetryWithTightROI(
                retryFocusRectQuartzPt: targetRectQuartzPt ?? CGRect(x: 100, y: 100, width: 64, height: 64),
                elapsedNanoseconds: 140_000_000
            )
            : .stalledPauseAfterTwoStrikes(elapsedNanoseconds: 140_000_000)
    }
}

private struct AllGrantedRecoveryPermissions: PermissionChecking, Sendable {
    func isGranted(_ kind: PermissionKind) -> Bool { true }
    func hasAudioInputDevice() -> Bool { true }
    func openSystemSettings(for target: SettingsNavigationTarget) {}
}

// MARK: - VisionUnsupportedRecoveryTests

final class VisionUnsupportedRecoveryTests: XCTestCase {
    private static func makeCanvasToolbarOCRCandidates() -> [CandidateElement] {
        ["Export CSV", "Reset View", "Toggle Grid", "Snap Guides", "Zoom In", "Zoom Out"]
            .enumerated()
            .map { index, label in
                CandidateElement(
                    id: "#o\(index + 1)",
                    snapshotEpoch: 1,
                    pid: 8300,
                    bundleID: "app.skydive.canvas-fixture",
                    windowID: 105,
                    role: "OCRText",
                    title: label,
                    enabled: true,
                    focused: false,
                    screenRectPt: CGRect(x: CGFloat(116 + index * 84), y: 92, width: 76, height: 22)
                )
            }
    }

    @MainActor
    func testTextOnlyBackendEntersPausedVisionUnsupportedOnPureVisualCanvasStepWithZeroFallback() async {
        let textOnlyEndpoint = EndpointConfiguration(
            displayName: "MLX LM",
            preset: .mlxLM,
            baseURLString: "http://127.0.0.1:8080",
            apiStyle: .chatCompletions,
            modelIdentifier: "mlx-community/qwen2.5-7b-instruct",
            visionOverride: false
        )
        let standbyVisionEndpoint = EndpointConfiguration(
            displayName: "Standby VLM",
            preset: .openAICompatibleCustom,
            baseURLString: "https://vlm.example.test/v1",
            apiStyle: .responses,
            modelIdentifier: "vlm-fast",
            visionOverride: true
        )

        let textOnlyBackend = RecoveryModelBackend(
            id: .openAICompatible(endpointID: textOnlyEndpoint.id),
            acceptsStillImages: false,
            transmitsExternally: false,
            brainLabel: "MLX LM -> 127.0.0.1:8080",
            payerLabel: "Local Hardware",
            decisions: [
                StepDecision(
                    mode: .act,
                    replyText: "Export CSV を押します。",
                    action: ActionSpec(target: .candidateID("#o1"), kind: .click)
                )
            ]
        )
        let standbyVisionBackend = RecoveryModelBackend(
            id: .openAICompatible(endpointID: standbyVisionEndpoint.id),
            acceptsStillImages: true,
            transmitsExternally: true,
            brainLabel: "Standby VLM -> vlm.example.test",
            payerLabel: "User API Key"
        )
        let appleFM = RecoveryModelBackend(
            id: .appleFoundationModels,
            acceptsStillImages: true,
            transmitsExternally: false,
            brainLabel: "Apple FM -> This Mac",
            payerLabel: "Local Hardware"
        )

        let initialCrop = CropTransform(
            cropID: "roi_current",
            originPt: CGPoint(x: 100, y: 80),
            sizePt: CGSize(width: 520, height: 312),
            imageSizePx: CGSize(width: 1_040, height: 624)
        )
        let perception = CanvasRecoveryPerceptionDouble(
            toolbarOCRCandidates: Self.makeCanvasToolbarOCRCandidates(),
            initialCrop: initialCrop,
            initialPNG: makeRecoveryPNG(width: 1_040, height: 624, tag: "EPOCH1_CANVAS")
        )
        let motor = RecoveryMotorExecutor()
        let store = RecoveryConfigStore(
            selection: .configuredEndpoint(endpointID: textOnlyEndpoint.id),
            endpoints: [textOnlyEndpoint, standbyVisionEndpoint]
        )
        let builder = RecoveryBackendBuilder(
            appleFM: appleFM,
            endpointBackends: [
                textOnlyEndpoint.id: textOnlyBackend,
                standbyVisionEndpoint.id: standbyVisionBackend
            ]
        )

        let coordinator = SessionCoordinator(
            configurationStore: store,
            backendBuilder: builder,
            perception: perception,
            motorExecutor: motor,
            permissionChecker: AllGrantedRecoveryPermissions()
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        await uiStore.flushCommands()

        // 1. Pure-visual zero-text chart bar target ("水色のQ4バーをクリックして") has 0 matching AX/OCR labels:
        //    must enter `.paused(.visionUnsupported)` with exact §6.2 strings, 0 model requests, 0 motor clicks, and 0 fallback.
        uiStore.submitUserText("水色のQ4バーをクリックして")
        await uiStore.flushCommands()

        XCTAssertEqual(uiStore.sessionState, .paused(.visionUnsupported))
        XCTAssertEqual(uiStore.statePresentation.hudPill, "Paused: Vision Unsupported")
        XCTAssertEqual(
            uiStore.statePresentation.inlineBannerTitle,
            "Selected Model Has No Image Input (Visual Step Blocked)"
        )
        XCTAssertEqual(
            uiStore.statePresentation.controlLabels,
            ["Select Model…", "Stop"]
        )
        XCTAssertTrue(textOnlyBackend.receivedRequests().isEmpty)
        XCTAssertTrue(standbyVisionBackend.receivedRequests().isEmpty, "Zero silent fallback to another model")
        let blockedMotorCalls = await motor.executedActions.count
        XCTAssertEqual(blockedMotorCalls, 0)
        let samplingWhileBlocked = await perception.samplingMode
        XCTAssertEqual(samplingWhileBlocked, .inactiveZeroFPS)

        // 2. Text-grounded Stratum A OCR target ("Click Export CSV") on the same text-only model succeeds via `#o1` without image!
        uiStore.submitUserText("Click Export CSV")
        await uiStore.flushCommands()

        XCTAssertEqual(uiStore.sessionState, .idle)
        XCTAssertEqual(textOnlyBackend.receivedRequests().count, 1)
        XCTAssertNil(textOnlyBackend.receivedRequests().first?.payload.roiImagePNG)
        let ocrMotorCalls = await motor.executedActions
        XCTAssertEqual(ocrMotorCalls.count, 1)
        XCTAssertEqual(ocrMotorCalls.first?.candidateID, "#o1")
    }

    @MainActor
    func testSwitchingToVisionBackendEntersPausedModelChangedUpdatesProvenancePreTurnAndFreshReObservesWithROIPNGOnResume() async {
        let textOnlyEndpoint = EndpointConfiguration(
            displayName: "MLX LM",
            preset: .mlxLM,
            baseURLString: "http://127.0.0.1:8080",
            apiStyle: .chatCompletions,
            modelIdentifier: "mlx-community/qwen2.5-7b-instruct",
            visionOverride: false
        )
        let visionEndpoint = EndpointConfiguration(
            displayName: "OpenCode Vision",
            preset: .openAICompatibleCustom,
            baseURLString: "https://api.opencode-vision.example.test/v1",
            apiStyle: .responses,
            modelIdentifier: "vision-low-cost",
            visionOverride: true
        )

        let textOnlyBackend = RecoveryModelBackend(
            id: .openAICompatible(endpointID: textOnlyEndpoint.id),
            acceptsStillImages: false,
            transmitsExternally: false,
            brainLabel: "MLX LM -> 127.0.0.1:8080",
            payerLabel: "Local Hardware"
        )
        let visionBackend = RecoveryModelBackend(
            id: .openAICompatible(endpointID: visionEndpoint.id),
            acceptsStillImages: true,
            transmitsExternally: true,
            brainLabel: "OpenCode Vision -> api.opencode-vision.example.test",
            payerLabel: "User API Key",
            decisions: [
                StepDecision(
                    mode: .act,
                    replyText: "水色のQ4バーを選択します。",
                    action: ActionSpec(
                        target: .roiPoint(cropID: "roi_current", nx: 0.62, ny: 0.55),
                        kind: .click
                    )
                ),
                StepDecision(
                    mode: .done,
                    replyText: "水色のQ4バーをクリックしました。"
                )
            ]
        )
        let appleFM = RecoveryModelBackend(
            id: .appleFoundationModels,
            acceptsStillImages: true,
            transmitsExternally: false,
            brainLabel: "Apple FM -> This Mac",
            payerLabel: "Local Hardware"
        )

        let epoch1Crop = CropTransform(
            cropID: "roi_current",
            originPt: CGPoint(x: 100, y: 80),
            sizePt: CGSize(width: 520, height: 312),
            imageSizePx: CGSize(width: 800, height: 600)
        )
        let epoch1PNG = makeRecoveryPNG(width: 800, height: 600, tag: "STALE_EPOCH_1_PNG")
        let perception = CanvasRecoveryPerceptionDouble(
            toolbarOCRCandidates: Self.makeCanvasToolbarOCRCandidates(),
            initialCrop: epoch1Crop,
            initialPNG: epoch1PNG
        )
        let motor = RecoveryMotorExecutor()
        await motor.setOnExecuteHook {
            await perception.advancePostClickLuma(180)
        }
        let store = RecoveryConfigStore(
            selection: .configuredEndpoint(endpointID: textOnlyEndpoint.id),
            endpoints: [textOnlyEndpoint, visionEndpoint]
        )
        let builder = RecoveryBackendBuilder(
            appleFM: appleFM,
            endpointBackends: [
                textOnlyEndpoint.id: textOnlyBackend,
                visionEndpoint.id: visionBackend
            ]
        )

        let coordinator = SessionCoordinator(
            configurationStore: store,
            backendBuilder: builder,
            perception: perception,
            motorExecutor: motor,
            permissionChecker: AllGrantedRecoveryPermissions(),
            postActionVerifier: PixelDeltaPostActionVerifier()
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        await uiStore.flushCommands()

        // 1. Text-only backend blocks in `.paused(.visionUnsupported)` at epoch 1.
        uiStore.submitUserText("水色のQ4バーをクリックして")
        await uiStore.flushCommands()
        XCTAssertEqual(uiStore.sessionState, SessionState.paused(.visionUnsupported))
        XCTAssertEqual(uiStore.provenanceBadge.formattedSentSummary, "0 bytes external")

        // 2. While paused, the user moves the canvas window -> fresh epoch 2 crop & PNG bytes.
        let shiftedEpoch2Crop = CropTransform(
            cropID: "roi_current",
            originPt: CGPoint(x: 240, y: 180),
            sizePt: CGSize(width: 520, height: 312),
            imageSizePx: CGSize(width: 800, height: 600)
        )
        let freshEpoch2PNG = makeRecoveryPNG(width: 800, height: 600, tag: "FRESH_EPOCH_2_ROI_PNG")
        await perception.updateCanvasGeometryAndPixels(
            newCrop: shiftedEpoch2Crop,
            newPNG: freshEpoch2PNG,
            newLuma: 48
        )

        // 3. Selecting the vision-capable model transitions to `.paused(.modelChanged)` and updates Provenance BEFORE `[ Resume ]`.
        uiStore.selectModel(.configuredEndpoint(endpointID: visionEndpoint.id))
        await uiStore.flushCommands()

        XCTAssertEqual(uiStore.sessionState, SessionState.paused(.modelChanged))
        XCTAssertEqual(uiStore.statePresentation.hudPill, "Paused: Model Changed")
        XCTAssertEqual(
            uiStore.statePresentation.inlineBannerTitle,
            "Model changed — review destination, then resume."
        )
        XCTAssertEqual(uiStore.statePresentation.controlLabels, ["Resume", "Stop"])
        XCTAssertEqual(
            uiStore.provenanceBadge.brainLabel,
            "OpenCode Vision -> api.opencode-vision.example.test"
        )
        XCTAssertEqual(uiStore.provenanceBadge.payerLabel, "User API Key")
        XCTAssertEqual(uiStore.provenanceBadge.formattedSentSummary, "Text + AX/OCR")
        XCTAssertTrue(visionBackend.receivedRequests().isEmpty, "Zero turns may execute before [ Resume ]")
        let motorBeforeResume = await motor.executedActions.count
        XCTAssertEqual(motorBeforeResume, 0)

        // 4. Clicking `[ Resume ]` captures a fresh ObservationSnapshot + ROI PNG (epoch 2), updates Provenance `(+ROI Img)`
        //    and 5-turn Inspector, executes `.roiPoint` against the fresh crop, verifies post-action delta, and finishes `.done`.
        uiStore.handleInlineControl(.resume)
        await uiStore.flushCommands()

        let finalState = uiStore.sessionState
        let capturedEpochs = await perception.capturedEpochs
        let visionRequests = visionBackend.receivedRequests()
        let executedActions = await motor.executedActions

        XCTAssertEqual(finalState, SessionState.idle)
        XCTAssertEqual(capturedEpochs, [1, 2, 3])
        XCTAssertEqual(visionRequests.count, 2)
        XCTAssertEqual(visionRequests.first?.snapshotEpoch, 2)
        XCTAssertEqual(visionRequests.first?.payload.roiImagePNG, freshEpoch2PNG)
        XCTAssertNotEqual(visionRequests.first?.payload.roiImagePNG, epoch1PNG)
        XCTAssertEqual(visionRequests.first?.payload.roiImageDimsPx, CGSize(width: 800, height: 600))

        XCTAssertEqual(uiStore.provenanceBadge.formattedSentSummary, "Text + AX/OCR (+ROI Img)")
        XCTAssertTrue(uiStore.provenanceBadge.transmittedModalities.contains(.stillImageROI))
        XCTAssertEqual(uiStore.turnInspectorEntries.first?.imageAttached, true)
        XCTAssertEqual(uiStore.turnInspectorEntries.first?.roiImagePNG, freshEpoch2PNG)

        XCTAssertEqual(executedActions.count, 1)
        XCTAssertEqual(executedActions.first?.snapshotEpoch, 2)
        XCTAssertEqual(executedActions.first?.roiCrop, shiftedEpoch2Crop)
        XCTAssertEqual(
            executedActions.first?.action.target,
            .roiPoint(cropID: "roi_current", nx: 0.62, ny: 0.55)
        )
    }
}

private func makeRecoveryPNG(width: UInt32, height: UInt32, tag: String) -> Data {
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
