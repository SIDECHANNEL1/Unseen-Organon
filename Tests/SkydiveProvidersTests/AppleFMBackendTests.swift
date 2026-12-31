import CoreGraphics
import Foundation
import FoundationModels
import SkydiveCore
@testable import SkydiveProviders
import XCTest
import os

final class AppleFMBackendTests: XCTestCase {
    func testProbeReadinessCapabilitiesAndZeroExternalProvenanceAcrossAvailabilityStates() async {
        let unavailableReasons: [ModelUnavailableReason] = [
            .modelNotReady,
            .appleIntelligenceNotEnabled,
            .deviceNotEligible,
            .runtimeMissingOrInvalid
        ]

        for reason in unavailableReasons {
            let seam = StubAvailabilityProvider(result: .failure(reason))
            let backend = AppleFMBackend(availabilityProvider: seam)
            let readiness = await backend.probeReadiness()
            XCTAssertEqual(readiness, .unavailable(reason))

            let caps = await backend.capabilities()
            XCTAssertNil(caps.contextWindowTokens)
            XCTAssertFalse(caps.allowsConcurrentTurns)
            XCTAssertEqual(caps.structuredOutput, .generable)
        }

        // Zero contextSize while available still normalises cleanly to nil.
        let zeroWindowBackend = AppleFMBackend(
            availabilityProvider: StubAvailabilityProvider(result: .success(0))
        )
        let zeroReady = await zeroWindowBackend.probeReadiness()
        let zeroCaps = await zeroWindowBackend.capabilities()
        XCTAssertEqual(zeroReady, .ready)
        XCTAssertNil(zeroCaps.contextWindowTokens)

        // Positive runtime contextSize (e.g. 4096) is surfaced verbatim alongside 0-bytes-external provenance.
        let readyBackend = AppleFMBackend(
            availabilityProvider: StubAvailabilityProvider(result: .success(4_096))
        )
        let readyCaps = await readyBackend.capabilities()
        XCTAssertEqual(readyCaps.contextWindowTokens, 4_096)
        XCTAssertFalse(readyCaps.allowsConcurrentTurns)
        XCTAssertEqual(readyCaps.tokenCounter, .exactRuntime)

        let provenance = await readyBackend.provenance(activeCustomRuleCount: 2, imageAttached: true)
        XCTAssertEqual(provenance.brainLabel, "Apple FM -> This Mac")
        XCTAssertEqual(provenance.payerLabel, "Local Hardware")
        XCTAssertFalse(provenance.transmitsExternally)
        XCTAssertEqual(provenance.formattedSentSummary, "0 bytes external")
    }

    func testGenerableProjectionDecodesGeneratedContentIntoCoreStepDecision() throws {
        // Exercises real FoundationModels @Generable macro synthesis & GeneratedContent decoding offline.
        let actJSON = """
        {
          "mode": "act",
          "replyText": "Step 1 をクリックします。",
          "annotations": null,
          "action": {
            "targetCandidateID": "#e1",
            "roiCropID": null,
            "roiNormalizedX": null,
            "roiNormalizedY": null,
            "kind": "click",
            "parameters": {
              "text": null,
              "keyCombo": null,
              "scrollDeltaXPt": null,
              "scrollDeltaYPt": null,
              "dragToCandidateID": null,
              "dragToNormalizedX": null,
              "dragToNormalizedY": null,
              "bundleIdentifier": null
            },
            "modelConsequenceHint": "none",
            "expectedDelta": "Button Step 1 activated"
          }
        }
        """

        let generatedAct = try GeneratedContent(json: actJSON)
        let projectedAct = try FMStepDecisionProjection(generatedAct)
        let coreAct = try projectedAct.toCoreStepDecision()

        XCTAssertEqual(coreAct.mode, .act)
        XCTAssertEqual(coreAct.replyText, "Step 1 をクリックします。")
        let action = try XCTUnwrap(coreAct.action)
        XCTAssertEqual(action.target, .candidateID("#e1"))
        XCTAssertEqual(action.kind, .click)
        XCTAssertEqual(action.modelConsequenceHint, ConsequenceClass.none)
        XCTAssertEqual(action.expectedDelta, "Button Step 1 activated")

        // mode == "act" without action is rejected fail-closed.
        let invalidAct = FMStepDecisionProjection(
            mode: "act",
            replyText: "Missing action",
            annotations: nil,
            action: nil
        )
        XCTAssertThrowsError(try invalidAct.toCoreStepDecision()) { error in
            guard case ProviderError.invalidStructuredOutput = error else {
                return XCTFail("Expected ProviderError.invalidStructuredOutput, got \(error)")
            }
        }
    }

