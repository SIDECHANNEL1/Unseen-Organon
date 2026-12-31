import CoreGraphics
import Foundation
import SkydiveCore
import XCTest
import os

// MARK: - Existential Dynamic-Dispatch Test Doubles (M1 Default-Extension vs M2 Overriding Conformers)

private actor M1LegacyAXPerformerMock: AXActionPerforming {
    func liveElementState(epoch: UInt64, candidateID: String) async -> AXLiveElementState? {
        nil
    }

    func performPress(epoch: UInt64, candidateID: String) async -> Bool {
        false
    }

    func setValue(_ text: String, epoch: UInt64, candidateID: String) async -> Bool {
        false
    }

    func focusElement(epoch: UInt64, candidateID: String) async -> Bool {
        false
    }
}

private actor M2WindowAwareAXPerformerMock: AXActionPerforming {
    private let windowState: AXLiveWindowState
    private(set) var queriedPairs: [(windowID: UInt32, ownerPID: Int32)] = []

    init(windowState: AXLiveWindowState) {
        self.windowState = windowState
    }

    func liveElementState(epoch: UInt64, candidateID: String) async -> AXLiveElementState? {
        nil
    }

    func liveWindowState(windowID: UInt32, ownerPID: Int32) async -> AXLiveWindowState? {
        queriedPairs.append((windowID, ownerPID))
        guard windowState.windowID == windowID, windowState.ownerPID == ownerPID else {
            return nil
        }
        return windowState
    }

    func performPress(epoch: UInt64, candidateID: String) async -> Bool {
        true
    }

    func setValue(_ text: String, epoch: UInt64, candidateID: String) async -> Bool {
        true
    }

    func focusElement(epoch: UInt64, candidateID: String) async -> Bool {
        true
    }
}

