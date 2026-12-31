import CoreGraphics
import Foundation
import SkydiveCore
import SkydivePerception
import XCTest

final class ObservationFreshnessTrackerTests: XCTestCase {
    private let baseFrame = CGRect(x: 120, y: 80, width: 1024, height: 768)

    private func makeCleanContext(
        pid: Int32 = 4201,
        windowNumber: Int? = 77,
        frame: CGRect? = CGRect(x: 120, y: 80, width: 1024, height: 768),
        title: String? = "Editor — Draft.md",
        modalDetected: Bool = false,
        pixelAnchorMatched: Bool = true,
        captureSource: CaptureSource? = .screenCaptureKit
    ) -> LiveStepValidationContext {
        LiveStepValidationContext(
            currentPID: pid,
            windowNumber: windowNumber,
            windowFramePt: frame,
            windowTitle: title,
            modalDetected: modalDetected,
            pixelAnchorMatched: pixelAnchorMatched,
            captureSource: captureSource
        )
    }

    private func recordDefaultView(
        on tracker: ObservationFreshnessTracker,
        snapshotEpoch: UInt64 = 10,
        frameSequence: UInt64? = 100,
        lumaHash: UInt64? = 0xfeed_face_cafe_babe,
        capturedAtTicks: UInt64 = 1_000,
        captureSource: CaptureSource = .screenCaptureKit,
        targetPID: Int32 = 4201,
        windowNumber: Int? = 77,
        windowFramePt: CGRect? = CGRect(x: 120, y: 80, width: 1024, height: 768),
        windowTitle: String? = "Editor — Draft.md"
    ) async -> ObservationFreshness {
        await tracker.recordCapturedView(
            snapshotEpoch: snapshotEpoch,
            frameSequence: frameSequence,
            lumaQuantizedHash: lumaHash,
            capturedAtTicks: capturedAtTicks,
            captureSource: captureSource,
            targetPID: targetPID,
            windowNumber: windowNumber,
            windowFramePt: windowFramePt,
            windowTitle: windowTitle
        )
    }

    // MARK: - P1: Watcher Invalidation Recording & Passive Contract

    func testP1WatcherEventsRecordTimestampsAndReasonsAndPreserveFirst() async {
        let reasons: [LiveInvalidationReason] = [
            .frameDelta,
            .axNotification,
            .captureSourceChanged
        ]

        for (index, reason) in reasons.enumerated() {
            let tracker = ObservationFreshnessTracker()
            let captured = await recordDefaultView(
                on: tracker,
                snapshotEpoch: UInt64(index + 1),
                capturedAtTicks: 500
            )
            XCTAssertTrue(captured.isFresh)
            XCTAssertFalse(captured.isInvalidated)

            let eventTicks = UInt64(1_500 + index * 100)
            await tracker.recordWatcherEvent(reason, atTicks: eventTicks)

            let afterFirst = await tracker.currentFreshness()
            XCTAssertEqual(afterFirst?.invalidatedAtTicks, eventTicks)
            XCTAssertEqual(afterFirst?.invalidationReason, reason)
            XCTAssertTrue(afterFirst?.isInvalidated ?? false)

            // Subsequent watcher event must preserve the original invalidation timestamp & reason.
            await tracker.recordWatcherEvent(.modalDialog, atTicks: eventTicks + 999)
            let afterSecond = await tracker.currentFreshness()
            XCTAssertEqual(afterSecond?.invalidatedAtTicks, eventTicks)
            XCTAssertEqual(afterSecond?.invalidationReason, reason)
        }
    }

    func testP1WatcherEventBeforeFirstCaptureIsSafeNoOp() async {
        let tracker = ObservationFreshnessTracker()
        let initial = await tracker.currentFreshness()
        XCTAssertNil(initial)

        await tracker.recordWatcherEvent(.frameDelta, atTicks: 2_000)
        let after = await tracker.currentFreshness()
        XCTAssertNil(after)
    }

    func testP1ObservationTierDecisionSufficiencyAndNoModelReferences() {
        for tier in ObservationTier.allCases {
            if tier == .eventOnly {
                XCTAssertFalse(tier.isSufficientForDecision)
            } else {
                XCTAssertTrue(tier.isSufficientForDecision)
            }
        }

        let tracker = ObservationFreshnessTracker()
        let childLabels = Mirror(reflecting: tracker).children.compactMap(\.label)
        let forbiddenTokens = ["backend", "model", "callback", "orchestrator", "handler"]
        for label in childLabels {
            let lowered = label.lowercased()
            for token in forbiddenTokens {
                XCTAssertFalse(lowered.contains(token), "Unexpected active dependency field: \(label)")
            }
        }
    }

    // MARK: - P2: Single-Use View Generation & Zero Stale Dispatches

    func testP2PreCaptureConsumeReturnsStale() async {
        let tracker = ObservationFreshnessTracker()
        let result = await tracker.consumeSingleUseView(
            generation: 1,
            validation: makeCleanContext(),
            nowTicks: 100
        )
        XCTAssertEqual(result, .stale(.frameDelta))
        XCTAssertFalse(result.isValid)
        XCTAssertEqual(result.staleReason, .frameDelta)
    }

