import CoreGraphics
import Foundation
import os
import SkydiveCore
import SkydiveMotor
import SkydiveOrchestrator
import SkydivePerception
import Synchronization
import XCTest

private final class StubTypedDecisionBackend: TypedDecisionBackend, Sendable {
    let id: BackendID = .appleFoundationModels
    let isLocal: Bool
    private let responder: @Sendable (TypedDecisionRequest) throws -> TypedDecisionResult

    init(isLocal: Bool = true, responder: @escaping @Sendable (TypedDecisionRequest) throws -> TypedDecisionResult) {
        self.isLocal = isLocal
        self.responder = responder
    }

    func capabilities() async -> TypedDecisionCapabilities {
        TypedDecisionCapabilities(isLocalWeights: isLocal)
    }

    func decideTyped(_ request: TypedDecisionRequest, abortToken: AbortToken) async throws -> TypedDecisionResult {
        try abortToken.throwIfAborted()
        return try responder(request)
    }
}

final class StepSelectorAndBatchTests: XCTestCase {
    private func makeSnapshot(candidates: [CandidateElement], bundleID: String = "com.apple.TextEdit") -> ObservationSnapshot {
        ObservationSnapshot(
            epoch: 1,
            capturedAtContinuousTicks: 100,
            frontmostPID: 42,
            frontmostBundleID: bundleID,
            frontmostAppName: "App",
            windowID: 10,
            windowTitle: "Doc",
            candidates: candidates
        )
    }