private actor M1LegacyMotorExecutorMock: MotorExecuting {
    private(set) var legacyExecuteCallCount: Int = 0
    private(set) var lastExecutedAction: ActionSpec?

    func execute(
        action: ActionSpec,
        candidate: CandidateElement?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        legacyExecuteCallCount += 1
        lastExecutedAction = action
        return .executed(
            MotorDispatchRecord(
                stepIndex: stepIndex,
                kind: .axPerformPress,
                emittedAtContinuousTicks: 100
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

private actor M2ResolvedMotorExecutorMock: MotorExecuting {
    private(set) var legacyExecuteCallCount: Int = 0
    private(set) var resolvedCallCount: Int = 0
    private(set) var lastTargetContext: MotorTargetContext?

    func execute(
        action: ActionSpec,
        candidate: CandidateElement?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        legacyExecuteCallCount += 1
        return .targetUnresolvable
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
        resolvedCallCount += 1
        lastTargetContext = targetContext
        return .executed(
            MotorDispatchRecord(
                stepIndex: stepIndex,
                kind: .cgMouseClick,
                emittedAtContinuousTicks: 200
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

private actor FakeScreenCapturer: ScreenCapturing {
    private var mode: CaptureStreamSamplingMode = .inactiveZeroFPS
    private(set) var recordedPixelScaleOverrides: [Double?] = []

    func setSamplingMode(_ mode: CaptureStreamSamplingMode) async {
        self.mode = mode
    }

    func currentSamplingMode() async -> CaptureStreamSamplingMode {
        mode
    }

    func latestStreamLumaGrid() async -> LumaGrid64x36? {
        LumaGrid64x36(
            cellMeans: [UInt8](repeating: 48, count: LumaGrid64x36.cellCount),
            sourceBoundsQuartzPt: CGRect(x: 0, y: 0, width: 1440, height: 900),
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
        recordedPixelScaleOverrides.append(pixelScaleOverride)
        let bounds = preferredWindowBoundsQuartzPt ?? CGRect(x: 0, y: 0, width: 520, height: 312)
        let scale = pixelScaleOverride ?? 2.0
        let crop = CropTransform(
            cropID: cropID,
            originPt: bounds.origin,
            sizePt: bounds.size,
            imageSizePx: CGSize(width: bounds.width * scale, height: bounds.height * scale)
        )
        let grid = LumaGrid64x36(
            cellMeans: [UInt8](repeating: 64, count: LumaGrid64x36.cellCount),
            sourceBoundsQuartzPt: bounds,
            computedAtContinuousTicks: 600
        )
        let meta = CapturedFrameMetadata(
            frameSequence: 1,
            displayID: 1,
            windowID: preferredWindowID,
            capturedAtContinuousTicks: 600,
            pixelWidth: Int(crop.imageSizePx.width),
            pixelHeight: Int(crop.imageSizePx.height),
            backingScaleFactor: scale,
            contentRectQuartzPt: bounds,
            excludedWindowIDs: [901, 902]
        )
        return (crop: crop, pngData: Data([0x89, 0x50, 0x4E, 0x47]), lumaGrid: grid, metadata: meta)
    }
}

private actor FakeMultimodalPerceptionService: MultimodalPerceptionCapturing {
    private(set) var samplingMode: CaptureStreamSamplingMode = .inactiveZeroFPS

    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        ObservationSnapshot(epoch: epoch, capturedAtContinuousTicks: 10)
    }

    func setSamplingMode(_ mode: CaptureStreamSamplingMode) async {
        samplingMode = mode
    }

    func captureMultimodalSnapshot(_ request: MultimodalCaptureRequest) async -> ObservationSnapshot {
        ObservationSnapshot(
            epoch: request.epoch,
            capturedAtContinuousTicks: 20,
            ocrStandaloneCount: 3,
            requiresVisualCanvasGrounding: !request.backendAcceptsStillImages
        )
    }

    func captureVerificationDigestAndLuma(
        epoch: UInt64,
        targetWindowID: UInt32?,
        targetRectQuartzPt: CGRect?
    ) async -> (axDigest: AXSnapshotDigest, lumaGrid: LumaGrid64x36?) {
        let snap = ObservationSnapshot(
            epoch: epoch,
            capturedAtContinuousTicks: 30,
            windowID: targetWindowID
        )
        return (AXSnapshotDigest.compute(from: snap), nil)
    }
}

private struct FakeAXNotificationObserver: AXNotificationObserving {
    let batch: AXObservedNotificationBatch

    func waitForNotifications(
        pid: Int32,
        notificationNames: [String],
        timeoutNanoseconds: UInt64,
        abortToken: AbortToken
    ) async -> AXObservedNotificationBatch {
        abortToken.isAborted ? .empty : batch
    }
}

private struct FakePostActionVerifier: PostActionVerifying {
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
        if post.axDigest != preActionAXDigest {
            return .verifiedDelta(
                axChanged: true,
                pixelROIChanged: false,
                observedAXNotifications: ["AXValueChanged"],
                elapsedNanoseconds: 25_000_000
            )
        }
        if priorConsecutiveZeroDeltaStrikes == 0 {
            return .zeroDeltaAttempt1RetryWithTightROI(
                retryFocusRectQuartzPt: targetRectQuartzPt ?? .zero,
                elapsedNanoseconds: 140_000_000
            )
        }
        return .stalledPauseAfterTwoStrikes(elapsedNanoseconds: 140_000_000)
    }
}

@MainActor
private final class FakeOverlayPresenter: OverlayPresenting {
    private(set) var activeAnnotations: [ResolvedAnnotationItem] = []
    var overlayWindowIDs: Set<UInt32> = [501, 502]
    var onUserDismissedAnnotation: ((String, [ResolvedAnnotationItem]) -> Void)?

    func present(
        annotations: [AnnotationSpec],
        against snapshot: ObservationSnapshot,
        appearanceMode: AppearanceMode
    ) -> [ResolvedAnnotationItem] {
        activeAnnotations = annotations.enumerated().map { index, spec in
            let anchor = CGRect(x: 100 + CGFloat(index) * 80, y: 120, width: 60, height: 30)
            return ResolvedAnnotationItem(
                id: spec.id,
                badgeNumber: index + 1,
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

    func clearAll() {
        activeAnnotations.removeAll()
    }
}

@MainActor
private final class M1LegacySessionCoordinatorMock: SessionCoordinating {
    var sessionState: SessionState = .idle
    var inputModality: InputModality = .text
    var actionSpeedProfile: ActionSpeedProfile = .balanced
    var provenanceBadge: ProvenanceBadge = .appleFoundationModelsDefault
    var transcriptEntries: [TranscriptEntry] = []
    var turnInspectorEntries: [TurnInspectorEntry] = []
    var isTurnInspectorPresented: Bool = false
    var hasActiveOverlays: Bool = false
    var hasCompletedInitialOnboarding: Bool = true
    var permissionStatuses: [PermissionKind: Bool] = [:]
    var supportedSpeechLocales: Set<String> = ["ja_JP", "en_US"]
    var installedSpeechLocales: Set<String> = ["ja_JP", "en_US"]
    var selectedSpeechLocale: String = "ja_JP"
    var hasAudioInputDevice: Bool = true
    var savedModelSelection: SavedModelSelection = .appleFoundationModels
    var endpointConfigurations: [EndpointConfiguration] = []
    var ollamaLocalityStatuses: [UUID: OllamaLocalityStatus] = [:]
    var latestConnectionProbeResults: [UUID: ConnectionProbeResult] = [:]
    var keychainPersistenceMode: KeychainPersistenceMode = .systemDataProtectionKeychain
    var lastQuotaOrLimitNotice: String?
    var summonShortcut: KeyboardShortcutSpec = .defaultControlSpace
    var initialInputModalityPreference: InputModality = .text
    var ttsVoiceIdentifier: String?
    var ttsRate: Float = 0.5
    var isTTSMuted: Bool = false
    var appearanceMode: AppearanceMode = .dark
    var hudSnapCorner: HUDSnapCorner = .topCenter
    var isEvalJSONLLoggingEnabled: Bool = false
    var onOpenSettingsTab: ((SettingsTabID) -> Void)?

    func submitUserText(_ text: String) {}
    func setComposerFocusAndTypingHold(isFocused: Bool, hasActiveTyping: Bool) {}
    func toggleInputModality() {}
    func setMicMuted(_ muted: Bool) {}
    func setActionSpeedProfile(_ profile: ActionSpeedProfile) {}
    func stopSession() {}
    func resumeSession() {}
    func resumeTaskOnlyMuted() {}
    func clearAnnotations() { hasActiveOverlays = false }
    func handleInlineControl(_ control: InlineControlID) {}
    func refreshSystemReadiness() {}
    func openPrivacyOrSystemSettings(for target: SettingsNavigationTarget) {}
    func requestSpeechPackInstall(locale: String) {}
    func startWithTextOnly() {}
    func selectModel(_ selection: SavedModelSelection) {}
    func upsertEndpointConfiguration(_ config: EndpointConfiguration, apiKey: String?) {}
    func acknowledgeExternalRoute(for endpointID: UUID) {}
    func testConnectionAndCapabilities(for endpointID: UUID) {}
    func setSummonShortcut(_ shortcut: KeyboardShortcutSpec) {}
    func setInitialInputModalityPreference(_ modality: InputModality) {}
    func setSelectedSpeechLocale(_ locale: String) {}
    func setTTSPreferences(voiceID: String?, rate: Float, muted: Bool) {}
    func setAppearanceMode(_ mode: AppearanceMode) {}
    func setHUDSnapCorner(_ corner: HUDSnapCorner) {}
    func clearTurnInspector() {}
    func setEvalJSONLLoggingEnabled(_ enabled: Bool) {}
}

@MainActor
private final class M2OverlaySessionCoordinatorMock: SessionCoordinating {
    var sessionState: SessionState = .idle
    var inputModality: InputModality = .text
    var actionSpeedProfile: ActionSpeedProfile = .balanced
    var provenanceBadge: ProvenanceBadge = .appleFoundationModelsDefault
    var transcriptEntries: [TranscriptEntry] = []
    var turnInspectorEntries: [TurnInspectorEntry] = []
    var isTurnInspectorPresented: Bool = false
    var hasActiveOverlays: Bool
    var activeAnnotations: [ResolvedAnnotationItem]
    var hasCompletedInitialOnboarding: Bool = true
    var permissionStatuses: [PermissionKind: Bool] = [:]
    var supportedSpeechLocales: Set<String> = ["ja_JP", "en_US"]
    var installedSpeechLocales: Set<String> = ["ja_JP", "en_US"]
    var selectedSpeechLocale: String = "ja_JP"
    var hasAudioInputDevice: Bool = true
    var savedModelSelection: SavedModelSelection = .appleFoundationModels
    var endpointConfigurations: [EndpointConfiguration] = []
    var ollamaLocalityStatuses: [UUID: OllamaLocalityStatus] = [:]
    var latestConnectionProbeResults: [UUID: ConnectionProbeResult] = [:]
    var keychainPersistenceMode: KeychainPersistenceMode = .systemDataProtectionKeychain
    var lastQuotaOrLimitNotice: String?
    var summonShortcut: KeyboardShortcutSpec = .defaultControlSpace
    var initialInputModalityPreference: InputModality = .text
    var ttsVoiceIdentifier: String?
    var ttsRate: Float = 0.5
    var isTTSMuted: Bool = false
    var appearanceMode: AppearanceMode = .dark
    var hudSnapCorner: HUDSnapCorner = .topCenter
    var isEvalJSONLLoggingEnabled: Bool = false
    var onOpenSettingsTab: ((SettingsTabID) -> Void)?

    private(set) var dismissedIDs: [String] = []

    init(annotations: [ResolvedAnnotationItem]) {
        self.activeAnnotations = annotations
        self.hasActiveOverlays = !annotations.isEmpty
    }

    func dismissAnnotation(id: String) {
        dismissedIDs.append(id)
        activeAnnotations.removeAll { $0.id == id }
        hasActiveOverlays = !activeAnnotations.isEmpty
    }

    func submitUserText(_ text: String) {}
    func setComposerFocusAndTypingHold(isFocused: Bool, hasActiveTyping: Bool) {}
    func toggleInputModality() {}
    func setMicMuted(_ muted: Bool) {}
    func setActionSpeedProfile(_ profile: ActionSpeedProfile) {}
    func stopSession() {}
    func resumeSession() {}
    func resumeTaskOnlyMuted() {}
    func clearAnnotations() {
        activeAnnotations.removeAll()
        hasActiveOverlays = false
    }
    func handleInlineControl(_ control: InlineControlID) {}
    func refreshSystemReadiness() {}
    func openPrivacyOrSystemSettings(for target: SettingsNavigationTarget) {}
    func requestSpeechPackInstall(locale: String) {}
    func startWithTextOnly() {}
    func selectModel(_ selection: SavedModelSelection) {}
    func upsertEndpointConfiguration(_ config: EndpointConfiguration, apiKey: String?) {}
    func acknowledgeExternalRoute(for endpointID: UUID) {}
    func testConnectionAndCapabilities(for endpointID: UUID) {}
    func setSummonShortcut(_ shortcut: KeyboardShortcutSpec) {}
    func setInitialInputModalityPreference(_ modality: InputModality) {}
    func setSelectedSpeechLocale(_ locale: String) {}
    func setTTSPreferences(voiceID: String?, rate: Float, muted: Bool) {}
    func setAppearanceMode(_ mode: AppearanceMode) {}
    func setHUDSnapCorner(_ corner: HUDSnapCorner) {}
    func clearTurnInspector() {}
    func setEvalJSONLLoggingEnabled(_ enabled: Bool) {}
}

// MARK: - MultimodalContractsTests

final class MultimodalContractsTests: XCTestCase {
    func testCGRectIntersectionOverUnionExactAndDegenerateCases() {
        let base = CGRect(x: 100, y: 200, width: 100, height: 80)

        // Identical positive rects -> 1.0.
        XCTAssertEqual(base.intersectionOverUnion(with: base), 1.0, accuracy: 1e-12)

        // Half horizontal overlap: inter = 50*80 = 4000, union = 8000 + 8000 - 4000 = 12000 -> 1/3.
        let shiftedHalf = CGRect(x: 150, y: 200, width: 100, height: 80)
        XCTAssertEqual(base.intersectionOverUnion(with: shiftedHalf), 1.0 / 3.0, accuracy: 1e-12)
        XCTAssertEqual(shiftedHalf.intersectionOverUnion(with: base), 1.0 / 3.0, accuracy: 1e-12)

        // Strictly contained quarter-area box -> 0.25.
        let quarterInner = CGRect(x: 125, y: 220, width: 50, height: 40)
        XCTAssertEqual(base.intersectionOverUnion(with: quarterInner), 0.25, accuracy: 1e-12)

        // Highlight padding clamp check: 60x30 control padded by 3 pt -> 66x36; IoU = 1800 / 2376 = 0.7575 >= 0.65.
        let smallAnchor = CGRect(x: 300, y: 120, width: 60, height: 30)
        let clampedHighlight = smallAnchor.insetBy(dx: -3, dy: -3)
        XCTAssertGreaterThanOrEqual(clampedHighlight.intersectionOverUnion(with: smallAnchor), 0.65)

        // Disjoint, edge-touching, and corner-touching rects -> 0.0.
        XCTAssertEqual(base.intersectionOverUnion(with: CGRect(x: 500, y: 500, width: 40, height: 40)), 0.0)
        XCTAssertEqual(base.intersectionOverUnion(with: CGRect(x: 200, y: 200, width: 50, height: 80)), 0.0)
        XCTAssertEqual(base.intersectionOverUnion(with: CGRect(x: 200, y: 280, width: 50, height: 50)), 0.0)

        // Degenerate rects (.zero, zero-width/height, negative dimensions, .null, .infinite, NaN) -> 0.0.
        let degenerateCases: [CGRect] = [
            .zero,
            .null,
            .infinite,
            CGRect(x: 120, y: 220, width: 0, height: 40),
            CGRect(x: 120, y: 220, width: 40, height: 0),
            CGRect(x: 150, y: 240, width: -20, height: 30),
            CGRect(x: 150, y: 240, width: 20, height: -30),
            CGRect(x: CGFloat.nan, y: 200, width: 50, height: 50),
            CGRect(x: 100, y: 200, width: CGFloat.infinity, height: 50)
        ]
        for degenerate in degenerateCases {
            XCTAssertEqual(base.intersectionOverUnion(with: degenerate), 0.0)
            XCTAssertEqual(degenerate.intersectionOverUnion(with: base), 0.0)
            XCTAssertEqual(degenerate.intersectionOverUnion(with: degenerate), 0.0)
        }
    }

    func testLumaGrid64x36DiffGlobalAndTargetROICellThresholds() {
        XCTAssertEqual(LumaGrid64x36.columns, 64)
        XCTAssertEqual(LumaGrid64x36.rows, 36)
        XCTAssertEqual(LumaGrid64x36.cellCount, 2_304)
        XCTAssertEqual(LumaGrid64x36.defaultPerCellDeltaThreshold, 12)
        XCTAssertEqual(LumaGrid64x36.defaultGlobalChangedFractionThreshold, 0.005)

        // With 640x360 Quartz bounds, each cell maps cleanly to an exact 10x10 pt Quartz square.
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 360)
        let baselineCells = [UInt8](repeating: 32, count: LumaGrid64x36.cellCount)
        let gridA = LumaGrid64x36(
            cellMeans: baselineCells,
            sourceBoundsQuartzPt: bounds,
            computedAtContinuousTicks: 1_000
        )
        XCTAssertEqual(gridA.cellMeans.count, LumaGrid64x36.cellCount)
        XCTAssertEqual(gridA.cellRectQuartzPt(column: 4, row: 5), CGRect(x: 40, y: 50, width: 10, height: 10))

        // 1. Identical grids -> 0 changed cells, nil dirty rect, hasMeaningfulDelta == false.
        let identicalDiff = LumaGrid64x36.diff(from: gridA, to: gridA)
        XCTAssertEqual(identicalDiff, .zero)
        XCTAssertNil(identicalDiff.dirtyBoundingRectQuartzPt)
        XCTAssertFalse(identicalDiff.hasMeaningfulDelta)

        // 2. Sub-threshold noise (+11 < 12) staying inside the same 4-bit bucket (32 >> 4 == 2, 43 >> 4 == 2)
        // preserves quantizedHash AND produces 0 changed cells.
        let subThresholdCells = [UInt8](repeating: 43, count: LumaGrid64x36.cellCount)
        let noisyGrid = LumaGrid64x36(
            cellMeans: subThresholdCells,
            sourceBoundsQuartzPt: bounds,
            computedAtContinuousTicks: 1_100
        )
        XCTAssertEqual(noisyGrid.quantizedHash, gridA.quantizedHash)
        let noisyDiff = LumaGrid64x36.diff(from: gridA, to: noisyGrid)
        XCTAssertEqual(noisyDiff.changedCellCount, 0)
        XCTAssertFalse(noisyDiff.hasMeaningfulDelta)

        // 3. Localized 2-cell change at exact per-cell threshold (+12: 32 -> 44, crossing 43 -> 48 bucket at +16):
        //    Globally 2 / 2304 = 0.000868 < 0.005 (false), but inside a 4x4 (16-cell) target ROI -> 2 / 16 = 0.125 (true).
        var twoCellCells = baselineCells
        twoCellCells[5 * 64 + 4] = 44  // (col 4, row 5): delta == 12
        twoCellCells[7 * 64 + 6] = 80  // (col 6, row 7): delta == 48 (bucket 2 -> 5)
        let twoCellGrid = LumaGrid64x36(
            cellMeans: twoCellCells,
            sourceBoundsQuartzPt: bounds,
            computedAtContinuousTicks: 1_200
        )
        XCTAssertNotEqual(twoCellGrid.quantizedHash, gridA.quantizedHash)

        let globalTwoCellDiff = LumaGrid64x36.diff(from: gridA, to: twoCellGrid, roiQuartzPt: nil)
        XCTAssertEqual(globalTwoCellDiff.changedCellCount, 2)
        XCTAssertEqual(globalTwoCellDiff.changedFraction, 2.0 / 2_304.0, accuracy: 1e-12)
        XCTAssertEqual(globalTwoCellDiff.roiChangedCellCount, 0)
        XCTAssertEqual(globalTwoCellDiff.roiChangedFraction, 0.0)
        XCTAssertEqual(globalTwoCellDiff.dirtyBoundingRectQuartzPt, CGRect(x: 40, y: 50, width: 30, height: 30))
        XCTAssertFalse(globalTwoCellDiff.hasMeaningfulDelta)

        let matchingTargetROI = CGRect(x: 40, y: 50, width: 40, height: 40) // Exact 4x4 = 16 cells
        let targetROIDiff = LumaGrid64x36.diff(from: gridA, to: twoCellGrid, roiQuartzPt: matchingTargetROI)
        XCTAssertEqual(targetROIDiff.changedCellCount, 2)
        XCTAssertEqual(targetROIDiff.roiChangedCellCount, 2)
        XCTAssertEqual(targetROIDiff.roiChangedFraction, 2.0 / 16.0, accuracy: 1e-12)
        XCTAssertTrue(targetROIDiff.hasMeaningfulDelta)

        // 4. Background animation outside target ROI (20 cells changed in bottom-right, 0 inside top-left target ROI)
        // must NOT fool target-ROI post-action verification.
        var backgroundAnimatedCells = baselineCells
        for offset in 0..<20 {
            backgroundAnimatedCells[30 * 64 + 40 + offset] = 160
        }
        let backgroundAnimatedGrid = LumaGrid64x36(
            cellMeans: backgroundAnimatedCells,
            sourceBoundsQuartzPt: bounds,
            computedAtContinuousTicks: 1_300
        )
        let globalBackgroundDiff = LumaGrid64x36.diff(from: gridA, to: backgroundAnimatedGrid, roiQuartzPt: nil)
        XCTAssertEqual(globalBackgroundDiff.changedCellCount, 20)
        XCTAssertTrue(globalBackgroundDiff.hasMeaningfulDelta)

        let isolatedTargetDiff = LumaGrid64x36.diff(
            from: gridA,
            to: backgroundAnimatedGrid,
            roiQuartzPt: matchingTargetROI
        )
        XCTAssertEqual(isolatedTargetDiff.changedCellCount, 20)
        XCTAssertEqual(isolatedTargetDiff.roiChangedCellCount, 0)
        XCTAssertEqual(isolatedTargetDiff.roiChangedFraction, 0.0)
        XCTAssertFalse(isolatedTargetDiff.hasMeaningfulDelta)

        // 5. Global threshold boundary: 11 cells (11 / 2304 = 0.004774 < 0.005) -> false; 12 cells (0.005208) -> true.
        var elevenCells = baselineCells
        for col in 0..<11 {
            elevenCells[col] = 44
        }
        let elevenGrid = LumaGrid64x36(cellMeans: elevenCells, sourceBoundsQuartzPt: bounds)
        XCTAssertFalse(LumaGrid64x36.diff(from: gridA, to: elevenGrid).hasMeaningfulDelta)

        var twelveCells = elevenCells
        twelveCells[11] = 44
        let twelveGrid = LumaGrid64x36(cellMeans: twelveCells, sourceBoundsQuartzPt: bounds)
        XCTAssertTrue(LumaGrid64x36.diff(from: gridA, to: twelveGrid).hasMeaningfulDelta)

        // 6. Cross-bounds spatial mapping: full display (0,0,1280,720) vs sub-window (320,180,640,360) with uniform luma.
        let fullDisplayGrid = LumaGrid64x36(
            cellMeans: baselineCells,
            sourceBoundsQuartzPt: CGRect(x: 0, y: 0, width: 1280, height: 720)
        )
        let subWindowUnchanged = LumaGrid64x36(
            cellMeans: baselineCells,
            sourceBoundsQuartzPt: CGRect(x: 320, y: 180, width: 640, height: 360)
        )
        let crossBoundsZeroDiff = LumaGrid64x36.diff(from: fullDisplayGrid, to: subWindowUnchanged)
        XCTAssertEqual(crossBoundsZeroDiff.changedCellCount, 0)
        XCTAssertFalse(crossBoundsZeroDiff.hasMeaningfulDelta)
    }

    func testCropTransformNormalizedToQuartzRoundTripSubHalfPoint() throws {
        // 1. QuantizedQuartzRect & OCRCacheKey quantization and degenerate non-finite safety.
        let quantized = QuantizedQuartzRect(CGRect(x: 199.6, y: 80.4, width: 520.49, height: 311.51))
        XCTAssertEqual(quantized, QuantizedQuartzRect(xPt: 200, yPt: 80, widthPt: 520, heightPt: 312))
        XCTAssertEqual(quantized.cgRect, CGRect(x: 200, y: 80, width: 520, height: 312))
        XCTAssertEqual(QuantizedQuartzRect(.null), QuantizedQuartzRect(xPt: 0, yPt: 0, widthPt: 0, heightPt: 0))
        XCTAssertEqual(QuantizedQuartzRect(.infinite), QuantizedQuartzRect(xPt: 0, yPt: 0, widthPt: 0, heightPt: 0))

        let keyA = OCRCacheKey(
            windowID: 42,
            windowBoundsQuartzPt: CGRect(x: 200.2, y: 80.1, width: 520.2, height: 311.9),
            quantized64x36LumaHash: 0x1234_5678_9ABC_DEF0
        )
        let keyB = OCRCacheKey(
            windowID: 42,
            windowBounds: QuantizedQuartzRect(xPt: 200, yPt: 80, widthPt: 520, heightPt: 312),
            quantized64x36LumaHash: 0x1234_5678_9ABC_DEF0
        )
        XCTAssertEqual(keyA, keyB)
        XCTAssertEqual(Set([keyA, keyB]).count, 1)

        // 2. CropTransform normalized <-> Quartz & nearest-pixel round-trip (<= 0.25 pt at 2x, <= 0.50 pt at 1x).
        let crops: [(CropTransform, CGFloat)] = [
            (
                CropTransform(
                    cropID: "roi_current",
                    originPt: CGPoint(x: 180, y: 96),
                    sizePt: CGSize(width: 520, height: 312),
                    imageSizePx: CGSize(width: 1040, height: 624)
                ),
                0.25
            ),
            (
                CropTransform(
                    cropID: "roi_1x",
                    originPt: CGPoint(x: -1400, y: 120),
                    sizePt: CGSize(width: 520, height: 276),
                    imageSizePx: CGSize(width: 520, height: 276)
                ),
                0.50
            ),
            (
                CropTransform(
                    cropID: "roi_retry_512",
                    originPt: CGPoint(x: 412.5, y: 224.5),
                    sizePt: CGSize(width: 256, height: 256),
                    imageSizePx: CGSize(width: 512, height: 512)
                ),
                0.25
            )
        ]

        let sampleUVs: [(Double, Double)] = [
            (0.0, 0.0),
            (0.5, 0.5),
            (1.0, 1.0),
            (0.137, 0.842),
            (0.731, 0.219),
            (0.999, 0.001)
        ]

        for (crop, maxPixelSnapErrorPt) in crops {
            for (nx, ny) in sampleUVs {
                let quartzPt = crop.quartzPoint(normalizedX: nx, normalizedY: ny)
                let roundTripNorm = try XCTUnwrap(crop.normalizedPoint(fromQuartz: quartzPt))
                XCTAssertEqual(Double(roundTripNorm.x), nx, accuracy: 1e-11)
                XCTAssertEqual(Double(roundTripNorm.y), ny, accuracy: 1e-11)

                let snappedPx = try XCTUnwrap(
                    crop.imagePixelPoint(fromQuartz: quartzPt, roundedToNearestPixel: true)
                )
                let snappedQuartzPt = try XCTUnwrap(crop.quartzPoint(fromImagePixel: snappedPx))
                XCTAssertLessThanOrEqual(abs(snappedQuartzPt.x - quartzPt.x), maxPixelSnapErrorPt + 1e-9)
                XCTAssertLessThanOrEqual(abs(snappedQuartzPt.y - quartzPt.y), maxPixelSnapErrorPt + 1e-9)
                XCTAssertLessThanOrEqual(abs(snappedQuartzPt.x - quartzPt.x), 0.50 + 1e-9)
                XCTAssertLessThanOrEqual(abs(snappedQuartzPt.y - quartzPt.y), 0.50 + 1e-9)
            }
        }

        // Clamped normalized lookup stays inside boundsPt.
        let retinaCrop = crops[0].0
        XCTAssertEqual(
            retinaCrop.clampedQuartzPoint(normalizedX: -0.4, normalizedY: 1.7),
            CGPoint(x: retinaCrop.boundsPt.minX, y: retinaCrop.boundsPt.maxY)
        )

        // Vision bottom-left (+Y up) normalized box flips to global top-left Quartz (+Y down).
        let visionBox = CGRect(x: 0.25, y: 0.10, width: 0.50, height: 0.20)
        let mappedQuartzBox = retinaCrop.quartzRect(fromVisionBottomLeftNormalizedRect: visionBox)
        // Top-left normalized Y = 1.0 - (0.10 + 0.20) = 0.70 -> 96 + 0.70 * 312 = 314.4
        XCTAssertEqual(mappedQuartzBox.origin.x, 180.0 + 0.25 * 520.0, accuracy: 1e-9)
        XCTAssertEqual(mappedQuartzBox.origin.y, 96.0 + 0.70 * 312.0, accuracy: 1e-9)
        XCTAssertEqual(mappedQuartzBox.size.width, 260.0, accuracy: 1e-9)
        XCTAssertEqual(mappedQuartzBox.size.height, 62.4, accuracy: 1e-9)
    }

    func testAXSnapshotDigestDetectsValueFocusWindowAndCandidateChanges() throws {
        let button1 = CandidateElement(
            id: "#e1",
            snapshotEpoch: 1,
            pid: 700,
            bundleID: "app.skydive.chart-fixture",
            windowID: 50,
            role: "AXRadioButton",
            title: "折れ線",
            valuePreview: "1",
            enabled: true,
            focused: true,
            screenRectPt: CGRect(x: 120, y: 140, width: 80, height: 28)
        )
        let ocrLabel = CandidateElement(
            id: "#o1",
            snapshotEpoch: 1,
            pid: 700,
            bundleID: "app.skydive.chart-fixture",
            windowID: 50,
            role: "OCRText",
            title: "凡例",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 240, y: 140, width: 48, height: 20)
        )
        XCTAssertTrue(button1.isAXCandidate)
        XCTAssertFalse(button1.isOCRCandidate)
        XCTAssertFalse(ocrLabel.isAXCandidate)
        XCTAssertTrue(ocrLabel.isOCRCandidate)

        // M1-style ObservationSnapshot initializer defaults all M2 fields cleanly.
        let baseSnapshot = ObservationSnapshot(
            epoch: 1,
            capturedAtContinuousTicks: 10_000,
            frontmostPID: 700,
            frontmostBundleID: "app.skydive.chart-fixture",
            frontmostAppName: "SkydiveChartFixture",
            windowID: 50,
            windowTitle: "売上グラフ",
            isPartialSnapshot: false,
            candidates: [button1, ocrLabel],
            roiCrop: nil
        )
        XCTAssertNil(baseSnapshot.windowBoundsQuartzPt)
        XCTAssertNil(baseSnapshot.roiImagePNG)
        XCTAssertNil(baseSnapshot.lumaGridHash64x36)
        XCTAssertEqual(baseSnapshot.ocrMergedIntoAXCount, 0)
        XCTAssertEqual(baseSnapshot.ocrStandaloneCount, 0)
        XCTAssertNil(baseSnapshot.visionRecognitionErrorDescription)
        XCTAssertFalse(baseSnapshot.requiresVisualCanvasGrounding)

        let baseDigest = AXSnapshotDigest.compute(from: baseSnapshot)
        XCTAssertEqual(baseDigest.frontmostPID, 700)
        XCTAssertEqual(baseDigest.windowID, 50)
        XCTAssertEqual(baseDigest.windowTitle, "売上グラフ")
        XCTAssertEqual(baseDigest.candidateCount, 2)
        XCTAssertNotNil(baseDigest.focusedCandidateSignature)

        // Advancing epoch and capturedAtContinuousTicks with identical UI produces an EQUAL digest (0 false delta).
        var restampedButton1 = button1
        restampedButton1.snapshotEpoch = 2
        var restampedOCR = ocrLabel
        restampedOCR.snapshotEpoch = 2
        let nextEpochIdenticalSnapshot = ObservationSnapshot(
            epoch: 2,
            capturedAtContinuousTicks: 99_999,
            frontmostPID: 700,
            frontmostBundleID: "app.skydive.chart-fixture",
            frontmostAppName: "SkydiveChartFixture",
            windowID: 50,
            windowTitle: "売上グラフ",
            isPartialSnapshot: false,
            candidates: [restampedButton1, restampedOCR],
            roiCrop: nil
        )
        XCTAssertEqual(AXSnapshotDigest.compute(from: nextEpochIdenticalSnapshot), baseDigest)

        // 1. Value change (#e1 valuePreview "1" -> "0") changes digest.
        var valueChangedButton = button1
        valueChangedButton.valuePreview = "0"
        var valueChangedSnapshot = baseSnapshot
        valueChangedSnapshot.candidates = [valueChangedButton, ocrLabel]
        XCTAssertNotEqual(AXSnapshotDigest.compute(from: valueChangedSnapshot), baseDigest)

        // 2. Focus change (#e1 unfocused, #o1 focused) changes focusedCandidateSignature and structuralHash64.
        var unfocusedButton = button1
        unfocusedButton.focused = false
        var focusedOCR = ocrLabel
        focusedOCR.focused = true
        var focusChangedSnapshot = baseSnapshot
        focusChangedSnapshot.candidates = [unfocusedButton, focusedOCR]
        let focusChangedDigest = AXSnapshotDigest.compute(from: focusChangedSnapshot)
        XCTAssertNotEqual(focusChangedDigest, baseDigest)
        XCTAssertNotEqual(focusChangedDigest.focusedCandidateSignature, baseDigest.focusedCandidateSignature)

        // 3. Window ID / title / bounds change changes digest.
        var windowChangedSnapshot = baseSnapshot
        windowChangedSnapshot.windowID = 51
        windowChangedSnapshot.windowTitle = "編集後グラフ"
        XCTAssertNotEqual(AXSnapshotDigest.compute(from: windowChangedSnapshot), baseDigest)

        var boundsChangedSnapshot = baseSnapshot
        boundsChangedSnapshot.windowBoundsQuartzPt = CGRect(x: 100, y: 100, width: 800, height: 600)
        XCTAssertNotEqual(AXSnapshotDigest.compute(from: boundsChangedSnapshot), baseDigest)

        // 4. Candidate addition/removal changes candidateCount and structuralHash64.
        var fewerCandidatesSnapshot = baseSnapshot
        fewerCandidatesSnapshot.candidates = [button1]
        let fewerDigest = AXSnapshotDigest.compute(from: fewerCandidatesSnapshot)
        XCTAssertEqual(fewerDigest.candidateCount, 1)
        XCTAssertNotEqual(fewerDigest, baseDigest)

        // Full M2 ObservationSnapshot Codable round-trip.
        let fullM2Snapshot = ObservationSnapshot(
            epoch: 9,
            capturedAtContinuousTicks: 123_456,
            frontmostPID: 700,
            frontmostBundleID: "app.skydive.canvas-fixture",
            frontmostAppName: "SkydiveCanvasFixture",
            windowID: 88,
            windowTitle: "T7 Canvas",
            isPartialSnapshot: false,
            candidates: [ocrLabel],
            roiCrop: CropTransform(
                cropID: "roi_current",
                originPt: CGPoint(x: 100, y: 100),
                sizePt: CGSize(width: 520, height: 312),
                imageSizePx: CGSize(width: 1040, height: 624)
            ),
            windowBoundsQuartzPt: CGRect(x: 100, y: 100, width: 520, height: 312),
            roiImagePNG: Data([0x89, 0x50, 0x4E, 0x47]),
            lumaGridHash64x36: 0xABCD_EF01_2345_6789,
            ocrMergedIntoAXCount: 1,
            ocrStandaloneCount: 6,
            visionRecognitionErrorDescription: nil,
            requiresVisualCanvasGrounding: true
        )
        let decodedSnapshot = try JSONDecoder().decode(
            ObservationSnapshot.self,
            from: try JSONEncoder().encode(fullM2Snapshot)
        )
        XCTAssertEqual(decodedSnapshot, fullM2Snapshot)
    }

    @MainActor
    func testExistentialDynamicDispatchForAXActionPerformingMotorExecutingAndSessionCoordinating() async throws {
        // 1. `any AXActionPerforming` dynamic dispatch: M1 mock -> nil default, M2 conformer -> live window state.
        let expectedWindow = AXLiveWindowState(
            windowID: 77,
            ownerPID: 9001,
            isFrontmostLayer: true,
            boundsQuartzPt: CGRect(x: 120, y: 80, width: 800, height: 600)
        )
        let legacyAX: any AXActionPerforming = M1LegacyAXPerformerMock()
        let windowAwareConcrete = M2WindowAwareAXPerformerMock(windowState: expectedWindow)
        let m2AX: any AXActionPerforming = windowAwareConcrete

        let legacyWindowResult = await legacyAX.liveWindowState(windowID: 77, ownerPID: 9001)
        XCTAssertNil(legacyWindowResult)
        let m2WindowResult = await m2AX.liveWindowState(windowID: 77, ownerPID: 9001)
        XCTAssertEqual(m2WindowResult, expectedWindow)
        let recordedQueries = await windowAwareConcrete.queriedPairs
        XCTAssertEqual(recordedQueries.count, 1)

        // 2. `any MotorExecuting` dynamic dispatch: M1 mock forwards `executeResolved` -> `execute`;
        //    M2 conformer dispatches directly to `executeResolved` with `MotorTargetContext`.
        let roiAction = ActionSpec(
            target: .roiPoint(cropID: "roi_current", nx: 0.5, ny: 0.5),
            kind: .click
        )
        let targetContext = MotorTargetContext(
            roiCrop: CropTransform(
                cropID: "roi_current",
                originPt: CGPoint(x: 100, y: 100),
                sizePt: CGSize(width: 400, height: 300),
                imageSizePx: CGSize(width: 800, height: 600)
            ),
            snapshotWindowID: 77,
            snapshotWindowOwnerPID: 9001,
            snapshotWindowBoundsQuartzPt: expectedWindow.boundsQuartzPt
        )

        let legacyMotorConcrete = M1LegacyMotorExecutorMock()
        let legacyMotor: any MotorExecuting = legacyMotorConcrete
        let legacyOutcome = await legacyMotor.executeResolved(
            action: roiAction,
            candidate: nil,
            targetContext: targetContext,
            snapshotEpoch: 3,
            stepIndex: 1,
            speedProfile: .fast,
            abortToken: .never
        )
        if case .executed(let record) = legacyOutcome {
            XCTAssertEqual(record.kind, .axPerformPress)
        } else {
            XCTFail("Expected legacy motor default extension to forward to execute()")
        }
        let legacyCalls = await legacyMotorConcrete.legacyExecuteCallCount
        XCTAssertEqual(legacyCalls, 1)

        let m2MotorConcrete = M2ResolvedMotorExecutorMock()
        let m2Motor: any MotorExecuting = m2MotorConcrete
        let m2Outcome = await m2Motor.executeResolved(
            action: roiAction,
            candidate: nil,
            targetContext: targetContext,
            snapshotEpoch: 3,
            stepIndex: 2,
            speedProfile: .balanced,
            abortToken: .never
        )
        if case .executed(let record) = m2Outcome {
            XCTAssertEqual(record.kind, .cgMouseClick)
        } else {
            XCTFail("Expected M2 motor conformer to dispatch dynamically to executeResolved()")
        }
        let m2LegacyCalls = await m2MotorConcrete.legacyExecuteCallCount
        let m2ResolvedCalls = await m2MotorConcrete.resolvedCallCount
        let receivedContext = await m2MotorConcrete.lastTargetContext
        XCTAssertEqual(m2LegacyCalls, 0)
        XCTAssertEqual(m2ResolvedCalls, 1)
        XCTAssertEqual(receivedContext, targetContext)

        // 3. `any SessionCoordinating` dynamic dispatch for `activeAnnotations` & `dismissAnnotation(id:)`.
        let sampleSpec = AnnotationSpec(
            id: "ann-1",
            shape: .colorSwatch,
            targetCandidateID: "#e1",
            colorHex: "#38d9f5",
            backgroundHex: "#151f2b",
            text: "Cyan on Elevated"
        )
        let sampleResolved = ResolvedAnnotationItem(
            id: "ann-1",
            badgeNumber: 1,
            spec: sampleSpec,
            displayID: 1,
            anchorRectQuartzPt: CGRect(x: 200, y: 150, width: 100, height: 40),
            highlightRectQuartzPt: CGRect(x: 197, y: 147, width: 106, height: 46),
            visualEnvelopeQuartzPt: CGRect(x: 185, y: 135, width: 220, height: 90),
            dismissRectQuartzPt: CGRect(x: 185, y: 135, width: 24, height: 24),
            swatchCardRectQuartzPt: CGRect(x: 310, y: 147, width: 95, height: 48),
            resolvedForegroundHex: "#38d9f5",
            resolvedBackgroundHex: "#151f2b",
            contrastRatioText: "10.3:1"
        )
        XCTAssertEqual(ResolvedAnnotationItem.dismissBadgeSizePt, CGSize(width: 24, height: 24))

        let legacySession: any SessionCoordinating = M1LegacySessionCoordinatorMock()
        XCTAssertTrue(legacySession.activeAnnotations.isEmpty)
        legacySession.dismissAnnotation(id: "ann-1")
        XCTAssertTrue(legacySession.activeAnnotations.isEmpty)

        let m2SessionConcrete = M2OverlaySessionCoordinatorMock(annotations: [sampleResolved])
        let m2Session: any SessionCoordinating = m2SessionConcrete
        XCTAssertEqual(m2Session.activeAnnotations, [sampleResolved])
        m2Session.dismissAnnotation(id: "ann-1")
        XCTAssertTrue(m2Session.activeAnnotations.isEmpty)
        XCTAssertEqual(m2SessionConcrete.dismissedIDs, ["ann-1"])
        XCTAssertFalse(m2Session.hasActiveOverlays)

        // 4. `any ScreenCapturing`, `any MultimodalPerceptionCapturing`, `any AXNotificationObserving`,
        //    `any PostActionVerifying`, `any OverlayPresenting`, `ExcludedWindowBox`, and Codable checks.
        XCTAssertEqual(CaptureStreamSamplingMode.resolve(for: .idle), .inactiveZeroFPS)
        XCTAssertEqual(CaptureStreamSamplingMode.resolve(for: .muted), .inactiveZeroFPS)
        XCTAssertEqual(CaptureStreamSamplingMode.resolve(for: .stopped), .inactiveZeroFPS)
        XCTAssertEqual(CaptureStreamSamplingMode.resolve(for: .paused(.visionUnsupported)), .inactiveZeroFPS)
        XCTAssertEqual(CaptureStreamSamplingMode.resolve(for: .listening), .activeTwoFPS)
        XCTAssertEqual(CaptureStreamSamplingMode.resolve(for: .thinking), .activeTwoFPS)
        XCTAssertEqual(CaptureStreamSamplingMode.resolve(for: .acting), .activeTwoFPS)

        let capturerConcrete = FakeScreenCapturer()
        let capturer: any ScreenCapturing = capturerConcrete
        await capturer.setSamplingMode(.activeTwoFPS)
        let currentMode = await capturer.currentSamplingMode()
        XCTAssertEqual(currentMode, .activeTwoFPS)
        let defaultScaleCapture = await capturer.captureROIPNG(
            scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1024),
            preferredWindowID: 77,
            preferredWindowBoundsQuartzPt: CGRect(x: 0, y: 0, width: 520, height: 312),
            cropID: "roi_current"
        )
        XCTAssertNotNil(defaultScaleCapture)
        let recordedOverrides = await capturerConcrete.recordedPixelScaleOverrides
        XCTAssertEqual(recordedOverrides.count, 1)
        XCTAssertNil(recordedOverrides[0])

        let oneXCapture = await capturer.captureROIPNG(
            scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1024),
            preferredWindowID: 77,
            preferredWindowBoundsQuartzPt: CGRect(x: 0, y: 0, width: 520, height: 312),
            cropID: "roi_current",
            pixelScaleOverride: 1.0
        )
        XCTAssertEqual(oneXCapture?.crop.imageSizePx, CGSize(width: 520, height: 312))
        let updatedOverrides = await capturerConcrete.recordedPixelScaleOverrides
        XCTAssertEqual(updatedOverrides.count, 2)
        XCTAssertEqual(updatedOverrides[1], 1.0)

        let multimodal: any MultimodalPerceptionCapturing = FakeMultimodalPerceptionService()
        await multimodal.setSamplingMode(.activeTwoFPS)
        let mmSnap = await multimodal.captureMultimodalSnapshot(
            MultimodalCaptureRequest(
                epoch: 5,
                userUtterance: "グラフの種類をどこで変える？",
                backendAcceptsStillImages: false
            )
        )
        XCTAssertEqual(mmSnap.epoch, 5)
        XCTAssertEqual(mmSnap.ocrStandaloneCount, 3)
        XCTAssertTrue(mmSnap.requiresVisualCanvasGrounding)

        let observer: any AXNotificationObserving = FakeAXNotificationObserver(
            batch: AXObservedNotificationBatch(
                notifications: ["AXValueChanged"],
                firstReceivedAtContinuousTicks: 777
            )
        )
        let observedBatch = await observer.waitForNotifications(
            pid: 9001,
            notificationNames: ["AXValueChanged"],
            timeoutNanoseconds: 25_000_000,
            abortToken: .never
        )
        XCTAssertEqual(observedBatch.notifications, ["AXValueChanged"])
        XCTAssertEqual(observedBatch.firstReceivedAtContinuousTicks, 777)

        let verifier: any PostActionVerifying = FakePostActionVerifier()
        let unchangedDigest = AXSnapshotDigest(frontmostPID: 9001, windowID: 77, candidateCount: 2, structuralHash64: 11)
        let strike1 = await verifier.verifyPostAction(
            preActionAXDigest: unchangedDigest,
            preActionLumaGrid: nil,
            targetPID: 9001,
            targetWindowID: 77,
            targetRectQuartzPt: CGRect(x: 100, y: 100, width: 60, height: 24),
            priorConsecutiveZeroDeltaStrikes: 0,
            abortToken: .never
        ) {
            (unchangedDigest, nil)
        }
        let strike2 = await verifier.verifyPostAction(
            preActionAXDigest: unchangedDigest,
            preActionLumaGrid: nil,
            targetPID: 9001,
            targetWindowID: 77,
            targetRectQuartzPt: CGRect(x: 100, y: 100, width: 60, height: 24),
            priorConsecutiveZeroDeltaStrikes: 1,
            abortToken: .never
        ) {
            (unchangedDigest, nil)
        }
        let outcomesToRoundTrip: [PostActionVerificationOutcome] = [
            .verifiedDelta(
                axChanged: true,
                pixelROIChanged: true,
                observedAXNotifications: ["AXValueChanged"],
                elapsedNanoseconds: 32_000_000
            ),
            strike1,
            strike2,
            .aborted
        ]
        for outcome in outcomesToRoundTrip {
            let decoded = try JSONDecoder().decode(
                PostActionVerificationOutcome.self,
                from: try JSONEncoder().encode(outcome)
            )
            XCTAssertEqual(decoded, outcome)
        }

        var overlayPresenter: any OverlayPresenting = FakeOverlayPresenter()
        var callbackDismissedID: String?
        overlayPresenter.onUserDismissedAnnotation = { dismissedID, _ in
            callbackDismissedID = dismissedID
        }
        let presented = overlayPresenter.present(
            annotations: [sampleSpec],
            against: mmSnap,
            appearanceMode: .dark
        )
        XCTAssertEqual(presented.count, 1)
        overlayPresenter.dismissAnnotation(id: "ann-1")
        XCTAssertEqual(callbackDismissedID, "ann-1")
        XCTAssertTrue(overlayPresenter.activeAnnotations.isEmpty)

        // Thread-safe ExcludedWindowBox operations.
        let excludedBox = ExcludedWindowBox(initialWindowIDs: [10, 20])
        XCTAssertEqual(excludedBox.read(), [10, 20])
        excludedBox.insert([30, 40])
        excludedBox.insert(50)
        XCTAssertEqual(excludedBox.read(), [10, 20, 30, 40, 50])
        excludedBox.remove([20, 40])
        excludedBox.remove(10)
        XCTAssertEqual(excludedBox.read(), [30, 50])
        excludedBox.write([999])
        XCTAssertEqual(excludedBox.read(), [999])
    }
}