    func testP2MonotonicGenerationsAndSingleUseReplayRejection() async {
        let tracker = ObservationFreshnessTracker()

        let v1 = await recordDefaultView(on: tracker, snapshotEpoch: 1, capturedAtTicks: 100)
        let v2 = await recordDefaultView(on: tracker, snapshotEpoch: 2, capturedAtTicks: 200)
        let v3 = await recordDefaultView(on: tracker, snapshotEpoch: 3, capturedAtTicks: 300)

        XCTAssertEqual(v1.viewGeneration, 1)
        XCTAssertEqual(v2.viewGeneration, 2)
        XCTAssertEqual(v3.viewGeneration, 3)

        // Older generations are rejected without invalidating the active generation v3.
        let staleV1 = await tracker.consumeSingleUseView(
            generation: v1.viewGeneration,
            validation: makeCleanContext(),
            nowTicks: 310
        )
        XCTAssertEqual(staleV1, .stale(.frameDelta))
        let stillFresh = await tracker.currentFreshness()
        XCTAssertEqual(stillFresh?.viewGeneration, v3.viewGeneration)
        XCTAssertTrue(stillFresh?.isFresh ?? false)

        // First consume succeeds and atomically marks v3 consumed/invalidated.
        let first = await tracker.consumeSingleUseView(
            generation: v3.viewGeneration,
            validation: makeCleanContext(),
            nowTicks: 320
        )
        XCTAssertEqual(first, .valid)
        XCTAssertTrue(first.isValid)
        XCTAssertNil(first.staleReason)

        let afterConsume = await tracker.currentFreshness()
        XCTAssertTrue(afterConsume?.isInvalidated ?? false)
        XCTAssertEqual(afterConsume?.invalidatedAtTicks, 320)

        // Replay of the same generation is rejected.
        let replay = await tracker.consumeSingleUseView(
            generation: v3.viewGeneration,
            validation: makeCleanContext(),
            nowTicks: 330
        )
        XCTAssertFalse(replay.isValid)
    }

    func testP2ConcurrentSingleUseRaceAllowsExactlyOneDispatch() async {
        let tracker = ObservationFreshnessTracker()
        let view = await recordDefaultView(on: tracker)
        let context = makeCleanContext()

        let results = await withTaskGroup(of: FreshnessValidationResult.self) { group in
            for idx in 0..<8 {
                group.addTask {
                    await tracker.consumeSingleUseView(
                        generation: view.viewGeneration,
                        validation: context,
                        nowTicks: UInt64(2_000 + idx)
                    )
                }
            }
            var collected: [FreshnessValidationResult] = []
            for await item in group {
                collected.append(item)
            }
            return collected
        }

        XCTAssertEqual(results.count, 8)
        XCTAssertEqual(results.filter(\.isValid).count, 1)
        XCTAssertEqual(results.filter { !$0.isValid }.count, 7)
    }

    func testP2WatcherInvalidationBlocksSubsequentConsumeWithExactReason() async {
        let tracker = ObservationFreshnessTracker()
        let view = await recordDefaultView(on: tracker)
        await tracker.recordWatcherEvent(.axNotification, atTicks: 1_234)

        let result = await tracker.consumeSingleUseView(
            generation: view.viewGeneration,
            validation: makeCleanContext(),
            nowTicks: 1_300
        )
        XCTAssertEqual(result, .stale(.axNotification))
    }

    // MARK: - E7: Stop-Condition Fuzzing Matrix

    func testE7ModalDialogStopsAndRespectsPolicyFlag() async {
        let tracker = ObservationFreshnessTracker()
        let v1 = await recordDefaultView(on: tracker)
        let modalCtx = makeCleanContext(modalDetected: true)

        let stopped = await tracker.consumeSingleUseView(
            generation: v1.viewGeneration,
            validation: modalCtx,
            policy: .default,
            nowTicks: 1_100
        )
        XCTAssertEqual(stopped, .stale(.modalDialog))

        let v2 = await recordDefaultView(on: tracker, snapshotEpoch: 11)
        var lenient = LiveObservationPolicy.default
        lenient.stopOnModal = false
        let allowed = await tracker.consumeSingleUseView(
            generation: v2.viewGeneration,
            validation: modalCtx,
            policy: lenient,
            nowTicks: 1_200
        )
        XCTAssertEqual(allowed, .valid)
    }

    func testE7WindowGeometryDriftToleranceFailClosedAndPolicyFlag() async {
        let driftCases: [CGRect?] = [
            CGRect(x: 121.5, y: 80, width: 1024, height: 768),
            CGRect(x: 120, y: 82.0, width: 1024, height: 768),
            CGRect(x: 120, y: 80, width: 1026.0, height: 768),
            CGRect(x: 120, y: 80, width: 1024, height: 765.5),
            nil,
            .null,
            .infinite,
            CGRect(x: CGFloat.nan, y: 80, width: 1024, height: 768)
        ]

        for driftedFrame in driftCases {
            let tracker = ObservationFreshnessTracker()
            let view = await recordDefaultView(on: tracker, windowFramePt: baseFrame)
            let result = await tracker.consumeSingleUseView(
                generation: view.viewGeneration,
                validation: makeCleanContext(frame: driftedFrame),
                policy: .default,
                nowTicks: 1_100
            )
            XCTAssertEqual(result, .stale(.windowGeometry), "Expected drift rejection for \(String(describing: driftedFrame))")
        }

        // Exact boundary (<= 1.0 pt tolerance) stays valid.
        let boundaryTracker = ObservationFreshnessTracker()
        let boundaryView = await recordDefaultView(on: boundaryTracker, windowFramePt: baseFrame)
        let boundaryResult = await boundaryTracker.consumeSingleUseView(
            generation: boundaryView.viewGeneration,
            validation: makeCleanContext(frame: CGRect(x: 121.0, y: 79.0, width: 1025.0, height: 767.0)),
            policy: .default,
            nowTicks: 1_150
        )
        XCTAssertEqual(boundaryResult, .valid)

        // Policy flag disables geometry check.
        let lenientTracker = ObservationFreshnessTracker()
        let lenientView = await recordDefaultView(on: lenientTracker, windowFramePt: baseFrame)
        var lenient = LiveObservationPolicy.default
        lenient.stopOnWindowGeometryChange = false
        let lenientResult = await lenientTracker.consumeSingleUseView(
            generation: lenientView.viewGeneration,
            validation: makeCleanContext(frame: CGRect(x: 400, y: 300, width: 500, height: 500)),
            policy: lenient,
            nowTicks: 1_200
        )
        XCTAssertEqual(lenientResult, .valid)
    }