    func testSingleFlightSerializationAnd250msInterTurnFloorWithInjectedClock() async throws {
        let clock = FakeMonotonicClock(initialNanoseconds: 1_000_000_000)
        let driver = MockAppleFMDriver(clock: clock, perTurnAdvanceNs: 80_000_000)
        let backend = AppleFMBackend(
            driver: driver,
            interTurnFloorNanoseconds: 250_000_000,
            monotonicNowNs: { clock.nowNs() },
            sleepNs: { ns in clock.sleepAndAdvance(ns) }
        )

        let req1 = makeSampleFMRequest(utterance: "Step 1 をクリック")
        let req2 = makeSampleFMRequest(utterance: "Step 2 をクリック")

        // Launch two turns concurrently; actor must serialize them (maxConcurrency == 1)
        // and enforce the 250 ms inter-turn floor between Turn 1 completion and Turn 2 start.
        async let events1Task = runAndCollectFMTurn(backend: backend, request: req1)
        async let events2Task = runAndCollectFMTurn(backend: backend, request: req2)

        let (events1, events2) = try await (events1Task, events2Task)

        XCTAssertEqual(driver.maxObservedConcurrency, 1)
        XCTAssertEqual(driver.completedTurnCount, 2)
        XCTAssertEqual(clock.recordedSleepsNs, [250_000_000])

        XCTAssertEqual(
            events1,
            [
                .replyPreviewDelta("Step 1 "),
                .replyPreviewDelta("をクリックします。"),
                .completed(
                    StepDecision(
                        mode: .act,
                        replyText: "Step 1 をクリックします。",
                        action: ActionSpec(target: .candidateID("#e1"), kind: .click)
                    ),
                    promptTokens: 310
                )
            ]
        )
        XCTAssertEqual(events2.count, 3)

        // Advance clock by 300 ms (>= 250 ms floor): Turn 3 must require 0 ns additional sleep.
        clock.advance(by: 300_000_000)
        let req3 = makeSampleFMRequest(utterance: "完了")
        _ = try await runAndCollectFMTurn(backend: backend, request: req3)
        XCTAssertEqual(clock.recordedSleepsNs, [250_000_000])
    }

    func testMidStreamAbortCancelsActiveTurnWithoutEmittingCompletedDecision() async {
        let clock = FakeMonotonicClock(initialNanoseconds: 5_000_000_000)
        let driver = MockAppleFMDriver(clock: clock, perTurnAdvanceNs: 10_000_000, holdAfterFirstPreview: true)
        let backend = AppleFMBackend(
            driver: driver,
            monotonicNowNs: { clock.nowNs() },
            sleepNs: { ns in clock.sleepAndAdvance(ns) }
        )

        let epochSource = AbortEpochSource()
        let token = epochSource.issueToken()
        let stream = backend.decide(request: makeSampleFMRequest(utterance: "中断テスト"), abortToken: token)

        var receivedPreviews: [String] = []
        var receivedCompleted = false

        do {
            for try await event in stream {
                switch event {
                case .replyPreviewDelta(let text):
                    receivedPreviews.append(text)
                    epochSource.bumpEpoch()
                case .completed:
                    receivedCompleted = true
                }
            }
            XCTFail("Expected aborted stream to throw ProviderError.cancelled")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .cancelled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(receivedPreviews, ["Step 1 "])
        XCTAssertFalse(receivedCompleted)
    }
}

private func makeSampleFMRequest(utterance: String) -> DecisionRequest {
    DecisionRequest(
        snapshotEpoch: 1,
        payload: PromptPayload(
            systemContract: PromptRenderer.defaultSystemContract,
            userUtterance: utterance,
            candidates: [
                CandidateElement(
                    id: "#e1",
                    snapshotEpoch: 1,
                    pid: 99,
                    windowID: 1,
                    role: "AXButton",
                    title: "Step 1",
                    screenRectPt: CGRect(x: 10, y: 20, width: 80, height: 24)
                )
            ]
        )
    )
}

private func runAndCollectFMTurn(
    backend: AppleFMBackend,
    request: DecisionRequest,
    abortToken: AbortToken = .never
) async throws -> [DecisionStreamEvent] {
    var collected: [DecisionStreamEvent] = []
    for try await item in backend.decide(request: request, abortToken: abortToken) {
        collected.append(item)
    }
    return collected
}

// MARK: - Offline Apple FM Test Doubles

private struct StubAvailabilityProvider: AvailabilityProviding {
    let result: Result<Int?, ModelUnavailableReason>