    func testSelectorRedactsSecureValuesAndEnforcesThresholdsAndClosedIDs() async throws {
        let save = CandidateElement(
            id: "#e1", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.TextEdit", windowID: 10,
            role: "AXButton", title: "Save", screenRectPt: CGRect(x: 10, y: 10, width: 60, height: 24)
        )
        let secret = CandidateElement(
            id: "#e2", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.TextEdit", windowID: 10,
            role: "AXTextField", subrole: "AXSecureTextField", title: nil, valuePreview: "hunter2-secret",
            screenRectPt: CGRect(x: 10, y: 40, width: 120, height: 24)
        )
        let table = SelectorCandidateBuilder.buildTable(from: makeSnapshot(candidates: [save, secret]))
        XCTAssertFalse(table.stateSummary.contains("hunter2-secret"))
        XCTAssertTrue(table.stateSummary.contains("[secure field]"))
        XCTAssertFalse(table.stateSummary.contains("#e1"))

        let localSel = StepSelector(backend: StubTypedDecisionBackend(isLocal: true) { req in
            TypedDecisionResult(requestID: req.requestID, chosenOptionID: "opt-1", confidence: 0.90)
        })
        let localProv = await localSel.provenance()
        XCTAssertEqual(localProv.transmittedSummary, "0 bytes external")
        let selected = try await localSel.select(goal: "save", table: table, abortToken: .never)
        XCTAssertEqual(selected, .selected(optionID: "opt-1", action: table.options[0].action!, confidence: 0.90, reason: nil))

        let hostedSel = StepSelector(backend: StubTypedDecisionBackend(isLocal: false) { req in
            TypedDecisionResult(requestID: req.requestID, chosenOptionID: "opt-1", confidence: 0.50)
        }, confidenceThreshold: 0.75)
        let hostedProv = await hostedSel.provenance()
        XCTAssertEqual(hostedProv.transmittedSummary, "Text candidates only (no screenshot)")
        guard case .abstain(let lowReason) = try await hostedSel.select(goal: "save", table: table, abortToken: .never) else {
            return XCTFail("Expected abstain below threshold")
        }
        XCTAssertEqual(lowReason, "below_confidence_threshold")

        let unknownSel = StepSelector(backend: StubTypedDecisionBackend { req in
            TypedDecisionResult(requestID: req.requestID, chosenOptionID: "opt-999", confidence: 0.99)
        })
        guard case .abstain(let unkReason) = try await unknownSel.select(goal: "save", table: table, abortToken: .never) else {
            return XCTFail("Expected abstain on unknown option ID")
        }
        XCTAssertEqual(unkReason, "unknown_option_id")

        let reobsSel = StepSelector(backend: StubTypedDecisionBackend { req in
            TypedDecisionResult(requestID: req.requestID, chosenOptionID: SelectorCandidateBuilder.reobserveOptionID, confidence: 0.99)
        })
        guard case .reobserve = try await reobsSel.select(goal: "save", table: table, abortToken: .never) else {
            return XCTFail("Expected reobserve")
        }

        // Low-confidence reobserve and confidence > 1.0 fail closed to abstain.
        let lowReobsSel = StepSelector(backend: StubTypedDecisionBackend { req in
            TypedDecisionResult(requestID: req.requestID, chosenOptionID: SelectorCandidateBuilder.reobserveOptionID, confidence: 0.40)
        }, confidenceThreshold: 0.75)
        guard case .abstain = try await lowReobsSel.select(goal: "save", table: table, abortToken: .never) else {
            return XCTFail("Expected abstain on low-confidence reobserve")
        }
        let overOneSel = StepSelector(backend: StubTypedDecisionBackend { req in
            TypedDecisionResult(requestID: req.requestID, chosenOptionID: "opt-1", confidence: 1.5)
        })
        guard case .abstain(let invReason) = try await overOneSel.select(goal: "save", table: table, abortToken: .never) else {
            return XCTFail("Expected abstain on confidence > 1.0")
        }
        XCTAssertEqual(invReason, "invalid_confidence")

        // Non-secure valuePreview, candidate.role, manual option.description, and goal secrets are redacted before backend receives them.
        let secretToken = "sk-ant-1234567890abcdefghijkl"
        let leakedField = CandidateElement(
            id: "#e3", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.TextEdit", windowID: 10,
            role: "AXTextField \(secretToken)", title: "Notes", valuePreview: "token \(secretToken)",
            screenRectPt: CGRect(x: 10, y: 70, width: 120, height: 24)
        )
        let redactedTable = SelectorCandidateBuilder.buildTable(from: makeSnapshot(candidates: [leakedField]))
        XCTAssertFalse(redactedTable.stateSummary.contains(secretToken))
        XCTAssertFalse(redactedTable.options.contains { $0.description.contains(secretToken) })
        let manualTable = SelectorCandidateTable(
            snapshotEpoch: 1,
            options: [
                DecisionOption(id: "opt-1", description: "Manual \(secretToken)", action: ActionSpec(target: .candidateID("#e3"), kind: .click)),
                DecisionOption(id: SelectorCandidateBuilder.abstainOptionID, description: "Abstain", isAbstain: true)
            ],
            stateSummary: "manual state"
        )
        let seenState = OSAllocatedUnfairLock<String>(initialState: "")
        let redactSel = StepSelector(backend: StubTypedDecisionBackend { req in
            if case .choice(_, let instructions, let options)? = req.questions.first {
                let optText = options.map(\.description).joined(separator: "\n")
                seenState.withLock { $0 = req.state + "\n" + instructions + "\n" + optText }
            }
            return TypedDecisionResult(requestID: req.requestID, chosenOptionID: "opt-abstain", abstained: true)
        })
        _ = try await redactSel.select(goal: "Use \(secretToken)", table: redactedTable, abortToken: .never)
        XCTAssertFalse(seenState.withLock { $0 }.contains(secretToken))
        _ = try await redactSel.select(goal: "Use manual", table: manualTable, abortToken: .never)
        XCTAssertFalse(seenState.withLock { $0 }.contains(secretToken))

        // AbortToken firing concurrently with a non-cancel backend error throws ProviderError.cancelled.
        let abortSrc = AbortEpochSource()
        let abortTok = abortSrc.issueToken()
        let raceSel = StepSelector(backend: StubTypedDecisionBackend { _ in
            abortSrc.bumpEpoch()
            throw ProviderError.networkError("transient")
        })
        do {
            _ = try await raceSel.select(goal: "save", table: table, abortToken: abortTok)
            XCTFail("Expected ProviderError.cancelled")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    func testGuardedBatchHardCapQ5InterruptAndStopConditions() async throws {
        let benignBtn = CandidateElement(
            id: "#e1", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.TextEdit", windowID: 10,
            role: "AXButton", title: "Bold", screenRectPt: CGRect(x: 10, y: 10, width: 50, height: 24)
        )
        let sendBtn = CandidateElement(
            id: "#e2", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.mail", windowID: 10,
            role: "AXButton", title: "Send", screenRectPt: CGRect(x: 80, y: 10, width: 50, height: 24)
        )
        let baseFrame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let validCtx = LiveStepValidationContext(currentPID: 42, windowNumber: 10, windowFramePt: baseFrame, windowTitle: "Doc", modalDetected: false, pixelAnchorMatched: true, captureSource: .screenCaptureKit)

        // 1. Hard cap at 12 even when policy asks for 99.
        let t1 = ObservationFreshnessTracker()
        let v1 = await t1.recordCapturedView(snapshotEpoch: 1, captureSource: .screenCaptureKit, targetPID: 42, windowNumber: 10, windowFramePt: baseFrame, windowTitle: "Doc")
        let policy1 = LiveObservationPolicy(maxBatchSteps: 99)
        let exec1 = GuardedBatchExecutor(freshnessTracker: t1, policy: policy1)
        let count1 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let actions15 = (0..<15).map { _ in ActionSpec(target: .candidateID("#e1"), kind: .click) }
        let res1 = await exec1.execute(actions: actions15, viewGeneration: v1.viewGeneration, snapshot: makeSnapshot(candidates: [benignBtn]), abortToken: .never, sampleValidation: { validCtx }) { _, _ in
            count1.withLock { $0 += 1 }
        }
        XCTAssertEqual(res1.executedCount, 12)
        XCTAssertEqual(count1.withLock { $0 }, 12)
        XCTAssertEqual(res1.stopReason, .batchLimitReached(maxSteps: 12))

        // 2. E8: Q5 action in batch ALWAYS breaks before executing that step.
        let t2 = ObservationFreshnessTracker()
        let v2 = await t2.recordCapturedView(snapshotEpoch: 1, captureSource: .screenCaptureKit, targetPID: 42, windowNumber: 10, windowFramePt: baseFrame, windowTitle: "Compose")
        let exec2 = GuardedBatchExecutor(freshnessTracker: t2)
        let executedIndices = OSAllocatedUnfairLock<[Int]>(initialState: [])
        let q5Snap = makeSnapshot(candidates: [benignBtn, sendBtn], bundleID: "com.apple.mail")
        let res2 = await exec2.execute(
            actions: [
                ActionSpec(target: .candidateID("#e1"), kind: .click),
                ActionSpec(target: .candidateID("#e2"), kind: .click),
                ActionSpec(target: .candidateID("#e1"), kind: .click)
            ],
            viewGeneration: v2.viewGeneration, snapshot: q5Snap, abortToken: .never,
            sampleValidation: { validCtx }
        ) { idx, _ in executedIndices.withLock { $0.append(idx) } }
        XCTAssertEqual(executedIndices.withLock { $0 }, [0])
        XCTAssertEqual(res2.executedCount, 1)
        guard case .highConsequenceApprovalRequired(let stepIdx, _, let cls) = res2.stopReason else {
            return XCTFail("Expected highConsequenceApprovalRequired, got \(res2.stopReason)")
        }
        XCTAssertEqual(stepIdx, 1)
        XCTAssertEqual(cls.effectiveClass, .externalSend)

        // 3. P5: Modal, PID change, window change, geometry drift, pixel mismatch stop with 0 post-stop actions.
        let badContexts: [(LiveStepValidationContext, LiveInvalidationReason)] = [
            (LiveStepValidationContext(currentPID: 42, windowNumber: 10, windowFramePt: baseFrame, modalDetected: true, pixelAnchorMatched: true, captureSource: .screenCaptureKit), .modalDialog),
            (LiveStepValidationContext(currentPID: 99, windowNumber: 10, windowFramePt: baseFrame, modalDetected: false, pixelAnchorMatched: true, captureSource: .screenCaptureKit), .pidReuse),
            (LiveStepValidationContext(currentPID: 42, windowNumber: 77, windowFramePt: baseFrame, modalDetected: false, pixelAnchorMatched: true, captureSource: .screenCaptureKit), .windowMembership),
            (LiveStepValidationContext(currentPID: 42, windowNumber: 10, windowFramePt: CGRect(x: 50, y: 0, width: 800, height: 600), modalDetected: false, pixelAnchorMatched: true, captureSource: .screenCaptureKit), .windowGeometry),
            (LiveStepValidationContext(currentPID: 42, windowNumber: 10, windowFramePt: baseFrame, modalDetected: false, pixelAnchorMatched: false, captureSource: .screenCaptureKit), .pixelAnchorMismatch)
        ]
        for (badCtx, expectedReason) in badContexts {
            let tracker = ObservationFreshnessTracker()
            let view = await tracker.recordCapturedView(snapshotEpoch: 1, captureSource: .screenCaptureKit, targetPID: 42, windowNumber: 10, windowFramePt: baseFrame, windowTitle: "Doc")
            let exec = GuardedBatchExecutor(freshnessTracker: tracker)
            let calls = OSAllocatedUnfairLock<Int>(initialState: 0)
            let result = await exec.execute(
                actions: [ActionSpec(target: .candidateID("#e1"), kind: .click), ActionSpec(target: .candidateID("#e1"), kind: .click)],
                viewGeneration: view.viewGeneration, snapshot: makeSnapshot(candidates: [benignBtn]), abortToken: .never,
                sampleValidation: { badCtx }
            ) { _, _ in calls.withLock { $0 += 1 } }
            XCTAssertEqual(result.executedCount, 0)
            XCTAssertEqual(calls.withLock { $0 }, 0)
            XCTAssertEqual(result.stopReason, .stale(expectedReason))
        }

        // 4. Title-only change does NOT stop batch by default.
        let tTitle = ObservationFreshnessTracker()
        let vTitle = await tTitle.recordCapturedView(snapshotEpoch: 1, captureSource: .screenCaptureKit, targetPID: 42, windowNumber: 10, windowFramePt: baseFrame, windowTitle: "Old")
        let titleCtx = LiveStepValidationContext(currentPID: 42, windowNumber: 10, windowFramePt: baseFrame, windowTitle: "New", modalDetected: false, pixelAnchorMatched: true, captureSource: .screenCaptureKit)
        let titleRes = await GuardedBatchExecutor(freshnessTracker: tTitle).execute(
            actions: [ActionSpec(target: .candidateID("#e1"), kind: .click)],
            viewGeneration: vTitle.viewGeneration, snapshot: makeSnapshot(candidates: [benignBtn]), abortToken: .never,
            sampleValidation: { titleCtx }
        ) { _, _ in }
        XCTAssertEqual(titleRes.stopReason, .completed)
        XCTAssertEqual(titleRes.executedCount, 1)

        // 5. Abort stops batch immediately.
        let tAbort = ObservationFreshnessTracker()
        let vAbort = await tAbort.recordCapturedView(snapshotEpoch: 1, captureSource: .screenCaptureKit, targetPID: 42, windowNumber: 10, windowFramePt: baseFrame, windowTitle: "Doc")
        let abortRes = await GuardedBatchExecutor(freshnessTracker: tAbort).execute(
            actions: [ActionSpec(target: .candidateID("#e1"), kind: .click)],
            viewGeneration: vAbort.viewGeneration, snapshot: makeSnapshot(candidates: [benignBtn]), abortToken: .preAborted,
            sampleValidation: { validCtx }
        ) { _, _ in XCTFail("Must not dispatch when aborted") }
        XCTAssertEqual(abortRes.stopReason, .aborted)
        XCTAssertEqual(abortRes.executedCount, 0)
    }
}