    func testE7WindowMembershipSwapStopsAndRespectsPolicyFlag() async {
        for swappedWindow in [Int?(88), nil] {
            let tracker = ObservationFreshnessTracker()
            let view = await recordDefaultView(on: tracker, windowNumber: 77)
            let result = await tracker.consumeSingleUseView(
                generation: view.viewGeneration,
                validation: makeCleanContext(windowNumber: swappedWindow),
                policy: .default,
                nowTicks: 1_100
            )
            XCTAssertEqual(result, .stale(.windowMembership))
        }

        let tracker = ObservationFreshnessTracker()
        let view = await recordDefaultView(on: tracker, windowNumber: 77)
        var lenient = LiveObservationPolicy.default
        lenient.stopOnWindowMembershipChange = false
        let result = await tracker.consumeSingleUseView(
            generation: view.viewGeneration,
            validation: makeCleanContext(windowNumber: 88),
            policy: lenient,
            nowTicks: 1_200
        )
        XCTAssertEqual(result, .valid)
    }

    func testE7PIDReuseStopsAndRespectsPolicyFlag() async {
        let tracker = ObservationFreshnessTracker()
        let v1 = await recordDefaultView(on: tracker, targetPID: 4201)
        let stopped = await tracker.consumeSingleUseView(
            generation: v1.viewGeneration,
            validation: makeCleanContext(pid: 9999),
            policy: .default,
            nowTicks: 1_100
        )
        XCTAssertEqual(stopped, .stale(.pidReuse))

        let v2 = await recordDefaultView(on: tracker, snapshotEpoch: 11, targetPID: 4201)
        var lenient = LiveObservationPolicy.default
        lenient.stopOnPidChange = false
        let allowed = await tracker.consumeSingleUseView(
            generation: v2.viewGeneration,
            validation: makeCleanContext(pid: 9999),
            policy: lenient,
            nowTicks: 1_200
        )
        XCTAssertEqual(allowed, .valid)
    }

    func testE7PixelAnchorMismatchStopsOnlyWhenRequired() async {
        let tracker = ObservationFreshnessTracker()
        let v1 = await recordDefaultView(on: tracker)
        let stopped = await tracker.consumeSingleUseView(
            generation: v1.viewGeneration,
            validation: makeCleanContext(pixelAnchorMatched: false),
            policy: .default,
            nowTicks: 1_100
        )
        XCTAssertEqual(stopped, .stale(.pixelAnchorMismatch))

        let v2 = await recordDefaultView(on: tracker, snapshotEpoch: 11)
        var lenient = LiveObservationPolicy.default
        lenient.requireFreshPixelAnchor = false
        let allowed = await tracker.consumeSingleUseView(
            generation: v2.viewGeneration,
            validation: makeCleanContext(pixelAnchorMatched: false),
            policy: lenient,
            nowTicks: 1_200
        )
        XCTAssertEqual(allowed, .valid)
    }

    func testE7CaptureSourceChangeStops() async {
        let tracker = ObservationFreshnessTracker()
        let view = await recordDefaultView(on: tracker, captureSource: .screenCaptureKit)
        let stopped = await tracker.consumeSingleUseView(
            generation: view.viewGeneration,
            validation: makeCleanContext(captureSource: .sampled),
            policy: .default,
            nowTicks: 1_100
        )
        XCTAssertEqual(stopped, .stale(.captureSourceChanged))
    }

    func testE7TitleOnlyBehaviorForWatcherAndValidationContext() async {
        // Default policy: title-only changes do NOT invalidate.
        let defaultTracker = ObservationFreshnessTracker()
        let v1 = await recordDefaultView(on: defaultTracker, windowTitle: "Untitled 1")
        await defaultTracker.recordWatcherEvent(.titleOnly, atTicks: 1_100, policy: .default)
        let freshnessAfterWatcher = await defaultTracker.currentFreshness()
        XCTAssertTrue(freshnessAfterWatcher?.isFresh ?? false)
        XCTAssertNil(freshnessAfterWatcher?.invalidationReason)

        let allowed = await defaultTracker.consumeSingleUseView(
            generation: v1.viewGeneration,
            validation: makeCleanContext(title: "Untitled 1 — Edited"),
            policy: .default,
            nowTicks: 1_200
        )
        XCTAssertEqual(allowed, .valid)

        // Opt-in strict policy: title-only invalidates via watcher AND validation context.
        var strictPolicy = LiveObservationPolicy.default
        strictPolicy.titleOnlyChangeInvalidates = true

        let watcherStrictTracker = ObservationFreshnessTracker()
        let v2 = await recordDefaultView(on: watcherStrictTracker, windowTitle: "Untitled 1")
        await watcherStrictTracker.recordWatcherEvent(.titleOnly, atTicks: 1_300, policy: strictPolicy)
        let watcherStrictResult = await watcherStrictTracker.consumeSingleUseView(
            generation: v2.viewGeneration,
            validation: makeCleanContext(title: "Untitled 1"),
            policy: strictPolicy,
            nowTicks: 1_400
        )
        XCTAssertEqual(watcherStrictResult, .stale(.titleOnly))

        let ctxStrictTracker = ObservationFreshnessTracker()
        let v3 = await recordDefaultView(on: ctxStrictTracker, windowTitle: "Untitled 1")
        let ctxStrictResult = await ctxStrictTracker.consumeSingleUseView(
            generation: v3.viewGeneration,
            validation: makeCleanContext(title: "Untitled 2"),
            policy: strictPolicy,
            nowTicks: 1_500
        )
        XCTAssertEqual(ctxStrictResult, .stale(.titleOnly))
    }