    func currentAppleFMAvailability() -> Result<Int?, ModelUnavailableReason> {
        result
    }
}

private final class FakeMonotonicClock: Sendable {
    private struct State: Sendable {
        var now: UInt64
        var sleeps: [UInt64] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(initialNanoseconds: UInt64) {
        self.state = OSAllocatedUnfairLock(initialState: State(now: initialNanoseconds))
    }

    var recordedSleepsNs: [UInt64] {
        state.withLock { $0.sleeps }
    }

    func nowNs() -> UInt64 {
        state.withLock { $0.now }
    }

    func advance(by deltaNs: UInt64) {
        state.withLock { $0.now += deltaNs }
    }

    func sleepAndAdvance(_ durationNs: UInt64) {
        state.withLock { s in
            s.sleeps.append(durationNs)
            s.now += durationNs
        }
    }
}

private final class MockAppleFMDriver: AppleFMRuntimeDriving, Sendable {
    private struct Metrics: Sendable {
        var activeStreams = 0
        var maxConcurrency = 0
        var completedTurns = 0
    }

    private let clock: FakeMonotonicClock
    private let perTurnAdvanceNs: UInt64
    private let holdAfterFirstPreview: Bool
    private let metrics = OSAllocatedUnfairLock(initialState: Metrics())

    init(
        clock: FakeMonotonicClock,
        perTurnAdvanceNs: UInt64,
        holdAfterFirstPreview: Bool = false
    ) {
        self.clock = clock
        self.perTurnAdvanceNs = perTurnAdvanceNs
        self.holdAfterFirstPreview = holdAfterFirstPreview
    }

    var maxObservedConcurrency: Int {
        metrics.withLock { $0.maxConcurrency }
    }

    var completedTurnCount: Int {
        metrics.withLock { $0.completedTurns }
    }

    func currentAvailability() -> Result<Int?, ModelUnavailableReason> {
        .success(4_096)
    }

    func supportsVision() -> Bool {
        true
    }

    func countRuntimeTokens(
        systemInstructions: String,
        dynamicPromptText: String,
        roiImagePNG: Data?
    ) async throws -> Int {
        310
    }

    func streamTurn(
        systemInstructions: String,
        dynamicPromptText: String,
        roiImagePNG: Data?,
        maxResponseTokens: Int
    ) -> AsyncThrowingStream<AppleFMDriverEvent, Error> {
        let clockRef = self.clock
        let advanceNs = self.perTurnAdvanceNs
        let shouldHold = self.holdAfterFirstPreview
        let metricsRef = self.metrics

        return AsyncThrowingStream { continuation in
            let task = Task {
                metricsRef.withLock { m in
                    m.activeStreams += 1
                    m.maxConcurrency = max(m.maxConcurrency, m.activeStreams)
                }
                defer {
                    metricsRef.withLock { m in
                        m.activeStreams -= 1
                    }
                }

                continuation.yield(.partialReplyText("Step 1 "))
                await Task.yield()

                if shouldHold {
                    do {
                        try await Task.sleep(for: .seconds(10))
                    } catch {
                        continuation.finish(throwing: ProviderError.cancelled)
                        return
                    }
                }

                if Task.isCancelled {
                    continuation.finish(throwing: ProviderError.cancelled)
                    return
                }

                clockRef.advance(by: advanceNs)
                continuation.yield(.partialReplyText("Step 1 をクリックします。"))

                let decision = StepDecision(
                    mode: .act,
                    replyText: "Step 1 をクリックします。",
                    action: ActionSpec(target: .candidateID("#e1"), kind: .click)
                )
                metricsRef.withLock { $0.completedTurns += 1 }
                continuation.yield(.completed(decision, inputTokens: 310))
                continuation.finish()
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}
