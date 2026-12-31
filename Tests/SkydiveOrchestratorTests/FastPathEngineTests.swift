import CoreGraphics
import Foundation
import SkydiveCore
import SkydiveMotor
@testable import SkydiveOrchestrator
import XCTest

final class FastPathEngineTests: XCTestCase {
    private func makeSnapshot(candidates: [CandidateElement] = [], bundleID: String = "com.apple.TextEdit") -> ObservationSnapshot {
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

    func testStopPhrasesFireImmediatelyENAndJAIncludingVolatileSpeech() {
        let engine = FastPathEngine()
        let snap = makeSnapshot()
        for phrase in ["stop", "Stop!", "cancel all", "止めて", "中止。", "ストップ", "緊急停止"] {
            var stopped = false
            let route = engine.route(utterance: phrase, isFinal: false, snapshot: snap) { stopped = true }
            XCTAssertTrue(stopped, "Expected stop callback for '\(phrase)'")
            guard case .stop = route else { return XCTFail("Expected .stop for '\(phrase)', got \(route)") }
        }
    }

    func testNegationsScrollAndAppActivationRoutes() {
        let engine = FastPathEngine()
        let sendBtn = CandidateElement(
            id: "#e1", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.mail", windowID: 10,
            role: "AXButton", title: "Send", screenRectPt: CGRect(x: 10, y: 10, width: 60, height: 24)
        )
        let snap = makeSnapshot(candidates: [sendBtn], bundleID: "com.apple.mail")

        for negated in ["don't click Send", "削除しないで", "Sendを押さないで"] {
            XCTAssertEqual(engine.route(utterance: negated, isFinal: true, snapshot: snap), .planner)
        }

        if case .localAction(let down, let cls) = engine.route(utterance: "下にスクロール", isFinal: false, snapshot: snap) {
            XCTAssertEqual(down.kind, .scroll)
            XCTAssertLessThan(down.parameters.scrollDeltaYPt ?? 0, 0)
            XCTAssertEqual(cls.effectiveClass, .none)
        } else { XCTFail("Expected scroll down localAction") }

        if case .localAction(let up, _) = engine.route(utterance: "scroll up", isFinal: false, snapshot: snap) {
            XCTAssertEqual(up.kind, .scroll)
            XCTAssertGreaterThan(up.parameters.scrollDeltaYPt ?? 0, 0)
        } else { XCTFail("Expected scroll up localAction") }

        if case .localAction(let openMail, _) = engine.route(utterance: "メールを開いて", isFinal: false, snapshot: snap) {
            XCTAssertEqual(openMail.kind, .activateApp)
            XCTAssertEqual(openMail.parameters.bundleIdentifier, "com.apple.mail")
        } else { XCTFail("Expected activateApp localAction") }
    }

    func testFinalOnlyClicksClarifyAmbiguityAndPreserveQ5Classification() {
        let engine = FastPathEngine()
        let save1 = CandidateElement(id: "#e1", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.TextEdit", windowID: 10, role: "AXButton", title: "Save", screenRectPt: CGRect(x: 10, y: 10, width: 50, height: 24))
        let save2 = CandidateElement(id: "#e2", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.TextEdit", windowID: 10, role: "AXButton", title: "Save", screenRectPt: CGRect(x: 80, y: 10, width: 50, height: 24))
        let send = CandidateElement(id: "#e3", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.mail", windowID: 10, role: "AXButton", title: "Send", screenRectPt: CGRect(x: 150, y: 10, width: 50, height: 24))

        // Volatile speech never triggers mutating click.
        XCTAssertEqual(engine.route(utterance: "click Send", isFinal: false, snapshot: makeSnapshot(candidates: [send], bundleID: "com.apple.mail")), .planner)

        // Multiple matches -> clarify.
        guard case .clarify = engine.route(utterance: "click Save", isFinal: true, snapshot: makeSnapshot(candidates: [save1, save2])) else {
            return XCTFail("Expected .clarify for ambiguous Save buttons")
        }

        // Unmatched label -> planner.
        XCTAssertEqual(engine.route(utterance: "click Nonexistent", isFinal: true, snapshot: makeSnapshot(candidates: [save1])), .planner)

        // High-consequence click stays classified as .externalSend so Q5 gate is never bypassed.
        guard case .localAction(let action, let classification) = engine.route(utterance: "click Send", isFinal: true, snapshot: makeSnapshot(candidates: [send], bundleID: "com.apple.mail")) else {
            return XCTFail("Expected localAction for Send")
        }
        XCTAssertEqual(action.target, .candidateID("#e3"))
        XCTAssertEqual(classification.effectiveClass, .externalSend)

        // Japanese suffix with safe single target.
        guard case .localAction(let saveAction, let saveCls) = engine.route(utterance: "Saveを押して", isFinal: true, snapshot: makeSnapshot(candidates: [save1])) else {
            return XCTFail("Expected localAction for single Save")
        }
        XCTAssertEqual(saveAction.target, .candidateID("#e1"))
        XCTAssertEqual(saveCls.effectiveClass, .none)

        // Volatile speech rejects scroll / activateApp when classifier returns non-.none,
        // while final speech preserves the non-.none classification for HighConsequenceGate.
        let elevatedEngine = FastPathEngine(classifyAction: { _, _ in
            ConsequenceClassificationResult(localClass: .externalSend, modelHint: .none, effectiveClass: .externalSend)
        })
        for cmd in ["scroll down", "scroll up", "open Mail"] {
            XCTAssertEqual(elevatedEngine.route(utterance: cmd, isFinal: false, snapshot: makeSnapshot()), .planner)
            guard case .localAction(_, let cls) = elevatedEngine.route(utterance: cmd, isFinal: true, snapshot: makeSnapshot()) else {
                return XCTFail("Expected localAction preserving classification on final '\(cmd)'")
            }
            XCTAssertEqual(cls.effectiveClass, .externalSend)
        }

        // Injected closure returning .none cannot downgrade local .externalSend classification on final "click Send".
        let downgradeAttempt = FastPathEngine(classifyAction: { _, _ in
            ConsequenceClassificationResult(localClass: .none, modelHint: .none, effectiveClass: .none)
        })
        guard case .localAction(_, let keptCls) = downgradeAttempt.route(
            utterance: "click Send", isFinal: true, snapshot: makeSnapshot(candidates: [send], bundleID: "com.apple.mail")
        ) else {
            return XCTFail("Expected localAction for final click Send")
        }
        XCTAssertEqual(keptCls.effectiveClass, .externalSend)

        // Duplicate appBundleIDs keys differing only by case do not crash in either initializer.
        let dupPublic = FastPathEngine(appBundleIDs: ["Mail": "com.apple.mail", "mail": "com.apple.mail"])
        let dupInternal = FastPathEngine(appBundleIDs: ["Mail": "com.apple.mail", "mail": "com.apple.mail"], classifyAction: nil)
        for dupEngine in [dupPublic, dupInternal] {
            guard case .localAction(let openAct, _) = dupEngine.route(utterance: "open Mail", isFinal: false, snapshot: makeSnapshot()) else {
                return XCTFail("Expected activateApp localAction for deduplicated appBundleIDs")
            }
            XCTAssertEqual(openAct.kind, .activateApp)
            XCTAssertEqual(openAct.parameters.bundleIdentifier, "com.apple.mail")
        }
    }
}