    func testE7MultiViolationPriorityOrderPrefersModalDialog() async {
        let tracker = ObservationFreshnessTracker()
        let view = await recordDefaultView(on: tracker, targetPID: 4201, windowNumber: 77)
        let overloaded = LiveStepValidationContext(
            currentPID: 9999,
            windowNumber: 88,
            windowFramePt: CGRect(x: 0, y: 0, width: 10, height: 10),
            windowTitle: "Other",
            modalDetected: true,
            pixelAnchorMatched: false,
            captureSource: .sampled
        )
        let result = await tracker.consumeSingleUseView(
            generation: view.viewGeneration,
            validation: overloaded,
            policy: .default,
            nowTicks: 1_100
        )
        XCTAssertEqual(result, .stale(.modalDialog))
    }

    // MARK: - Guarded Batch Enforcement

    func testGuardedBatchDefaultAndClampedLimits() async {
        XCTAssertEqual(LiveObservationPolicy.default.maxBatchSteps, 4)
        XCTAssertEqual(LiveObservationPolicy.default.clampedMaxBatchSteps, 4)
        XCTAssertEqual(LiveObservationPolicy(maxBatchSteps: 0).clampedMaxBatchSteps, 1)
        XCTAssertEqual(LiveObservationPolicy(maxBatchSteps: -5).clampedMaxBatchSteps, 1)
        XCTAssertEqual(LiveObservationPolicy(maxBatchSteps: 99).clampedMaxBatchSteps, 12)

        // Default limit (4): steps 0..3 valid, step 4 rejected.
        let defaultTracker = ObservationFreshnessTracker()
        let dv = await recordDefaultView(on: defaultTracker)
        for step in 0..<4 {
            let r = await defaultTracker.validateBatchStep(
                generation: dv.viewGeneration,
                stepIndex: step,
                validation: makeCleanContext(),
                policy: .default,
                nowTicks: UInt64(1_100 + step)
            )
            XCTAssertEqual(r, .valid)
        }
        let overflowDefault = await defaultTracker.validateBatchStep(
            generation: dv.viewGeneration,
            stepIndex: 4,
            validation: makeCleanContext(),
            policy: .default,
            nowTicks: 1_110
        )
        XCTAssertEqual(overflowDefault, .stale(.frameDelta))

        // Lower clamp (0 -> 1): step 0 valid, step 1 rejected.
        let minTracker = ObservationFreshnessTracker()
        let mv = await recordDefaultView(on: minTracker)
        let minPolicy = LiveObservationPolicy(maxBatchSteps: 0)
        let minStep0 = await minTracker.validateBatchStep(
            generation: mv.viewGeneration,
            stepIndex: 0,
            validation: makeCleanContext(),
            policy: minPolicy,
            nowTicks: 1_200
        )
        let minStep1 = await minTracker.validateBatchStep(
            generation: mv.viewGeneration,
            stepIndex: 1,
            validation: makeCleanContext(),
            policy: minPolicy,
            nowTicks: 1_201
        )
        XCTAssertEqual(minStep0, .valid)
        XCTAssertEqual(minStep1, .stale(.frameDelta))

        // Upper clamp (99 -> 12): steps 0..11 valid, step 12 rejected.
        let maxTracker = ObservationFreshnessTracker()
        let xv = await recordDefaultView(on: maxTracker)
        let maxPolicy = LiveObservationPolicy(maxBatchSteps: 99)
        for step in 0..<12 {
            let r = await maxTracker.validateBatchStep(
                generation: xv.viewGeneration,
                stepIndex: step,
                validation: makeCleanContext(),
                policy: maxPolicy,
                nowTicks: UInt64(1_300 + step)
            )
            XCTAssertEqual(r, .valid)
        }
        let overflowMax = await maxTracker.validateBatchStep(
            generation: xv.viewGeneration,
            stepIndex: 12,
            validation: makeCleanContext(),
            policy: maxPolicy,
            nowTicks: 1_320
        )
        XCTAssertEqual(overflowMax, .stale(.frameDelta))
    }

    func testGuardedBatchRejectsDuplicateOutOfOrderAndNegativeSteps() async {
        let tracker = ObservationFreshnessTracker()
        let view = await recordDefaultView(on: tracker)
        let ctx = makeCleanContext()

        let neg = await tracker.validateBatchStep(generation: view.viewGeneration, stepIndex: -1, validation: ctx)
        XCTAssertEqual(neg, .stale(.frameDelta))

        let s0 = await tracker.validateBatchStep(generation: view.viewGeneration, stepIndex: 0, validation: ctx)
        let dup0 = await tracker.validateBatchStep(generation: view.viewGeneration, stepIndex: 0, validation: ctx)
        let s2 = await tracker.validateBatchStep(generation: view.viewGeneration, stepIndex: 2, validation: ctx)
        let back1 = await tracker.validateBatchStep(generation: view.viewGeneration, stepIndex: 1, validation: ctx)

        XCTAssertEqual(s0, .valid)
        XCTAssertEqual(dup0, .stale(.frameDelta))
        XCTAssertEqual(s2, .valid)
        XCTAssertEqual(back1, .stale(.frameDelta))
    }

    func testGuardedBatchMidBatchInvalidationsBlockAllPostStopSteps() async {
        let scenarios: [(LiveStepValidationContext, LiveInvalidationReason)] = [
            (makeCleanContext(modalDetected: true), .modalDialog),
            (makeCleanContext(pid: 9999), .pidReuse),
            (makeCleanContext(windowNumber: 99), .windowMembership),
            (makeCleanContext(frame: CGRect(x: 200, y: 200, width: 1024, height: 768)), .windowGeometry),
            (makeCleanContext(pixelAnchorMatched: false), .pixelAnchorMismatch),
            (makeCleanContext(captureSource: .sampled), .captureSourceChanged)
        ]

        for (badContext, expectedReason) in scenarios {
            let tracker = ObservationFreshnessTracker()
            let view = await recordDefaultView(on: tracker)

            let step0 = await tracker.validateBatchStep(
                generation: view.viewGeneration,
                stepIndex: 0,
                validation: makeCleanContext(),
                nowTicks: 1_100
            )
            XCTAssertEqual(step0, .valid)

            let step1 = await tracker.validateBatchStep(
                generation: view.viewGeneration,
                stepIndex: 1,
                validation: badContext,
                nowTicks: 1_110
            )
            XCTAssertEqual(step1, .stale(expectedReason))

            // Zero post-stop steps may execute even when the environment later looks clean.
            let step2 = await tracker.validateBatchStep(
                generation: view.viewGeneration,
                stepIndex: 2,
                validation: makeCleanContext(),
                nowTicks: 1_120
            )
            XCTAssertEqual(step2, .stale(expectedReason))
        }

        // Mid-batch watcher event also stops all subsequent steps.
        let watcherTracker = ObservationFreshnessTracker()
        let wv = await recordDefaultView(on: watcherTracker)
        let ws0 = await watcherTracker.validateBatchStep(
            generation: wv.viewGeneration,
            stepIndex: 0,
            validation: makeCleanContext(),
            nowTicks: 2_000
        )
        XCTAssertEqual(ws0, .valid)
        await watcherTracker.recordWatcherEvent(.frameDelta, atTicks: 2_010)
        let ws1 = await watcherTracker.validateBatchStep(
            generation: wv.viewGeneration,
            stepIndex: 1,
            validation: makeCleanContext(),
            nowTicks: 2_020
        )
        XCTAssertEqual(ws1, .stale(.frameDelta))
    }

    func testCrossGuardBetweenBatchAndSingleUseConsume() async {
        // Batch-used generation cannot be single-use consumed.
        let batchFirst = ObservationFreshnessTracker()
        let bv = await recordDefaultView(on: batchFirst)
        let b0 = await batchFirst.validateBatchStep(
            generation: bv.viewGeneration,
            stepIndex: 0,
            validation: makeCleanContext(),
            nowTicks: 1_100
        )
        let consumeAfterBatch = await batchFirst.consumeSingleUseView(
            generation: bv.viewGeneration,
            validation: makeCleanContext(),
            nowTicks: 1_110
        )
        XCTAssertEqual(b0, .valid)
        XCTAssertEqual(consumeAfterBatch, .stale(.frameDelta))

        // Single-use consumed generation cannot execute batch steps.
        let consumeFirst = ObservationFreshnessTracker()
        let cv = await recordDefaultView(on: consumeFirst)
        let c0 = await consumeFirst.consumeSingleUseView(
            generation: cv.viewGeneration,
            validation: makeCleanContext(),
            nowTicks: 1_200
        )
        let batchAfterConsume = await consumeFirst.validateBatchStep(
            generation: cv.viewGeneration,
            stepIndex: 0,
            validation: makeCleanContext(),
            nowTicks: 1_210
        )
        XCTAssertEqual(c0, .valid)
        XCTAssertFalse(batchAfterConsume.isValid)
    }

    // MARK: - Round-1 Audit Regressions & P1 Benchmark

    func testRT1B1AndB2GeometryRejectsNilAndNonPositiveRectsFailClosed() async {
        let cases: [(captured: CGRect?, current: CGRect?, label: String)] = [
            (nil, nil, "(nil, nil)"),
            (nil, baseFrame, "(nil, baseFrame)"),
            (baseFrame, nil, "(baseFrame, nil)"),
            (.zero, .zero, "(.zero, .zero)"),
            (
                CGRect(x: 120, y: 80, width: 1, height: 768),
                CGRect(x: 120, y: 80, width: 0, height: 768),
                "width 1 -> 0"
            ),
            (
                CGRect(x: 120, y: 80, width: 1024, height: 1),
                CGRect(x: 120, y: 80, width: 1024, height: 0),
                "height 1 -> 0"
            ),
            (
                CGRect(x: 120, y: 80, width: -10, height: 768),
                CGRect(x: 120, y: 80, width: -10, height: 768),
                "negative width"
            ),
            (
                CGRect(x: 120, y: 80, width: 1024, height: -5),
                CGRect(x: 120, y: 80, width: 1024, height: -5),
                "negative height"
            )
        ]

        for entry in cases {
            let tracker = ObservationFreshnessTracker()
            let view = await recordDefaultView(on: tracker, windowFramePt: entry.captured)
            let result = await tracker.consumeSingleUseView(
                generation: view.viewGeneration,
                validation: makeCleanContext(frame: entry.current),
                policy: .default,
                nowTicks: 1_100
            )
            XCTAssertEqual(result, .stale(.windowGeometry), "Expected fail-closed rejection for \(entry.label)")
        }

        // Batch validation also rejects (nil, nil) fail-closed.
        let batchTracker = ObservationFreshnessTracker()
        let batchView = await recordDefaultView(on: batchTracker, windowFramePt: nil)
        let batchResult = await batchTracker.validateBatchStep(
            generation: batchView.viewGeneration,
            stepIndex: 0,
            validation: makeCleanContext(frame: nil),
            policy: .default,
            nowTicks: 1_100
        )
        XCTAssertEqual(batchResult, .stale(.windowGeometry))

        // Disabling stopOnWindowGeometryChange permits (nil, nil).
        let lenientTracker = ObservationFreshnessTracker()
        let lenientView = await recordDefaultView(on: lenientTracker, windowFramePt: nil)
        var lenient = LiveObservationPolicy.default
        lenient.stopOnWindowGeometryChange = false
        let lenientResult = await lenientTracker.consumeSingleUseView(
            generation: lenientView.viewGeneration,
            validation: makeCleanContext(frame: nil),
            policy: lenient,
            nowTicks: 1_200
        )
        XCTAssertEqual(lenientResult, .valid)
    }

    func testRT1B3WindowMembershipRequiresBothNonNilAndEqual() async {
        let cases: [(captured: Int?, current: Int?, label: String)] = [
            (nil, nil, "(nil, nil)"),
            (nil, 77, "(nil, 77)"),
            (77, nil, "(77, nil)"),
            (77, 88, "(77, 88)")
        ]

        for entry in cases {
            let tracker = ObservationFreshnessTracker()
            let view = await recordDefaultView(on: tracker, windowNumber: entry.captured)
            let result = await tracker.consumeSingleUseView(
                generation: view.viewGeneration,
                validation: makeCleanContext(windowNumber: entry.current),
                policy: .default,
                nowTicks: 1_100
            )
            XCTAssertEqual(result, .stale(.windowMembership), "Expected fail-closed rejection for \(entry.label)")
        }

        let batchTracker = ObservationFreshnessTracker()
        let batchView = await recordDefaultView(on: batchTracker, windowNumber: nil)
        let batchResult = await batchTracker.validateBatchStep(
            generation: batchView.viewGeneration,
            stepIndex: 0,
            validation: makeCleanContext(windowNumber: nil),
            policy: .default,
            nowTicks: 1_100
        )
        XCTAssertEqual(batchResult, .stale(.windowMembership))

        let lenientTracker = ObservationFreshnessTracker()
        let lenientView = await recordDefaultView(on: lenientTracker, windowNumber: nil)
        var lenient = LiveObservationPolicy.default
        lenient.stopOnWindowMembershipChange = false
        let lenientResult = await lenientTracker.consumeSingleUseView(
            generation: lenientView.viewGeneration,
            validation: makeCleanContext(windowNumber: nil),
            policy: lenient,
            nowTicks: 1_200
        )
        XCTAssertEqual(lenientResult, .valid)
    }

    func testRT1B4LiveStepValidationContextDefaultsPixelAnchorToFalse() async {
        let defaultCtx = LiveStepValidationContext(
            currentPID: 4201,
            windowNumber: 77,
            windowFramePt: baseFrame,
            windowTitle: "Editor — Draft.md",
            captureSource: .screenCaptureKit
        )
        XCTAssertFalse(defaultCtx.pixelAnchorMatched)

        let consumeTracker = ObservationFreshnessTracker()
        let cv = await recordDefaultView(on: consumeTracker)
        let consumeResult = await consumeTracker.consumeSingleUseView(
            generation: cv.viewGeneration,
            validation: defaultCtx,
            policy: .default,
            nowTicks: 1_100
        )
        XCTAssertEqual(consumeResult, .stale(.pixelAnchorMismatch))

        let batchTracker = ObservationFreshnessTracker()
        let bv = await recordDefaultView(on: batchTracker)
        let batchResult = await batchTracker.validateBatchStep(
            generation: bv.viewGeneration,
            stepIndex: 0,
            validation: defaultCtx,
            policy: .default,
            nowTicks: 1_100
        )
        XCTAssertEqual(batchResult, .stale(.pixelAnchorMismatch))

        let explicitTrueCtx = LiveStepValidationContext(
            currentPID: 4201,
            windowNumber: 77,
            windowFramePt: baseFrame,
            windowTitle: "Editor — Draft.md",
            pixelAnchorMatched: true,
            captureSource: .screenCaptureKit
        )
        let okTracker = ObservationFreshnessTracker()
        let ov = await recordDefaultView(on: okTracker)
        let okResult = await okTracker.consumeSingleUseView(
            generation: ov.viewGeneration,
            validation: explicitTrueCtx,
            policy: .default,
            nowTicks: 1_200
        )
        XCTAssertEqual(okResult, .valid)

        let lenientTracker = ObservationFreshnessTracker()
        let lv = await recordDefaultView(on: lenientTracker)
        var lenient = LiveObservationPolicy.default
        lenient.requireFreshPixelAnchor = false
        let lenientResult = await lenientTracker.consumeSingleUseView(
            generation: lv.viewGeneration,
            validation: defaultCtx,
            policy: lenient,
            nowTicks: 1_300
        )
        XCTAssertEqual(lenientResult, .valid)
    }

    func testRT1B5PreFirstCaptureWatcherEventInvalidatesLateCapture() async {
        let tracker = ObservationFreshnessTracker()
        await tracker.recordWatcherEvent(.axNotification, atTicks: 2_000)
        let beforeCapture = await tracker.currentFreshness()
        XCTAssertNil(beforeCapture)

        // Late capture before watermark (< 2_000).
        let late = await recordDefaultView(on: tracker, snapshotEpoch: 1, capturedAtTicks: 1_900)
        XCTAssertTrue(late.isInvalidated)
        XCTAssertFalse(late.isFresh)
        XCTAssertEqual(late.invalidatedAtTicks, 2_000)
        XCTAssertEqual(late.invalidationReason, .axNotification)
        let lateConsume = await tracker.consumeSingleUseView(
            generation: late.viewGeneration,
            validation: makeCleanContext(),
            nowTicks: 2_100
        )
        XCTAssertEqual(lateConsume, .stale(.axNotification))

        // Boundary capture equal to watermark (== 2_000).
        let boundary = await recordDefaultView(on: tracker, snapshotEpoch: 2, capturedAtTicks: 2_000)
        XCTAssertTrue(boundary.isInvalidated)
        XCTAssertFalse(boundary.isFresh)
        XCTAssertEqual(boundary.invalidatedAtTicks, 2_000)
        XCTAssertEqual(boundary.invalidationReason, .axNotification)
        let boundaryBatch = await tracker.validateBatchStep(
            generation: boundary.viewGeneration,
            stepIndex: 0,
            validation: makeCleanContext(),
            nowTicks: 2_100
        )
        XCTAssertEqual(boundaryBatch, .stale(.axNotification))

        // Fresh capture strictly after watermark (> 2_000).
        let fresh = await recordDefaultView(on: tracker, snapshotEpoch: 3, capturedAtTicks: 2_001)
        XCTAssertTrue(fresh.isFresh)
        XCTAssertFalse(fresh.isInvalidated)
        let freshConsume = await tracker.consumeSingleUseView(
            generation: fresh.viewGeneration,
            validation: makeCleanContext(),
            nowTicks: 2_200
        )
        XCTAssertEqual(freshConsume, .valid)

        // Pre-first-capture ignored title-only event must NOT pollute watermark.
        let titleDefaultTracker = ObservationFreshnessTracker()
        await titleDefaultTracker.recordWatcherEvent(.titleOnly, atTicks: 2_000, policy: .default)
        let titleDefaultView = await recordDefaultView(on: titleDefaultTracker, capturedAtTicks: 1_900)
        XCTAssertTrue(titleDefaultView.isFresh)
        XCTAssertNil(titleDefaultView.invalidationReason)

        // Pre-first-capture strict title-only event MUST pre-invalidate earlier captures.
        var strictPolicy = LiveObservationPolicy.default
        strictPolicy.titleOnlyChangeInvalidates = true
        let titleStrictTracker = ObservationFreshnessTracker()
        await titleStrictTracker.recordWatcherEvent(.titleOnly, atTicks: 2_000, policy: strictPolicy)
        let titleStrictView = await recordDefaultView(on: titleStrictTracker, capturedAtTicks: 1_900)
        XCTAssertTrue(titleStrictView.isInvalidated)
        XCTAssertEqual(titleStrictView.invalidatedAtTicks, 2_000)
        XCTAssertEqual(titleStrictView.invalidationReason, .titleOnly)
    }

    func testRT1B5MidStreamLateArrivalCaptureCannotResurrectStaleState() async {
        let tracker = ObservationFreshnessTracker()
        let v1 = await recordDefaultView(on: tracker, snapshotEpoch: 1, capturedAtTicks: 1_000)
        XCTAssertTrue(v1.isFresh)

        await tracker.recordWatcherEvent(.frameDelta, atTicks: 1_500)

        let v2 = await recordDefaultView(on: tracker, snapshotEpoch: 2, capturedAtTicks: 1_400)
        XCTAssertTrue(v2.isInvalidated)
        XCTAssertEqual(v2.invalidatedAtTicks, 1_500)
        XCTAssertEqual(v2.invalidationReason, .frameDelta)
        let v2Consume = await tracker.consumeSingleUseView(
            generation: v2.viewGeneration,
            validation: makeCleanContext(),
            nowTicks: 1_510
        )
        XCTAssertEqual(v2Consume, .stale(.frameDelta))

        let v3 = await recordDefaultView(on: tracker, snapshotEpoch: 3, capturedAtTicks: 1_500)
        XCTAssertTrue(v3.isInvalidated)
        XCTAssertEqual(v3.invalidatedAtTicks, 1_500)
        XCTAssertEqual(v3.invalidationReason, .frameDelta)
        let v3Batch = await tracker.validateBatchStep(
            generation: v3.viewGeneration,
            stepIndex: 0,
            validation: makeCleanContext(),
            nowTicks: 1_520
        )
        XCTAssertEqual(v3Batch, .stale(.frameDelta))

        // Second watcher event preserves active v3's first reason while advancing the watermark.
        await tracker.recordWatcherEvent(.modalDialog, atTicks: 1_800)
        let v3Still = await tracker.currentFreshness()
        XCTAssertEqual(v3Still?.invalidatedAtTicks, 1_500)
        XCTAssertEqual(v3Still?.invalidationReason, .frameDelta)

        let v4Late = await recordDefaultView(on: tracker, snapshotEpoch: 4, capturedAtTicks: 1_600)
        XCTAssertTrue(v4Late.isInvalidated)
        XCTAssertEqual(v4Late.invalidatedAtTicks, 1_800)
        XCTAssertEqual(v4Late.invalidationReason, .modalDialog)

        let v5Fresh = await recordDefaultView(on: tracker, snapshotEpoch: 5, capturedAtTicks: 1_801)
        XCTAssertTrue(v5Fresh.isFresh)
        let v5Consume = await tracker.consumeSingleUseView(
            generation: v5Fresh.viewGeneration,
            validation: makeCleanContext(),
            nowTicks: 1_900
        )
        XCTAssertEqual(v5Consume, .valid)
    }

    /// Measures real `ContinuousClock` wall-time for 50 `ObservationFreshnessTracker` actor
    /// invalidation paths (`recordWatcherEvent` -> observed invalidated `currentFreshness()`).
    /// Note: real `SCStream` / `AXObserver` live hook latency remains to be measured once wired
    /// into `ScreenCaptureService`.
    func testRT1A1P1WatcherInvalidationLatencyBenchmark() async {
        let tracker = ObservationFreshnessTracker()
        let clock = ContinuousClock()
        let reasons: [LiveInvalidationReason] = [.frameDelta, .axNotification, .modalDialog, .windowGeometry]
        var samplesMs: [Double] = []
        samplesMs.reserveCapacity(50)
        var lastEventTicks: UInt64 = 0

        for idx in 0..<50 {
            let reason = reasons[idx % reasons.count]
            let capturedAtTicks = max(MonotonicTime.nowTicks(), lastEventTicks &+ 1)
            let captured = await recordDefaultView(
                on: tracker,
                snapshotEpoch: UInt64(idx + 1),
                capturedAtTicks: capturedAtTicks
            )
            XCTAssertTrue(captured.isFresh)

            let eventTicks = max(MonotonicTime.nowTicks(), capturedAtTicks &+ 1)
            let start = clock.now
            await tracker.recordWatcherEvent(reason, atTicks: eventTicks)
            let observed = await tracker.currentFreshness()
            let elapsed = start.duration(to: clock.now)
            lastEventTicks = eventTicks

            let components = elapsed.components
            let elapsedMs = Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
            samplesMs.append(elapsedMs)

            XCTAssertEqual(observed?.isInvalidated, true)
            XCTAssertEqual(observed?.invalidationReason, reason)
            XCTAssertEqual(observed?.invalidatedAtTicks, eventTicks)
        }

        let sorted = samplesMs.sorted()
        XCTAssertEqual(sorted.count, 50)
        let p50Ms = sorted[24]
        let p95Ms = sorted[47]
        let maxMs = sorted[49]
        print(
            String(
                format: "[RT1-A1 P1] actor invalidation n=%d p50=%.4f ms p95=%.4f ms max=%.4f ms (real SCStream/AXObserver live hook latency pending ScreenCaptureService wiring)",
                sorted.count,
                p50Ms,
                p95Ms,
                maxMs
            )
        )
        XCTAssertLessThanOrEqual(p50Ms, 50.0)
        XCTAssertLessThanOrEqual(p95Ms, 120.0)
    }

    // MARK: - Codable Round-Trip

    func testAllValueTypesCodableRoundTrip() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for tier in ObservationTier.allCases {
            XCTAssertEqual(try decoder.decode(ObservationTier.self, from: encoder.encode(tier)), tier)
        }
        for source in CaptureSource.allCases {
            XCTAssertEqual(try decoder.decode(CaptureSource.self, from: encoder.encode(source)), source)
        }
        for reason in LiveInvalidationReason.allCases {
            XCTAssertEqual(try decoder.decode(LiveInvalidationReason.self, from: encoder.encode(reason)), reason)
        }

        let freshness = ObservationFreshness(
            snapshotEpoch: 42,
            viewGeneration: 7,
            frameSequence: 901,
            lumaQuantizedHash: 0xdead_beef,
            capturedAtTicks: 1_000,
            invalidatedAtTicks: 1_500,
            invalidationReason: .windowGeometry,
            captureSource: .screenCaptureKit,
            targetPID: 1234,
            windowNumber: 55,
            windowFramePt: baseFrame,
            windowTitle: "Doc"
        )
        XCTAssertEqual(try decoder.decode(ObservationFreshness.self, from: encoder.encode(freshness)), freshness)

        let policy = LiveObservationPolicy(
            isEnabled: true,
            maxBatchSteps: 6,
            requireFreshPixelAnchor: true,
            stopOnModal: true,
            stopOnWindowGeometryChange: true,
            stopOnWindowMembershipChange: true,
            stopOnPidChange: true,
            titleOnlyChangeInvalidates: false,
            allowForegroundFallback: false,
            captureSource: .wgc,
            geometryTolerancePt: 2.5
        )
        XCTAssertEqual(try decoder.decode(LiveObservationPolicy.self, from: encoder.encode(policy)), policy)

        let context = makeCleanContext(modalDetected: true, pixelAnchorMatched: false, captureSource: .xdamage)
        XCTAssertEqual(try decoder.decode(LiveStepValidationContext.self, from: encoder.encode(context)), context)

        let results: [FreshnessValidationResult] = [.valid, .stale(.pixelAnchorMismatch)]
        for res in results {
            XCTAssertEqual(try decoder.decode(FreshnessValidationResult.self, from: encoder.encode(res)), res)
        }
    }
}
