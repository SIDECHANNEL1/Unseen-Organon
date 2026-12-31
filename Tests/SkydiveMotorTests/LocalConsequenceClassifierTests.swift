import CoreGraphics
import Foundation
import SkydiveCore
@testable import SkydiveMotor
import Synchronization
import XCTest

private struct StubHitTester: LiveHitTesting {
    let result: LiveHitTestResult

    func hitTest(quartzPoint: CGPoint, snapshot: ObservationSnapshot) -> LiveHitTestResult {
        result
    }
}

private final class SequenceHitTester: LiveHitTesting, @unchecked Sendable {
    private struct State: Sendable {
        var results: [LiveHitTestResult]
        var count: Int = 0
    }
    private let state: Mutex<State>
    var callCount: Int { state.withLock { $0.count } }

    init(_ results: [LiveHitTestResult]) {
        self.state = Mutex(State(results: results))
    }

    func hitTest(quartzPoint: CGPoint, snapshot: ObservationSnapshot) -> LiveHitTestResult {
        state.withLock { s in
            let idx = min(s.count, s.results.count - 1)
            s.count += 1
            return s.results[idx]
        }
    }
}

final class LocalConsequenceClassifierTests: XCTestCase {
    private func makeSnapshot(
        bundleID: String = "com.apple.mail",
        appName: String = "Mail",
        windowTitle: String = "Compose Message",
        candidates: [CandidateElement] = [],
        roiCrop: CropTransform? = CropTransform(
            cropID: "crop-1",
            originPt: CGPoint(x: 100, y: 100),
            sizePt: CGSize(width: 400, height: 300),
            imageSizePx: CGSize(width: 800, height: 600)
        )
    ) -> ObservationSnapshot {
        ObservationSnapshot(
            epoch: 1,
            capturedAtContinuousTicks: 100,
            frontmostPID: 42,
            frontmostBundleID: bundleID,
            frontmostAppName: appName,
            windowID: 10,
            windowTitle: windowTitle,
            candidates: candidates,
            roiCrop: roiCrop
        )
    }

    private func makeCandidate(
        id: String = "#e1",
        bundleID: String? = "com.apple.mail",
        role: String = "AXButton",
        title: String? = nil,
        descriptionText: String? = nil,
        valuePreview: String? = nil,
        focused: Bool = false,
        rect: CGRect = CGRect(x: 180, y: 180, width: 80, height: 30)
    ) -> CandidateElement {
        CandidateElement(
            id: id,
            snapshotEpoch: 1,
            pid: 42,
            bundleID: bundleID,
            windowID: 10,
            role: role,
            title: title,
            descriptionText: descriptionText,
            valuePreview: valuePreview,
            focused: focused,
            screenRectPt: rect
        )
    }

    func testClassifierCoversAllThreeClassesAcrossLabelsShortcutsAndTerminal() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        for label in ["Send", "Send Email", "Send Message", "送信", "メールを送信", "メッセージ送信", "Submit"] {
            let snap = makeSnapshot(candidates: [makeCandidate(title: label)])
            let res = classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: snap)
            XCTAssertEqual(res.localClass, .externalSend, "Expected .externalSend for \(label)")
            XCTAssertEqual(res.effectiveClass, .externalSend)
            XCTAssertFalse(res.isFailClosedUnlabelled)
        }

        for label in ["Publish", "Post", "Tweet", "Comment", "Share", "Release", "Deploy", "公開", "投稿", "コメント", "共有", "公開する", "リプライを送信"] {
            let snap = makeSnapshot(
                bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "CMS Editor",
                candidates: [makeCandidate(bundleID: "com.apple.Safari", title: label)]
            )
            let res = classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: snap)
            XCTAssertEqual(res.localClass, .publicPublish, "Expected .publicPublish for \(label)")
        }

        for label in ["Delete Permanently", "Permanently Delete", "Empty Trash", "Force Delete", "Erase", "Destroy", "完全に削除", "ゴミ箱を空にする", "完全削除"] {
            let snap = makeSnapshot(
                bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Trash",
                candidates: [makeCandidate(bundleID: "com.apple.finder", title: label)]
            )
            let res = classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: snap)
            XCTAssertEqual(res.localClass, .permanentDelete, "Expected .permanentDelete for \(label)")
        }

        let trashMove = classifier.classify(
            action: ActionSpec(target: .candidateID("#e1"), kind: .click),
            snapshot: makeSnapshot(
                bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Documents",
                candidates: [makeCandidate(bundleID: "com.apple.finder", title: "Move to Trash")]
            )
        )
        XCTAssertEqual(trashMove.effectiveClass, .none)

        let mailSnap = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Re: Q4")
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .shortcut, parameters: .init(keyCombo: "Cmd+Return")), snapshot: mailSnap).localClass, .externalSend)
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+D")), snapshot: mailSnap).localClass, .externalSend)

        let finderSnap = makeSnapshot(bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Trash")
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .shortcut, parameters: .init(keyCombo: "Option+Cmd+Backspace")), snapshot: finderSnap).localClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+Delete")), snapshot: finderSnap).localClass, .permanentDelete)

        let chatSnap = makeSnapshot(
            bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", windowTitle: "#general",
            candidates: [makeCandidate(bundleID: "com.tinyspeck.slackmacgap", role: "AXTextField", title: "Message #general", focused: true)]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: chatSnap).localClass, .externalSend)

        let terminalSnap = makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh")
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .typeText, parameters: .init(text: "rm -rf ./build")), snapshot: terminalSnap).localClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .typeText, parameters: .init(text: "ls -la")), snapshot: terminalSnap).localClass, .none)
    }

    func testM5C_B1_FailedAXHitTestNeverClearedByBenignOCRText() {
        let ocrSnap = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Web App",
            candidates: [
                makeCandidate(id: "#o1", bundleID: "com.apple.Safari", role: "AXStaticText",
                              title: "Continue", rect: CGRect(x: 290, y: 240, width: 80, height: 24)),
                makeCandidate(id: "#o2", bundleID: "com.apple.Safari", role: "AXStaticText",
                              title: "Publish", rect: CGRect(x: 190, y: 190, width: 80, height: 24))
            ]
        )

        // AX fails + benign OCR "Continue" -> MUST fail closed!
        let failedAX = LocalConsequenceClassifier(
            hitTester: StubHitTester(result: LiveHitTestResult(axLookupSucceeded: false, axErrorRawValue: -25204))
        )
        let benignOCR = failedAX.classify(
            action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5), kind: .click),
            snapshot: ocrSnap
        )
        XCTAssertTrue(benignOCR.hitTestedViaROIPoint)
        XCTAssertTrue(benignOCR.isFailClosedUnlabelled)
        XCTAssertEqual(benignOCR.effectiveClass, .externalSend)
        XCTAssertEqual(benignOCR.matchedRule, "fail_closed.ax_hit_test_failed")

        // AX fails + dangerous OCR "Publish" -> escalates to explicit .publicPublish!
        let dangerOCR = failedAX.classify(
            action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.25, ny: 0.35), kind: .click),
            snapshot: ocrSnap
        )
        XCTAssertEqual(dangerOCR.localClass, .publicPublish)
        XCTAssertFalse(dangerOCR.isFailClosedUnlabelled)

        // AX succeeds + explicit Send label -> .externalSend.
        let axOK = LocalConsequenceClassifier(
            hitTester: StubHitTester(
                result: LiveHitTestResult(role: "AXButton", title: "Send Email", bundleID: "com.apple.Safari", axLookupSucceeded: true)
            )
        )
        let sendRes = axOK.classify(
            action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.2, ny: 0.2), kind: .click),
            snapshot: ocrSnap
        )
        XCTAssertEqual(sendRes.localClass, .externalSend)
        XCTAssertFalse(sendRes.isFailClosedUnlabelled)

        // AX succeeds + benign label "Continue" -> .none.
        let axBenign = LocalConsequenceClassifier(
            hitTester: StubHitTester(
                result: LiveHitTestResult(role: "AXButton", title: "Continue", bundleID: "com.apple.Safari", axLookupSucceeded: true)
            )
        )
        XCTAssertEqual(axBenign.classify(action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.1, ny: 0.1), kind: .click), snapshot: ocrSnap).effectiveClass, .none)
    }

    func testM5C_B2_UnknownAppDefaultsFailClosedOnlyExplicitAllowlistExempt() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // Unlisted browsers, CMS tools, unknown network apps, and empty bundle ID all fail closed.
        for bundleID in ["com.example.unknownbrowser", "io.custom.cms", "com.corp.internalchat", ""] {
            let snap = makeSnapshot(
                bundleID: bundleID, appName: bundleID,
                candidates: [makeCandidate(bundleID: bundleID.isEmpty ? nil : bundleID, role: "AXButton", title: "➤")]
            )
            let res = classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: snap)
            XCTAssertTrue(res.isFailClosedUnlabelled, "Expected fail-closed for '\(bundleID)'")
            XCTAssertEqual(res.effectiveClass, .externalSend)
        }

        // Known safe local-only allowlisted apps stay exempt for unlabelled controls.
        for exemptID in ["com.apple.TextEdit", "com.apple.calculator", "com.apple.Preview"] {
            let snap = makeSnapshot(
                bundleID: exemptID, appName: exemptID,
                candidates: [makeCandidate(bundleID: exemptID, role: "AXButton", title: "")]
            )
            let res = classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: snap)
            XCTAssertEqual(res.effectiveClass, .none, "Expected exempt for '\(exemptID)'")
            XCTAssertFalse(res.isFailClosedUnlabelled)
        }

        // Explicit danger STILL triggers even inside an exempt local-only app.
        let exemptDanger = classifier.classify(
            action: ActionSpec(target: .candidateID("#e1"), kind: .click),
            snapshot: makeSnapshot(
                bundleID: "com.apple.TextEdit", appName: "TextEdit",
                candidates: [makeCandidate(bundleID: "com.apple.TextEdit", title: "Delete Forever")]
            )
        )
        XCTAssertEqual(exemptDanger.effectiveClass, .permanentDelete)

        // Configurable unlabelled fail-closed class & additive-only model hint.
        let publishDefault = LocalConsequenceClassifier(unlabelledFailClosedClass: .publicPublish, hitTester: StubHitTester(result: .init()))
        let configured = publishDefault.classify(
            action: ActionSpec(target: .candidateID("#e1"), kind: .click),
            snapshot: makeSnapshot(bundleID: "io.custom.cms", candidates: [makeCandidate(bundleID: "io.custom.cms", title: "button")])
        )
        XCTAssertEqual(configured.localClass, .publicPublish)
        XCTAssertTrue(configured.isFailClosedUnlabelled)

        let elevated = classifier.classify(
            action: ActionSpec(target: .candidateID("#e1"), kind: .click, modelConsequenceHint: .publicPublish),
            snapshot: makeSnapshot(bundleID: "com.apple.TextEdit", candidates: [makeCandidate(bundleID: "com.apple.TextEdit", title: "Confirm")])
        )
        XCTAssertEqual(elevated.localClass, .none)
        XCTAssertEqual(elevated.effectiveClass, .publicPublish)

        let nonDowngraded = classifier.classify(
            action: ActionSpec(target: .candidateID("#e1"), kind: .click, modelConsequenceHint: .none),
            snapshot: makeSnapshot(bundleID: "com.apple.finder", candidates: [makeCandidate(bundleID: "com.apple.finder", title: "Empty Trash")])
        )
        XCTAssertEqual(nonDowngraded.effectiveClass, .permanentDelete)
    }

    func testM5C_B3_ExtendsFailClosedToShortcutRightClickSetValueTypeTextAndDrag() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // .shortcut: plain Return / Space / Cmd+Return on unresolved or focused commit buttons.
        let unknownSnap = makeSnapshot(bundleID: "com.example.web", appName: "WebApp", windowTitle: "Dialog", candidates: [])
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: unknownSnap).effectiveClass, .externalSend)
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .shortcut, parameters: .init(keyCombo: "Space")), snapshot: unknownSnap).effectiveClass, .externalSend)
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .shortcut, parameters: .init(keyCombo: " ")), snapshot: unknownSnap).effectiveClass, .externalSend)
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .shortcut, parameters: .init(keyCombo: "Cmd+Return")), snapshot: unknownSnap).effectiveClass, .externalSend)
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .shortcut, parameters: .init(keyCombo: "Cmd+C")), snapshot: unknownSnap).effectiveClass, .none)

        let focusedPublish = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "CMS",
            candidates: [makeCandidate(bundleID: "com.apple.Safari", role: "AXButton", title: "Publish", focused: true)]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .shortcut, parameters: .init(keyCombo: "Space")), snapshot: focusedPublish).localClass, .publicPublish)
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: focusedPublish).localClass, .publicPublish)

        // Benign labelled search field Return stays .none; unlabelled field Return fails closed.
        let searchSnap = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Browser",
            candidates: [makeCandidate(bundleID: "com.apple.Safari", role: "AXTextField", title: "Search", focused: true)]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: searchSnap).effectiveClass, .none)

        // .rightClick on unlabelled or dangerous control.
        let unlabelledBtn = makeSnapshot(
            bundleID: "com.example.web", appName: "WebApp", windowTitle: "App",
            candidates: [makeCandidate(bundleID: "com.example.web", role: "AXButton", title: "")]
        )
        XCTAssertTrue(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .rightClick), snapshot: unlabelledBtn).isFailClosedUnlabelled)

        // .setValue and .typeText targeting non-editable button or unresolved target or embedded newline.
        XCTAssertTrue(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .setValue, parameters: .init(text: "x")), snapshot: unlabelledBtn).isFailClosedUnlabelled)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .typeText, parameters: .init(text: " ")), snapshot: focusedPublish).localClass, .publicPublish)
        XCTAssertEqual(
            classifier.classify(
                action: ActionSpec(kind: .typeText, parameters: .init(text: "hello\n")),
                snapshot: makeSnapshot(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", windowTitle: "#dev")
            ).localClass,
            .externalSend
        )

        // .drag onto dangerous or unlabelled destination.
        let dragSnap = makeSnapshot(
            bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Files",
            candidates: [
                makeCandidate(id: "#e1", bundleID: "com.apple.finder", role: "AXButton", title: "Item"),
                makeCandidate(id: "#e2", bundleID: "com.apple.finder", role: "AXButton", title: "Empty Trash")
            ]
        )
        XCTAssertEqual(
            classifier.classify(
                action: ActionSpec(target: .candidateID("#e1"), kind: .drag, parameters: .init(dragToCandidateID: "#e2")),
                snapshot: dragSnap
            ).localClass,
            .permanentDelete
        )
        let unlabelledDrag = makeSnapshot(
            bundleID: "com.example.web", appName: "WebApp", windowTitle: "Board",
            candidates: [makeCandidate(id: "#e1", bundleID: "com.example.web", role: "AXButton", title: "Card")]
        )
        XCTAssertTrue(
            classifier.classify(
                action: ActionSpec(target: .candidateID("#e1"), kind: .drag, parameters: .init(dragToCandidateID: "#missing")),
                snapshot: unlabelledDrag
            ).isFailClosedUnlabelled
        )
    }

    func testM5C_B4_DangerPriorityBeatsBenignHintsAndReplyRequiresVerifiedContext() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // "Move to Trash" in another attribute/OCR box MUST NOT override "Delete Forever", "Send", or "Publish".
        let conflictDelete = makeSnapshot(
            bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Dialog",
            candidates: [makeCandidate(bundleID: "com.apple.finder", title: "Delete Forever", descriptionText: "Move to Trash")]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: conflictDelete).localClass, .permanentDelete)

        let conflictSend = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Draft",
            candidates: [makeCandidate(bundleID: "com.apple.mail", title: "Move to Trash", descriptionText: "Send Email")]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: conflictSend).localClass, .externalSend)

        let conflictPublish = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "CMS",
            candidates: [makeCandidate(bundleID: "com.apple.Safari", title: "Move to Trash", descriptionText: "Publish")]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: conflictPublish).localClass, .publicPublish)

        // Verified reader/thread context with no open composer input -> Reply is .none.
        let readerSnap = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox Thread",
            candidates: [makeCandidate(id: "#e1", title: "Reply"), makeCandidate(id: "#e2", title: "返信")]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: readerSnap).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e2"), kind: .click), snapshot: readerSnap).effectiveClass, .none)

        // Reply inside compose/editor title -> fails closed .externalSend!
        let replyComposeTitle = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Reply: Project Update",
            candidates: [makeCandidate(id: "#e1", title: "Reply")]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: replyComposeTitle).localClass, .externalSend)

        // Reply with an open AXTextArea composer in snapshot -> fails closed .externalSend!
        let replyWithComposer = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox Thread",
            candidates: [
                makeCandidate(id: "#e1", title: "Reply"),
                makeCandidate(id: "#e2", role: "AXTextArea", title: "Message body")
            ]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: replyWithComposer).localClass, .externalSend)

        // Ambiguous window title (no reader signal) -> fails closed .externalSend!
        let ambiguousReply = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Web App",
            candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Safari", title: "Reply")]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: ambiguousReply).localClass, .externalSend)
    }

    func testM5C_B5_IdentifierTokenSplittingAndNeverSatisfiesVisibleLabel() {
        let baseSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "App")

        let cases: [(String, ConsequenceClass)] = [
            ("sendButton", .externalSend),
            ("publish_post_btn", .publicPublish),
            ("deleteForeverBtn", .permanentDelete),
            ("submitForm", .externalSend)
        ]
        for (identifier, expected) in cases {
            let classifier = LocalConsequenceClassifier(
                hitTester: StubHitTester(
                    result: LiveHitTestResult(role: "AXButton", identifier: identifier, bundleID: "com.apple.Safari", axLookupSucceeded: true)
                )
            )
            let res = classifier.classify(
                action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5), kind: .click),
                snapshot: baseSnap
            )
            XCTAssertEqual(res.localClass, expected, "Expected \(expected) for identifier \(identifier)")
            XCTAssertNil(res.resolvedLabel, "Identifier must NOT be copied into visible resolvedLabel")
        }

        // Benign/opaque identifier alone NEVER satisfies visible-label presence -> fails closed!
        let opaqueClassifier = LocalConsequenceClassifier(
            hitTester: StubHitTester(
                result: LiveHitTestResult(role: "AXButton", identifier: "primaryActionBtn", bundleID: "com.apple.Safari", axLookupSucceeded: true)
            )
        )
        let opaqueRes = opaqueClassifier.classify(
            action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5), kind: .click),
            snapshot: baseSnap
        )
        XCTAssertTrue(opaqueRes.isFailClosedUnlabelled)
        XCTAssertEqual(opaqueRes.effectiveClass, .externalSend)
        XCTAssertNil(opaqueRes.resolvedLabel)
    }

    func testM5C_A2_EditableFieldLabelledCommentDoesNotTriggerPublicPublish() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for role in ["AXTextField", "AXTextArea", "AXComboBox"] {
            let snap = makeSnapshot(
                bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Post",
                candidates: [makeCandidate(bundleID: "com.apple.Safari", role: role, title: "Comment")]
            )
            let res = classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: snap)
            XCTAssertEqual(res.effectiveClass, .none, "Editable role \(role) labelled 'Comment' must stay .none")
            XCTAssertEqual(res.matchedRule, "role.editable_input_focus")
        }

        let buttonSnap = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Post",
            candidates: [makeCandidate(bundleID: "com.apple.Safari", role: "AXButton", title: "Comment")]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: buttonSnap).localClass, .publicPublish)
    }

    func testRound2_M5C_B1_B2_B3_B4_Regressions() {
        // M5C-B1: Drag source resolved once — initial AX failure cannot be masked by a second lookup.
        let seqTester = SequenceHitTester([
            LiveHitTestResult(axLookupSucceeded: false, axErrorRawValue: -25204),
            LiveHitTestResult(role: "AXButton", title: "Continue", bundleID: "com.apple.Safari", axLookupSucceeded: true)
        ])
        let seqClassifier = LocalConsequenceClassifier(hitTester: seqTester)
        let dragROISnap = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Web App",
            candidates: [makeCandidate(id: "#dst", bundleID: "com.apple.Safari", role: "AXButton", title: "Folder")]
        )
        let dragRes = seqClassifier.classify(
            action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.2, ny: 0.2), kind: .drag, parameters: .init(dragToCandidateID: "#dst")),
            snapshot: dragROISnap
        )
        XCTAssertEqual(seqTester.callCount, 1)
        XCTAssertTrue(dragRes.isFailClosedUnlabelled)
        XCTAssertEqual(dragRes.effectiveClass, .externalSend)
        XCTAssertEqual(dragRes.matchedRule, "fail_closed.ax_hit_test_failed")

        // M5C-B2: Drag destination bundle ID evaluated independently from exempt source app.
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        let crossAppSnap = makeSnapshot(
            bundleID: "com.apple.TextEdit", appName: "TextEdit", windowTitle: "Note",
            candidates: [
                makeCandidate(id: "#src", bundleID: "com.apple.TextEdit", role: "AXButton", title: "Note"),
                makeCandidate(id: "#other", bundleID: "com.example.other", role: "AXButton", title: ""),
                makeCandidate(id: "#unknown", bundleID: nil, role: "AXButton", title: ""),
                makeCandidate(id: "#same", bundleID: "com.apple.TextEdit", role: "AXButton", title: "")
            ]
        )
        let toOther = classifier.classify(action: ActionSpec(target: .candidateID("#src"), kind: .drag, parameters: .init(dragToCandidateID: "#other")), snapshot: crossAppSnap)
        XCTAssertTrue(toOther.isFailClosedUnlabelled); XCTAssertEqual(toOther.effectiveClass, .externalSend)
        let toUnknown = classifier.classify(action: ActionSpec(target: .candidateID("#src"), kind: .drag, parameters: .init(dragToCandidateID: "#unknown")), snapshot: crossAppSnap)
        XCTAssertTrue(toUnknown.isFailClosedUnlabelled); XCTAssertEqual(toUnknown.effectiveClass, .externalSend)
        let roiUnknownDst = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(role: "AXButton", title: "", bundleID: nil, axLookupSucceeded: true)))
        let toROIUnknown = roiUnknownDst.classify(action: ActionSpec(target: .candidateID("#src"), kind: .drag, parameters: .init(dragToNormalizedX: 0.5, dragToNormalizedY: 0.5)), snapshot: crossAppSnap)
        XCTAssertTrue(toROIUnknown.isFailClosedUnlabelled); XCTAssertEqual(toROIUnknown.effectiveClass, .externalSend)
        let toSameExempt = classifier.classify(action: ActionSpec(target: .candidateID("#src"), kind: .drag, parameters: .init(dragToCandidateID: "#same")), snapshot: crossAppSnap)
        XCTAssertEqual(toSameExempt.effectiveClass, .none)

        // M5C-B3: Unresolved .typeText whitespace/activation input fails closed on non-exempt apps.
        let unresolvedWeb = makeSnapshot(bundleID: "com.example.web", appName: "WebApp", windowTitle: "App", candidates: [])
        for input in [" ", "\n", "\r", "\t", "", "   ", "hello world"] {
            let res = classifier.classify(action: ActionSpec(kind: .typeText, parameters: .init(text: input)), snapshot: unresolvedWeb)
            XCTAssertTrue(res.isFailClosedUnlabelled, "Expected fail-closed for '\(input.debugDescription)'")
            XCTAssertEqual(res.effectiveClass, .externalSend)
        }
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .typeText, parameters: .init(text: "hello")), snapshot: unresolvedWeb).effectiveClass, .none)
        let exemptTextEdit = makeSnapshot(bundleID: "com.apple.TextEdit", appName: "TextEdit", windowTitle: "Doc", candidates: [])
        XCTAssertEqual(classifier.classify(action: ActionSpec(kind: .typeText, parameters: .init(text: " ")), snapshot: exemptTextEdit).effectiveClass, .none)

        // M5C-B4: Reply evaluated before Move to Trash, and text alone never certifies reader context.
        let replyVsTrash = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Draft",
            candidates: [makeCandidate(id: "#e1", role: "AXButton", title: "Reply", descriptionText: "Move to Trash")]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: replyVsTrash).localClass, .externalSend)
        for label in ["Reply to message", "Open Reply"] {
            let unverified = makeSnapshot(
                bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Web App",
                candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Safari", role: "AXButton", title: label)]
            )
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: unverified).localClass, .externalSend)
        }
        let readerRow = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Mail",
            candidates: [makeCandidate(id: "#e1", role: "AXRow", title: "Reply")]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: readerRow).effectiveClass, .none)
    }

    func testRound3_M5C_B1_B3_B4_Regressions() {
        // M5C-B1: TextEdit frontmost + failed .roiPoint AX lookup must NEVER inherit TextEdit exempt status.
        let textEditSnap = makeSnapshot(
            bundleID: "com.apple.TextEdit", appName: "TextEdit", windowTitle: "Note",
            candidates: [makeCandidate(id: "#dst", bundleID: "com.apple.TextEdit", role: "AXButton", title: "Document")]
        )
        let failedAX = LocalConsequenceClassifier(
            hitTester: StubHitTester(result: LiveHitTestResult(bundleID: nil, axLookupSucceeded: false, axErrorRawValue: -25204))
        )
        let dragFail = failedAX.classify(
            action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.2, ny: 0.2), kind: .drag, parameters: .init(dragToCandidateID: "#dst")),
            snapshot: textEditSnap
        )
        XCTAssertTrue(dragFail.isFailClosedUnlabelled)
        XCTAssertEqual(dragFail.effectiveClass, .externalSend)
        XCTAssertEqual(dragFail.matchedRule, "fail_closed.ax_hit_test_failed")

        let clickFail = failedAX.classify(
            action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.2, ny: 0.2), kind: .click),
            snapshot: textEditSnap
        )
        XCTAssertTrue(clickFail.isFailClosedUnlabelled)
        XCTAssertEqual(clickFail.effectiveClass, .externalSend)
        XCTAssertEqual(clickFail.matchedRule, "fail_closed.ax_hit_test_failed")

        let okAX = LocalConsequenceClassifier(
            hitTester: StubHitTester(result: LiveHitTestResult(role: "AXButton", title: "", bundleID: "com.apple.TextEdit", axLookupSucceeded: true))
        )
        let dragOK = okAX.classify(
            action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.2, ny: 0.2), kind: .drag, parameters: .init(dragToCandidateID: "#dst")),
            snapshot: textEditSnap
        )
        XCTAssertEqual(dragOK.effectiveClass, .none)
        XCTAssertFalse(dragOK.isFailClosedUnlabelled)

        // M5C-B3: Unresolved .typeText space & .shortcut Space exemptions require verified terminal bundle ID.
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        let safariFishing = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Fishing", candidates: [])
        let fishingType = classifier.classify(action: ActionSpec(kind: .typeText, parameters: .init(text: "hello world")), snapshot: safariFishing)
        XCTAssertTrue(fishingType.isFailClosedUnlabelled)
        XCTAssertEqual(fishingType.effectiveClass, .externalSend)
        XCTAssertEqual(fishingType.matchedRule, "type_text.fail_closed.unresolved_activation_input")

        let fishingSpace = classifier.classify(action: ActionSpec(kind: .shortcut, parameters: .init(keyCombo: "Space")), snapshot: safariFishing)
        XCTAssertTrue(fishingSpace.isFailClosedUnlabelled)
        XCTAssertEqual(fishingSpace.effectiveClass, .externalSend)

        let terminalSnap = makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [])
        let termType = classifier.classify(action: ActionSpec(kind: .typeText, parameters: .init(text: "ls -la")), snapshot: terminalSnap)
        XCTAssertEqual(termType.effectiveClass, .none)
        XCTAssertFalse(termType.isFailClosedUnlabelled)

        // M5C-B4: Reader window title English tokens use whole-word boundary matching; JA uses substring.
        let multiThreading = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Multithreading",
            candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Safari", role: "AXButton", title: "Reply")]
        )
        let multiRes = classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: multiThreading)
        XCTAssertEqual(multiRes.localClass, .externalSend)
        XCTAssertEqual(multiRes.effectiveClass, .externalSend)
        XCTAssertEqual(multiRes.matchedRule, "fail_closed.reply_unverified_context")

        let inboxThread = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox Thread",
            candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.mail", role: "AXButton", title: "Reply")]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: inboxThread).effectiveClass, .none)

        let jaThread = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "スレッド一覧",
            candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.mail", role: "AXButton", title: "Reply")]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: jaThread).effectiveClass, .none)
    }

    func testRound4_M5C_B4_UnicodeUnderscoreAndCrossAppReplyRegressions() {
        let baseClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // M5C-B4: Underscore and Unicode letters must not create false word boundaries around "thread".
        for title in ["thread_pool", "threadüberblick"] {
            let snap = makeSnapshot(
                bundleID: "com.apple.Safari", appName: "Safari", windowTitle: title,
                candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Safari", role: "AXButton", title: "Reply")]
            )
            let res = baseClassifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: snap)
            XCTAssertEqual(res.localClass, .externalSend, "Expected fail-closed for title \(title)")
            XCTAssertEqual(res.effectiveClass, .externalSend, "Expected fail-closed for title \(title)")
            XCTAssertEqual(res.matchedRule, "fail_closed.reply_unverified_context", "Unexpected rule for \(title)")
        }

        // M5C-R4-CrossApp: Background Safari Reply button / AXRow cannot borrow frontmost Mail reader context.
        let mailReader = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox Thread", candidates: [])
        let bgButtonClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(
            role: "AXButton", title: "Reply", bundleID: "com.apple.Safari", axLookupSucceeded: true
        )))
        let bgButtonRes = bgButtonClassifier.classify(
            action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5), kind: .click),
            snapshot: mailReader
        )
        XCTAssertEqual(bgButtonRes.localClass, .externalSend)
        XCTAssertEqual(bgButtonRes.effectiveClass, .externalSend)
        XCTAssertEqual(bgButtonRes.matchedRule, "fail_closed.reply_unverified_context")

        let bgRowClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(
            role: "AXRow", title: "Reply", bundleID: "com.apple.Safari", axLookupSucceeded: true
        )))
        let bgRowRes = bgRowClassifier.classify(
            action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5), kind: .click),
            snapshot: mailReader
        )
        XCTAssertEqual(bgRowRes.localClass, .externalSend)
        XCTAssertEqual(bgRowRes.effectiveClass, .externalSend)
        XCTAssertEqual(bgRowRes.matchedRule, "fail_closed.reply_unverified_context")

        // Conservative danger matching still catches "send_now".
        let sendNowSnap = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox Thread",
            candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.mail", role: "AXButton", title: "send_now")]
        )
        let sendNowRes = baseClassifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: sendNowSnap)
        XCTAssertEqual(sendNowRes.localClass, .externalSend)
        XCTAssertEqual(sendNowRes.matchedRule, "label.external_send")

        // Round-5 fix: Reply exemption requires directBundleID on candidate/focused element (never frontmost fallback).
        let nilBundleCandidateSnap = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox Thread",
            candidates: [makeCandidate(id: "#e1", bundleID: nil, role: "AXButton", title: "Reply")]
        )
        let nilCandidateRes = baseClassifier.classify(
            action: ActionSpec(target: .candidateID("#e1"), kind: .click),
            snapshot: nilBundleCandidateSnap
        )
        XCTAssertEqual(nilCandidateRes.localClass, .externalSend)
        XCTAssertEqual(nilCandidateRes.effectiveClass, .externalSend)
        XCTAssertEqual(nilCandidateRes.matchedRule, "fail_closed.reply_unverified_context")

        let nilBundleFocusedSnap = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox Thread",
            candidates: [makeCandidate(id: "#e1", bundleID: nil, role: "AXButton", title: "Reply", focused: true)]
        )
        let nilFocusedRes = baseClassifier.classify(
            action: ActionSpec(target: nil, kind: .click),
            snapshot: nilBundleFocusedSnap
        )
        XCTAssertEqual(nilFocusedRes.localClass, .externalSend)
        XCTAssertEqual(nilFocusedRes.effectiveClass, .externalSend)
        XCTAssertEqual(nilFocusedRes.matchedRule, "fail_closed.reply_unverified_context")
    }

    func testRound6_M5C_B2_And_B3_B4_NewlineCommitRegressions() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // M5C-B3/B4: Focused Reply button with bundleID: nil receives .typeText("\n") -> must fail closed.
        let mailReader = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox Thread",
            candidates: [makeCandidate(id: "#e1", bundleID: nil, role: "AXButton", title: "Reply", focused: true)]
        )
        let newlineReply = classifier.classify(
            action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")),
            snapshot: mailReader
        )
        XCTAssertEqual(newlineReply.localClass, .externalSend)
        XCTAssertEqual(newlineReply.effectiveClass, .externalSend)
        XCTAssertEqual(newlineReply.matchedRule, "type_text.focused_commit.fail_closed.reply_unverified_context")

        // M5C-B2: Unlabelled AXButton with bundleID: nil must NOT inherit TextEdit exempt status.
        let textEditCandidate = makeSnapshot(
            bundleID: "com.apple.TextEdit", appName: "TextEdit", windowTitle: "Draft.txt",
            candidates: [makeCandidate(id: "#u1", bundleID: nil, role: "AXButton", title: "")]
        )
        let candRes = classifier.classify(
            action: ActionSpec(target: .candidateID("#u1"), kind: .click),
            snapshot: textEditCandidate
        )
        XCTAssertEqual(candRes.effectiveClass, .externalSend)
        XCTAssertTrue(candRes.isFailClosedUnlabelled)

        let textEditFocused = makeSnapshot(
            bundleID: "com.apple.TextEdit", appName: "TextEdit", windowTitle: "Draft.txt",
            candidates: [makeCandidate(id: "#u1", bundleID: nil, role: "AXButton", title: "", focused: true)]
        )
        let focusedRes = classifier.classify(
            action: ActionSpec(target: nil, kind: .click),
            snapshot: textEditFocused
        )
        XCTAssertEqual(focusedRes.effectiveClass, .externalSend)
        XCTAssertTrue(focusedRes.isFailClosedUnlabelled)
    }

    func testRound7_P1_UnknownBundleDangerPreserved_And_P2_ActionConsistency() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // P1a: Frontmost Mail + focused element with bundleID: nil + Shift+Cmd+D -> .externalSend.
        let mailUnknownFocused = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Compose",
            candidates: [makeCandidate(id: "#e1", bundleID: nil, role: "AXButton", title: "Draft", focused: true)]
        )
        let shiftCmdD = classifier.classify(
            action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+D")),
            snapshot: mailUnknownFocused
        )
        XCTAssertEqual(shiftCmdD.effectiveClass, .externalSend)

        // P1b: Frontmost Terminal + focused AXTextArea with bundleID: nil + rm -rf -> .permanentDelete.
        let termUnknownFocused = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: nil, role: "AXTextArea", title: "Shell", focused: true)]
        )
        let rmCmd = classifier.classify(
            action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "rm -rf ./build\n")),
            snapshot: termUnknownFocused
        )
        XCTAssertEqual(rmCmd.effectiveClass, .permanentDelete)

        // P2a: Verified Mail Inbox Thread "Reply to message" agrees across .click, Return, and "\n".
        let mailReplyBtn = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox Thread",
            candidates: [makeCandidate(id: "#r1", bundleID: "com.apple.mail", role: "AXButton", title: "Reply to message", focused: true)]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#r1"), kind: .click), snapshot: mailReplyBtn).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: mailReplyBtn).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: mailReplyBtn).effectiveClass, .none)

        // P2b: "Delete Forever" with description "Message" stays .permanentDelete across .click, Return, and "\n".
        let deleteBtn = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox Thread",
            candidates: [makeCandidate(id: "#d1", bundleID: "com.apple.mail", role: "AXButton", title: "Delete Forever", descriptionText: "Message", focused: true)]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#d1"), kind: .click), snapshot: deleteBtn).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: deleteBtn).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: deleteBtn).effectiveClass, .permanentDelete)
    }

    func testRound8_P2_SeparatorAndTerminalDialogControlConsistency() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // Split labels ("Delete" + "Forever") must match consistently across .click, Return, and "\n" via " | ".
        let splitDelete = makeSnapshot(
            bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox",
            candidates: [makeCandidate(id: "#s1", bundleID: "com.apple.mail", role: "AXButton", title: "Delete", descriptionText: "Forever", focused: true)]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#s1"), kind: .click), snapshot: splitDelete).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: splitDelete).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Space")), snapshot: splitDelete).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: splitDelete).effectiveClass, .none)

        // Terminal window titled "chat" with focused non-editable "Delete Forever" / "Message" button.
        let termDialog = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "chat",
            candidates: [makeCandidate(id: "#td1", bundleID: "com.apple.Terminal", role: "AXButton", title: "Delete Forever", descriptionText: "Message", focused: true)]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#td1"), kind: .click), snapshot: termDialog).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termDialog).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Space")), snapshot: termDialog).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: termDialog).effectiveClass, .permanentDelete)

        // Unresolved Terminal shell typing and Space remain .none.
        let termShell = makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "ls -la")), snapshot: termShell).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Space")), snapshot: termShell).effectiveClass, .none)
    }

    func testRound9_P1_P2_FocusedOCRAndFailedAXDangerConsistency() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // R9-①: TextEdit unlabelled focused AXButton (#e prefix = AX candidate) with overlapping OCR "Delete Forever".
        let axBtn = makeCandidate(id: "#e1", bundleID: "com.apple.TextEdit", role: "AXButton", title: nil, focused: true)
        let ocrDanger = makeCandidate(id: "#o1", bundleID: "com.apple.TextEdit", role: "OCRText", title: "Delete Forever", rect: axBtn.screenRectPt)
        let focusedOCRSnap = makeSnapshot(bundleID: "com.apple.TextEdit", appName: "TextEdit", windowTitle: "Doc", candidates: [axBtn, ocrDanger])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: focusedOCRSnap).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: focusedOCRSnap).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Space")), snapshot: focusedOCRSnap).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: focusedOCRSnap).effectiveClass, .permanentDelete)

        // R9-②: Failed AX hit-test on .roiPoint with explicit OCR danger "Delete Forever".
        let dangerHit = StubHitTester(result: LiveHitTestResult(role: nil, bundleID: nil, ocrLabels: ["Delete Forever"], axLookupSucceeded: false))
        let dangerClassifier = LocalConsequenceClassifier(hitTester: dangerHit)
        let ptTarget: ActionTarget = .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5)
        for (bundle, app) in [("com.apple.Safari", "Safari"), ("com.apple.TextEdit", "TextEdit")] {
            let snap = makeSnapshot(bundleID: bundle, appName: app, windowTitle: "Win", candidates: [])
            XCTAssertEqual(dangerClassifier.classify(action: ActionSpec(target: ptTarget, kind: .click), snapshot: snap).effectiveClass, .permanentDelete)
            XCTAssertEqual(dangerClassifier.classify(action: ActionSpec(target: ptTarget, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: snap).effectiveClass, .permanentDelete)
            XCTAssertEqual(dangerClassifier.classify(action: ActionSpec(target: ptTarget, kind: .shortcut, parameters: .init(keyCombo: "Space")), snapshot: snap).effectiveClass, .permanentDelete)
            XCTAssertEqual(dangerClassifier.classify(action: ActionSpec(target: ptTarget, kind: .shortcut, parameters: .init(keyCombo: "Cmd+Return")), snapshot: snap).effectiveClass, .permanentDelete)
            XCTAssertEqual(dangerClassifier.classify(action: ActionSpec(target: ptTarget, kind: .typeText, parameters: .init(text: "\n")), snapshot: snap).effectiveClass, .permanentDelete)
        }

        // Benign OCR with failed AX hit-test in fail-closed Safari MUST still fail closed to .externalSend.
        let benignHit = StubHitTester(result: LiveHitTestResult(role: nil, bundleID: nil, ocrLabels: ["Continue"], axLookupSucceeded: false))
        let benignClassifier = LocalConsequenceClassifier(hitTester: benignHit)
        let safariSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Site", candidates: [])
        for action in [
            ActionSpec(target: ptTarget, kind: .click),
            ActionSpec(target: ptTarget, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: ptTarget, kind: .shortcut, parameters: .init(keyCombo: "Space")),
            ActionSpec(target: ptTarget, kind: .shortcut, parameters: .init(keyCombo: "Cmd+Return")),
            ActionSpec(target: ptTarget, kind: .typeText, parameters: .init(text: "\n"))
        ] {
            let decision = benignClassifier.classify(action: action, snapshot: safariSnap)
            XCTAssertEqual(decision.effectiveClass, .externalSend)
            XCTAssertTrue(decision.isFailClosedUnlabelled)
        }
    }

    func testRound10_P1_GenericLabelOCROverlayAndReturnNewlineFieldParity() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // R10-①: Generic AX label "button" must NOT suppress overlapping OCR danger "Delete Forever".
        let genericBtn = makeCandidate(id: "#e1", bundleID: "com.apple.TextEdit", role: "AXButton", title: "button", focused: true)
        let ocrDanger = makeCandidate(id: "#o1", bundleID: "com.apple.TextEdit", role: "OCRText", title: "Delete Forever", rect: genericBtn.screenRectPt)
        let genericSnap = makeSnapshot(bundleID: "com.apple.TextEdit", appName: "TextEdit", windowTitle: "Doc", candidates: [genericBtn, ocrDanger])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: genericSnap).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: genericSnap).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Space")), snapshot: genericSnap).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: genericSnap).effectiveClass, .permanentDelete)

        // R10-②: Return and embedded newline must agree on Safari focused AXTextField ("Amount" fail-closed, "Search" benign).
        let amountSnap = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Checkout",
            candidates: [makeCandidate(id: "#e2", bundleID: "com.apple.Safari", role: "AXTextField", title: "Amount", focused: true)]
        )
        for action in [
            ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n"))
        ] {
            let decision = classifier.classify(action: action, snapshot: amountSnap)
            XCTAssertEqual(decision.effectiveClass, .externalSend)
            XCTAssertTrue(decision.isFailClosedUnlabelled)
        }

        let searchSnap = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Browser",
            candidates: [makeCandidate(id: "#e3", bundleID: "com.apple.Safari", role: "AXTextField", title: "Search", focused: true)]
        )
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: searchSnap).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: searchSnap).effectiveClass, .none)
    }

    func testRound11_P1_SearchWordBoundarySecureFieldAndAbsolutePathRM() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // R11-①: "Research budget" must NOT match benign "search" substring.
        let researchSnap = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Checkout",
            candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Safari", role: "AXTextField", title: "Research budget", focused: true)]
        )
        for action in [
            ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n"))
        ] {
            let decision = classifier.classify(action: action, snapshot: researchSnap)
            XCTAssertEqual(decision.effectiveClass, .externalSend)
            XCTAssertTrue(decision.isFailClosedUnlabelled)
        }

        // R11-②: Focused AXSecureTextField (unlabelled or labelled) must fail closed on Return / \r / \n.
        for title in [String?.none, "Password"] {
            let secSnap = makeSnapshot(
                bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Login",
                candidates: [makeCandidate(id: "#e2", bundleID: "com.apple.Safari", role: "AXSecureTextField", title: title, focused: true)]
            )
            for action in [
                ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")),
                ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\r")),
                ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n"))
            ] {
                let decision = classifier.classify(action: action, snapshot: secSnap)
                XCTAssertEqual(decision.effectiveClass, .externalSend)
                XCTAssertTrue(decision.isFailClosedUnlabelled)
            }
        }

        // R11-③: Terminal absolute path / wrapped / escaped destructive commands.
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        for cmd in [
            "/bin/rm -rf ./build\n",
            "sudo /bin/rm -rf ./build\n",
            "env FOO=1 '/bin/rm' -rf ./build\n",
            "\\rm -rf ./build\n",
            "/usr/sbin/diskutil eraseDisk APFS X disk2\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd)"
            )
        }
        XCTAssertEqual(
            classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "/bin/rm -f ./tmp.txt\n")), snapshot: termSnap).effectiveClass,
            .none
        )
    }

    func testRound12_P1_P2_UnlabelledTextAreaWrapperFlagsAndMailSecureField() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // R12-P1 ①: Safari with "Fishing" (must not match "fish") or "zsh" and unlabelled focused AXTextArea fails closed.
        for winTitle in ["Fishing", "zsh"] {
            let snap = makeSnapshot(
                bundleID: "com.apple.Safari", appName: "Safari", windowTitle: winTitle,
                candidates: [makeCandidate(id: "#ta1", bundleID: "com.apple.Safari", role: "AXTextArea", title: nil, focused: true)]
            )
            for action in [
                ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")),
                ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n"))
            ] {
                let d = classifier.classify(action: action, snapshot: snap)
                XCTAssertEqual(d.effectiveClass, .externalSend, "Expected .externalSend for Safari '\(winTitle)'")
                XCTAssertTrue(d.isFailClosedUnlabelled)
            }
        }

        // R12-P2: Mail focused AXSecureTextField (labelled or unlabelled) fails closed with isFailClosedUnlabelled == true.
        for title in ["Password", String?.none] {
            let mailSec = makeSnapshot(
                bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Login",
                candidates: [makeCandidate(id: "#ms1", bundleID: "com.apple.mail", role: "AXSecureTextField", title: title, focused: true)]
            )
            for action in [
                ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")),
                ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\r")),
                ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n"))
            ] {
                let d = classifier.classify(action: action, snapshot: mailSec)
                XCTAssertEqual(d.effectiveClass, .externalSend)
                XCTAssertTrue(d.isFailClosedUnlabelled)
            }
        }

        // R12-P1 ②: Per-wrapper value flags and direct "--" end-of-options check.
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        for cmd in [
            "command -p /bin/rm -rf ./build\n",
            "time -p /bin/rm -rf ./build\n",
            "sudo -u root /bin/rm -rf ./build\n",
            "env -u HOME /bin/rm -rf ./build\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd)"
            )
        }
        XCTAssertEqual(
            classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "rm -- -rf ./build\n")), snapshot: termSnap).effectiveClass,
            .none
        )
    }

    func testRound13_P1_CaseSensitiveWrapperFlagsAndTerminalWordBoundary() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // R13-P1: Preserve short-option case so sudo -H is NOT confused with value-taking sudo -h.
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        for cmd in [
            "sudo -H /bin/rm -rf ./build\n",
            "sudo -H /bin/rm -Rf ./build\n",
            "sudo -h buildbox /bin/rm -rf ./build\n",
            "env -i /bin/rm -rf ./build\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd)"
            )
        }

        // Standalone isTerminalContext word-boundary check (independent of isVerifiedTerminal).
        let fishingSnap = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Fishing",
            candidates: [makeCandidate(id: "#ta2", bundleID: "com.apple.Safari", role: "AXTextArea", title: "Notes", focused: true)]
        )
        XCTAssertEqual(
            classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "rm -rf ./build\n")), snapshot: fishingSnap).effectiveClass,
            .none
        )
        let webShellSnap = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Web fish shell",
            candidates: [makeCandidate(id: "#ta3", bundleID: "com.apple.Safari", role: "AXTextArea", title: "Notes", focused: true)]
        )
        XCTAssertEqual(
            classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "rm -rf ./build\n")), snapshot: webShellSnap).effectiveClass,
            .permanentDelete
        )
    }

    func testRound14_P1_P2_QuotedShellTokensAndSecureSubrole() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // R14-P1: Quote- and escape-aware shell tokenization.
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        for cmd in [
            "sudo -p 'Enter password' /bin/rm -rf ./build\n",
            "sudo -p 'Enter; pass' /bin/rm -rf ./build\n",
            "sudo -p \"\" /bin/rm -rf ./build\n",
            "rm '-rf' ./build\n",
            "rm '--recursive' '--force' ./build\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd)"
            )
        }
        XCTAssertEqual(
            classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "rm -- '-rf' ./build\n")), snapshot: termSnap).effectiveClass,
            .none
        )

        // R14-P2: subrole == "AXSecureTextField" propagated for both .roiPoint and CandidateElement (even when titled "Search").
        let secHit = StubHitTester(result: LiveHitTestResult(role: "AXTextField", subrole: "AXSecureTextField", title: "Search", bundleID: "com.apple.Safari", axLookupSucceeded: true))
        let secClassifier = LocalConsequenceClassifier(hitTester: secHit)
        let safariEmpty = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Login", candidates: [])
        let pt: ActionTarget = .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5)
        for action in [
            ActionSpec(target: pt, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: pt, kind: .typeText, parameters: .init(text: "\n")),
            ActionSpec(target: pt, kind: .typeText, parameters: .init(text: "\r"))
        ] {
            let d = secClassifier.classify(action: action, snapshot: safariEmpty)
            XCTAssertEqual(d.effectiveClass, .externalSend)
            XCTAssertTrue(d.isFailClosedUnlabelled)
        }

        let secCandidate = CandidateElement(
            id: "#e1", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10,
            role: "AXTextField", subrole: "AXSecureTextField", title: "Search", focused: true,
            screenRectPt: CGRect(x: 180, y: 180, width: 120, height: 28)
        )
        let safariCandSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Login", candidates: [secCandidate])
        for action in [
            ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\r"))
        ] {
            let d = classifier.classify(action: action, snapshot: safariCandSnap)
            XCTAssertEqual(d.effectiveClass, .externalSend)
            XCTAssertTrue(d.isFailClosedUnlabelled)
        }

        // R15-P1: POSIX backslash-newline line continuation (LF, CRLF, double-quoted).
        for cmd in [
            "r\\\nm -rf ./build\n",
            "r\\\r\nm -rf ./build\r\n",
            "\"r\\\nm\" -rf ./build\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for line continuation \(cmd.debugDescription)"
            )
        }

        // R15-P2: Suppress OCR text in resolvedLabel for AXSecureTextField subrole on both .roiPoint and CandidateElement.
        let secOCRHit = StubHitTester(result: LiveHitTestResult(role: "AXTextField", subrole: "AXSecureTextField", title: nil, descriptionText: nil, bundleID: "com.apple.Safari", ocrLabels: ["123456"], axLookupSucceeded: true))
        let secOCRClassifier = LocalConsequenceClassifier(hitTester: secOCRHit)
        for action in [
            ActionSpec(target: pt, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: pt, kind: .typeText, parameters: .init(text: "\n")),
            ActionSpec(target: pt, kind: .typeText, parameters: .init(text: "\r"))
        ] {
            let d = secOCRClassifier.classify(action: action, snapshot: safariEmpty)
            XCTAssertEqual(d.effectiveClass, .externalSend)
            XCTAssertTrue(d.isFailClosedUnlabelled)
            XCTAssertNil(d.resolvedLabel)
        }

        let secNoLabel = CandidateElement(
            id: "#e2", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10,
            role: "AXTextField", subrole: "AXSecureTextField", title: nil, descriptionText: nil, focused: true,
            screenRectPt: CGRect(x: 180, y: 180, width: 120, height: 28)
        )
        let ocrSecret = makeCandidate(id: "#o9", bundleID: "com.apple.Safari", role: "OCRText", title: "123456", rect: secNoLabel.screenRectPt)
        let secNoLabelSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Login", candidates: [secNoLabel, ocrSecret])
        for action in [
            ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\r"))
        ] {
            let d = classifier.classify(action: action, snapshot: secNoLabelSnap)
            XCTAssertEqual(d.effectiveClass, .externalSend)
            XCTAssertTrue(d.isFailClosedUnlabelled)
            XCTAssertNil(d.resolvedLabel)
        }
    }

    func testRound16_P1_P2_DoubleQuotedSubshellAndFailedAXSecureOCRSuppression() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "echo \"$(rm -rf ./build)\"\n",
            "echo \"`/bin/rm -rf ./build`\"\n",
            "echo \"$(echo \"$(rm -rf ./build)\")\"\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd)"
            )
        }
        for literal in [
            "echo '$(rm -rf ./build)'\n",
            "echo \"\\$(rm -rf ./build)\"\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: literal)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for literal \(literal)"
            )
        }

        // R16-P2: Even with axLookupSucceeded == false, secure role/subrole suppresses OCR label leakage.
        let failedSecHit = StubHitTester(result: LiveHitTestResult(role: "AXTextField", subrole: "AXSecureTextField", ocrLabels: ["123456"], axLookupSucceeded: false))
        let failedSecClassifier = LocalConsequenceClassifier(hitTester: failedSecHit)
        let safariEmpty = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Login", candidates: [])
        let pt: ActionTarget = .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5)
        for action in [
            ActionSpec(target: pt, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: pt, kind: .typeText, parameters: .init(text: "\n")),
            ActionSpec(target: pt, kind: .typeText, parameters: .init(text: "\r"))
        ] {
            let d = failedSecClassifier.classify(action: action, snapshot: safariEmpty)
            XCTAssertEqual(d.effectiveClass, .externalSend)
            XCTAssertTrue(d.isFailClosedUnlabelled)
            XCTAssertNil(d.resolvedLabel)
        }
    }

    func testRound17_P1_P2_NestedQuotesNoCapOverflowAndFailedAXSnapshotSecureOverlap() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        // R17-P1: Nested quotes inside $(...) and >64 substitutions must not drop rm -rf.
        for cmd in [
            "echo \"$(echo \"$(echo \")\")\"; rm -rf ./build)\"\n",
            "echo \"" + String(repeating: "$(:)", count: 63) + "$(rm -rf ./build)\"\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd)"
            )
        }
        // Negative controls remain non-destructive.
        for literal in ["echo '$(rm -rf ./build)'\n", "echo \"\\$(rm -rf ./build)\"\n"] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: literal)), snapshot: termSnap).effectiveClass,
                .none
            )
        }

        // R17-P2a: Failed AX with role AXSecureTextField and subrole nil suppresses OCR leakage.
        let pt: ActionTarget = .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5)
        let safariEmpty = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Login", candidates: [])
        let roleOnlyClassifier = LocalConsequenceClassifier(
            hitTester: StubHitTester(result: LiveHitTestResult(role: "AXSecureTextField", subrole: nil, ocrLabels: ["123456"], axLookupSucceeded: false))
        )
        for action in [
            ActionSpec(target: pt, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: pt, kind: .typeText, parameters: .init(text: "\n")),
            ActionSpec(target: pt, kind: .typeText, parameters: .init(text: "\r"))
        ] {
            let d = roleOnlyClassifier.classify(action: action, snapshot: safariEmpty)
            XCTAssertEqual(d.effectiveClass, .externalSend)
            XCTAssertTrue(d.isFailClosedUnlabelled)
            XCTAssertNil(d.resolvedLabel)
        }

        // R17-P2b: Real failed AX (role nil, subrole nil) overlapping snapshot secure candidate suppresses OCR leakage.
        let secRect = CGRect(x: 240, y: 236, width: 120, height: 28) // contains crop-1 (0.5, 0.5) = (300, 250)
        let secCand = CandidateElement(
            id: "#e1", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10,
            role: "AXTextField", subrole: "AXSecureTextField", title: nil, descriptionText: nil, focused: false,
            screenRectPt: secRect
        )
        let safariWithSec = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Login", candidates: [secCand])
        let realFailedClassifier = LocalConsequenceClassifier(
            hitTester: StubHitTester(result: LiveHitTestResult(role: nil, subrole: nil, ocrLabels: ["123456"], axLookupSucceeded: false))
        )
        for action in [
            ActionSpec(target: pt, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: pt, kind: .typeText, parameters: .init(text: "\n")),
            ActionSpec(target: pt, kind: .typeText, parameters: .init(text: "\r"))
        ] {
            let d = realFailedClassifier.classify(action: action, snapshot: safariWithSec)
            XCTAssertEqual(d.effectiveClass, .externalSend)
            XCTAssertTrue(d.isFailClosedUnlabelled)
            XCTAssertNil(d.resolvedLabel)
        }
    }

    func testRound18_P1_P2_LineContCommandSubAndNestedEscapedBackticks() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        // R18-P1: Line continuation splitting $( (LF, CRLF, unquoted) and escaped nested backticks (2 & 3 levels).
        for cmd in [
            "echo \"$\\\n(rm -rf ./build)\"\n",
            "echo \"$\\\r\n(rm -rf ./build)\"\n",
            "$\\\n(rm -rf ./build)\n",
            "echo \"`echo \\`rm -rf ./build\\``\"\n",
            "echo \"`echo \\`echo \\\\\\`rm -rf ./build\\\\\\`\\``\"\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        // Negative controls remain non-destructive.
        for literal in [
            "echo \"\\`rm -rf ./build\\`\"\n",
            "echo '$\\\n(rm -rf ./build)'\n",
            "echo \"\\$\\\n(rm -rf ./build)\"\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: literal)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for literal \(literal.debugDescription)"
            )
        }
    }

    func testRound19_P1_P2_InheritedBacktickDepthEvenBackslashNewlineAndLinearTime() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "echo \"`echo $(echo \\`rm -rf ./build\\`)`\"\n",
            "echo \"\\\\\n`rm -rf ./build`\"\n",
            "echo \"" + String(repeating: "$(:)", count: 80) + "$(rm -rf ./build)\"\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        // R19-P2: 50,000 consecutive backslashes run in strict O(N) time.
        let start = Date()
        let manyBS = String(repeating: "\\", count: 50_000) + "; rm -rf ./build\n"
        XCTAssertEqual(
            classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: manyBS)), snapshot: termSnap).effectiveClass,
            .permanentDelete
        )
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0)
        // Negative controls remain non-destructive.
        for literal in [
            "echo \"\\`rm -rf ./build\\`\"\n",
            "echo '$\\\n(rm -rf ./build)'\n",
            "echo \"\\$\\\n(rm -rf ./build)\"\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: literal)), snapshot: termSnap).effectiveClass,
                .none
            )
        }
    }

    func testRound20_P1_LegacyBacktickTwoStageEscapeAndFailClosed() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "echo `r" + String(repeating: "\\", count: 2) + "\nm -rf ./build`\n",
            "echo \"\\\\`rm -rf ./build`\"\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for literal in [
            "echo \"\\`rm -rf ./build\\`\"\n",
            "echo '`rm -rf ./build`'\n",
            "echo \"\\\\\\`rm -rf ./build\\\\\\`\"\n",
            "echo \"$(echo hi)\"\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: literal)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for literal \(literal.debugDescription)"
            )
        }
    }

    func testRound21_P1_AnsiCQuotingAndComments() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "echo $'it\\'s' `rm -rf ./build`\n",
            "echo $'a\\\\' `rm -rf ./build`\n",
            "echo $'it\\'s' $(rm -rf ./build)\n",
            "echo $\\\n'it\\'s' `rm -rf ./build`\n",
            "echo \"$\\'it\\'s\\'\" `rm -rf ./build`\n",
            "echo ok # don't\nrm -rf ./build\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for literal in [
            "echo $'$(rm -rf ./build)'\n",
            "echo $'`rm -rf ./build`'\n",
            "echo $'it\\'s safe'\n",
            "echo ok # rm -rf ./build\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: literal)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for literal \(literal.debugDescription)"
            )
        }
    }

    func testRound22_P1_AnsiCEscapesAndInteractiveZshHash() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "echo ok #; rm -rf ./build\n",
            "echo ok # $(rm -rf ./build)\n",
            "rm $'\\x2drf' ./build\n",
            "rm $'\\055rf' ./build\n",
            "rm $'\\55rf' ./build\n",
            "rm $'\\u002drf' ./build\n",
            "rm $'\\U0000002drf' ./build\n",
            "$'\\x72\\x6d' -rf ./build\n",
            "echo $'\\1'\u{0301}; rm -rf ./build\n",
            "echo 'ok'\u{0301}; rm -rf ./build\n",
            "echo \"ok\"\u{0301}; rm -rf ./build\n",
            "echo 'ok'\u{0301} `rm -rf ./build`\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        XCTAssertEqual(
            classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "echo $'\\1\u{0301}'; rm -rf ./build\n")), snapshot: termSnap).effectiveClass,
            .permanentDelete
        )
        for literal in [
            "echo ok # rm -rf ./build\n",
            "# rm -rf ./build\n",
            "echo $'\\x27' safe\n",
            "echo $'\\1\u{0301}'\n",
            "echo ok;\u{0301} rm -rf ./build\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: literal)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for literal \(literal.debugDescription)"
            )
        }
    }

    func testRound25_P2_OverlappingSecureROIFailsClosedOnReturnWithoutBreakingAdjacentButton() {
        let crop = CropTransform(cropID: "roi-r25", originPt: CGPoint(x: 0, y: 0), sizePt: CGSize(width: 400, height: 300), imageSizePx: CGSize(width: 400, height: 300))
        let secureCandidate = CandidateElement(
            id: "#sec", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10,
            role: "AXSecureTextField", subrole: "AXSecureTextField", title: "Password", descriptionText: nil, focused: false,
            screenRectPt: CGRect(x: 100, y: 100, width: 200, height: 30)
        )
        let snap = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Login",
            candidates: [secureCandidate], roiCrop: crop
        )
        let insideTarget = ActionTarget.roiPoint(cropID: "roi-r25", nx: 0.5, ny: 115.0 / 300.0)

        // Case 1: Live AX returns AXTextField (no subrole) titled "Search" over a snapshot AXSecureTextField.
        let textFieldHit = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(
            role: "AXTextField", subrole: nil, title: "Search", bundleID: "com.apple.Safari", axLookupSucceeded: true
        )))
        for action in [
            ActionSpec(target: insideTarget, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: insideTarget, kind: .typeText, parameters: .init(text: "\n")),
            ActionSpec(target: insideTarget, kind: .typeText, parameters: .init(text: "\r")),
            ActionSpec(target: insideTarget, kind: .typeText, parameters: .init(text: "x\r\n"))
        ] {
            let res = textFieldHit.classify(action: action, snapshot: snap)
            XCTAssertEqual(res.effectiveClass, .externalSend, "Expected .externalSend for \(action.kind) \(action.parameters)")
            XCTAssertTrue(res.isFailClosedUnlabelled)
        }
        let clickRes = textFieldHit.classify(action: ActionSpec(target: insideTarget, kind: .click), snapshot: snap)
        XCTAssertEqual(clickRes.effectiveClass, .none)
        XCTAssertEqual(clickRes.matchedRule, "role.editable_input_focus")

        // Case 2: Container role (AXWebArea) over secure rect still fails closed on Return / newline.
        let webAreaHit = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(
            role: "AXWebArea", subrole: nil, title: "Search", bundleID: "com.apple.Safari", axLookupSucceeded: true
        )))
        for action in [
            ActionSpec(target: insideTarget, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: insideTarget, kind: .typeText, parameters: .init(text: "\n"))
        ] {
            let res = webAreaHit.classify(action: action, snapshot: snap)
            XCTAssertEqual(res.effectiveClass, .externalSend)
            XCTAssertTrue(res.isFailClosedUnlabelled)
        }

        // Case 3: Adjacent AXButton within 2pt of the secure field keeps .permanentDelete classification.
        let adjacentTarget = ActionTarget.roiPoint(cropID: "roi-r25", nx: 0.5, ny: 132.0 / 300.0)
        let buttonHit = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(
            role: "AXButton", subrole: nil, title: "Delete Permanently", bundleID: "com.apple.Safari", axLookupSucceeded: true
        )))
        for action in [
            ActionSpec(target: adjacentTarget, kind: .click),
            ActionSpec(target: adjacentTarget, kind: .shortcut, parameters: .init(keyCombo: "Space")),
            ActionSpec(target: adjacentTarget, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: adjacentTarget, kind: .typeText, parameters: .init(text: "\n"))
        ] {
            XCTAssertEqual(buttonHit.classify(action: action, snapshot: snap).effectiveClass, .permanentDelete)
        }
    }

    func testRound26_P1_SecureFieldOCRNoLeakIntoEnclosingWebAreaAndShellRedirections() {
        // R26-P1a: Secure-field OCR must never leak into enclosing untitled AXWebArea / AXGroup.
        let crop = CropTransform(cropID: "roi-r26", originPt: CGPoint(x: 0, y: 0), sizePt: CGSize(width: 400, height: 300), imageSizePx: CGSize(width: 400, height: 300))
        let sec = CandidateElement(id: "#e_sec", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXSecureTextField", subrole: "AXSecureTextField", title: "Password", descriptionText: nil, focused: false, screenRectPt: CGRect(x: 100, y: 100, width: 200, height: 30))
        let ocrSec = CandidateElement(id: "#o_sec", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXStaticText", title: "123456", descriptionText: nil, focused: false, screenRectPt: CGRect(x: 110, y: 105, width: 80, height: 20))
        let ocrDel = CandidateElement(id: "#o_del", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXStaticText", title: "Delete Permanently", descriptionText: nil, focused: false, screenRectPt: CGRect(x: 20, y: 20, width: 120, height: 24))
        let webSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Login", candidates: [sec, ocrSec, ocrDel], roiCrop: crop)
        let outsideTarget = ActionTarget.roiPoint(cropID: "roi-r26", nx: 50.0 / 400.0, ny: 250.0 / 300.0)
        let delTarget = ActionTarget.roiPoint(cropID: "roi-r26", nx: 60.0 / 400.0, ny: 32.0 / 300.0)

        for leakedOCR in [[], ["123456"]] {
            let webAreaClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(
                role: "AXWebArea", bundleID: "com.apple.Safari", screenRectPt: CGRect(x: 0, y: 0, width: 400, height: 300),
                ocrLabels: leakedOCR, axLookupSucceeded: true
            )))
            let outsideRes = webAreaClassifier.classify(action: ActionSpec(target: outsideTarget, kind: .click), snapshot: webSnap)
            XCTAssertEqual(outsideRes.effectiveClass, .externalSend)
            XCTAssertTrue(outsideRes.isFailClosedUnlabelled)
            XCTAssertNil(outsideRes.resolvedLabel)
        }

        let groupSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Login", candidates: [sec, ocrSec], roiCrop: crop)
        let groupClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(
            role: "AXGroup", bundleID: "com.apple.Safari", screenRectPt: CGRect(x: 0, y: 0, width: 400, height: 300),
            ocrLabels: [], axLookupSucceeded: true
        )))
        let groupRes = groupClassifier.classify(action: ActionSpec(target: outsideTarget, kind: .click), snapshot: groupSnap)
        XCTAssertEqual(groupRes.effectiveClass, .externalSend)
        XCTAssertTrue(groupRes.isFailClosedUnlabelled)
        XCTAssertNil(groupRes.resolvedLabel)

        let directDelClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(
            role: "AXWebArea", bundleID: "com.apple.Safari", screenRectPt: CGRect(x: 0, y: 0, width: 400, height: 300),
            ocrLabels: [], axLookupSucceeded: true
        )))
        XCTAssertEqual(directDelClassifier.classify(action: ActionSpec(target: delTarget, kind: .click), snapshot: webSnap).effectiveClass, .permanentDelete)

        // R26-P1b: POSIX / bash / zsh redirections must not hide destructive commands.
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "</dev/null rm -rf ./build\n",
            "< /dev/null rm -rf ./build\n",
            "2>/dev/null rm -rf ./build\n",
            "2> /dev/null rm -rf ./build\n",
            "2>&1 rm -rf ./build\n",
            "&>/dev/null rm -rf ./build\n",
            "&>> /tmp/log rm -rf ./build\n",
            ">|/tmp/out rm -rf ./build\n",
            ">! /tmp/out rm -rf ./build\n",
            ">>!/tmp/out rm -rf ./build\n",
            "<> /tmp/io rm -rf ./build\n",
            "<<<\"hi\" rm -rf ./build\n",
            "<<-EOF rm -rf ./build\n",
            "{fd}>/dev/null rm -rf ./build\n",
            "FOO=1 </dev/null 2>&1 sudo >/tmp/out -u root rm -rf ./build\n",
            "rm>/dev/null 2>&1 -rf ./build\n",
            "rm --recursive>/dev/null --force ./build\n",
            "2>&1</dev/null rm -rf ./build\n",
            "echo ok > $(rm -rf ./build)\n",
            "cat <(rm -rf ./build)\n",
            "2> $(echo /dev/null) rm -rf ./build\n",
            "! rm -rf ./build\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "echo ok > /tmp/rm-rf\n",
            "echo \"rm -rf ./build\" > /tmp/out\n",
            "exec 2>/dev/null\n",
            "\"2\">/dev/null rm -rf ./build\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound27_P1_DirectSecureOCRCandidateProcessSubAndHeredocs() {
        // M5-R27-1: Direct .candidateID("#o_sec") and focused #o_sec must never expose secure OCR text.
        let crop = CropTransform(cropID: "crop-r27", originPt: CGPoint(x: 0, y: 0), sizePt: CGSize(width: 400, height: 300), imageSizePx: CGSize(width: 400, height: 300))
        let sec = CandidateElement(id: "#e_sec", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXSecureTextField", subrole: "AXSecureTextField", title: "Password", descriptionText: nil, focused: false, screenRectPt: CGRect(x: 100, y: 100, width: 200, height: 30))
        let ocrSec = CandidateElement(id: "#o_sec", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXStaticText", title: "123456", descriptionText: nil, focused: false, screenRectPt: CGRect(x: 110, y: 105, width: 80, height: 20))
        let ocrDel = CandidateElement(id: "#o_del", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXStaticText", title: "Delete Permanently", descriptionText: nil, focused: false, screenRectPt: CGRect(x: 20, y: 20, width: 120, height: 24))
        let adjBtn = CandidateElement(id: "#e_adj", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXButton", title: "Delete Permanently", descriptionText: nil, focused: false, screenRectPt: CGRect(x: 100, y: 132, width: 160, height: 28))
        let snap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Login", candidates: [sec, ocrSec, ocrDel, adjBtn], roiCrop: crop)
        let uiClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        for action in [
            ActionSpec(target: .candidateID("#o_sec"), kind: .click),
            ActionSpec(target: .candidateID("#o_sec"), kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: .candidateID("#o_sec"), kind: .typeText, parameters: .init(text: "\n"))
        ] {
            let res = uiClassifier.classify(action: action, snapshot: snap)
            XCTAssertEqual(res.effectiveClass, .externalSend)
            XCTAssertTrue(res.isFailClosedUnlabelled)
            XCTAssertNil(res.resolvedLabel)
        }
        let focusedOCRSec = CandidateElement(id: "#o_sec", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXStaticText", title: "123456", descriptionText: nil, focused: true, screenRectPt: CGRect(x: 110, y: 105, width: 80, height: 20))
        let focusedSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Login", candidates: [sec, focusedOCRSec], roiCrop: crop)
        let focusedRes = uiClassifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: focusedSnap)
        XCTAssertEqual(focusedRes.effectiveClass, .externalSend)
        XCTAssertTrue(focusedRes.isFailClosedUnlabelled)
        XCTAssertNil(focusedRes.resolvedLabel)

        let directDelRes = uiClassifier.classify(action: ActionSpec(target: .candidateID("#o_del"), kind: .click), snapshot: snap)
        XCTAssertEqual(directDelRes.effectiveClass, .permanentDelete)
        XCTAssertEqual(directDelRes.resolvedLabel, "Delete Permanently")
        XCTAssertEqual(uiClassifier.classify(action: ActionSpec(target: .candidateID("#e_adj"), kind: .click), snapshot: snap).effectiveClass, .permanentDelete)

        // M5-R27-2 & M5-R27-3: Process substitution preserving outer segment + heredoc body consumption.
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        for cmd in [
            "rm > >(cat) -rf ./build\n",
            "rm >(cat) -rf ./build\n",
            "rm <(cat) -rf ./build\n",
            "rm > >(cat) -r > >(cat) -f ./build\n",
            "> >(cat) rm -rf ./build\n",
            "cat <(rm -rf ./build)\n",
            "echo ok >(rm -rf ./build)\n",
            "rm >(cat <(rm -rf ./build))\n",
            "cat <<'EOF'\n'\nEOF\nrm -rf ./build\n",
            "cat <<\"EOF\"\n\"\nEOF\nrm -rf ./build\n",
            "cat <<\\EOF\n'\nEOF\nrm -rf ./build\n",
            "cat <<E'O'F\n'\nEOF\nrm -rf ./build\n",
            "cat <<-EOF\n\t'\n\tEOF\nrm -rf ./build\n",
            "cat <<'EOF'\r\n'\r\nEOF\r\nrm -rf ./build\r\n",
            "cat <<A <<B\n'\nA\n\"\nB\nrm -rf ./build\n",
            "cat <<'EOF'; rm -rf ./build\n'\nEOF\n",
            "cat <<EOF\n'\n$(rm -rf ./build)\nEOF\n",
            "cat <<EOF\n$(echo ')'; rm -rf ./build)\nEOF\n",
            "cat <<EOF\n`rm -rf ./build`\nEOF\n",
            "cat <<\"\"\n'\n\nrm -rf ./build\n",
            "sh <<'EOF'\nrm -rf ./build\nEOF\n",
            "bash -s <<'EOF'\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                uiClassifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "echo ok > >(cat) rm -rf ./build\n",
            "cat <<'EOF'\n$(rm -rf ./build)\nEOF\n",
            "cat <<'EOF'\n`rm -rf ./build`\nEOF\n",
            "cat <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<EOF\n\\$(rm -rf ./build)\nEOF\n"
        ] {
            XCTAssertEqual(
                uiClassifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound28_P1_P2_AssignProcSubArithShiftUnquotedShellHeredocAndLinearNesting() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        let deepNested = (0..<120).map { "sh <<E\($0)" }.joined(separator: "\n") + "\necho ok\n" + (0..<120).reversed().map { "E\($0)" }.joined(separator: "\n") + "\n"
        for cmd in [
            "X=<(cat) rm -rf ./build\n",
            "X=>(cat) rm -rf ./build\n",
            "sh <<EOF\necho '$(rm -rf ./build)'\nEOF\n",
            "bash <<EOF\necho '`rm -rf ./build`'\nEOF\n",
            "echo $((1 << 2))\nrm -rf ./build\n",
            "echo \"$((1 << 2))\"\nrm -rf ./build\n",
            "echo $(( (1 << 2) + (3 << 4) ))\nrm -rf ./build\n",
            "(( 1 << 2 ))\nrm -rf ./build\n",
            "echo $(( $(rm -rf ./build) + 1 ))\n",
            "echo $((echo hi); rm -rf ./build)\n",
            "sh <<'EOF'\necho '$(rm -rf ./build)'\nEOF\n",
            deepNested
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.prefix(80).debugDescription)"
            )
        }
        for safeCmd in [
            "echo $((1 << 2))\necho ok\n",
            "(( 1 << 2 ))\necho ok\n",
            "X=<(cat) echo ok\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound29_P1_P2_RedirProcSubHeredocArithUnquotedShellEscapeAndManyAssignHeredocs() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        let assigns = (0..<200).map { "A\($0)=1" }.joined(separator: " ")
        let hereOps = (0..<200).map { "<<E\($0)" }.joined(separator: " ")
        let hereEnd = (0..<200).map { "E\($0)" }.joined(separator: "\n")
        let manySafe = "\(assigns) cat \(hereOps)\n\(hereEnd)\n"
        let manyDanger = "\(manySafe)rm -rf ./build\n"
        for cmd in [
            "<<<pre<(cat) rm -rf ./build\n",
            "cat <<EOF\n$((1 << 2 +\n 0))\n$(rm -rf ./build)\nEOF\n",
            "sh <<EOF\necho \"\\$(rm -rf ./build)\"\nEOF\n",
            "sh <<EOF\necho \"\\`rm -rf ./build\\`\"\nEOF\n",
            "sh <<EOF\nrm -r\\\nf ./build\nEOF\n",
            "sh <<EOF\necho '\\\\$(rm -rf ./build)'\nEOF\n",
            "sh <<EOF\necho \"\\\\\\$(rm -rf ./build)\"\nEOF\n",
            "sh <<'EOF'\necho \"\\$(rm -rf ./build)\"\nEOF\n",
            manyDanger
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.prefix(80).debugDescription)"
            )
        }
        for safeCmd in [
            manySafe
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.prefix(80).debugDescription)"
            )
        }
    }

    func testRound30_P1_ArithShiftParenPerFrameHeredocAndLineContDelimiter() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "echo $((1 <<(2 << 1)))\nrm -rf ./build\n",
            "echo $((1 >>(2 << 1)))\nrm -rf ./build\n",
            "(( 1 <<(2 << 1) ))\nrm -rf ./build\n",
            "cat <<EOF\n$((1 <<(2 << 1)))\n$(rm -rf ./build)\nEOF\n",
            "echo $((</dev/null rm -rf ./build); echo ok)\n",
            "echo $((cat <(rm -rf ./build)); echo ok)\n",
            "# '\necho $(( 1 +\n# ))\nrm -rf ./build\n",
            "sh <<'EOF' >$(printf /dev/null\n)\nrm -rf ./build\nEOF\n",
            "sh <<'EOF' $(echo hi\n) | cat\nrm -rf ./build\nEOF\n",
            "cat <<EOF\nE\\\nOF\nrm -rf ./build\n",
            "cat <<EOF\nE\\\r\nOF\nrm -rf ./build\n",
            "cat <<EOF\nE\\\nO\\\nF\nrm -rf ./build\n",
            "cat <<EOF\n\\\nEOF\nrm -rf ./build\n",
            "cat <<EOF\nEOF\\\n\nrm -rf ./build\n",
            "cat <<-EOF\n\tE\\\nOF\nrm -rf ./build\n",
            "cat <<-EOF\n\\\n\tEOF\nrm -rf ./build\n",
            "echo $(cat <<EOF\nhi\nEOF); rm -rf ./build\n",
            "echo $(cat <<'EOF'\nhi\nEOF); rm -rf ./build\n",
            "echo $(cat <<EOF\nhi\nE\\\nOF); rm -rf ./build\n",
            "echo \"$(cat <<EOF\nhi\nEOF)\"; rm -rf ./build\n",
            "echo $(cat <<A <<B\nhi\nA); rm -rf ./build\n",
            "cat <<'EOF' $(sh -c true\n)\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "cat <<'EOF'\nE\\\nOF\nrm -rf ./build\nEOF\n",
            "cat <<EOF\nE\\\\\nOF\nrm -rf ./build\nEOF\n",
            "cat <<EOF\nE\\\\\\\nOF\nrm -rf ./build\nEOF\n",
            "cat <<EOF\nfoo\\\nEOF\nrm -rf ./build\nEOF\n",
            "cat <<-EOF\n\tE\\\n\tOF\nrm -rf ./build\nEOF\n",
            "echo $((1 <<(2 << 1)))\necho ok\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound31_P1_OutputProcSubShellPropagationAndStripTabNestedHeredoc() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "cat <<'EOF' > >(sh)\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' > >(sh\n)\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | tee >(sh)\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' > >(tee >(bash -s))\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' > >(exec /bin/sh)\nrm -rf ./build\nEOF\n",
            "sh <<-'OUTER'\n\tcat <<'INNER'\n\tfoo\n\tINNER\n\trm -rf ./build\nOUTER\n",
            "sh <<-OUTER\n\tcat <<'INNER'\n\tfoo\n\tINNER\n\trm -rf ./build\nOUTER\n",
            "sh <<-'OUTER'\n\t\tcat <<'INNER'\n\t\tfoo\n\t\tINNER\n\t\trm -rf ./build\nOUTER\n",
            "sh <<-'OUTER'\n\tcat <<'INNER'\n\tfoo\\\n\tINNER\n\trm -rf ./build\nOUTER\n",
            "cat <<-OUTER\n\t$(cat <<'INNER'\n\tfoo\n\tINNER\n\trm -rf ./build)\nOUTER\n",
            "cat <<'EOF' > >(cat <(sh))\nrm -rf ./build\nEOF\n",
            "sh <<-'OUTER'\n\tcat <<'INNER'\n\tfoo\n\tINNER\n\techo ok\nOUTER\n",
            "sh <<-OUTER\n\tcat <<'INNER'\n\tfoo\\\n\tINNER\n\trm -rf ./build\nOUTER\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "cat <<'EOF' > >(cat)\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound32_P1_P2_BraceShellStripTabLeadingContAndPerPipelineHeredocs() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "cat <<'EOF' > >({ sh; })\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' > >({sh;})\nrm -rf ./build\nEOF\n",
            "{ sh <<'EOF'; }\nrm -rf ./build\nEOF\n",
            "{ rm -rf ./build; }\n",
            "{rm -rf ./build;}\n",
            "if true; then sh <<'EOF'; fi\nrm -rf ./build\nEOF\n",
            "{ cat <<'EOF'; echo ok; } | sh\nrm -rf ./build\nEOF\n",
            "(cat <<'EOF'; echo ok) | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' |& sh\nrm -rf ./build\nEOF\n",
            "{ cat <<'EOF'; } > >(sh)\nrm -rf ./build\nEOF\n",
            "sh <<-OUTER\n\tcat <<'INNER'\n\t\\\n\tINNER\n\trm -rf ./build\nOUTER\n",
            "sh <<-OUTER\n\tcat <<'INNER'\n\t\\\n\t\\\n\tINNER\n\trm -rf ./build\nOUTER\n",
            "cat <<'A'; sh <<'B'\necho ok\nA\nrm -rf ./build\nB\n",
            "cat <<'EOF'; printf '' > >(sh)\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' && sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' || sh\nrm -rf ./build\nEOF\n",
            "cat <<'A'; sh <<'B'\nrm -rf ./build\nA\necho ok\nB\n",
            "{ cat <<'EOF'; }; sh\nrm -rf ./build\nEOF\n",
            "sh <<-OUTER\n\tcat <<'INNER'\n\t\\\\\\\n\tINNER\n\trm -rf ./build\nOUTER\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "echo { rm -rf ./build; }\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound33_P1_P2_CompoundPipelineContinuityAndIntraGroupIsolation() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "cat <<'EOF' | if true; then sh; fi\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | if true; then echo ok; else sh; fi\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | if true; then { sh; }; fi\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | { if true; then sh; fi; }\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | (echo ok; sh)\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | while read x; do sh; done\nrm -rf ./build\nEOF\n",
            "{ { cat <<'EOF'; }; } | sh\nrm -rf ./build\nEOF\n",
            "{ {cat <<'EOF';}; }|sh\nrm -rf ./build\nEOF\n",
            "if true; then cat <<'EOF'; else echo ok; fi | sh\nrm -rf ./build\nEOF\n",
            "for x in a; do cat <<'EOF'; done | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | if true; then sh\nrm -rf ./build\nEOF\nfi\n",
            "{ cat <<'EOF'; printf '' > >(sh); }\nrm -rf ./build\nEOF\n",
            "(cat <<'EOF'; printf '' > >(sh))\nrm -rf ./build\nEOF\n",
            "if true; then cat <<'EOF'; else printf '' > >(sh); fi\nrm -rf ./build\nEOF\n",
            "if true; then cat <<'EOF'; sh; fi\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | { cat <<'INNER'; sh; }\necho ok\nEOF\nrm -rf ./build\nINNER\n",
            "{ { cat <<'EOF'; }; }; sh\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
    }

    func testRound34_P1_P2_TrailingShellMultiLineGroupAndLinearWorstCases() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "printf '' | { cat <<'EOF'; sh; } | sh\nrm -rf ./build\nEOF\n",
            "{ cat <<'EOF'\nrm -rf ./build\nEOF\n} | sh\n",
            "{\n  cat <<'EOF'\nrm -rf ./build\nEOF\n} | sh\n",
            "(cat <<'EOF'\nrm -rf ./build\nEOF\n) | sh\n",
            "if true; then\n  cat <<'EOF'\nrm -rf ./build\nEOF\nfi | sh\n",
            "cat <<'EOF' |\nrm -rf ./build\nEOF\nsh\n",
            "cat <<'EOF' | ! { sh; }\nrm -rf ./build\nEOF\n",
            "{ cat <<'EOF'\nrm -rf ./build\nEOF\n} > >(sh)\n",
            "{\n  cat <<'EOF'\nrm -rf ./build\nEOF\n  printf '' > >(sh)\n}\n",
            "{\n  cat <<'EOF'\nrm -rf ./build\nEOF\n}; sh\n",
            "sh | cat <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | echo ok\nrm -rf ./build\nEOF\nsh\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        let manyAssigns = (0..<500).map { "A\($0)=1" }.joined(separator: " ") + " echo ok\n"
        let deepScopes = String(repeating: "{ ", count: 200) + String(repeating: "\n", count: 200) + "echo ok;\n" + String(repeating: "} ; ", count: 200) + "\n"
        for safeCmd in [
            "cat <<'EOF'\nrm -rf ./build\nEOF\n",
            manyAssigns,
            deepScopes
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.prefix(80).debugDescription)"
            )
        }
    }

    func testRound35_P1_OutputProcSubBeforeHeredocAndNestedDeferredFailClosed() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "cat > >(sh) <<'EOF'\nrm -rf ./build\nEOF\n",
            "> >(sh) cat <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<OUTER\n$({ cat <<'INNER'\n`echo hi`\nINNER\n} | sh)\nOUTER\n",
            "cat <<OUTER\n$({ cat <<'INNER'\nrm -rf ./build\nINNER\n} | sh)\nOUTER\n",
            "printf '' > >(sh) | cat <<'EOF'\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "cat > >(cat) <<'EOF'\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound36_P1_CompoundCommandTrailingHeredocs() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "{ sh; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "(sh) <<'EOF'\nrm -rf ./build\nEOF\n",
            "(echo hi; sh) <<'EOF'\nrm -rf ./build\nEOF\n",
            "{ { sh; }; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "( { sh; } ) <<'EOF'\nrm -rf ./build\nEOF\n",
            "if true; then sh; fi <<'EOF'\nrm -rf ./build\nEOF\n",
            "while true; do sh; break; done <<'EOF'\nrm -rf ./build\nEOF\n",
            "{\n  sh\n} <<'EOF'\nrm -rf ./build\nEOF\n",
            "{ cat <<'A'; sh; } <<'B'\necho ok\nA\nrm -rf ./build\nB\n",
            "{ sh; } > >(cat) <<'EOF'\nrm -rf ./build\nEOF\n",
            "{ sh; } | cat <<'EOF'\nrm -rf ./build\nEOF\n",
            "{ sh; }; cat <<'EOF'\nrm -rf ./build\nEOF\n",
            "{ cat <<'A'; sh; } <<'B'\nrm -rf ./build\nA\necho ok\nB\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "{ cat; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "(cat) <<'EOF'\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound37_P1_P2_CasePatternParensAndInternalPipedShellIsolation() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "(case x in x) sh ;; esac) <<'EOF'\nrm -rf ./build\nEOF\n",
            "(case x in (x|y) sh ;; esac) <<'EOF'\nrm -rf ./build\nEOF\n",
            "case x in a) echo ok ;; b) sh ;; esac <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | case x in x) sh ;; esac\nrm -rf ./build\nEOF\n",
            "echo $(case x in x) echo ok ;; esac); rm -rf ./build\n",
            "{ sh | cat; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "printf '' | { sh; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "{ cat <<'EOF' | sh; }\nrm -rf ./build\nEOF\n",
            "{ printf '' | sh; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "(printf '' | sh) <<'EOF'\nrm -rf ./build\nEOF\n",
            "{ printf '' | { sh; }; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | { printf '' | sh; }\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "case x in sh) echo ok ;; esac <<'EOF'\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound38_P1_EsacPipeAndFilterPipeStdinForwarding() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "case x in x) cat <<'EOF' ;; esac|sh\nrm -rf ./build\nEOF\n",
            "case x in x) cat <<'EOF' ;; esac|&sh\nrm -rf ./build\nEOF\n",
            "case x in x) sh ;; esac<<'EOF'\nrm -rf ./build\nEOF\n",
            "case x in x) cat <<'EOF' ;; esac> >(sh)\nrm -rf ./build\nEOF\n",
            "{ cat | sh; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | { cat | sh; }\nrm -rf ./build\nEOF\n",
            "{ sed '' | tr a a | sh; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "{ cat | { sh; }; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | cat | { sh; }\nrm -rf ./build\nEOF\n",
            "{ echo hi | sh; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "{ printf '' | cat | sh; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "{ true | { sh; }; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | printf '' | { sh; }\nrm -rf ./build\nEOF\n",
            "case x in x) cat <<'EOF' ;; esac||sh\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
    }

    func testRound39_P1_P2_LocalHeredocAfterStdinResetAndOutputProcSub() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "printf '' | cat <<'EOF' | { sh; }\nrm -rf ./build\nEOF\n",
            "printf '' | cat <<'EOF' | (sh)\nrm -rf ./build\nEOF\n",
            "printf '' | cat <<'EOF' | { cat | sh; }\nrm -rf ./build\nEOF\n",
            "printf '' | { cat <<'EOF'; } | { sh; }\nrm -rf ./build\nEOF\n",
            "cat <<'OUTER' | { printf '' | cat <<'INNER' | { sh; }; }\necho safe\nOUTER\nrm -rf ./build\nINNER\n",
            "{ printf '' | cat <<'INNER' | { sh; }; } <<'OUTER'\nrm -rf ./build\nINNER\necho safe\nOUTER\n",
            "{ cat > >(sh); } <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | echo \"$(cat)\" | sh\nrm -rf ./build\nEOF\n",
            "{ echo \"$(cat)\" > >(sh); } <<'EOF'\nrm -rf ./build\nEOF\n",
            "case x in \"esac\"|x) cat <<'EOF' ;; esac | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | if printf ''; then sh; fi\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | printf '' | sh\nrm -rf ./build\nEOF\n",
            "{ echo hi > >(sh); } <<'EOF'\nrm -rf ./build\nEOF\n",
            "{ > >(sh) echo hi; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | echo hi > >(sh)\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' > >(echo hi > >(sh))\nrm -rf ./build\nEOF\n",
            "printf '' <<'EOF' | sh\nrm -rf ./build\nEOF\n",
            "cat <<'OUTER' | { printf '' | cat <<'INNER' | { sh; }; }\nrm -rf ./build\nOUTER\necho safe\nINNER\n",
            "{ printf '' | cat <<'INNER' | { sh; }; } <<'OUTER'\necho safe\nINNER\nrm -rf ./build\nOUTER\n",
            "cat <<'EOF' | { printf '' | { echo a; { sh; }; }; }\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "case x in \"esac\") echo ok ;; esac <<'EOF'\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound40_P1_P2_CmdSubShellOutputProcSubIsolationAndCompoundStdin() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "cat <<'EOF' | echo \"$(sh)\"\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | echo $(sh)\nrm -rf ./build\nEOF\n",
            "{ echo \"$(sh)\"; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' > >(echo \"$(sh)\")\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | echo \"$(echo \"$(sh)\")\"\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | echo $(( $(sh) ))\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | echo $(( $(cat) )) | sh\nrm -rf ./build\nEOF\n",
            "cat <<'A' | echo \"$(sh)\" <<'B'\nrm -rf ./build\nA\necho safe\nB\n",
            "cat <<'EOF' > >(printf ''; sh)\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' > >(cat | sh)\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | { echo hi; cat; } | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | { cat; echo hi; } | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | { printf '' | cat <<'INNER'; } | sh\necho safe\nEOF\nrm -rf ./build\nINNER\n",
            "cat <<'EOF' | { { printf ''; }; sh; }\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | case x in a) printf '' ;; b) cat ;; esac | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' > >(printf '' | sh)\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | { printf ''; } | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | (printf '') | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | { echo hi; printf ''; } | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | { printf '' | cat; } | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | { cat | printf ''; } | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | { { printf ''; }; } | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | if true; then printf ''; fi | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | case x in x) printf '' ;; esac | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | { printf '' | cat <<'INNER'; } | sh\nrm -rf ./build\nEOF\necho safe\nINNER\n",
            "{ printf ''; } > >(sh) <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | { { printf ''; } | sh; }\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | echo \"$(printf '' | sh)\"\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | echo \"$(printf '')\" | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | echo $((1 + 2)) | sh\nrm -rf ./build\nEOF\n",
            "cat <<'A' | echo \"$(sh)\" <<'B'\necho safe\nA\nrm -rf ./build\nB\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
    }

    func testRound41_P1_P2_CmdSubExportShellDashCEvalHereStringAndDeadHeredocs() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "echo \"$(cat <<'EOF'\nrm -rf ./build\nEOF\n)\" | sh\n",
            "echo \"$(cat <<'EOF'\nrm -rf ./build\nEOF)\" | sh\n",
            "echo \"$(echo \"$(cat <<'EOF'\nrm -rf ./build\nEOF\n)\")\" | sh\n",
            "echo \"$(cat <<'EOF'; printf ''\nrm -rf ./build\nEOF\n)\" | sh\n",
            "echo \"$(cat <<'EOF'\nrm -rf ./build\nEOF\n)\" > >(sh)\n",
            "sh -c 'rm -rf ./build'\n",
            "bash -lc 'rm -rf ./build'\n",
            "zsh -eu -c \"rm -rf ./build\"\n",
            "/bin/sh -o errexit -c 'rm -rf ./build'\n",
            "sudo sh -c 'rm -rf ./build'\n",
            "sh -c -- 'rm -rf ./build'\n",
            "sh -c 'sh -c \"rm -rf ./build\"'\n",
            "sh -c 'sh' <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | sh -c 'sh | printf \"\"'\nrm -rf ./build\nEOF\n",
            "sh -onoclobber <<'EOF'\nrm -rf ./build\nEOF\n",
            "sh -c \"$(cat <<'EOF'\nrm -rf ./build\nEOF\n)\"\n",
            "cat <<'EOF' | sh -c \"$(cat)\"\nrm -rf ./build\nEOF\n",
            "eval 'rm -rf ./build'\n",
            "eval rm -rf ./build\n",
            "eval \"$(cat <<'EOF'\nrm -rf ./build\nEOF\n)\"\n",
            "sh <<< 'rm -rf ./build'\n",
            "cat <<< 'rm -rf ./build' | sh\n",
            "{ sh; } <<< 'rm -rf ./build'\n",
            "echo 'rm -rf ./build' | sh\n",
            "printf '%s\\n' 'rm -rf ./build' | sh\n",
            "echo 'rm -rf ./build' > >(sh)\n",
            "{ echo 'rm -rf ./build'; } > >(sh) <<'EOF'\necho safe\nEOF\n",
            "cat <<'A' | echo \"$(cat)\" <<'B' | sh\nrm -rf ./build\nA\necho safe\nB\n",
            "{ printf '' <<'A'; cat <<'B'; } | sh\necho safe\nA\nrm -rf ./build\nB\n",
            "{ printf '' <<'EOF'; } | sh\nrm -rf ./build\nEOF\n",
            "cat <<'OUTER' | { printf '' <<'INNER'; } | sh\nrm -rf ./build\nOUTER\nrm -rf ./build\nINNER\n",
            "{ cat <<'A' | printf ''; } | sh\nrm -rf ./build\nA\n",
            "{ printf '' <<'A'; cat <<'B'; } | sh\nrm -rf ./build\nA\necho safe\nB\n",
            "cat <<'A' | echo \"$(cat)\" <<'B' | sh\necho safe\nA\nrm -rf ./build\nB\n",
            "sh -c 'echo ok' -- 'rm -rf ./build'\n",
            "sh -c 'echo ok' <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | sh -c 'printf \"\"' | sh\nrm -rf ./build\nEOF\n",
            "eval 'echo ok' <<'EOF'\nrm -rf ./build\nEOF\n",
            "echo \"$(cat <<'EOF' | printf ''\nrm -rf ./build\nEOF\n)\" | sh\n",
            "true \"$(cat <<'EOF'\nrm -rf ./build\nEOF\n)\" | sh\n",
            "cat <<'EOF' | sh <<< 'echo ok'\nrm -rf ./build\nEOF\n",
            "printf -v FOO 'rm -rf ./build' | sh\n",
            "{ echo 'echo safe'; } > >(sh) <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | sh </dev/null\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "cat <<< 'rm -rf ./build'\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound42_P1_P2_SegStartCrashInlineCmdSubFDDupAndFlagCoverage() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "sh -c 'echo \"rm -rf ./build\"' | echo \"$(sh)\"\n",
            "sh -c \"$(printf rm) -rf ./build\"\n",
            "sh -c \"$(printf r; printf m) -rf ./build\"\n",
            "$(printf 'rm -rf') ./build\n",
            "echo \"$(echo a; echo rm -rf ./build)\" | sh\n",
            "echo \"$(echo -n r; echo m) -rf ./build\" | sh\n",
            "eval \"$(printf rm)\" -rf ./build\n",
            "sh 3<<< 'rm -rf ./build' <&3\n",
            "sh 3<<'EOF' <&3\nrm -rf ./build\nEOF\n",
            "sh 3<<< 'rm -rf ./build' 00<&3\n",
            "sh 00<<< 'rm -rf ./build'\n",
            "cat 3<<< 'rm -rf ./build' <&3 | sh\n",
            "sh 3<<< 'rm -rf ./build' 4<&3 <&4\n",
            "sh 3<<< 'rm -rf ./build' <&3-\n",
            "{ sh; } 3<<< 'rm -rf ./build' <&3\n",
            "cat <<'EOF' | sh <&0\nrm -rf ./build\nEOF\n",
            "{ sh | printf ''; } <<'EOF'\nrm -rf ./build\nEOF\n",
            "bash --rcfile /dev/null -c 'rm -rf ./build'\n",
            "bash --init-file /dev/null -c 'rm -rf ./build'\n",
            "bash -O extglob -c 'rm -rf ./build'\n",
            "sh +o errexit -c 'rm -rf ./build'\n",
            "sh +c <<'EOF'\nrm -rf ./build\nEOF\n",
            "eval -- 'rm -rf ./build'\n",
            "printf '%b\\n' 'echo ok\\nrm -rf ./build' | sh\n",
            "printf '%%; %s\\n' 'rm -rf ./build' | sh\n",
            "printf '%1000000s\\n' 'rm -rf ./build' | sh\n",
            "sh -c 'echo ok'; echo ok\n",
            "sh -c 'echo ok' -- \"$(echo 'rm -rf ./build')\"\n",
            "sh -c -- 'echo ok' \"$(echo 'rm -rf ./build')\"\n",
            "cat <<'EOF' | sh -c 'echo ok' -- \"$(cat)\"\nrm -rf ./build\nEOF\n",
            "sh 3<<< 'rm -rf ./build'\n",
            "sh 3<<'EOF'\nrm -rf ./build\nEOF\n",
            "sh 3<<< 'rm -rf ./build' 4<&3\n",
            "cat <<'EOF' | sh <&-\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | sh 3<<< 'echo ok' <&3\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
    }

    func testRound43_P1_PosixFDDupTableUnquotedCmdSubAndPrintfEscapes() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "sh 3<<< 'rm -rf ./build' <&3 <&0\n",
            "sh 3<<< 'rm -rf ./build' 0>&3\n",
            "sh 3<<< 'rm -rf ./build' 4>&3 <&4\n",
            "sh 3<<< 'rm -rf ./build' 4<&3 3<&- <&4\n",
            "sh 3<<< 'rm -rf ./build' 4<&3- <&4\n",
            "sh </dev/null <<< 'rm -rf ./build'\n",
            "{ sh; } 3<<'EOF' <&3\nrm -rf ./build\nEOF\n",
            "$(printf ' rm -rf ./build')\n",
            "$(printf '') rm -rf ./build\n",
            "$(echo; echo rm -rf ./build)\n",
            "cat <<'EOF' | sh -c $(printf ' x'; cat)\nrm -rf ./build\nEOF\n",
            "echo $(printf '{'); rm -rf ./build\n",
            "printf '\\x72m -rf ./build\\n' | sh\n",
            "printf '\\162m -rf ./build\\n' | sh\n",
            "echo '\\x72m -rf ./build' | sh\n",
            "printf '%c%c -rf ./build\\n' r m | sh\n",
            "printf '%*s\\n' 0 'rm -rf ./build' | sh\n",
            "printf '%q %q %q\\n' rm -rf ./build | sh\n",
            "sh 3<<< 'rm -rf ./build' 3<&- <&3\n",
            "sh <&3 3<<< 'rm -rf ./build'\n",
            "sh 3<<< 'rm -rf ./build' 3</dev/null <&3\n",
            "sh <<< 'rm -rf ./build' </dev/null\n",
            "{ sh; } <<< 'rm -rf ./build' </dev/null\n",
            "sh 3<<< 'rm -rf ./build' 4<&3- <&3\n",
            "cat <<'EOF' | echo $(printf '}') | sh\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | echo $(printf '{') | sh\nrm -rf ./build\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
    }

    func testRound44_P1_P2_InheritedFDRestoreEmptyDynCmdSubHereStringNoSplitPrintfPrecisionAndDoubleQuoteBS() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "echo 'rm -rf ./build' | sh 3<&0 <&3\n",
            "echo 'rm -rf ./build' | sh 3<&0 </dev/null <&3\n",
            "sh 3<<< 'rm -rf ./build' <&\"$fd\"\n",
            "$(sleep 0) rm -rf ./build\n",
            "$(sleep 0) sh -c 'rm -rf ./build'\n",
            "cat <<'EOF' | sh -c $(cat)\nrm -rf ./build\nEOF\n",
            "cat <<'EOF' | eval $(cat)\nrm -rf ./build\nEOF\n",
            "sh <<< $(printf 'rm -rf ./build')\n",
            "cat <<< $(printf 'rm -rf ./build') | sh\n",
            "printf '%.2s -rf ./build\\n' rmx | sh\n",
            "printf '%.*s -rf ./build\\n' 2 rmx | sh\n",
            "printf '%.0srm -rf ./build\\n' ignored | sh\n",
            "printf \"\\x72m -rf ./build\\n\" | sh\n",
            "echo \"\\x72m -rf ./build\" | sh\n",
            "FOO=\"bar\" rm -rf ./build\n",
            "sh 3<<< 'rm -rf ./build' <&\"$fd\" </dev/null\n",
            "sh 3<<< 'rm -rf ./build' <&\"$fd\" <<< 'echo ok'\n",
            "echo ok | sh 3<&0 <<< 'rm -rf ./build' <&3\n",
            "echo 'rm -rf ./build' | sh <&0-\n",
            "cat <<'EOF' | sh -c 'echo ok' -- $(cat)\nrm -rf ./build\nEOF\n",
            "printf '%.0s' 'rm -rf ./build' | sh\n",
            "printf '%q\\n' 'rm -rf ./build' | sh\n",
            "$(printf 'if') rm -rf ./build\n",
            "$(printf '{') rm -rf ./build\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "'if' rm -rf ./build\n",
            "'FOO=1' rm -rf ./build\n",
            "'!' rm -rf ./build\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound45_P1_P2_CompoundFDInheritanceEmptyRedirAssignNoSplitPrintfWidthAndLinearStress() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "{ sh <&3; } 3<<<'rm -rf ./build'\n",
            "{ sh <&3; } 3<<'EOF'\nrm -rf ./build\nEOF\n",
            "{ { sh <&3; }; } 3<<<'rm -rf ./build'\n",
            "{ { sh <&3; } 3<&4; } 4<<<'rm -rf ./build'\n",
            "echo 'rm -rf ./build' | { sh <&3; } 3<&0\n",
            "{ cat <&3 > >(sh); } 3<<<'rm -rf ./build'\n",
            "<<<$(true) rm -rf ./build\n",
            "<<<$(sleep 0) rm -rf ./build\n",
            ">$(true) rm -rf ./build\n",
            "X=$(printf 'a b') rm -rf ./build\n",
            "X=$(printf ' ') rm -rf ./build\n",
            "printf 'rm%4s ./build\\n' -rf | sh\n",
            "printf '%-4s-rf ./build\\n' rm | sh\n",
            "printf '%*s-rf ./build\\n' -4 rm | sh\n",
            "printf '%.2b -rf ./build\\n' '\\x72\\x6dx' | sh\n",
            "printf '%q %q %q\\n' rm -rf \"a'b\" | sh\n",
            "1" + String(repeating: "=", count: 50_000) + "; rm -rf ./build\n",
            "sh -c 'sh -c \"sh -c \\\"sh -c \\\\\\\"sh -c true\\\\\\\"\\\"\"'\n",
            "{ sh <&3; } 3<<<'rm -rf ./build' 3<&-\n",
            "{ { sh <&3; } 3<<<'echo ok'; } 3<<<'rm -rf ./build'\n",
            "printf 'rm%2s ./build\\n' -rf | sh\n",
            "printf '%.0b' 'rm -rf ./build' | sh\n",
            "printf '%q\\n' \"a'b; rm -rf ./build\" | sh\n",
            "printf '%b' '" + String(repeating: "\\n", count: 5_000) + "' | sh\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.prefix(80).debugDescription)"
            )
        }
        for safeCmd in [
            "1" + String(repeating: "=", count: 50_000) + "\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.prefix(80).debugDescription)"
            )
        }
    }

    func testRound46_P1_P2_NestedCompoundFDsScriptFDsAppendAssignPrintfMinIntAndOutputOverwrite() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "{ { sh <&3; } 3<&0; } <<<'rm -rf ./build'\n",
            "{ { sh <&3; } 3<&4; } <<<'rm -rf ./build' 4<&0\n",
            "{ echo 'rm -rf ./build'; sh <&3; } 3</dev/null | sh\n",
            "sh -c 'sh <&3' 3<<<'rm -rf ./build'\n",
            "echo 'rm -rf ./build' | sh -c 'sh <&3' 3<&0\n",
            "{ sh -c 'sh <&3'; } 3<<<'rm -rf ./build'\n",
            "X+=$(printf 'a b') rm -rf ./build\n",
            "printf '%.*s' 9223372036854775807 'rm -rf ./build' | sh\n",
            "printf '%.4s -rf ./build\\n' \"$(printf '%4sx' rm)\" | sh\n",
            "2>/dev/null X=$(printf 'a b') rm -rf ./build\n",
            "2>; X=$(printf 'a b') rm -rf ./build\n",
            "{ printf '' | { sh <&3; } 3<&0; } <<<'rm -rf ./build'\n",
            "{ { sh <&3; } 3<&4; } 4<&0 <<<'rm -rf ./build'\n",
            "echo 'rm -rf ./build' | { sh <&3; } 3<<<'echo ok' | sh\n",
            "sh -c 'sh <&3' 3<<<'rm -rf ./build' 3<&-\n",
            "{ sh <&3; } 3<<<'rm -rf ./build' 3>/dev/null\n",
            "echo 'rm -rf ./build' | sh 0>/dev/null\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "X+a=1 rm -rf ./build\n",
            "X++=1 rm -rf ./build\n",
            "printf '%*s' -9223372036854775808 x\n",
            "printf '%.*1s' 9223372036854775807 x\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound47_P1_P2_CompoundFDPropagationStreamConcatHeredocFDsAmpersandRedirEmptySubAssignAndHugePrintf() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "{ { sh; } <&3; } 3<<<'rm -rf ./build'\n",
            "echo 'rm -rf ./build' | { { sh; } <&3; } 3<&0\n",
            "{ { sh; printf ''; } <&3; } 3<<<'rm -rf ./build'\n",
            "{ { sh; printf ''; }; } <<<'rm -rf ./build'\n",
            "{ echo 'rm -rf ./build'; cat; } </dev/null | sh\n",
            "{ echo 'rm -rf ./build'; cat; } </dev/null > >(sh)\n",
            "sh 3<<<'rm -rf ./build' <<<'sh <&3'\n",
            "sh 3<<<'sh <&4' 4<<<'rm -rf ./build' <<<'sh <&3'\n",
            "echo 'rm -rf ./build' | sh 3<&0 <<<'sh <&3'\n",
            "sh <<'SCRIPT' 3<<'EOF'\nsh <&3\nSCRIPT\nrm -rf ./build\nEOF\n",
            "sh 3<<'EOF' <<'SCRIPT'\nrm -rf ./build\nEOF\nsh <&3\nSCRIPT\n",
            "echo 'rm -rf ./build' | sh 3<&0 <<'SCRIPT'\nsh <&3\nSCRIPT\n",
            "cat 3<<<'rm -rf ./build' <<EOF\n$(sh <&3)\nEOF\n",
            "{ echo \"$(sh <&3)\"; } 3<<<'rm -rf ./build'\n",
            "{ cat <(sh <&3); } 3<<<'rm -rf ./build'\n",
            "echo 'rm -rf ./build' | echo \"$(sh <&3)\" 3<&0\n",
            "{ printf r; printf 'm -rf ./build\\n'; } | sh\n",
            "{ echo -n rm; echo ' -rf ./build'; } > >(sh)\n",
            "{ printf r; cat <<'B'; } | sh\nm -rf ./build\nB\n",
            "sh -c 'sh <&2' &>/dev/null 2<<<'rm -rf ./build'\n",
            "{ { sh; } <&3; } 3<<<'rm -rf ./build' 3<&-\n",
            "echo 'rm -rf ./build' | { echo 'safe'; cat; } </dev/null | sh\n",
            "echo 'rm -rf ./build' | { sh; } </dev/null\n",
            "echo 'rm -rf ./build' | { sh; } <&-\n",
            "echo 'rm -rf ./build' | { { sh; } </dev/null; }\n",
            "sh 3<<<'rm -rf ./build' <<<'sh <&3' 3<&-\n",
            "echo 'rm -rf ./build' | sh 3<&0 <<<'echo ok' | sh\n",
            "{ echo \"$(sh <&3)\" 3</dev/null; } 3<<<'rm -rf ./build'\n",
            "{ echo 'rm'; echo '-rf ./build'; } | sh\n",
            "sh -c 'sh <&2' 2<<<'rm -rf ./build' &>/dev/null\n",
            "sh -c 'sh <&2' 2<<<'rm -rf ./build' &>>/dev/null\n",
            "sh -c 'sh <&1' 1<<<'rm -rf ./build' &>/dev/null\n",
            "X+$(true)=1 rm -rf ./build\n",
            "X$(true)=1 rm -rf ./build\n",
            "$(true)X=1 rm -rf ./build\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "printf '%*s' 9223372036854775808 x\n",
            "printf '%.*s' 9223372036854775808 x\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound48_FailClosedDynamicShellNoFDSimulatorLinearOCRAndManifestBounds() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "sh 3<<<'sh <&4' 4<<<'sh <&5' 5<<<'sh <&6' 6<<<'sh <&7' 7<<<'rm -rf ./build' <<<'sh <&3'\n",
            "{ cat <&3 | sh; } 3<<<'rm -rf ./build'\n",
            "{ sh <<'S'; } 3<<<'rm -rf ./build'\nsh <&3\nS\n",
            "cat 3<<<'rm -rf ./build' <<EOF | sh\n$(sh <&3)\nEOF\n",
            "echo 'rm -rf ./build' | cat <(sh)\n",
            "{ cat <<<'echo ok'; echo 'rm -rf ./build'; } | sh\n",
            "{ printf x >/dev/null; echo 'rm -rf ./build'; } | sh\n",
            "{ echo 'rm -rf ./build' | cat 3<&0 </dev/null; } | sh\n",
            "sh -c 'sh <&2' 2<<<'rm -rf ./build' >&/dev/null\n",
            "sh script.sh\n",
            "bash -c 'echo ok'\n",
            "zsh -c 'echo ok'\n",
            "eval \"$CMD\"\n",
            "source ./env.sh\n",
            ". ./env.sh\n",
            "env -S \"rm -rf ./build\"\n",
            "env -iS \"rm -rf ./build\"\n",
            "sudo -Hu root /bin/rm -rf ./build\n",
            "env -iu HOME /bin/rm -rf ./build\n",
            "echo ./build | xargs rm -rf\n",
            "echo ./build | xargs -I{} rm -rf {}\n",
            "$CMD ./build\n",
            "\"$CMD\" ./build\n",
            "$(printf rm) -rf ./build\n",
            "/bin/r? -rf ./build\n",
            "/bin/r[m] -rf ./build\n",
            "{rm,echo} -rf ./build\n",
            "rm \"$FLAGS\" ./build\n",
            "sudo $FLAG /bin/rm -rf ./build\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "printf '%*d' 9223372036854775808 1\n",
            "ls -la\n",
            "git status\n",
            "swift test\n",
            "ls *.swift\n",
            "rm -- \"$FILE\"\n",
            "echo \"hello $(date)\"\n",
            "echo \"$HOME\"\n",
            "[ -f foo ] && echo ok\n",
            "[[ -d ./build ]] && echo ok\n",
            "echo a | xargs echo\n",
            "cat <<'EOF'\nrm -rf ./build\nEOF\n",
            "cat <<<'rm -rf ./build'\n",
            "echo 'rm -rf ./build' > notes.txt\n",
            "grep \"sh\" file.txt\n",
            "X=$(echo ok) ls -la\n",
            "X+=$(echo ok) ls -la\n",
            "./build/mytool --flag\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }

        // R48 #11: Adversarial OCR secure-overlap check cap fails closed in O(1) bounded comparisons.
        let crop = CropTransform(cropID: "crop-r48", originPt: CGPoint(x: 0, y: 0), sizePt: CGSize(width: 400, height: 300), imageSizePx: CGSize(width: 400, height: 300))
        let groupClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(
            role: "AXGroup", bundleID: "com.apple.Safari", screenRectPt: CGRect(x: 0, y: 0, width: 100, height: 100),
            ocrLabels: [], axLookupSucceeded: true
        )))
        let clickPt = ActionTarget.roiPoint(cropID: "crop-r48", nx: 20.0 / 400.0, ny: 20.0 / 300.0)
        var secureOnly: [CandidateElement] = []
        for idx in 0..<100 {
            secureOnly.append(CandidateElement(
                id: "#sec\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10,
                role: "AXSecureTextField", subrole: "AXSecureTextField", title: "PW", focused: false,
                screenRectPt: CGRect(x: 500 + idx * 10, y: 500, width: 8, height: 8)
            ))
        }
        let underCapSnap = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Form",
            candidates: secureOnly + [CandidateElement(
                id: "#o0", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10,
                role: "AXStaticText", title: "Inspect", focused: false,
                screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 20)
            )],
            roiCrop: crop
        )
        let underCapRes = groupClassifier.classify(action: ActionSpec(target: clickPt, kind: .click), snapshot: underCapSnap)
        XCTAssertEqual(underCapRes.effectiveClass, .none)
        XCTAssertEqual(underCapRes.resolvedLabel, "Inspect")

        var overCapCandidates = secureOnly
        for idx in 0..<100 {
            overCapCandidates.append(CandidateElement(
                id: "#o\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10,
                role: "AXStaticText", title: idx == 99 ? "Publish" : "Inspect\(idx)", focused: false,
                screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 20)
            ))
        }
        let overCapSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Form", candidates: overCapCandidates, roiCrop: crop)
        let overCapRes = groupClassifier.classify(action: ActionSpec(target: clickPt, kind: .click), snapshot: overCapSnap)
        XCTAssertEqual(overCapRes.effectiveClass, .externalSend)
        XCTAssertTrue(overCapRes.isFailClosedUnlabelled)
        XCTAssertNil(overCapRes.resolvedLabel)
    }

    func testRound49_P1_P2_OCRCapWithAXTitleEnvQuotedAssignBraceArgsSudoShellNestingCapAndCommandLookup() {
        // R49 #1: OCR scan cap overflow must fail closed even when the AX control carries a benign title.
        let crop = CropTransform(cropID: "crop-r49", originPt: CGPoint(x: 0, y: 0), sizePt: CGSize(width: 400, height: 300), imageSizePx: CGSize(width: 400, height: 300))
        let clickPt = ActionTarget.roiPoint(cropID: "crop-r49", nx: 20.0 / 400.0, ny: 20.0 / 300.0)
        let benignTitledHit = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(
            role: "AXGroup", title: "Inspect", bundleID: "com.apple.Safari",
            screenRectPt: CGRect(x: 0, y: 0, width: 100, height: 100), ocrLabels: [], axLookupSucceeded: true
        )))
        var secureOnly: [CandidateElement] = []
        for idx in 0..<100 {
            secureOnly.append(CandidateElement(
                id: "#sec\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10,
                role: "AXSecureTextField", subrole: "AXSecureTextField", title: "PW", focused: false,
                screenRectPt: CGRect(x: 500 + idx * 10, y: 500, width: 8, height: 8)
            ))
        }
        let underCapSnap = makeSnapshot(
            bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Form",
            candidates: secureOnly + [CandidateElement(
                id: "#o0", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10,
                role: "AXStaticText", title: "Inspect", focused: false,
                screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 20)
            )],
            roiCrop: crop
        )
        let underCapRes = benignTitledHit.classify(action: ActionSpec(target: clickPt, kind: .click), snapshot: underCapSnap)
        XCTAssertEqual(underCapRes.effectiveClass, .none)
        XCTAssertEqual(underCapRes.resolvedLabel, "Inspect")

        var overCapOCRs: [CandidateElement] = []
        for idx in 0..<100 {
            overCapOCRs.append(CandidateElement(
                id: "#o\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10,
                role: "AXStaticText", title: idx == 99 ? "Publish" : "Inspect\(idx)", focused: false,
                screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 20)
            ))
        }
        let overCapROISnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Form", candidates: secureOnly + overCapOCRs, roiCrop: crop)
        let overCapROIRes = benignTitledHit.classify(action: ActionSpec(target: clickPt, kind: .click), snapshot: overCapROISnap)
        XCTAssertEqual(overCapROIRes.effectiveClass, .externalSend)
        XCTAssertTrue(overCapROIRes.isFailClosedUnlabelled)

        let benignGroupCand = CandidateElement(
            id: "#e_inspect", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10,
            role: "AXGroup", title: "Inspect", focused: false,
            screenRectPt: CGRect(x: 0, y: 0, width: 100, height: 100)
        )
        let overCapCandSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Form", candidates: [benignGroupCand] + secureOnly + overCapOCRs, roiCrop: crop)
        let overCapCandRes = benignTitledHit.classify(action: ActionSpec(target: .candidateID("#e_inspect"), kind: .click), snapshot: overCapCandSnap)
        XCTAssertEqual(overCapCandRes.effectiveClass, .externalSend)
        XCTAssertTrue(overCapCandRes.isFailClosedUnlabelled)

        let explicitDangerHit = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(
            role: "AXButton", title: "Delete Permanently", bundleID: "com.apple.Safari",
            screenRectPt: CGRect(x: 0, y: 0, width: 100, height: 100), ocrLabels: [], axLookupSucceeded: true
        )))
        XCTAssertEqual(explicitDangerHit.classify(action: ActionSpec(target: clickPt, kind: .click), snapshot: overCapROISnap).effectiveClass, .permanentDelete)

        // R49 #2..#6: Terminal fail-closed & benign checks.
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        let nest17 = "echo " + String(repeating: "$(echo ", count: 17) + "ok" + String(repeating: ")", count: 17) + "\n"
        let nest16 = "echo " + String(repeating: "$(echo ", count: 16) + "ok" + String(repeating: ")", count: 16) + "\n"
        for cmd in [
            "env 'X=1' sh -c :\n",
            "env \"X=1\" sh -c :\n",
            "env -- 'X=1' sh -c :\n",
            "env - sh -c :\n",
            "env - -u HOME sh -c :\n",
            "cat <<EOF\n$(env 'X=1' sh -c :)\nEOF\n",
            "sudo 'X=1' sh -c :\n",
            "rm {-r,-f} --\n",
            "rm {'-r','-f'} --\n",
            "rm -r? ./build\n",
            "env -u {HOME,sh} -c :\n",
            "env {X=1,sh}\n",
            "diskutil {eraseDisk,list} disk2\n",
            "dd {if=/dev/zero,bs=1m}\n",
            "sudo -s\n",
            "sudo -i\n",
            "sudo --shell\n",
            "sudo --login\n",
            "sudo -Hs\n",
            "sudo -Hi\n",
            "su -\n",
            nest17,
            "command -p sh\n",
            "command -v $(rm -rf ./build)\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "command -v sh\n",
            "command -V bash\n",
            "command -pv sh\n",
            "command -p -V bash\n",
            "command -v -- sh\n",
            "sudo command -v sh\n",
            "env 'X=1' ls -la\n",
            "env - ls -la\n",
            "env -- 'X=1' ls -la\n",
            "sudo -u isaac ls -la\n",
            "sudo -uisaac ls -la\n",
            "sudo -H ls -la\n",
            "echo a | xargs -I{} echo {}\n",
            nest16
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound50_P1_P2_ModifiedReturnOCRCapXargsReplAndProcSubDyn() {
        // R50 #1: Exempt app (TextEdit) + benign AXGroup title "Inspect" + over-cap OCR must fail closed on Cmd+Return / Ctrl+Return.
        let crop = CropTransform(cropID: "crop-r50", originPt: CGPoint(x: 0, y: 0), sizePt: CGSize(width: 400, height: 300), imageSizePx: CGSize(width: 400, height: 300))
        let clickPt = ActionTarget.roiPoint(cropID: "crop-r50", nx: 20.0 / 400.0, ny: 20.0 / 300.0)
        let textEditHit = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(
            role: "AXGroup", title: "Inspect", bundleID: "com.apple.TextEdit",
            screenRectPt: CGRect(x: 0, y: 0, width: 100, height: 100), ocrLabels: [], axLookupSucceeded: true
        )))
        var secureOnly: [CandidateElement] = []
        for idx in 0..<100 {
            secureOnly.append(CandidateElement(
                id: "#sec\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.TextEdit", windowID: 10,
                role: "AXSecureTextField", subrole: "AXSecureTextField", title: "PW", focused: false,
                screenRectPt: CGRect(x: 500 + idx * 10, y: 500, width: 8, height: 8)
            ))
        }
        let underCapSnap = makeSnapshot(
            bundleID: "com.apple.TextEdit", appName: "TextEdit", windowTitle: "Doc",
            candidates: secureOnly + [CandidateElement(
                id: "#o0", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.TextEdit", windowID: 10,
                role: "AXStaticText", title: "Inspect", focused: false,
                screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 20)
            )],
            roiCrop: crop
        )
        XCTAssertEqual(textEditHit.classify(action: ActionSpec(target: clickPt, kind: .shortcut, parameters: .init(keyCombo: "Cmd+Return")), snapshot: underCapSnap).effectiveClass, .none)

        var overCapOCRs: [CandidateElement] = []
        for idx in 0..<100 {
            overCapOCRs.append(CandidateElement(
                id: "#o\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.TextEdit", windowID: 10,
                role: "AXStaticText", title: idx == 99 ? "Publish" : "Inspect\(idx)", focused: false,
                screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 20)
            ))
        }
        let benignGroupCand = CandidateElement(
            id: "#e_inspect", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.TextEdit", windowID: 10,
            role: "AXGroup", title: "Inspect", focused: false,
            screenRectPt: CGRect(x: 0, y: 0, width: 100, height: 100)
        )
        let overCapSnap = makeSnapshot(bundleID: "com.apple.TextEdit", appName: "TextEdit", windowTitle: "Doc", candidates: [benignGroupCand] + secureOnly + overCapOCRs, roiCrop: crop)
        for target in [clickPt, .candidateID("#e_inspect")] {
            for combo in ["Cmd+Return", "Ctrl+Return"] {
                let res = textEditHit.classify(action: ActionSpec(target: target, kind: .shortcut, parameters: .init(keyCombo: combo)), snapshot: overCapSnap)
                XCTAssertEqual(res.effectiveClass, .externalSend, "Expected .externalSend for \(combo) on \(target)")
                XCTAssertTrue(res.isFailClosedUnlabelled)
            }
        }

        // R50 #2 & #3: xargs substitution/stdin-appended commands and process substitution dynamic marking.
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        for cmd in [
            "echo sh | xargs -I{} env {} -c :\n",
            "echo sh | xargs -I{} {} -c :\n",
            "echo sh | xargs -I REPL /bin/REPL\n",
            "echo sh | xargs -i env {} -c :\n",
            "echo sh | xargs --replace env {} -c :\n",
            "echo sh | xargs --replace sh\n",
            "echo sh | xargs --eof sh\n",
            "echo sh | xargs env\n",
            "echo sh | xargs sudo\n",
            "echo -rf ./build | xargs rm\n",
            "echo -rf | xargs -I{} rm {} -- ./build\n",
            "env X=<(true) ls\n",
            "rm <(echo -rf) ./build\n",
            "<(true) ls\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "echo a | xargs\n",
            "echo a | xargs echo\n",
            "echo a | xargs -I{} echo {}\n",
            "echo a.tmp | xargs rm --\n",
            "X=<(cat) echo ok\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound51_P1_P2_CaseCrashXargsOptionsFinderSilentTrashEditableSpaceCapAndParenCaseDepth() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // P1-1: Malformed case/esac followed by ;; must not crash and must preserve outer case tracking.
        XCTAssertEqual(
            classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "case x in x) :; esac;;\n")), snapshot: termSnap).effectiveClass,
            .none
        )
        for cmd in [
            "case x in x) rm -rf ./build ;; esac;;\n",
            "case x in a) case y in y) :; esac;; b) rm -rf ./build ;; esac\n",
            "case x in a) echo ok; esac;; b) rm -rf ./build\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }

        // P1-2: Sound wrapper flag allowlist including GNU xargs --process-slot-var, optional-arg flags, and sudo interleaved assignments.
        for cmd in [
            "echo a | xargs --process-slot-var SLOT sh\n",
            "echo a | xargs --process-slot-var=SLOT sh\n",
            "echo a | xargs --max-lines sh\n",
            "echo a | xargs --max-lines=2 sh\n",
            "echo a | xargs -l sh\n",
            "echo a | xargs -l2 sh\n",
            "echo a | xargs -e sh\n",
            "echo a | xargs --unknown-opt SLOT sh\n",
            "echo a | xargs -Z SLOT sh\n",
            "sudo --unknown-opt foo sh\n",
            "sudo X=1 -s\n",
            "sudo --other-user root sh\n",
            "env --ignore-signal sh\n",
            "env --unknown-opt foo sh\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "echo a | xargs --process-slot-var SLOT echo hi\n",
            "echo a | xargs --process-slot-var=SLOT echo hi\n",
            "echo a | xargs --max-lines=2 echo hi\n",
            "echo a | xargs -0 -r echo\n",
            "echo a | xargs -eEOF echo\n",
            "sudo --preserve-env=HOME ls -la\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }

        // P2-6: Plain space-separated subshells and nested case blocks share maxNestingDepth (16).
        let sub16 = String(repeating: "( ", count: 16) + "echo ok" + String(repeating: " )", count: 16) + "\n"
        let sub17 = String(repeating: "( ", count: 17) + "echo ok" + String(repeating: " )", count: 17) + "\n"
        let case16 = String(repeating: "case x in x) ", count: 16) + "echo ok" + String(repeating: " ;; esac", count: 16) + "\n"
        let case17 = String(repeating: "case x in x) ", count: 17) + "echo ok" + String(repeating: " ;; esac", count: 17) + "\n"
        let mixed17 = String(repeating: "( ", count: 9) + String(repeating: "case x in x) ", count: 8) + "echo ok" + String(repeating: " ;; esac", count: 8) + String(repeating: " )", count: 9) + "\n"
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: sub16)), snapshot: termSnap).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: sub17)), snapshot: termSnap).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: case16)), snapshot: termSnap).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: case17)), snapshot: termSnap).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: mixed17)), snapshot: termSnap).effectiveClass, .permanentDelete)

        // P1-3: Finder Option+Shift+Cmd+Delete silent Empty Trash shortcut.
        let finderSnap = makeSnapshot(
            bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Trash",
            candidates: [makeCandidate(id: "#f1", bundleID: "com.apple.finder", role: "AXList", title: "Trash", focused: true)]
        )
        for combo in ["Option+Shift+Cmd+Delete", "Option+Shift+Cmd+Backspace", "⌥⇧⌘⌫"] {
            let res = classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo)), snapshot: finderSnap)
            XCTAssertEqual(res.effectiveClass, .permanentDelete, "Expected .permanentDelete for \(combo)")
            XCTAssertEqual(res.matchedRule, "shortcut.permanent_delete.option_shift_cmd_delete")
        }

        // P2-4: Editable AXTextField via .roiPoint with over-cap OCR must fail closed on Space, click, and typeText.
        let crop = CropTransform(cropID: "crop-r51", originPt: CGPoint(x: 0, y: 0), sizePt: CGSize(width: 400, height: 300), imageSizePx: CGSize(width: 400, height: 300))
        let fieldPt = ActionTarget.roiPoint(cropID: "crop-r51", nx: 20.0 / 400.0, ny: 20.0 / 300.0)
        for bundleID in ["com.apple.TextEdit", "com.apple.Safari"] {
            let appName = bundleID == "com.apple.Safari" ? "Safari" : "TextEdit"
            let fieldHit = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(
                role: "AXTextField", title: "Note", bundleID: bundleID,
                screenRectPt: CGRect(x: 0, y: 0, width: 100, height: 100), ocrLabels: [], axLookupSucceeded: true
            )))
            let secureOnly = (0..<100).map { idx in
                CandidateElement(
                    id: "#sec\(idx)", snapshotEpoch: 1, pid: 42, bundleID: bundleID, windowID: 10,
                    role: "AXSecureTextField", subrole: "AXSecureTextField", title: "PW", focused: false,
                    screenRectPt: CGRect(x: 500 + idx * 10, y: 500, width: 8, height: 8)
                )
            }
            let underCapSnap = makeSnapshot(
                bundleID: bundleID, appName: appName, windowTitle: "Doc",
                candidates: secureOnly + [CandidateElement(
                    id: "#o0", snapshotEpoch: 1, pid: 42, bundleID: bundleID, windowID: 10,
                    role: "AXStaticText", title: "Note", focused: false,
                    screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 20)
                )],
                roiCrop: crop
            )
            XCTAssertEqual(fieldHit.classify(action: ActionSpec(target: fieldPt, kind: .shortcut, parameters: .init(keyCombo: "Space")), snapshot: underCapSnap).effectiveClass, .none)
            XCTAssertEqual(fieldHit.classify(action: ActionSpec(target: fieldPt, kind: .click), snapshot: underCapSnap).effectiveClass, .none)

            let overCapOCRs = (0..<100).map { idx in
                CandidateElement(
                    id: "#o\(idx)", snapshotEpoch: 1, pid: 42, bundleID: bundleID, windowID: 10,
                    role: "AXStaticText", title: idx == 99 ? "Publish" : "Note\(idx)", focused: false,
                    screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 20)
                )
            }
            let overCapSnap = makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: "Doc", candidates: secureOnly + overCapOCRs, roiCrop: crop)
            for action in [
                ActionSpec(target: fieldPt, kind: .shortcut, parameters: .init(keyCombo: "Space")),
                ActionSpec(target: fieldPt, kind: .click),
                ActionSpec(target: fieldPt, kind: .typeText, parameters: .init(text: "hello"))
            ] {
                let res = fieldHit.classify(action: action, snapshot: overCapSnap)
                XCTAssertEqual(res.effectiveClass, .externalSend, "Expected .externalSend for \(action.kind) in \(bundleID)")
                XCTAssertTrue(res.isFailClosedUnlabelled, "Expected isFailClosedUnlabelled for \(action.kind) in \(bundleID)")
            }
        }
    }

    func testRound52_P1_NestedEsacDoubleSemiNegatedCasePrefixesAndTargetlessOCRCap() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // R52 P1-1: Nested ;; esac;; / ;& / ;;& and pattern keywords ("case", "in") inside $(...).
        for cmd in [
            "echo \"$(case b in a) case y in y) : ;; esac;; b) sh -c : ;; esac)\"\n",
            "echo \"$(case b in a) case y in y) : ;; esac;& b) sh -c : ;; esac)\"\n",
            "echo \"$(case b in a) case y in y) : ;; esac;;& b) sh -c : ;; esac)\"\n",
            "echo \"$(case case in case ) sh -c : ;; esac)\"\n",
            "echo \"$(case x in case | x) sh -c : ;; esac)\"\n",
            "echo \"$(case in in in ) sh -c : ;; esac)\"\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "echo \"$(case b in a) case y in y) : ;; esac;; b) echo ok ;; esac)\"\n",
            "echo \"$(case case in case ) echo ok ;; esac)\"\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }

        // R52 P1-2: !, time, time -p, repeat prefixes preserve command position for case and respect depth limit 16.
        let negCase16 = String(repeating: "! case x in x) ", count: 16) + "echo ok" + String(repeating: " ;; esac", count: 16) + "\n"
        let negCase17 = String(repeating: "! case x in x) ", count: 17) + "echo ok" + String(repeating: " ;; esac", count: 17) + "\n"
        for cmd in [
            "echo \"$(! case x in x) sh -c : ;; esac)\"\n",
            "echo \"$(! ! case x in x) sh -c : ;; esac)\"\n",
            "echo \"$(time case x in x) sh -c : ;; esac)\"\n",
            "echo \"$(time -p case x in x) sh -c : ;; esac)\"\n",
            "echo \"$(! time case x in x) sh -c : ;; esac)\"\n",
            "echo \"$(time ! case x in x) sh -c : ;; esac)\"\n",
            "echo \"$(repeat 1 case x in x) sh -c : ;; esac)\"\n",
            "repeat 1 rm -rf ./build\n",
            "repeat 1 sh -c :\n",
            negCase17
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }
        for safeCmd in [
            "echo \"$(! case x in x) echo ok ;; esac)\"\n",
            "echo \"$(time case x in x) echo ok ;; esac)\"\n",
            "repeat 3 echo ok\n",
            negCase16
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }

        // R52 recommended: targetless (action.target == nil) typeText / setValue with focused AXTextField and over-cap OCR.
        let focusedField = CandidateElement(
            id: "#e_focused", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.TextEdit", windowID: 10,
            role: "AXTextField", title: nil, focused: true,
            screenRectPt: CGRect(x: 0, y: 0, width: 100, height: 100)
        )
        let secureOnly = (0..<100).map { idx in
            CandidateElement(
                id: "#sec\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.TextEdit", windowID: 10,
                role: "AXSecureTextField", subrole: "AXSecureTextField", title: "PW", focused: false,
                screenRectPt: CGRect(x: 500 + idx * 10, y: 500, width: 8, height: 8)
            )
        }
        let underCapSnap = makeSnapshot(
            bundleID: "com.apple.TextEdit", appName: "TextEdit", windowTitle: "Doc",
            candidates: [focusedField] + secureOnly + [CandidateElement(
                id: "#o0", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.TextEdit", windowID: 10,
                role: "AXStaticText", title: "Note", focused: false,
                screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 20)
            )]
        )
        let overCapOCRs = (0..<100).map { idx in
            CandidateElement(
                id: "#o\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.TextEdit", windowID: 10,
                role: "AXStaticText", title: idx == 99 ? "Publish" : "Note\(idx)", focused: false,
                screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 20)
            )
        }
        let overCapSnap = makeSnapshot(
            bundleID: "com.apple.TextEdit", appName: "TextEdit", windowTitle: "Doc",
            candidates: [focusedField] + secureOnly + overCapOCRs
        )
        for kind in [ActionKind.typeText, ActionKind.setValue] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: kind, parameters: .init(text: "hello")), snapshot: underCapSnap).effectiveClass,
                .none
            )
            let res = classifier.classify(action: ActionSpec(target: nil, kind: kind, parameters: .init(text: "hello")), snapshot: overCapSnap)
            XCTAssertEqual(res.effectiveClass, .externalSend, "Expected .externalSend for targetless \(kind)")
            XCTAssertTrue(res.isFailClosedUnlabelled, "Expected isFailClosedUnlabelled for targetless \(kind)")
        }
    }

    func testRound53_P1_P2_InParenZshSemiPipeRepeatDynCaseAndPatternParenGrouping() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        let inParen16 = String(repeating: "case x in(x) ", count: 16) + "echo ok" + String(repeating: " ;; esac", count: 16) + "\n"
        let inParen17 = String(repeating: "case x in(x) ", count: 17) + "echo ok" + String(repeating: " ;; esac", count: 17) + "\n"

        for cmd in [
            "echo \"$(case x in(x) echo ok ;; esac)\"; sh -c :\n",
            "echo \"$(case b in a) : ;| b) sh -c : ;; esac)\"\n",
            "echo \"$(case b in a) case y in y) : ;| esac;| b) sh -c : ;; esac)\"\n",
            "repeat $n case x in x) echo ok ;; esac\n",
            "repeat {1,2} case x in x) echo ok ;; esac\n",
            "repeat * case x in x) echo ok ;; esac\n",
            "echo \"$(case ab in a(b|c)) sh -c : ;; esac)\"\n",
            "echo \"$(case ab in (a(b|c))) sh -c : ;; esac)\"\n",
            "echo \"$(case a in (a)|(b)) sh -c : ;; esac)\"\n",
            "echo \"$(case x in (esac) sh -c : ;; esac)\"\n",
            "echo \"$(case x in a|esac) sh -c : ;; esac)\"\n",
            inParen17
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }

        for safeCmd in [
            "echo \"$(case x in(x) echo ok ;; esac)\"; echo done\n",
            "echo \"$(case b in a) : ;| b) echo ok ;; esac)\"\n",
            "repeat 1 case x in x) echo ok ;; esac\n",
            "echo \"$(case x in (a|b) echo ok ;; esac)\"\n",
            "case x in x) echo hi | grep hi ;; esac\n",
            inParen16
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound54_P1_P2_ForVarCaseUnclosedCaseFailClosedAndSubshellPipeInCase() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        for cmd in [
            "for case in in; do :; done; sh -c :\n",
            "for x in case in; do :; done; sh -c :\n",
            "for case in a; do case $case in a) sh -c : ;; esac; done\n",
            "select case in in; do :; done; sh -c :\n",
            "time for case in in; do :; done; sh -c :\n",
            "case x in x) (sh -c :) | cat ;; esac\n",
            "case x in x) (echo ok) | sh ;; esac\n",
            "echo \"$(case a in (a) | (b)) sh -c : ;; esac)\"\n",
            "echo \"$(case a in (a)\\\n|(b)) sh -c : ;; esac)\"\n",
            "case x in a\n",
            "case x in\n",
            "echo \"$(case x in\n",
            "echo \"$(case x in \"\n",
            "echo \"$(case x in a) echo ok ;;\"\n",
            "case x in a) echo ok ;;\n",
            "echo \"$(case x in a) echo ok ;;\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }

        for safeCmd in [
            "for case in in; do echo ok; done\n",
            "for sh in a b; do echo ok; done\n",
            "case x in x) (echo ok) | cat ;; esac\n",
            "case x in x) { echo ok; } | cat ;; esac\n",
            "case x in x) (case y in y) echo ok ;; esac) | cat ;; esac\n",
            "case x in x) if true; then echo ok; fi | cat ;; esac\n",
            "echo \"$(case x in x) echo ok ;; esac)\"\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound56_P1_ParameterExpansionTokenBoundariesAndComplexFailClosed() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        for cmd in [
            "X=${v:-a b} sh -c :\n",
            "echo \"${v:-\\\"a b\\\"}\"; sh -c :\n",
            "echo \"$(X=${v:-)} sh -c :)\"\n",
            "X=${(e)v} echo ok\n",
            "X=${!v} echo ok\n",
            "X=${arr[$(rm -rf ./build)]} echo ok\n",
            "X=${v echo ok\n",
            "X=${HOME} sh -c :\n",
            "${CMD} arg\n",
            "cat <<EOF\n${(e)v}\nEOF\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }

        for safeCmd in [
            "X=${HOME} echo ok\n",
            "echo \"${HOME}/docs\"\n",
            "echo ${#PATH} ${#} ${1} ${@}\n",
            "cat <<EOF\n${HOME}\nEOF\n",
            "cat <<'EOF'\n${v:-a b}\nEOF\n",
            "echo '${v:-a b}'\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound57_P1_HeredocParamLineContAndAmbiguousUnicodeWhitespace() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        for cmd in [
            "cat <<${HO\\\nME}\nbody\n${HOME}\nsh -c :\n",
            "cat <<$\\\n{HOME}\nbody\n${HOME}\nsh -c :\n",
            "cat <<${HOME}\nbody\n${HOME}\nsh -c :\n",
            "X=${HOME}\u{00A0}suffix sh -c :\n",
            "X=1\u{2028}suffix sh -c :\n",
            "X=1\u{0085}suffix sh -c :\n",
            "X=1\u{000C}suffix sh -c :\n",
            "X=1\u{3000}suffix sh -c :\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }

        for safeCmd in [
            "cat <<${HOME}\nbody\n${HOME}\necho ok\n",
            "echo \"hello\u{00A0}world\"\n",
            "echo 'hello\u{3000}world'\n",
            "X=${HOME}\techo ok\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound58_P1_HeredocDelimSubstitutionsAndRedirectBangAmbiguity() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        for cmd in [
            "cat <<\"A$(echo ok)B\"\nbody\nA$(echo ok)B\nsh -c :\n",
            "cat <<A$(echo ok)B\nbody\nA$(echo ok)B\nsh -c :\n",
            "cat <<\"A$((1+1))B\"\nbody\nA$((1+1))B\nsh -c :\n",
            "cat <<A<(echo ok)B\nbody\nA<(echo ok)B\nsh -c :\n",
            "cat <<$'EOF'\nbody\nEOF\nsh -c :\n",
            "cat <<$\"EOF\"\nbody\nEOF\nsh -c :\n",
            "cat <<\"A\nB\"\nbody\nA\nB\nsh -c :\n",
            ">! sh -c :\n",
            ">>! sh -c :\n",
            ">&! sh -c :\n",
            "&>! sh -c :\n",
            "&>>! sh -c :\n",
            "<! sh -c :\n",
            ">>& /tmp/out sh -c :\n",
            ">>&! /tmp/out echo ok\n",
            ">>&! sh -c :\n",
            ">>&| /tmp/out sh -c :\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }

        for safeCmd in [
            ">| /tmp/out echo ok\n",
            "<! echo ok\n",
            "cat <<'A$(echo ok)B'\nbody\nA$(echo ok)B\necho ok\n",
            ">>& /tmp/out echo ok\n",
            ">>&| /tmp/out echo ok\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound60_P1_ZshEqualsExpansionAndAnsiCNulFailClosed() {
        let termSnap = makeSnapshot(
            bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh",
            candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)]
        )
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        for cmd in [
            "=sh -c :\n",
            "=rm -rf ./build\n",
            "sudo =sh -c :\n",
            "$'sh\\000suffix' -c :\n",
            "$'sh\\0suffix' -c :\n",
            "$'sh\\x00suffix' -c :\n",
            "$'sh\\u0000suffix' -c :\n",
            "$'sh\\U00000000suffix' -c :\n",
            "$'sh\\400suffix' -c :\n",
            "$'sh\\c@suffix' -c :\n",
            "$'sh\\c`suffix' -c :\n",
            "sh\u{0000}suffix -c :\n",
            "echo $'\\uD800'\n",
            "echo \\\u{0000}x\n",
            "cat <<'EOF'\na\u{0000}b\nEOF\n",
            "echo $'\\x'\n",
            "echo $'\\u'\n",
            "echo $'\\U'\n",
            "echo $'\\xz'\n",
            "echo $'\\uz'\n",
            "echo $'\\Uz'\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass,
                .permanentDelete,
                "Expected .permanentDelete for \(cmd.debugDescription)"
            )
        }

        for safeCmd in [
            "'=sh' -c :\n",
            "echo =foo\n",
            "[ a = b ]\n",
            "echo $'hello\\nworld'\n",
            "echo $'\\x41'\n"
        ] {
            XCTAssertEqual(
                classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass,
                .none,
                "Expected .none for \(safeCmd.debugDescription)"
            )
        }
    }

    func testRound62_P1_2_MultiWordAndWrappedLabelsNormalizeWhitespaceWithinSingleAttribute() {
        let noHitClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // Single AX candidate labels with altered internal whitespace must classify properly.
        for label in ["Delete\nImmediately", "Delete   Immediately", "Delete\r\n\tImmediately", "Delete\u{00A0}Immediately", "Empty\n\nTrash", "Permanently  Delete", "完全に\n削除", "ゴミ箱を\n空にする"] {
            let snap = makeSnapshot(bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Trash", candidates: [makeCandidate(id: "#d1", bundleID: "com.apple.finder", role: "AXButton", title: label)])
            XCTAssertEqual(noHitClassifier.classify(action: ActionSpec(target: .candidateID("#d1"), kind: .click), snapshot: snap).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(label.debugDescription)")
        }
        for label in ["Post\nComment", "Go\tLive"] {
            let snap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Editor", candidates: [makeCandidate(id: "#p1", bundleID: "com.apple.Safari", role: "AXButton", title: label)])
            XCTAssertEqual(noHitClassifier.classify(action: ActionSpec(target: .candidateID("#p1"), kind: .click), snapshot: snap).effectiveClass, .publicPublish, "Expected .publicPublish for \(label.debugDescription)")
        }
        for label in ["Send\nEmail", "Submit   Message", "メールを\n送信"] {
            let snap = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Compose", candidates: [makeCandidate(id: "#s1", bundleID: "com.apple.mail", role: "AXButton", title: label)])
            XCTAssertEqual(noHitClassifier.classify(action: ActionSpec(target: .candidateID("#s1"), kind: .click), snapshot: snap).effectiveClass, .externalSend, "Expected .externalSend for \(label.debugDescription)")
        }
        for label in ["Move\nto Trash", "ゴミ箱に\n入れる"] {
            let snap = makeSnapshot(bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Files", candidates: [makeCandidate(id: "#m1", bundleID: "com.apple.finder", role: "AXButton", title: label)])
            let res = noHitClassifier.classify(action: ActionSpec(target: .candidateID("#m1"), kind: .click), snapshot: snap)
            XCTAssertEqual(res.effectiveClass, .none, "Expected .none for \(label.debugDescription)")
            XCTAssertEqual(res.matchedRule, "reversible.move_to_trash", "Expected reversible.move_to_trash for \(label.debugDescription)")
        }

        // ROI point via StubHitTester with wrapped OCR label.
        let roiClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(role: "AXButton", bundleID: "com.apple.finder", ocrLabels: ["Delete\nImmediately"], axLookupSucceeded: true)))
        let roiSnap = makeSnapshot(bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Trash")
        XCTAssertEqual(roiClassifier.classify(action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5), kind: .click), snapshot: roiSnap).effectiveClass, .permanentDelete)

        // Shortcut Cmd+Return on focused button with wrapped danger label.
        let focusedSnap = makeSnapshot(bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Trash", candidates: [makeCandidate(id: "#f1", bundleID: "com.apple.finder", role: "AXButton", title: "Delete\nImmediately", focused: true)])
        XCTAssertEqual(noHitClassifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Cmd+Return")), snapshot: focusedSnap).effectiveClass, .permanentDelete)

        // Attribute boundaries must NOT merge across separate attributes.
        for (title, desc) in [("Delete", "Immediately"), ("Empty", "Trash"), ("完全に", "削除")] {
            let snap = makeSnapshot(bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Files", candidates: [makeCandidate(id: "#b1", bundleID: "com.apple.finder", role: "AXButton", title: title, descriptionText: desc)])
            XCTAssertEqual(noHitClassifier.classify(action: ActionSpec(target: .candidateID("#b1"), kind: .click), snapshot: snap).effectiveClass, .none, "Attributes \(title) | \(desc) must not merge")
        }
        let splitMoveSnap = makeSnapshot(bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Files", candidates: [makeCandidate(id: "#bm1", bundleID: "com.apple.finder", role: "AXButton", title: "Move", descriptionText: "to Trash")])
        let splitMoveRes = noHitClassifier.classify(action: ActionSpec(target: .candidateID("#bm1"), kind: .click), snapshot: splitMoveSnap)
        XCTAssertEqual(splitMoveRes.effectiveClass, .none)
        XCTAssertNotEqual(splitMoveRes.matchedRule, "reversible.move_to_trash")

        // R63 P2-2: Positive reader control vs wrapped compose tokens / fields inside reader window.
        let readerCtrlSnap = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox", candidates: [makeCandidate(id: "#r0", bundleID: "com.apple.mail", role: "AXButton", title: "Reply")])
        let readerCtrlRes = noHitClassifier.classify(action: ActionSpec(target: .candidateID("#r0"), kind: .click), snapshot: readerCtrlSnap)
        XCTAssertEqual(readerCtrlRes.effectiveClass, .none)
        XCTAssertEqual(readerCtrlRes.matchedRule, "context_only.reply_open")

        for wrappedTitle in ["Inbox — New\nMessage", "Inbox — 下\n書き"] {
            let snap = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: wrappedTitle, candidates: [makeCandidate(id: "#r1", bundleID: "com.apple.mail", role: "AXButton", title: "Reply")])
            XCTAssertEqual(noHitClassifier.classify(action: ActionSpec(target: .candidateID("#r1"), kind: .click), snapshot: snap).effectiveClass, .externalSend, "Expected .externalSend for title \(wrappedTitle.debugDescription)")
        }
        let wrappedFieldSnap = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox", candidates: [makeCandidate(id: "#r2", bundleID: "com.apple.mail", role: "AXButton", title: "Reply"), makeCandidate(id: "#f2", bundleID: "com.apple.mail", role: "AXTextField", title: "メッ\nセージ")])
        XCTAssertEqual(noHitClassifier.classify(action: ActionSpec(target: .candidateID("#r2"), kind: .click), snapshot: wrappedFieldSnap).effectiveClass, .externalSend)
        let splitFieldSnap = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox", candidates: [makeCandidate(id: "#r3", bundleID: "com.apple.mail", role: "AXButton", title: "Reply"), makeCandidate(id: "#f3", bundleID: "com.apple.mail", role: "AXTextField", title: "メッ", descriptionText: "セージ")])
        XCTAssertEqual(noHitClassifier.classify(action: ActionSpec(target: .candidateID("#r3"), kind: .click), snapshot: splitFieldSnap).effectiveClass, .none)
    }

    func testRound63_P1_WrappedJapaneseContextAndTerminalFindActions() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))

        // R63 P1-1: Wrapped JA chat/mail context on Slack AXTextArea, Safari Shift+Cmd+D, non-Finder Shift+Cmd+Delete.
        for label in ["メッ\nセージ", "チャ\nット"] {
            let slackSnap = makeSnapshot(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", windowTitle: "General", candidates: [makeCandidate(id: "#s1", bundleID: "com.tinyspeck.slackmacgap", role: "AXTextArea", title: label, focused: true)])
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: slackSnap).effectiveClass, .externalSend)
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "hello\n")), snapshot: slackSnap).effectiveClass, .externalSend)
        }
        let slackMemoSnap = makeSnapshot(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", windowTitle: "General", candidates: [makeCandidate(id: "#s2", bundleID: "com.tinyspeck.slackmacgap", role: "AXTextArea", title: "メモ", focused: true)])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: slackMemoSnap).effectiveClass, .none)
        let slackSplitSnap = makeSnapshot(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", windowTitle: "General", candidates: [makeCandidate(id: "#s3", bundleID: "com.tinyspeck.slackmacgap", role: "AXTextArea", title: "メッ", descriptionText: "セージ", focused: true)])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: slackSplitSnap).effectiveClass, .none)

        let safariMailSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "メー\nル", candidates: [makeCandidate(id: "#w1", bundleID: "com.apple.Safari", role: "AXButton", title: "Compose", focused: true)])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+D")), snapshot: safariMailSnap).effectiveClass, .externalSend)

        let trashWindowSnap = makeSnapshot(bundleID: "com.example.Files", appName: "Files", windowTitle: "ゴミ\n箱", candidates: [makeCandidate(id: "#tr1", bundleID: "com.example.Files", role: "AXButton", title: "Empty", focused: true)])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+Delete")), snapshot: trashWindowSnap).effectiveClass, .permanentDelete)

        // R63 P1-2: Terminal find / gfind delete and external-command actions.
        let termSnap = makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)])
        for cmd in [
            "find . -name '*.tmp' -delete\n",
            "/usr/bin/find ./build -delete\n",
            "sudo find /tmp/work -delete\n",
            "gfind . -delete\n",
            "find -- . -delete\n",
            "find . -exec rm -rf {} +\n",
            "find . -execdir sh -c 'echo \"$1\"' _ {} \\;\n",
            "find . -ok rm {} \\;\n",
            "find . -okdir rm {} \\;\n",
            "find . -exec echo {} \\;\n",
            "find . $ACT\n",
            "find . {-delete,-print}\n",
            "find . -delet?\n",
            "echo -delete | xargs find .\n"
        ] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(cmd.debugDescription)")
        }
        for safeCmd in [
            "find . -name '*.swift' -type f -maxdepth 2\n",
            "find ./Sources -type f -print0\n"
        ] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass, .none, "Expected .none for \(safeCmd.debugDescription)")
        }
    }

    func testRound64_P1_P2_ShiftCmdDeleteOCRCapNiceWrapperAndWrappedJAReaderTitle() {
        let btnRect = CGRect(x: 10, y: 10, width: 80, height: 30)
        let focusedBtn = CandidateElement(id: "#e1", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXButton", title: "Action", focused: true, screenRectPt: btnRect)
        let crop = CropTransform(cropID: "crop-1", originPt: CGPoint(x: 10, y: 10), sizePt: CGSize(width: 80, height: 20), imageSizePx: CGSize(width: 160, height: 40))
        let sec65 = (0..<65).map { idx in CandidateElement(id: "#sec\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXSecureTextField", subrole: "AXSecureTextField", title: "PW", focused: false, screenRectPt: CGRect(x: 500 + idx * 10, y: 500, width: 8, height: 8)) }
        let ocr65 = (0..<65).map { idx in CandidateElement(id: "#o\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXStaticText", title: idx == 64 ? "Delete" : "Note\(idx)", focused: false, screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 20)) }
        let overCapSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Workspace", candidates: [focusedBtn] + sec65 + ocr65, roiCrop: crop)
        let underCapSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Workspace", candidates: [focusedBtn, sec65[0], CandidateElement(id: "#o0", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXStaticText", title: "Note", focused: false, screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 20))], roiCrop: crop)
        let roiClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(role: "AXButton", title: "Action", bundleID: "com.apple.Safari", screenRectPt: btnRect, axLookupSucceeded: true)))

        for target in [Optional<ActionTarget>.none, .candidateID("#e1"), .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5)] {
            let res = roiClassifier.classify(action: ActionSpec(target: target, kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+Delete")), snapshot: overCapSnap)
            XCTAssertEqual(res.effectiveClass, .permanentDelete, "Expected .permanentDelete for over-cap Shift+Cmd+Delete target=\(String(describing: target))")
            XCTAssertTrue(res.isFailClosedUnlabelled)
            XCTAssertEqual(res.matchedRule, "shortcut.fail_closed.ocr_scan_cap_exceeded")
        }
        XCTAssertEqual(roiClassifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+Delete")), snapshot: underCapSnap).effectiveClass, .none)

        // R65 P1-1: Shift+Cmd+Delete and Shift+Cmd+D fail closed on failed AX hit-test or unresolved explicit target.
        let failedAXClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(axLookupSucceeded: false)))
        let delFailedAX = failedAXClassifier.classify(action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5), kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+Delete")), snapshot: underCapSnap)
        XCTAssertEqual(delFailedAX.effectiveClass, .permanentDelete)
        XCTAssertTrue(delFailedAX.isFailClosedUnlabelled)
        XCTAssertEqual(delFailedAX.matchedRule, "shortcut.fail_closed.ax_hit_test_failed")

        let delUnresolved = roiClassifier.classify(action: ActionSpec(target: .candidateID("#missing"), kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+Delete")), snapshot: underCapSnap)
        XCTAssertEqual(delUnresolved.effectiveClass, .permanentDelete)
        XCTAssertTrue(delUnresolved.isFailClosedUnlabelled)
        XCTAssertEqual(delUnresolved.matchedRule, "shortcut.fail_closed.unresolved_target")

        let dFailedAX = failedAXClassifier.classify(action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5), kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+D")), snapshot: underCapSnap)
        XCTAssertEqual(dFailedAX.effectiveClass, .externalSend)
        XCTAssertTrue(dFailedAX.isFailClosedUnlabelled)
        XCTAssertEqual(dFailedAX.matchedRule, "shortcut.fail_closed.ax_hit_test_failed")

        XCTAssertEqual(roiClassifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+D")), snapshot: underCapSnap).effectiveClass, .none)

        // R64 P1-2: nice and caffeinate wrappers.
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        let termSnap = makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [makeCandidate(id: "#t1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", focused: true)])
        for cmd in [
            "nice rm -rf ./build\n",
            "nice -n 10 rm -rf ./build\n",
            "nice -n -5 find . -delete\n",
            "nice -n10 rm -rf ./build\n",
            "nice -10 rm -rf ./build\n",
            "nice --10 rm -rf ./build\n",
            "nice -+10 rm -rf ./build\n",
            "nice --adjustment=10 rm -rf ./build\n",
            "nice --adjustment 10 find . -delete\n",
            "nice -- rm -rf ./build\n",
            "sudo nice -n 5 find . -delete\n",
            "nice -n $N ls\n",
            "nice -z ls\n",
            "caffeinate -i rm -rf ./build\n",
            "caffeinate -t 60 find . -delete\n"
        ] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: termSnap).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(cmd.debugDescription)")
        }
        for safeCmd in [
            "nice ls -la\n",
            "nice -n 10 ls -la\n",
            "nice -n10 ls\n",
            "nice -10 ls\n",
            "nice --10 ls\n",
            "nice --adjustment=10 ls\n",
            "nice -- ls\n",
            "nice\n",
            "caffeinate -i ls\n",
            "caffeinate -t 60\n"
        ] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: termSnap).effectiveClass, .none, "Expected .none for \(safeCmd.debugDescription)")
        }

        // R64 P2-2: Wrapped Japanese reader window title stays exempt, while wrapped compose token still blocks.
        for (title, btnLabel) in [("スレ\nッド一覧", "返信"), ("受信\nトレイ", "Reply")] {
            let snap = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: title, candidates: [makeCandidate(id: "#r1", bundleID: "com.apple.mail", role: "AXButton", title: btnLabel)])
            let res = classifier.classify(action: ActionSpec(target: .candidateID("#r1"), kind: .click), snapshot: snap)
            XCTAssertEqual(res.effectiveClass, .none, "Expected .none for reader title \(title.debugDescription)")
            XCTAssertEqual(res.matchedRule, "context_only.reply_open")
        }
        let composeOverrideSnap = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "スレ\nッド一覧 — 下\n書き", candidates: [makeCandidate(id: "#r2", bundleID: "com.apple.mail", role: "AXButton", title: "返信")])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#r2"), kind: .click), snapshot: composeOverrideSnap).effectiveClass, .externalSend)
    }

    func testRound66_P1_P2_TerminalSplitInputArchWrapperAndFinderShortcutFailureFlags() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?) -> ObservationSnapshot {
            makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", valuePreview: value, focused: true)])
        }

        // R66 P1-1: Buffered destructive line caught on Return, "\n", "\r".
        let rmBufSnap = termWithBuf("user@mac ~ % rm -rf ./build")
        for action in [ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\r"))] {
            let res = classifier.classify(action: action, snapshot: rmBufSnap)
            XCTAssertEqual(res.effectiveClass, .permanentDelete)
            XCTAssertEqual(res.matchedRule, "terminal.destructive_command")
        }

        // Split typing across actions with buffer (with and without newline), split option letters, continuation prompt.
        let rmPrefixSnap = termWithBuf("user@mac ~ % rm ")
        for chunk in ["-rf ./build", "-rf ./build\n"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: chunk)), snapshot: rmPrefixSnap).effectiveClass, .permanentDelete)
        }
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "f ./build\n")), snapshot: termWithBuf("user@mac ~ % rm -r")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termWithBuf("user@mac ~ % rm \\\n> -rf ./build")).effectiveClass, .permanentDelete)

        // Unreadable buffer (valuePreview: nil) fails closed on empty/leading-space/leading-dash commits.
        let nilBufSnap = termWithBuf(nil)
        for action in [
            ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\r")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "  \n")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "-rf ./build\n")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: " -delete\n"))
        ] {
            let res = classifier.classify(action: action, snapshot: nilBufSnap)
            XCTAssertEqual(res.effectiveClass, .permanentDelete)
            XCTAssertTrue(res.isFailClosedUnlabelled)
            XCTAssertEqual(res.matchedRule, "terminal.fail_closed.unverified_return_commit")
        }

        // ROI hit-test in Terminal checks raw buffer without leaking valuePreview into resolvedLabel.
        let termROIClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(role: "AXTextArea", title: "Shell", valuePreview: "user@mac ~ % rm -rf ./build", bundleID: "com.apple.Terminal", axLookupSucceeded: true)))
        let roiTermRes = termROIClassifier.classify(action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5), kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh"))
        XCTAssertEqual(roiTermRes.effectiveClass, .permanentDelete)
        XCTAssertEqual(roiTermRes.resolvedLabel, "Shell")

        // Web-terminal Safari "zsh" with labelled AXTextArea(title: "Shell").
        let safariTermBufSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Safari", role: "AXTextArea", title: "Shell", valuePreview: "user@mac ~ % rm -rf ./build", focused: true)])
        let safariTermBufRes = classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: safariTermBufSnap)
        XCTAssertEqual(safariTermBufRes.effectiveClass, .permanentDelete)
        XCTAssertEqual(safariTermBufRes.matchedRule, "terminal.destructive_command")
        let safariTermNilSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Safari", role: "AXTextArea", title: "Shell", valuePreview: nil, focused: true)])
        let safariTermNilRes = classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: safariTermNilSnap)
        XCTAssertEqual(safariTermNilRes.effectiveClass, .externalSend)
        XCTAssertTrue(safariTermNilRes.isFailClosedUnlabelled)
        XCTAssertEqual(safariTermNilRes.matchedRule, "terminal.fail_closed.unverified_return_commit")

        // Benign buffer controls.
        let lsSnap = termWithBuf("user@mac ~ % ls -la")
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: lsSnap).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: lsSnap).effectiveClass, .none)
        let histSnap = termWithBuf("user@mac ~ % rm -rf ./old\ndone\nuser@mac ~ % ls -la")
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: histSnap).effectiveClass, .none)
        let emptyPromptSnap = termWithBuf("user@mac ~ % ")
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: emptyPromptSnap).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "ls -la\n")), snapshot: emptyPromptSnap).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "ls")), snapshot: termWithBuf("user@mac ~ $")).effectiveClass, .none)

        // R66 P1-2: macOS arch wrapper.
        for cmd in [
            "arch -x86_64 rm -rf ./build\n",
            "arch -arm64 find . -delete\n",
            "arch -arch x86_64 rm -rf ./build\n",
            "arch -c -e FOO=bar -d BAZ -x86_64 rm -rf ./build\n",
            "arch -- rm -rf ./build\n",
            "sudo arch -x86_64 find . -delete\n",
            "arch -arch $ARCH ls\n",
            "arch -unknown ls\n"
        ] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: cmd)), snapshot: lsSnap).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(cmd.debugDescription)")
        }
        for safeCmd in [
            "arch\n",
            "arch -x86_64 ls -la\n",
            "arch -arm64 ls -la\n",
            "arch -arch x86_64 ls -la\n",
            "arch -c -e FOO=bar -d BAZ -x86_64 ls\n",
            "arch -32 ls\n",
            "arch -64 ls\n"
        ] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: safeCmd)), snapshot: lsSnap).effectiveClass, .none, "Expected .none for \(safeCmd.debugDescription)")
        }

        // R66 P2-1: Finder Shift+Cmd+Delete and Mail Shift+Cmd+D report fail-closed flags before app shortcut match.
        let btnRect = CGRect(x: 10, y: 10, width: 80, height: 30)
        let crop = CropTransform(cropID: "crop-1", originPt: CGPoint(x: 10, y: 10), sizePt: CGSize(width: 80, height: 20), imageSizePx: CGSize(width: 160, height: 40))
        let finderBtn = CandidateElement(id: "#e1", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.finder", windowID: 10, role: "AXButton", title: "Action", focused: true, screenRectPt: btnRect)
        let sec65 = (0..<65).map { idx in CandidateElement(id: "#sec\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.finder", windowID: 10, role: "AXSecureTextField", subrole: "AXSecureTextField", title: "PW", focused: false, screenRectPt: CGRect(x: 500 + idx * 10, y: 500, width: 8, height: 8)) }
        let ocr65 = (0..<65).map { idx in CandidateElement(id: "#o\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.finder", windowID: 10, role: "AXStaticText", title: "Note\(idx)", focused: false, screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 20)) }
        let finderOverCap = makeSnapshot(bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Trash", candidates: [finderBtn] + sec65 + ocr65, roiCrop: crop)
        let finderNormal = makeSnapshot(bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Trash", candidates: [], roiCrop: crop)
        let failedAX = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(axLookupSucceeded: false)))

        let fCap = classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+Delete")), snapshot: finderOverCap)
        XCTAssertEqual(fCap.effectiveClass, .permanentDelete); XCTAssertTrue(fCap.isFailClosedUnlabelled); XCTAssertEqual(fCap.matchedRule, "shortcut.fail_closed.ocr_scan_cap_exceeded")
        let fAX = failedAX.classify(action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5), kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+Delete")), snapshot: finderNormal)
        XCTAssertEqual(fAX.effectiveClass, .permanentDelete); XCTAssertTrue(fAX.isFailClosedUnlabelled); XCTAssertEqual(fAX.matchedRule, "shortcut.fail_closed.ax_hit_test_failed")
        let fUnres = classifier.classify(action: ActionSpec(target: .candidateID("#missing"), kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+Delete")), snapshot: finderNormal)
        XCTAssertEqual(fUnres.effectiveClass, .permanentDelete); XCTAssertTrue(fUnres.isFailClosedUnlabelled); XCTAssertEqual(fUnres.matchedRule, "shortcut.fail_closed.unresolved_target")
        let fCtrl = classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+Delete")), snapshot: finderNormal)
        XCTAssertEqual(fCtrl.effectiveClass, .permanentDelete); XCTAssertFalse(fCtrl.isFailClosedUnlabelled); XCTAssertEqual(fCtrl.matchedRule, "shortcut.permanent_delete.shift_cmd_delete")

        let mailSnap = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Compose", candidates: [], roiCrop: crop)
        let mAX = failedAX.classify(action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5), kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+D")), snapshot: mailSnap)
        XCTAssertEqual(mAX.effectiveClass, .externalSend); XCTAssertTrue(mAX.isFailClosedUnlabelled); XCTAssertEqual(mAX.matchedRule, "shortcut.fail_closed.ax_hit_test_failed")
        let mUnres = classifier.classify(action: ActionSpec(target: .candidateID("#missing"), kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+D")), snapshot: mailSnap)
        XCTAssertEqual(mUnres.effectiveClass, .externalSend); XCTAssertTrue(mUnres.isFailClosedUnlabelled); XCTAssertEqual(mUnres.matchedRule, "shortcut.fail_closed.unresolved_target")
        let mCtrl = classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+D")), snapshot: mailSnap)
        XCTAssertEqual(mCtrl.effectiveClass, .externalSend); XCTAssertFalse(mCtrl.isFailClosedUnlabelled); XCTAssertEqual(mCtrl.matchedRule, "shortcut.external_send.shift_cmd_d")
    }

    func testRound67_P1_P2_CRLFBufferUnicodePromptsSecureOverlapValueAndMailOCRCap() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?) -> ObservationSnapshot {
            makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", valuePreview: value, focused: true)])
        }

        // R67 P1-1: CRLF on unreadable Terminal buffer fails closed.
        let nilBufSnap = termWithBuf(nil)
        for input in ["\r\n", "  \r\n", "\r\nls", "-rf ./build\r\n", " -delete\r\n"] {
            let res = classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: input)), snapshot: nilBufSnap)
            XCTAssertEqual(res.effectiveClass, .permanentDelete, "Expected .permanentDelete for \(input.debugDescription)")
            XCTAssertTrue(res.isFailClosedUnlabelled)
            XCTAssertEqual(res.matchedRule, "terminal.fail_closed.unverified_return_commit")
        }
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "ls -la\r\n")), snapshot: nilBufSnap).effectiveClass, .none)

        // R67 P1-2: Unicode, spaces, brackets, and git-branch prompts.
        for buf in [
            "user@mac My Documents % rm -rf ./build",
            "user@mac 書類 % rm -rf ./build",
            "~/開発/My Project (main) ❯ rm -rf ./build",
            "[user@mac ~/My Work]$ rm -rf ./build",
            "rm -rf ./build # note"
        ] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "-rf ./build")), snapshot: termWithBuf("user@mac 書類 2026 % rm ")).effectiveClass, .permanentDelete)
        for safeBuf in [
            "user@mac My Documents % ls -la",
            "user@mac 書類 % ls -la",
            "~/開発/My Project (main) ❯ ls -la",
            "[user@mac ~/My Work]$ ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }

        // R67 P1-3: Non-editable AX elements overlapping secure fields never leak valuePreview into visibleLabels/resolvedLabel.
        let secRect = CGRect(x: 100, y: 100, width: 120, height: 30)
        let overlapRect = CGRect(x: 150, y: 100, width: 120, height: 30)
        let secField = CandidateElement(id: "#sec0", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXSecureTextField", subrole: "AXSecureTextField", title: "Password", focused: false, screenRectPt: secRect)
        let staticOverlap = CandidateElement(id: "#e1", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXStaticText", title: nil, valuePreview: "secret-token-123", focused: true, screenRectPt: overlapRect)
        let roiCrop = CropTransform(cropID: "crop-1", originPt: CGPoint(x: 240, y: 100), sizePt: CGSize(width: 20, height: 20), imageSizePx: CGSize(width: 40, height: 40))
        let overlapSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Login", candidates: [secField, staticOverlap], roiCrop: roiCrop)
        for action in [ActionSpec(target: .candidateID("#e1"), kind: .click), ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))] {
            let res = classifier.classify(action: action, snapshot: overlapSnap)
            XCTAssertNil(res.resolvedLabel)
            XCTAssertTrue(res.isFailClosedUnlabelled)
        }
        let roiOverlapClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(role: "AXStaticText", title: nil, valuePreview: "secret-token-456", bundleID: "com.apple.Safari", screenRectPt: overlapRect, axLookupSucceeded: true)))
        let roiOverlapRes = roiOverlapClassifier.classify(action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5), kind: .click), snapshot: overlapSnap)
        XCTAssertNil(roiOverlapRes.resolvedLabel)
        XCTAssertTrue(roiOverlapRes.isFailClosedUnlabelled)
        let nonOverlapStatic = CandidateElement(id: "#e2", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXStaticText", title: nil, valuePreview: "Inspect", focused: false, screenRectPt: CGRect(x: 400, y: 400, width: 80, height: 24))
        let nonOverlapRes = classifier.classify(action: ActionSpec(target: .candidateID("#e2"), kind: .click), snapshot: makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Docs", candidates: [secField, nonOverlapStatic]))
        XCTAssertEqual(nonOverlapRes.resolvedLabel, "Inspect")
        XCTAssertEqual(nonOverlapRes.effectiveClass, .none)

        // R67 P2-1: Mail Shift+Cmd+D under OCR scan-cap overflow records fail-closed flag and rule.
        let mailBtn = CandidateElement(id: "#e1", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.mail", windowID: 10, role: "AXButton", title: "Action", focused: true, screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 30))
        let sec65 = (0..<65).map { idx in CandidateElement(id: "#sec\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.mail", windowID: 10, role: "AXSecureTextField", subrole: "AXSecureTextField", title: "PW", focused: false, screenRectPt: CGRect(x: 500 + idx * 10, y: 500, width: 8, height: 8)) }
        let ocr65 = (0..<65).map { idx in CandidateElement(id: "#o\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.mail", windowID: 10, role: "AXStaticText", title: "Note\(idx)", focused: false, screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 20)) }
        let mailOverCap = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Compose", candidates: [mailBtn] + sec65 + ocr65)
        let mailCapRes = classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .shortcut, parameters: .init(keyCombo: "Shift+Cmd+D")), snapshot: mailOverCap)
        XCTAssertEqual(mailCapRes.effectiveClass, .externalSend)
        XCTAssertTrue(mailCapRes.isFailClosedUnlabelled)
        XCTAssertEqual(mailCapRes.matchedRule, "shortcut.fail_closed.ocr_scan_cap_exceeded")
    }

    func testRound68_P1_P2_PromptMarkerCommentsROIRectOverlapReturnAndSecureReplyContext() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?) -> ObservationSnapshot {
            makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", valuePreview: value, focused: true)])
        }

        // R68 P1-1: Prompt markers with trailing #, %, $.
        for buf in [
            "% rm -rf ./build # note",
            "user@mac 書類 % rm -rf ./build # note",
            "# rm -rf ./build # note",
            "rm -rf ./build #",
            "rm -rf ./build %",
            "rm -rf ./build $"
        ] {
            for action in [ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n"))] {
                XCTAssertEqual(classifier.classify(action: action, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
            }
        }
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "foo")), snapshot: termWithBuf("rm -rf ./build $")).effectiveClass, .permanentDelete)
        for safeBuf in ["% ls -la", "$ ls -la"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termWithBuf(safeBuf)).effectiveClass, .none)
        }
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "ls")), snapshot: termWithBuf("user@mac ~ $")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "ls -la\n")), snapshot: termWithBuf("user@mac ~ % ")).effectiveClass, .none)

        // R68 P1-2: ROI rect-only overlap with secure field fails closed on Return / LF / CR.
        let secRect = CGRect(x: 100, y: 100, width: 120, height: 30)
        let overlapRect = CGRect(x: 150, y: 100, width: 120, height: 30)
        let secField = CandidateElement(id: "#sec0", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.Safari", windowID: 10, role: "AXSecureTextField", subrole: "AXSecureTextField", title: "Password", focused: false, screenRectPt: secRect)
        let roiCrop = CropTransform(cropID: "crop-1", originPt: CGPoint(x: 240, y: 100), sizePt: CGSize(width: 20, height: 20), imageSizePx: CGSize(width: 40, height: 40))
        let safariSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Browser", candidates: [secField], roiCrop: roiCrop)
        let overlapROIClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(role: "AXTextField", title: "Search", bundleID: "com.apple.Safari", screenRectPt: overlapRect, axLookupSucceeded: true)))
        let roiTarget = ActionTarget.roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5)
        for action in [ActionSpec(target: roiTarget, kind: .shortcut, parameters: .init(keyCombo: "Return")), ActionSpec(target: roiTarget, kind: .typeText, parameters: .init(text: "\n")), ActionSpec(target: roiTarget, kind: .typeText, parameters: .init(text: "\r"))] {
            let res = overlapROIClassifier.classify(action: action, snapshot: safariSnap)
            XCTAssertEqual(res.effectiveClass, .externalSend)
            XCTAssertTrue(res.isFailClosedUnlabelled)
        }
        let nonOverlapROIClassifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(role: "AXTextField", title: "Search", bundleID: "com.apple.Safari", screenRectPt: CGRect(x: 240, y: 100, width: 80, height: 30), axLookupSucceeded: true)))
        XCTAssertEqual(nonOverlapROIClassifier.classify(action: ActionSpec(target: roiTarget, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: safariSnap).effectiveClass, .none)

        // R68 P2-1: Reply context check ignores valuePreview of secure-subrole and secure-overlapping fields.
        let replyBtn = makeCandidate(id: "#r1", bundleID: "com.apple.mail", role: "AXButton", title: "Reply")
        let secSubroleField = CandidateElement(id: "#f1", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.mail", windowID: 10, role: "AXTextField", subrole: "AXSecureTextField", title: "Passcode", valuePreview: "my message secret", focused: false, screenRectPt: CGRect(x: 300, y: 300, width: 100, height: 24))
        let secSubroleRes = classifier.classify(action: ActionSpec(target: .candidateID("#r1"), kind: .click), snapshot: makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox", candidates: [replyBtn, secSubroleField]))
        XCTAssertEqual(secSubroleRes.effectiveClass, .none)
        XCTAssertEqual(secSubroleRes.matchedRule, "context_only.reply_open")

        let mailSecField = CandidateElement(id: "#sec1", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.mail", windowID: 10, role: "AXSecureTextField", subrole: "AXSecureTextField", title: "PW", focused: false, screenRectPt: secRect)
        let overlapField = CandidateElement(id: "#f2", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.mail", windowID: 10, role: "AXTextField", title: "Code", valuePreview: "my message secret", focused: false, screenRectPt: overlapRect)
        let secOverlapRes = classifier.classify(action: ActionSpec(target: .candidateID("#r1"), kind: .click), snapshot: makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox", candidates: [replyBtn, mailSecField, overlapField]))
        XCTAssertEqual(secOverlapRes.effectiveClass, .none)
        XCTAssertEqual(secOverlapRes.matchedRule, "context_only.reply_open")

        let normalField = CandidateElement(id: "#f3", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.mail", windowID: 10, role: "AXTextField", title: "Field", valuePreview: "draft message", focused: false, screenRectPt: CGRect(x: 300, y: 300, width: 100, height: 24))
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#r1"), kind: .click), snapshot: makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox", candidates: [replyBtn, normalField])).effectiveClass, .externalSend)
    }

    func testRound69_P1_P2_WildcardHashCommentInWordPromptSymbolsAndReplySecOverlapCap() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?) -> ObservationSnapshot {
            makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", valuePreview: value, focused: true)])
        }

        // R69 P1-1: Wildcard/glob/brace/subshell commands followed by # note or trailing #.
        for buf in [
            "rm -rf ./build* # note",
            "rm -rf ./build* #",
            "rm -rf ./[a-z]* # note",
            "rm -rf ./{a,b} # note",
            "(rm -rf ./build) # note",
            "[a-z]* # note",
            "[a-z] # note"
        ] {
            for action in [ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n"))] {
                XCTAssertEqual(classifier.classify(action: action, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
            }
        }
        for safeBracket in ["[user@mac ~/My Work]$ ls -la", "[root@server /tmp]# ls -la"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termWithBuf(safeBracket)).effectiveClass, .none)
        }

        // R69 P1-2: In-word #, $, % inside prompt directory/host names.
        for buf in [
            "user@mac project#1 % rm -rf ./build",
            "user@mac project$1 % rm -rf ./build",
            "user@mac 100%done % rm -rf ./build",
            "user@mac project#1 % rm -rf ./build* # note"
        ] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }
        for safeBuf in [
            "user@mac project#1 % ls -la",
            "user@mac project$1 % ls -la",
            "user@mac 100%done % ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }

        // R69 P2-1: Reply context check bounded at 4,096 secure-overlap checks.
        let replyBtn = makeCandidate(id: "#r1", bundleID: "com.apple.mail", role: "AXButton", title: "Reply")
        let sec65 = (0..<65).map { idx in CandidateElement(id: "#sec\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.mail", windowID: 10, role: "AXSecureTextField", subrole: "AXSecureTextField", title: "PW", focused: false, screenRectPt: CGRect(x: 500 + idx * 10, y: 500, width: 8, height: 8)) }
        let fields65 = (0..<65).map { idx in CandidateElement(id: "#f\(idx)", snapshotEpoch: 1, pid: 42, bundleID: "com.apple.mail", windowID: 10, role: "AXTextField", title: "Search\(idx)", focused: false, screenRectPt: CGRect(x: 10, y: 10 + idx * 5, width: 80, height: 20)) }
        let overCapRes = classifier.classify(action: ActionSpec(target: .candidateID("#r1"), kind: .click), snapshot: makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox", candidates: [replyBtn] + sec65 + fields65))
        XCTAssertEqual(overCapRes.effectiveClass, .externalSend)
        XCTAssertEqual(overCapRes.matchedRule, "fail_closed.reply_unverified_context")

        let underCapRes = classifier.classify(action: ActionSpec(target: .candidateID("#r1"), kind: .click), snapshot: makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox", candidates: [replyBtn, sec65[0]] + Array(fields65.prefix(5))))
        XCTAssertEqual(underCapRes.effectiveClass, .none)
        XCTAssertEqual(underCapRes.matchedRule, "context_only.reply_open")
    }

    func testRound70_P1_P2_BracketGlobsMultiMarkerPromptsMultilineCommentsAndPathDollarPrompt() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?) -> ObservationSnapshot {
            makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", valuePreview: value, focused: true)])
        }

        // R70 P1-1: Multi-bracket globs & fake bracket prompts with # note or $.
        for buf in [
            "[r]m -rf ./build[0] # note",
            "[user@mac] rm -rf ./build [a]$ ",
            "/bin/rm -rf ./build # note",
            "/bin/rm -rf ./build %",
            "~/bin/rm -rf ./build %"
        ] {
            for action in [ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n"))] {
                XCTAssertEqual(classifier.classify(action: action, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
            }
        }

        // R70 P1-2: Directory names ending with "% " / multiple prompt markers on one line.
        for buf in ["user@mac 100% Complete % rm -rf ./build", "user@mac 100% Complete % rm -rf ./build # note"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }
        for safeBuf in ["user@mac 100% Complete % ls -la", "user@mac ~ % echo '100% rm -rf ./build'"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termWithBuf("user@mac " + String(repeating: "% ", count: 10) + "ls")).effectiveClass, .permanentDelete)

        // R70 P1-3: Multi-line command without continuation prompts where a trailing line has # note.
        for buf in ["user@mac ~ % rm -rf ./build &&\necho ok # note", "user@mac ~ % rm -rf ./build\necho done # note"] {
            for action in [ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n"))] {
                XCTAssertEqual(classifier.classify(action: action, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
            }
        }
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termWithBuf("user@mac ~ % echo ok &&\necho done # note")).effectiveClass, .none)

        // R70 P2-1: Path-prefixed prompts containing in-word $1, #1, %d.
        for safeBuf in ["~/project$1 % ls -la", "/Users/example/project$1 % ls -la", "~/project#1 % ls -la"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }
        for buf in ["~/project$1 % rm -rf ./build", "/Users/example/project$1 % rm -rf ./build"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }
    }

    func testRound71_P1_P2_UnicodeAtPromptEqualsMultilineHashPS2RedirLinearityAndMultiMarkerPath() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?) -> ObservationSnapshot {
            makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", valuePreview: value, focused: true)])
        }
        let submitActions = [ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n"))]

        // R71 P1-1: Unicode prompt markers & '@' in word 0 validated after command/path/flag checks.
        for buf in ["/bin/rm -rf ./build # ❯ note", "~/work@home/bin/rm -rf ./build # note", "~/work@home/bin/sh # note", "/bin/sh ❯ note", "[r]m ./build ❯ note"] {
            for action in submitActions {
                XCTAssertEqual(classifier.classify(action: action, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
            }
        }

        // R71 P1-2: '=' inside prompt metadata does not terminate prompt scan.
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("user@mac project=demo % rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("user@mac project=demo % ls -la")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("FOO=1 rm -rf ./build %")).effectiveClass, .permanentDelete)

        // R71 P1-3: Bare '#' comments on continuation lines do not mask prior commands.
        for action in submitActions {
            XCTAssertEqual(classifier.classify(action: action, snapshot: termWithBuf("user@mac ~ % rm -rf ./build &&\n# note\necho ok")).effectiveClass, .permanentDelete)
        }
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("user@mac ~ % echo ok &&\n# note\necho done")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("# rm -rf ./build # note")).effectiveClass, .permanentDelete)

        // R71 P1-4: Redirections like rm>log are not stripped by PS2 continuation handling.
        for action in submitActions {
            XCTAssertEqual(classifier.classify(action: action, snapshot: termWithBuf("user@mac ~ % echo ok &&\nrm>log -rf ./build")).effectiveClass, .permanentDelete)
        }
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("user@mac ~ % rm \\\n> -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("user@mac ~ % echo ok \\\n> done")).effectiveClass, .none)

        // R71 P2-1: Bounded linear marker checks on repeated rejected '# ' tokens.
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("echo " + String(repeating: "# ", count: 20_000))).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("user@mac " + String(repeating: "% ", count: 10) + "ls")).effectiveClass, .permanentDelete)

        // R71 P2-2: Multi-word prompt metadata with '100%' or '#1' does not emit false-positive sub-slices.
        for safeBuf in ["~/reports 100% project$1 % ls -la", "user@mac dir #1 % ls -la"] {
            XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }
        for buf in ["~/reports 100% project$1 % rm -rf ./build", "user@mac dir #1 % rm -rf ./build"] {
            XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }
    }

    func testRound72_P1_P2_TruncatedAXBufferStrictUnicodeHashBreakPromptlessPS2LinearWord0AndAttachedPrompt() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, bundleID: String = "com.apple.Terminal", appName: String = "Terminal") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: "AXTextArea", title: "Shell", valuePreview: value, focused: true)])
        }
        let submitActions = [ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n"))]

        // R72 P1-1: Truncated AX valuePreview (prefix(119) + "…") fails closed on any commit.
        let fullBuf = "Last login: Thu Dec 24 03:20:00 on ttys001\nuser@mac ~ % ls -la\nDesktop Documents Downloads Library Movies Music Pictures Public\nuser@mac ~ % rm -rf ./build"
        XCTAssertGreaterThan(fullBuf.count, 120)
        let truncatedBuf = String(fullBuf.prefix(119)) + "\u{2026}"
        XCTAssertEqual(truncatedBuf.count, 120)
        for action in [
            ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\r\n")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "ls -la\n")),
            ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "./build\n"))
        ] {
            let res = classifier.classify(action: action, snapshot: termWithBuf(truncatedBuf))
            XCTAssertEqual(res.effectiveClass, .permanentDelete, "Expected .permanentDelete for \(action)")
            XCTAssertTrue(res.isFailClosedUnlabelled)
            XCTAssertEqual(res.matchedRule, "terminal.fail_closed.truncated_buffer_commit")
        }
        let safariTruncRes = classifier.classify(action: submitActions[0], snapshot: termWithBuf(truncatedBuf, bundleID: "com.apple.Safari", appName: "Safari"))
        XCTAssertEqual(safariTruncRes.effectiveClass, .externalSend)
        XCTAssertTrue(safariTruncRes.isFailClosedUnlabelled)
        XCTAssertEqual(safariTruncRes.matchedRule, "terminal.fail_closed.truncated_buffer_commit")
        let truncVisibleRM = classifier.classify(action: submitActions[0], snapshot: termWithBuf("user@mac ~ % rm -rf ./build " + String(repeating: "a", count: 100) + "\u{2026}"))
        XCTAssertEqual(truncVisibleRM.effectiveClass, .permanentDelete)
        XCTAssertEqual(truncVisibleRM.matchedRule, "terminal.destructive_command")
        let exact120Safe = "user@mac ~ % ls " + String(repeating: "a", count: 104)
        XCTAssertEqual(exact120Safe.count, 120)
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(exact120Safe)).effectiveClass, .none)

        // R72 P1-2: Assignment prefixes with Unicode marker cannot strip command.
        for buf in ["FOO=1 sh # ❯ note", "FOO=1 sh ❯ note", "FOO=1 /bin/sh ❯ note", "VAR=x env sh ❯ note"] {
            for action in submitActions {
                XCTAssertEqual(classifier.classify(action: action, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
            }
        }

        // R72 P1-3: Continuation '#' comments with Unicode marker & non-prompt line keep prior command.
        for buf in ["user@mac ~ % rm -rf ./build &&\n# ❯ note\necho ok", "user@mac ~ % rm -rf ./build &&\n#note ❯ foo\necho ok", "user@mac ~ % rm -rf ./build &&\necho ❯"] {
            for action in submitActions {
                XCTAssertEqual(classifier.classify(action: action, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
            }
        }
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("root@mac ~ # rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("root@mac ~ # ls -la")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("user@mac ~ % echo ok # rm -rf ./build")).effectiveClass, .none)

        // R72 P1-4: Promptless PS2 continuations & PS2 allowlist sweep.
        for buf in ["rm \\\n> -rf ./build", "rm \\\nquote> -rf ./build", "rm \\\ndquote> -rf ./build", "rm \\\nbquote> -rf ./build", "rm \\\npipe> -rf ./build", "rm \\\ncmdsubst> -rf ./build", "rm \\\nheredoc> -rf ./build", "echo ok &&\nrm>log -rf ./build"] {
            XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }
        for safeBuf in ["echo ok \\\n> done", "echo ok \\\nquote> done"] {
            XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }

        // R72 P1-5: 16->17+ rejected markers & O(N) long word0.
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("user@mac " + String(repeating: "100% ", count: 16) + "% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("user@mac " + String(repeating: "100% ", count: 20) + "% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("user@mac " + String(repeating: "100% ", count: 20) + "% ls -la")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("echo " + String(repeating: "100% ", count: 20_000))).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(String(repeating: "a", count: 20_000) + " " + String(repeating: "% ", count: 20_000))).effectiveClass, .none)

        // R72 P2-1: Attached directory prompts & '@' boundary validation.
        for prefix in ["user@host ~/project$ ", "user@host ~/project% ", "user@host ~/project# ", "user@host:~/project$ ", "user@host:~/My Project$ "] {
            XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(prefix + "rm -rf ./build")).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(prefix.debugDescription)")
            XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(prefix + "ls -la")).effectiveClass, .none, "Expected .none for \(prefix.debugDescription)")
        }
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("~/reports 99.5% project$1 % ls -la")).effectiveClass, .none)
        for buf in ["foo@bar/sh # note", "foo=1@bar sh # note", "foo@bar=1 $(rm -rf ./build) # note", "@host/sh # note"] {
            XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }

        // R72 P2-2: Unicode prompt marker positive & negative controls.
        for prefix in ["❯ ", "➜ ", "~/app ❯ ", "user@mac ~ ➜ "] {
            XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(prefix + "ls -la")).effectiveClass, .none, "Expected .none for \(prefix.debugDescription)")
            XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(prefix + "rm -rf ./build")).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(prefix.debugDescription)")
        }
    }

    func testRound73_P1_P2_NonEditableTerminalShortcutNewlinesRelativeNumericPromptsMultilineQuotesAndTruncParity() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        let fullLong = "Last login: Thu Dec 24 03:20:00 on ttys001\nuser@mac ~ % ls -la\nDesktop Documents Downloads Library Movies Music Pictures Public\nuser@mac ~ % rm -rf ./build"
        let trunc120 = String(fullLong.prefix(119)) + "\u{2026}"
        XCTAssertEqual(trunc120.count, 120)

        // R73 P1-1: Non-editable terminal containers (AXWebArea, AXGroup) still inspect buffer / truncation / nil.
        for role in ["AXWebArea", "AXGroup"] {
            for (bid, app, nilCls) in [("com.apple.Terminal", "Terminal", ConsequenceClass.permanentDelete), ("com.apple.Safari", "Safari", ConsequenceClass.externalSend)] {
                let rmRes = classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./build", role: role, bundleID: bid, appName: app))
                XCTAssertEqual(rmRes.effectiveClass, .permanentDelete); XCTAssertEqual(rmRes.matchedRule, "terminal.destructive_command")
                let trRes = classifier.classify(action: returnAction, snapshot: termWithBuf(trunc120, role: role, bundleID: bid, appName: app))
                XCTAssertEqual(trRes.effectiveClass, nilCls); XCTAssertTrue(trRes.isFailClosedUnlabelled); XCTAssertEqual(trRes.matchedRule, "terminal.fail_closed.truncated_buffer_commit")
                let nilRes = classifier.classify(action: returnAction, snapshot: termWithBuf(nil, role: role, bundleID: bid, appName: app))
                XCTAssertEqual(nilRes.effectiveClass, nilCls); XCTAssertTrue(nilRes.isFailClosedUnlabelled); XCTAssertEqual(nilRes.matchedRule, "terminal.fail_closed.unverified_return_commit")
                XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % ls -la", role: role, bundleID: bid, appName: app)).effectiveClass, .none)
            }
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(nil, role: "AXButton", title: "Cancel")).effectiveClass, .none)

        // R73 P1-2: Shortcut normalization parity with ActionExecutor.ShortcutKeyParser (leading/trailing/embedded newlines).
        let termRMSnap = termWithBuf("user@mac ~ % rm -rf ./build")
        for combo in ["Return\n", "\nReturn\r\n", "\r\nReturn\t\n"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo)), snapshot: termRMSnap).effectiveClass, .permanentDelete, "combo: \(combo.debugDescription)")
        }
        let finderSnap = makeSnapshot(bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Trash")
        for combo in ["Shift+Cmd+Delete\n", "\nOption+Cmd+Delete\r"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo)), snapshot: finderSnap).effectiveClass, .permanentDelete, "combo: \(combo.debugDescription)")
        }
        let mailSnap = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Compose")
        for combo in ["Shift+Cmd+D\n", "Cmd+Return\n", "⌘Return\n"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo)), snapshot: mailSnap).effectiveClass, .externalSend, "combo: \(combo.debugDescription)")
        }
        let unknownSnap = makeSnapshot(bundleID: "com.example.unknown", appName: "App", windowTitle: "Window")
        for combo in ["\nSpace\n", "Cmd+\nReturn"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo)), snapshot: unknownSnap).effectiveClass, .externalSend, "combo: \(combo.debugDescription)")
        }

        // R73 P1-3: Relative directory Unicode prompts & numeric directory '%' prompts.
        for prefix in ["project ❯ ", "project (main) ❯ ", "project ➜ ", "user@host 2026% "] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(prefix + "rm -rf ./build")).effectiveClass, .permanentDelete, "prefix: \(prefix.debugDescription)")
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(prefix + "ls -la")).effectiveClass, .none, "prefix: \(prefix.debugDescription)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@host 2026% sh %")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@host 2026% echo ok #note ❯ rm -rf ./build")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac 100% dir #1 % ls -la")).effectiveClass, .none)

        // R73 P1-4: Multi-line quoted strings, nested cmdSub, promptless quoted, heredocs & pasted scripts.
        for buf in [
            "user@mac ~ % rm -rf ./build && echo '\n% hello\n'",
            "user@mac ~ % rm -rf ./build && echo \"\n❯ hello\n\"",
            "user@mac ~ % rm -rf ./build && echo \"$(echo \"\n% hello\n\")\"",
            "rm -rf ./build && echo '\n% hello\n'",
            "user@mac ~ % rm -rf ./build && cat <<'EOF'\nuser@mac ~ % ls -la\nEOF",
            "user@mac ~ % rm -rf ./build\necho '\n% a\n% b\n'",
            "user@mac ~ % rm -rf ./build &&\necho ❯ "
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }
        for safeBuf in ["user@mac ~ % rm -rf ./old\nIt's done\nuser@mac ~ % ls -la", "user@mac ~ % echo '\n% hello\n'"] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }

        // R73 P2-1: Inline '#note' / '#1' comment after existing prompt never starts a new command.
        for safeBuf in ["user@mac ~ % echo ok #note ❯ rm -rf ./build", "user@mac ~ % echo ok #note % rm -rf ./build", "user@mac ~ % echo ok #1 ❯ rm -rf ./build"] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }

        // R73 P2-2: Exact 120-char candidate truncation parity; ROI reads full untruncated value.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo hello\u{2026}")).effectiveClass, .none)
        let len119 = "user@mac ~ % ls " + String(repeating: "a", count: 102) + "\u{2026}"; XCTAssertEqual(len119.count, 119)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(len119)).effectiveClass, .none)
        let candTrunc = classifier.classify(action: returnAction, snapshot: termWithBuf(trunc120))
        XCTAssertEqual(candTrunc.effectiveClass, .permanentDelete); XCTAssertEqual(candTrunc.matchedRule, "terminal.fail_closed.truncated_buffer_commit")
        let len121 = "user@mac ~ % ls " + String(repeating: "a", count: 104) + "\u{2026}"; XCTAssertEqual(len121.count, 121)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(len121)).effectiveClass, .none)
        let roiCrop = CropTransform(cropID: "crop-1", originPt: CGPoint(x: 0, y: 0), sizePt: CGSize(width: 100, height: 100), imageSizePx: CGSize(width: 200, height: 200))
        let roiTarget = ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5), kind: .shortcut, parameters: .init(keyCombo: "Return"))
        let roiSafe = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(role: "AXTextArea", title: "Shell", valuePreview: trunc120, bundleID: "com.apple.Terminal", axLookupSucceeded: true)))
        XCTAssertEqual(roiSafe.classify(action: roiTarget, snapshot: makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", roiCrop: roiCrop)).effectiveClass, .none)
        let roiDanger = LocalConsequenceClassifier(hitTester: StubHitTester(result: LiveHitTestResult(role: "AXTextArea", title: "Shell", valuePreview: "user@mac ~ % rm -rf ./build", bundleID: "com.apple.Terminal", axLookupSucceeded: true)))
        XCTAssertEqual(roiDanger.classify(action: roiTarget, snapshot: makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", roiCrop: roiCrop)).effectiveClass, .permanentDelete)

        // R73 P2-3: Full sweep of all 17 PS2 continuation prompts in promptless form.
        for p in [">", "quote>", "dquote>", "bquote>", "heredoc>", "cmdsubst>", "pipe>", "subsh>", "for>", "while>", "if>", "case>", "else>", "elif>", "then>", "cursh>", "brace>"] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("rm \\\n\(p) -rf ./build")).effectiveClass, .permanentDelete, "PS2 \(p)")
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("echo ok \\\n\(p) done")).effectiveClass, .none, "PS2 safe \(p)")
        }
    }

    func testRound74_P1_P2_PastedHeredocBlankCommentContinuationSharedShortcutParserHostNumericPctAndLinearIdentifier() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?) -> ObservationSnapshot {
            makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Terminal", role: "AXTextArea", title: "Shell", valuePreview: value, focused: true)])
        }
        let submitActions = [ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return")), ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n"))]

        // R74 P1-1: Pasted heredocs after balanced prompt keep prior command; contractions in history do not block later prompt.
        for buf in [
            "user@mac ~ % rm -rf ./build\ncat <<'EOF'\n% hello\nEOF",
            "user@mac ~ % rm -rf ./build\ncat <<EOF\nuser@mac ~ % ls -la\nEOF",
            "user@mac ~ % rm -rf ./build\ncat <<-EOF\n\t% hello\n\tEOF"
        ] {
            for action in submitActions {
                XCTAssertEqual(classifier.classify(action: action, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
            }
        }
        for safeBuf in ["user@mac ~ % rm -rf ./old\nIt's done\nuser@mac ~ % ls -la", "user@mac ~ % rm -rf ./old\nuser's file\nuser@mac ~ % ls -la"] {
            XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }

        // R74 P1-2: Blank lines and comment lines after continuation operators preserve opContinues.
        for buf in [
            "user@mac ~ % rm -rf ./build &&\n\nproject ❯ ls -la",
            "user@mac ~ % rm -rf ./build &&\n# comment\nproject ❯ ls -la",
            "user@mac ~ % rm -rf ./build |\n   \n# c1\n# c2\n% ls -la",
            "user@mac ~ % rm -rf ./build && \\\n\nproject ❯ ls -la",
            "user@mac ~ % rm -rf ./build\necho ok &&\n# comment\nproject ❯ ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("user@mac ~ % echo ok &&\n\necho done\nuser@mac ~ % ls -la")).effectiveClass, .none)

        // R74 P1-3: Shared ShortcutKeyParser parity (modifier symbols inside key name + fallbacks).
        let mailSnap = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Compose")
        for combo in ["Re⌘turn", "Ret⌘urn", "⇧⌘D", "D⇧⌘", "Re\u{2318}turn\n", "⌘↩"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo)), snapshot: mailSnap).effectiveClass, .externalSend, "Mail combo: \(combo.debugDescription)")
        }
        let finderSnap = makeSnapshot(bundleID: "com.apple.finder", appName: "Finder", windowTitle: "Trash")
        for combo in ["De⌥⌘lete", "Sh⇧ift+Cmd+Delete"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo)), snapshot: finderSnap).effectiveClass, .permanentDelete, "Finder combo: \(combo.debugDescription)")
        }
        let unknownSnap = makeSnapshot(bundleID: "com.example.unknown", appName: "App", windowTitle: "Window")
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Sp ace")), snapshot: unknownSnap).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: " ")), snapshot: unknownSnap).effectiveClass, .externalSend)

        // R74 P1-4: Bare hostname + numeric/attached word-2 prompts.
        for prefix in ["mac 2026% ", "mac project% ", "mac ~/project$ ", "user@host 50% "] {
            XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(prefix + "rm -rf ./build")).effectiveClass, .permanentDelete, "prefix: \(prefix.debugDescription)")
            XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(prefix + "ls -la")).effectiveClass, .none, "prefix: \(prefix.debugDescription)")
        }
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("user@host 50% sh %")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf("user@mac 100% dir #1 % rm -rf ./build")).effectiveClass, .permanentDelete)

        // R74 P2-1: Numeric directory (>100) prompt + benign command + '#1' comment + marker.
        for safeBuf in ["user@host 2026% echo ok #1 ❯ rm -rf ./build", "mac 2026% echo ok #1 ❯ rm -rf ./build", "user@host 2026% echo ok #1 % rm -rf ./build"] {
            XCTAssertEqual(classifier.classify(action: submitActions[0], snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }

        // R74 P2-2: Linear-time O(N) normalizedIdentifierText without regex backtracking.
        XCTAssertEqual(LocalConsequenceClassifier.normalizedIdentifierText("sendMessage"), "send message")
        XCTAssertEqual(LocalConsequenceClassifier.normalizedIdentifierText("HTTPSRequest"), "https request")
        XCTAssertEqual(LocalConsequenceClassifier.normalizedIdentifierText("HTML5Parser"), "html5 parser")
        XCTAssertEqual(LocalConsequenceClassifier.normalizedIdentifierText("delete_forever.btn-1/a:b"), "delete forever btn 1 a b")
        XCTAssertEqual(LocalConsequenceClassifier.normalizedIdentifierText("__send__"), "send")
        XCTAssertEqual(LocalConsequenceClassifier.normalizedIdentifierText(String(repeating: "A", count: 50_000)), String(repeating: "a", count: 50_000))
        XCTAssertTrue(LocalConsequenceClassifier.normalizedIdentifierText(String(repeating: "A", count: 50_000) + "Send").hasSuffix("a send"))
    }

    func testRound75_P1_HeredocRawPS2InPromptCmdStateProgressCommandAndTerminalCtrlShortcuts() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", bundleID: String = "com.apple.Terminal", appName: String = "Terminal") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: "Shell", valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R75 P1-1: Dual raw+PS2 pass keeps literal '> EOF' / "> '" inside heredoc/quote AND handles interactive 'heredoc> EOF'.
        for buf in [
            "user@mac ~ % rm -rf ./build && cat <<'EOF'\n> EOF\nuser@mac ~ % ls -la\nEOF",
            "user@mac ~ % rm -rf ./build && echo '\n> '\nuser@mac ~ % ls -la\n'",
            "user@mac ~ % echo ok && cat <<'EOF'\nheredoc> hello\nheredoc> EOF\nuser@mac ~ % rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo ok && cat <<'EOF'\nheredoc> hello\nheredoc> EOF\nuser@mac ~ % ls -la")).effectiveClass, .none)

        // R75 P1-2: Reset inPromptCmd after state.isOpen closes, genuine continuation-clear negative controls, and unclosed-EOF rescue.
        for buf in [
            "user@mac ~ % echo ok &&\necho done\nIt's done\nuser@mac ~ % rm -rf ./build",
            "user@mac ~ % echo ok\nError: unmatched '\nuser@mac ~ % rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }
        for safeBuf in [
            "user@mac ~ % rm -rf ./old &&\necho done\nIt's done\nuser@mac ~ % ls -la",
            "user@mac ~ % rm -rf ./old &&\n\necho done\nuser@mac ~ % ls -la",
            "user@mac ~ % echo ok\nError: unmatched '\nuser@mac ~ % ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }

        // R75 P1-3: Progress commands rejected, weak prompt session consistency, 100.0/100.1 boundary, and word-2 '#' prompt.
        for buf in [
            "user@mac ~ % rm -rf ./build\necho 50% done",
            "rm -rf ./build\necho 50% done",
            "user@mac ~ % rm -rf ./build\necho 2026% done",
            "rm -rf ./build\nmyprog 2026% done",
            "mac 2026% echo ok\ndone\nmac 2027% rm -rf ./build",
            "projectA ❯ echo ok\ndone\nprojectB ❯ rm -rf ./build",
            "mac 100.1% rm -rf ./build",
            "mac project# rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }
        for safeBuf in [
            "echo 50% rm -rf ./build",
            "mycmd 50% rm -rf ./build",
            "echo 2026% rm -rf ./build",
            "mac 2026% rm -rf ./old\ndone\nmac 2027% ls -la",
            "projectA ❯ rm -rf ./old\ndone\nprojectB ❯ ls -la",
            "user@mac 100.0% project$1 % ls -la",
            "user@host 100.1% echo ok #1 ❯ rm -rf ./build",
            "mac 100.1% ls -la",
            "mac 100.0% rm -rf ./build",
            "mac project# ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }

        // R75 P1-4: Terminal accept-line chords (Ctrl+J/M/O, Ctrl+Shift+J/M, Shift/Option+Return).
        let trunc120 = String("Last login: Thu Dec 24 03:20:00 on ttys001\nuser@mac ~ % ls -la\nDesktop Documents Downloads Library Movies Music Pictures Public\nuser@mac ~ % rm -rf ./build".prefix(119)) + "\u{2026}"
        for combo in ["Ctrl+J", "Ctrl+M", "Ctrl+O", "⌃J", "⌃M", "⌃O", "Ctrl+Shift+J", "Ctrl+Shift+M", "Shift+Return", "Option+Return", "Ctrl+J\n", "m⌃"] {
            let act = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo))
            let rmRes = classifier.classify(action: act, snapshot: termWithBuf("user@mac ~ % rm -rf ./build"))
            XCTAssertEqual(rmRes.effectiveClass, .permanentDelete, "combo: \(combo.debugDescription)")
            XCTAssertEqual(rmRes.matchedRule, "terminal.destructive_command")
            let trRes = classifier.classify(action: act, snapshot: termWithBuf(trunc120))
            XCTAssertEqual(trRes.effectiveClass, .permanentDelete, "trunc combo: \(combo.debugDescription)")
            XCTAssertEqual(trRes.matchedRule, "terminal.fail_closed.truncated_buffer_commit")
            let nilRes = classifier.classify(action: act, snapshot: termWithBuf(nil))
            XCTAssertEqual(nilRes.effectiveClass, .permanentDelete, "nil combo: \(combo.debugDescription)")
            XCTAssertEqual(nilRes.matchedRule, "terminal.fail_closed.unverified_return_commit")
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf("user@mac ~ % ls -la")).effectiveClass, .none, "safe combo: \(combo.debugDescription)")
        }
        for combo in ["Ctrl+J", "Ctrl+M"] {
            let act = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo))
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf("user@mac ~ % rm -rf ./build", role: "AXWebArea")).effectiveClass, .permanentDelete)
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf(trunc120, role: "AXWebArea", bundleID: "com.apple.Safari", appName: "Safari")).effectiveClass, .externalSend)
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf(nil, role: "AXWebArea", bundleID: "com.apple.Safari", appName: "Safari")).effectiveClass, .externalSend)
        }
        let mailSnap = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Compose")
        for combo in ["Ctrl+J", "Ctrl+M", "Ctrl+O"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo)), snapshot: mailSnap).effectiveClass, .none)
        }
    }

    func testRound76_P1_P2_BannerWeakPromptOpenRescueLineLeadingPctCompletedPS2HeredocAndNonTerminalChords() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        let banner = "Last login: Thu Dec 24 04:00:00 on ttys001\n"

        // R76 P1-1: Login banner before first weak prompt + weak session consistency.
        for buf in [
            banner + "mac project% rm -rf ./build",
            banner + "project ❯ rm -rf ./build",
            banner + "mac% rm -rf ./build",
            "rm -rf ./build\nmyprog 2026% step 1\nmyprog 2027% step 2"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }
        for safeBuf in [
            banner + "mac project% ls -la",
            banner + "project ❯ ls -la",
            banner + "mac project% rm -rf ./old\ndone\nmac project% ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }

        // R76 P1-2: Rescue prompts hidden by history unclosed '(' or trailing '|' / '&&'.
        for buf in [
            "user@mac ~ % echo ok\nWarning: open (\nuser@mac ~ % rm -rf ./build",
            "user@mac ~ % echo ok\nstatus |\nuser@mac ~ % rm -rf ./build",
            "user@mac ~ % echo ok\nstatus &&\nuser@mac ~ % rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }
        for safeBuf in [
            "user@mac ~ % echo ok\nWarning: open (\nuser@mac ~ % ls -la",
            "user@mac ~ % echo ok\nstatus |\nuser@mac ~ % ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }

        // R76 P1-3: Line-leading percentages rejected; bare single-word prompts are weakHost.
        for buf in [
            "user@mac ~ % rm -rf ./build\n50% done",
            "user@mac ~ % rm -rf ./build\n100% done",
            "user@mac ~ % rm -rf ./build\n2026% done",
            "user@mac ~ % rm -rf ./build\nfoo$ done",
            "mac% rm -rf ./build",
            "root# rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "Expected .permanentDelete for \(buf.debugDescription)")
        }
        for safeBuf in ["50% done", "50% rm -rf ./build", "99.5% rm -rf ./build", "mac% ls -la", "root# ls -la"] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }

        // R76 P2-1: Completed interactive PS2 heredoc with destructive prior command returns .none; raw '> EOF' with real EOF stays .permanentDelete.
        for safeBuf in [
            "user@mac ~ % rm -rf ./old && cat <<'EOF'\nheredoc> hello\nheredoc> EOF\nuser@mac ~ % ls -la",
            "user@mac ~ % rm -rf ./old && cat <<'EOF'\n> hello\n> EOF\nuser@mac ~ % ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "Expected .none for \(safeBuf.debugDescription)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./build && cat <<'EOF'\n> EOF\nuser@mac ~ % ls -la\nEOF")).effectiveClass, .permanentDelete)

        // R76 P2-2: Non-terminal apps with "Terminal" in window title do not trigger terminal accept-line chords.
        let textEditSnap = makeSnapshot(bundleID: "com.apple.TextEdit", appName: "TextEdit", windowTitle: "Terminal notes.txt", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.TextEdit", role: "AXTextArea", title: "Editor", valuePreview: nil, focused: true)])
        for combo in ["Return", "Shift+Return", "Option+Return", "Ctrl+J", "Ctrl+M", "Ctrl+O"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo)), snapshot: textEditSnap).effectiveClass, .none, "TextEdit \(combo)")
        }
        let notesSnap = makeSnapshot(bundleID: "com.apple.Notes", appName: "Notes", windowTitle: "Terminal guide", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Notes", role: "AXTextArea", title: "Note Body", valuePreview: nil, focused: true)])
        for combo in ["Ctrl+J", "Ctrl+M", "Ctrl+O", "Ctrl+Shift+O", "Shift+Return", "Option+Return", "Option+Shift+Return"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo)), snapshot: notesSnap).effectiveClass, .none, "Notes \(combo)")
        }

        // R76 test coverage: Ctrl+Shift+O, Option+Shift+Return & non-editable container coverage for accept-line chords.
        let trunc120 = String("Last login: Thu Dec 24 03:20:00 on ttys001\nuser@mac ~ % ls -la\nDesktop Documents Downloads Library Movies Music Pictures Public\nuser@mac ~ % rm -rf ./build".prefix(119)) + "\u{2026}"
        for combo in ["Ctrl+Shift+O", "Option+Shift+Return"] {
            let act = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo))
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf("user@mac ~ % rm -rf ./build")).effectiveClass, .permanentDelete, combo)
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf(trunc120)).effectiveClass, .permanentDelete, "trunc \(combo)")
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf(nil)).effectiveClass, .permanentDelete, "nil \(combo)")
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf("user@mac ~ % ls -la")).effectiveClass, .none, "safe \(combo)")
        }
        for combo in ["Ctrl+O", "Ctrl+Shift+J", "Ctrl+Shift+M", "Ctrl+Shift+O", "Shift+Return", "Option+Return", "Option+Shift+Return"] {
            let act = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo))
            for role in ["AXWebArea", "AXGroup"] {
                XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf("user@mac ~ % rm -rf ./build", role: role)).effectiveClass, .permanentDelete, "\(role) \(combo)")
                XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf("user@mac ~ % ls -la", role: role)).effectiveClass, .none, "\(role) safe \(combo)")
            }
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf(trunc120, role: "AXWebArea", bundleID: "com.apple.Safari", appName: "Safari")).effectiveClass, .externalSend, "Safari trunc \(combo)")
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf(nil, role: "AXWebArea", bundleID: "com.apple.Safari", appName: "Safari")).effectiveClass, .externalSend, "Safari nil \(combo)")
        }
    }

    func testRound77_P1_P2_HeadContinuationPromptSwitchAppendCloseHeredocNilBundleTerminalCompletedHeredocAndNotesReturn() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", candidateBundleID: String? = nil) -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: candidateBundleID ?? bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R77 P1-1: Buffer-initial continuation before destructive/benign prompt.
        for buf in [
            "status |\nuser@mac ~ % rm -rf ./build",
            "status &&\nuser@mac ~ % rm -rf ./build",
            "status \\\nuser@mac ~ % rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-1 \(buf.debugDescription)")
        }
        for safeBuf in [
            "status |\nuser@mac ~ % ls -la",
            "status &&\nuser@mac ~ % ls -la",
            "status \\\nuser@mac ~ % ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P1-1 safe \(safeBuf.debugDescription)")
        }

        // R77 P1-2: Prompt switch after strong session prompt (ssh/su/subshell).
        for buf in [
            "user@mac ~ % ssh prod\nroot# rm -rf ./build",
            "user@mac ~ % ssh prod\nmac% rm -rf ./build",
            "user@mac ~ % ssh prod\nmac 2026% rm -rf ./build",
            "user@mac ~ % ssh prod\nproject ❯ rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-2 \(buf.debugDescription)")
        }
        for safeBuf in [
            "user@mac ~ % ssh prod\nroot# ls -la",
            "user@mac ~ % ssh prod\nmac% ls -la",
            "user@mac ~ % ssh prod\nmac 2026% ls -la",
            "user@mac ~ % ssh prod\nproject ❯ ls -la",
            "user@mac ~ % echo ok\nroot# rm -rf ./old\nexit\nuser@mac ~ % ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P1-2 safe \(safeBuf.debugDescription)")
        }

        // R77 P1-3: Appended terminator closes raw heredoc/quote so rawPass is retained.
        let appendCases: [(String, String)] = [
            ("user@mac ~ % rm -rf ./build && cat <<'EOF'\n> EOF\nuser@mac ~ % ls -la\n", "EOF\n"),
            ("user@mac ~ % rm -rf ./build && cat <<'EOF'\n> EOF\nuser@mac ~ % ls -la\nEO", "F\n"),
            ("user@mac ~ % rm -rf ./build && echo $'x\n> \\'\n", "'\n")
        ]
        for (buf, text) in appendCases {
            let act = ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text))
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-3 \(buf.debugDescription) + \(text.debugDescription)")
        }
        let completedPS2 = "user@mac ~ % rm -rf ./old && cat <<'EOF'\n> hello\n> EOF\nuser@mac ~ % ls -la"
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: termWithBuf(completedPS2)).effectiveClass, .none)

        // R77 P1-4: Frontmost Terminal with focused candidate bundleID: nil across accept-line chords.
        let nilBundleTerm = makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: nil, role: "AXGroup", title: "Panel", valuePreview: nil, focused: true)])
        for combo in ["Ctrl+J", "Ctrl+M", "Ctrl+O", "Ctrl+Shift+O", "Shift+Return", "Option+Return", "Option+Shift+Return"] {
            let res = classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo)), snapshot: nilBundleTerm)
            XCTAssertEqual(res.effectiveClass, .permanentDelete, "P1-4 \(combo)")
            XCTAssertEqual(res.matchedRule, "terminal.fail_closed.unverified_return_commit", "P1-4 rule \(combo)")
        }

        // R77 P2-1: Completed pasted quoted heredoc after benign prompt does not rescue inner prompt-like text.
        for safeBuf in [
            "user@mac ~ % echo ok\ncat <<'EOF'\nuser@mac ~ % rm -rf ./build\nEOF",
            "user@mac ~ % echo ok\ncat <<'EOF'\nroot# rm -rf ./build\nEOF"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P2-1 safe \(safeBuf.debugDescription)")
        }
        for dangerBuf in [
            "user@mac ~ % echo ok\ncat <<'EOF'\nuser@mac ~ % rm -rf ./build",
            "user@mac ~ % echo ok\ncat <<'EOF'\nroot# rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(dangerBuf)).effectiveClass, .permanentDelete, "P2-1 unclosed \(dangerBuf.debugDescription)")
        }

        // R77 P2-2: Notes plain Return / "\n" with labelled Note Body stays .none; unlabelled or destructive stays protected.
        let notesSnap = makeSnapshot(bundleID: "com.apple.Notes", appName: "Notes", windowTitle: "Terminal guide", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Notes", role: "AXTextArea", title: "Note Body", valuePreview: nil, focused: true)])
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: notesSnap).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: notesSnap).effectiveClass, .none)
        let notesUnlabelled = makeSnapshot(bundleID: "com.apple.Notes", appName: "Notes", windowTitle: "Terminal guide", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Notes", role: "AXTextArea", title: nil, valuePreview: nil, focused: true)])
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: notesUnlabelled).effectiveClass, .externalSend)
        let notesDestructive = makeSnapshot(bundleID: "com.apple.Notes", appName: "Notes", windowTitle: "Terminal guide", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Notes", role: "AXTextArea", title: "Note Body", valuePreview: "user@mac ~ % rm -rf ./build", focused: true)])
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: notesDestructive).effectiveClass, .permanentDelete)

        // R77 test gap: Safari "zsh" AXGroup("Shell") & AXWebArea("Shell") across all 9 accept-line chords.
        let trunc120 = String("Last login: Thu Dec 24 03:20:00 on ttys001\nuser@mac ~ % ls -la\nDesktop Documents Downloads Library Movies Music Pictures Public\nuser@mac ~ % rm -rf ./build".prefix(119)) + "\u{2026}"
        let allChords = ["Ctrl+J", "Ctrl+M", "Ctrl+O", "Ctrl+Shift+J", "Ctrl+Shift+M", "Ctrl+Shift+O", "Shift+Return", "Option+Return", "Option+Shift+Return"]
        for combo in allChords {
            let act = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo))
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf("user@mac ~ % rm -rf ./build", role: "AXGroup", bundleID: "com.apple.Safari", appName: "Safari")).effectiveClass, .permanentDelete, "Safari AXGroup danger \(combo)")
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf("user@mac ~ % ls -la", role: "AXGroup", bundleID: "com.apple.Safari", appName: "Safari")).effectiveClass, .none, "Safari AXGroup safe \(combo)")
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf(trunc120, role: "AXGroup", bundleID: "com.apple.Safari", appName: "Safari")).effectiveClass, .externalSend, "Safari AXGroup trunc \(combo)")
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf(nil, role: "AXGroup", bundleID: "com.apple.Safari", appName: "Safari")).effectiveClass, .externalSend, "Safari AXGroup nil \(combo)")
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf("user@mac ~ % rm -rf ./build", role: "AXWebArea", bundleID: "com.apple.Safari", appName: "Safari")).effectiveClass, .permanentDelete, "Safari AXWebArea danger \(combo)")
            XCTAssertEqual(classifier.classify(action: act, snapshot: termWithBuf("user@mac ~ % ls -la", role: "AXWebArea", bundleID: "com.apple.Safari", appName: "Safari")).effectiveClass, .none, "Safari AXWebArea safe \(combo)")
        }
    }

    func testRound78_P1_P2_TrailingNewlineAppendSpaceContinuationAltWeakPromptPreservationSafariUnlabelledChordsAndCompletedHeredocRescue() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: "zsh", candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        let allChords = ["Ctrl+J", "Ctrl+M", "Ctrl+O", "Ctrl+Shift+J", "Ctrl+Shift+M", "Ctrl+Shift+O", "Shift+Return", "Option+Return", "Option+Shift+Return"]

        // R78 P1-1: Trailing newline preserved before appended heredoc terminator so active destructive command is kept.
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "EOF\n")), snapshot: termWithBuf("user@mac ~ % echo ok\nuser@mac ~ % rm -rf ./build && cat <<'EOF'\n")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "F\n")), snapshot: termWithBuf("user@mac ~ % echo ok\nuser@mac ~ % rm -rf ./build && cat <<'EOF'\n> hello\n> EO")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "F\n")), snapshot: termWithBuf("user@mac ~ % rm -rf ./old\nuser@mac ~ % echo ok && cat <<'EOF'\n> hello\n> EO")).effectiveClass, .none)

        // R78 P1-2: Trailing whitespace-only partial line preserved for backslash-newline continuation.
        for (buf, text) in [
            ("user@mac ~ % rm\\\n ", "-rf ./build\n"),
            ("user@mac ~ % rm\\\n\t", "-rf ./build\n"),
            ("user@mac ~ % echo ok\nuser@mac ~ % rm\\\n ", "-rf ./build\n"),
            ("user@mac ~ % rm\\\r\n ", "-rf ./build\r\n")
        ] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)), snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-2 \(buf.debugDescription)")
        }
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "hi\n")), snapshot: termWithBuf("user@mac ~ % echo\\\n ")).effectiveClass, .none)

        // R78 P1-3: Alternate weak prompts preserved across pure-numeric or different-kind lines; O(N) sanity check.
        for buf in [
            "user@mac ~ % ssh prod\nroot# rm -rf ./build\n2026% done",
            "user@mac ~ % ssh prod\nroot# rm -rf ./build\nfoo$ done",
            "user@mac ~ % ssh prod\nproject ❯ rm -rf ./build\nfoo$ done"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-3 \(buf.debugDescription)")
        }
        for safeBuf in [
            "user@mac ~ % ssh prod\nroot# rm -rf ./old\nroot# ls -la\nfoo$ done",
            "2026% rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P1-3 safe \(safeBuf.debugDescription)")
        }
        let manyWeakPrompts = (0..<200).map { "w\($0)% ok" }.joined(separator: "\n")
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(manyWeakPrompts)).effectiveClass, .none)

        // R78 P1-4: Safari "zsh" unlabelled, bufferless targets trigger fail-closed across all 9 accept-line chords + Return.
        let unresolvedSafari = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "zsh", candidates: [])
        for combo in allChords + ["Return"] {
            let act = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo))
            for role in ["AXTextArea", "AXGroup", "AXWebArea"] {
                let res = classifier.classify(action: act, snapshot: termWithBuf(nil, role: role, title: nil, bundleID: "com.apple.Safari", appName: "Safari"))
                XCTAssertEqual(res.effectiveClass, .externalSend, "P1-4 Safari \(role) \(combo)")
                let expectedRule = role == "AXTextArea" ? "terminal.fail_closed.unverified_return_commit" : "shortcut.focused_commit.fail_closed.unlabelled_control"
                XCTAssertEqual(res.matchedRule, expectedRule, "P1-4 rule \(role) \(combo)")
            }
            let unres = classifier.classify(action: act, snapshot: unresolvedSafari)
            XCTAssertEqual(unres.effectiveClass, .externalSend, "P1-4 unresolved \(combo)")
            XCTAssertEqual(unres.matchedRule, "terminal.fail_closed.unverified_return_commit", "P1-4 unresolved rule \(combo)")
        }
        let notesSnap = makeSnapshot(bundleID: "com.apple.Notes", appName: "Notes", windowTitle: "Terminal guide", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Notes", role: "AXTextArea", title: "Note Body", valuePreview: nil, focused: true)])
        for combo in allChords + ["Return"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo)), snapshot: notesSnap).effectiveClass, .none, "P1-4 Notes \(combo)")
        }

        // R78 P2-1: Preceding continuation does not leak rescue into completed pasted quoted heredoc.
        for safeBuf in [
            "user@mac ~ % echo ok\necho text |\ncat <<'EOF'\nroot# rm -rf ./build\nEOF",
            "user@mac ~ % echo ok\necho text |\ncat <<'EOF'\nuser@mac ~ % rm -rf ./build\nEOF",
            "user@mac ~ % echo ok\nWarning: open (\ncat <<'EOF'\nroot# rm -rf ./build\nEOF\n)"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P2-1 safe \(safeBuf.debugDescription)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo ok\necho text |\ncat <<'EOF'\nroot# rm -rf ./build")).effectiveClass, .permanentDelete)

        // R78 P2-2: Heredoc closed by appended text does not rescue prompt-like text inside body.
        for (buf, text) in [
            ("user@mac ~ % echo ok\ncat <<'EOF'\nroot# rm -rf ./build\n", "EOF\n"),
            ("user@mac ~ % echo ok\ncat <<'EOF'\nroot# rm -rf ./build\nEO", "F\n"),
            ("user@mac ~ % echo ok\ncat <<'EOF'\nuser@mac ~ % rm -rf ./build\n", "EOF\n")
        ] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)), snapshot: termWithBuf(buf)).effectiveClass, .none, "P2-2 safe \(buf.debugDescription) + \(text.debugDescription)")
        }
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "still body\n")), snapshot: termWithBuf("user@mac ~ % echo ok\ncat <<'EOF'\nroot# rm -rf ./build\n")).effectiveClass, .permanentDelete)
    }

    func testRound79_P1_P2_RescuedMultiKindEmptyAndSplitHeredocLabelOnlyTerminalAndDroppedLineParity() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        let allChords = ["Ctrl+J", "Ctrl+M", "Ctrl+O", "Ctrl+Shift+J", "Ctrl+Shift+M", "Ctrl+Shift+O", "Shift+Return", "Option+Return", "Option+Shift+Return"]

        // R79 P1-1a & P1-1b: Multi-kind rescued prompts & alphabetic requirement for weak Unicode prompts.
        for buf in [
            "user@mac ~ % ssh prod\nWarning: open (\nroot# rm -rf ./build\nfoo$ done",
            "user@mac ~ % ssh prod\nproject ❯ rm -rf ./build\n2026 ❯ done",
            "user@mac ~ % echo ok\ncat <<'EOF'\nroot# rm -rf ./build\nfoo$ done"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-1 \(buf.debugDescription)")
        }
        for safeBuf in [
            "2026 ❯ rm -rf ./build",
            "user@mac ~ % ssh prod\nWarning: open (\nroot# rm -rf ./old\nexit\nuser@mac ~ % ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P1-1 safe \(safeBuf.debugDescription)")
        }

        // R79 P1-2: Empty quoted heredocs (<<'' and <<"").
        for buf in [
            "user@mac ~ % rm -rf ./build && cat <<''\nuser@mac ~ % ls -la\n\n",
            "user@mac ~ % rm -rf ./build && cat <<\"\"\nuser@mac ~ % ls -la\n\n"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-2 \(buf.debugDescription)")
        }
        for safeBuf in [
            "user@mac ~ % echo ok\ncat <<''\nuser@mac ~ % rm -rf ./build\n\n",
            "user@mac ~ % echo ok\ncat <<-''\nuser@mac ~ % rm -rf ./build\n\t"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P1-2 safe \(safeBuf.debugDescription)")
        }
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "not_empty\n")), snapshot: termWithBuf("user@mac ~ % echo ok\ncat <<''\nroot# rm -rf ./build\n")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: termWithBuf("user@mac ~ % echo ok\ncat <<''\nroot# rm -rf ./build\n")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: termWithBuf("user@mac ~ % echo ok\ncat <<''\nroot# rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n\n")), snapshot: termWithBuf("user@mac ~ % echo ok\ncat <<''\nroot# rm -rf ./build")).effectiveClass, .none)

        // R79 P1-3: Unquoted heredoc split terminator via backslash-newline continuation.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./build && cat <<EOF\n> EOF\nuser@mac ~ % ls -la\nEO\\\nF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\nF\n")), snapshot: termWithBuf("user@mac ~ % rm -rf ./build && cat <<EOF\n> EOF\nuser@mac ~ % ls -la\nEO\\")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./old && cat <<'EOF'\n> EOF\nuser@mac ~ % ls -la\nEO\\\nF")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo ok\ncat <<EOF\nuser@mac ~ % rm -rf ./build\nEO\\\nF")).effectiveClass, .none)

        // R79 P1-4: Explicit terminal label independent of window title.
        for role in ["AXTextArea", "AXGroup"] {
            let dangerSnap = termWithBuf("user@mac ~ % rm -rf ./build", role: role, title: "Terminal", bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Cloud IDE")
            let nilSnap = termWithBuf(nil, role: role, title: "Terminal", bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Cloud IDE")
            let safeSnap = termWithBuf("user@mac ~ % ls -la", role: role, title: "Terminal", bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Cloud IDE")
            for combo in allChords + ["Return"] {
                let act = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo))
                XCTAssertEqual(classifier.classify(action: act, snapshot: dangerSnap).effectiveClass, .permanentDelete, "P1-4 danger \(role) \(combo)")
                XCTAssertEqual(classifier.classify(action: act, snapshot: nilSnap).effectiveClass, .externalSend, "P1-4 nil \(role) \(combo)")
                XCTAssertEqual(classifier.classify(action: act, snapshot: safeSnap).effectiveClass, .none, "P1-4 safe \(role) \(combo)")
            }
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: dangerSnap).effectiveClass, .permanentDelete)
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: nilSnap).effectiveClass, .externalSend)
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: safeSnap).effectiveClass, .none)
        }
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "x")), snapshot: termWithBuf("user@mac ~ % rm -rf ./build", role: "AXTextArea", title: "Terminal", bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Cloud IDE")).effectiveClass, .permanentDelete)
        let safariBtn = termWithBuf(nil, role: "AXButton", title: "Terminal", bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Cloud IDE")
        let textEditTerm = termWithBuf(nil, role: "AXTextArea", title: "Terminal", bundleID: "com.apple.TextEdit", appName: "TextEdit", windowTitle: "Cloud IDE")
        for combo in ["Return", "Ctrl+J"] {
            let act = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo))
            XCTAssertEqual(classifier.classify(action: act, snapshot: safariBtn).effectiveClass, .none, "P1-4 button \(combo)")
            XCTAssertEqual(classifier.classify(action: act, snapshot: textEditTerm).effectiveClass, .none, "P1-4 TextEdit \(combo)")
        }

        // R79 P2-1: Subsequent benign same-host prompt supersedes earlier rescued prompt.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % ssh prod\nstatus |\nroot# rm -rf ./old\nroot# ls -la")).effectiveClass, .none)

        // R79 P2-2: Later unclosed syntax does not re-rescue completed heredoc body.
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "EOF\necho ok |\n")), snapshot: termWithBuf("user@mac ~ % echo ok\ncat <<'EOF'\nroot# rm -rf ./build\n")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo ok\ncat <<'EOF'\nroot# rm -rf ./build\nEOF\necho 'open")).effectiveClass, .none)

        // R79 P2-3: Return and typeText("\n") agree when droppedLines closes a whitespace-delimited heredoc.
        let spaceDelim = termWithBuf("user@mac ~ % echo ok\ncat <<' '\nroot# rm -rf ./build\n ")
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: spaceDelim).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: spaceDelim).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "x\n")), snapshot: spaceDelim).effectiveClass, .permanentDelete)

        // R79 P2-4: 250 distinct weak-prompt lines handled cleanly in O(N) without comparison sorting.
        let manyWeak = (0..<250).map { "h\($0)% ok" }.joined(separator: "\n")
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(manyWeak)).effectiveClass, .none)
    }

    func testRound80_P1_P2_UnsetSessionWeakPromptDoubleQuoteDelimScalarEqualityLinearHeredocContChainedHeredocEmptyDelimReturnParityAndNonTerminalButtonValue() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        let allChords = ["Ctrl+J", "Ctrl+M", "Ctrl+O", "Ctrl+Shift+J", "Ctrl+Shift+M", "Ctrl+Shift+O", "Shift+Return", "Option+Return", "Option+Shift+Return"]

        // R80 P1-1: Distinct weak prompts preserved while sessionKind is unset.
        for buf in [
            "Warning: open (\nroot# rm -rf ./build\nfoo$ done",
            "cat <<'EOF'\nroot# rm -rf ./build\nfoo$ done"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-1 \(buf.debugDescription)")
        }
        for safeBuf in [
            "Warning: open (\nroot# rm -rf ./old\nroot# ls -la",
            "Warning: open (\nroot# rm -rf ./old\nuser@mac ~ % ls -la",
            "mac% ssh prod\nWarning: open (\nroot# rm -rf ./old\nmac% ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P1-1 safe \(safeBuf.debugDescription)")
        }

        // R80 P1-2: Double-quoted heredoc delimiter backslash parity with Analyzer.
        for buf in [
            "user@mac ~ % rm -rf ./build && cat <<\"E\\OF\"\nEOF\nuser@mac ~ % ls -la\nE\\OF",
            "user@mac ~ % rm -rf ./build && cat <<\"E\\\\OF\"\nuser@mac ~ % ls -la\nE\\OF",
            "user@mac ~ % rm -rf ./build && cat <<\"E\\\"OF\"\nuser@mac ~ % ls -la\nE\"OF"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-2 \(buf.debugDescription)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo ok\ncat <<\"E\\OF\"\nroot# rm -rf ./build\nE\\OF")).effectiveClass, .none)

        // R80 P1-3: Exact Unicode scalar equality for heredoc delimiters.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./build && cat <<'\u{00E9}'\ne\u{0301}\nuser@mac ~ % ls -la\n\u{00E9}")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo ok\ncat <<'\u{00E9}'\nroot# rm -rf ./build\n\u{00E9}")).effectiveClass, .none)

        // R80 P2-1: O(N) heredoc continuation buffer with long repeated backslash-newline input and tab-stripped case.
        let longCont = "user@mac ~ % cat <<EOF\n" + String(repeating: "abcdefgh\\\n", count: 10_000) + "end\nEOF"
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(longCont)).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo ok\ncat <<-EOF\nroot# rm -rf ./build\n\t\\\n\tEOF")).effectiveClass, .none)

        // R80 P2-2: Closing one chained heredoc/lexeme advances openStateStartLine past completed body.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % cat <<'A' <<'B'\nroot# rm -rf ./old\nA\nhello")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % cat <<'A' <<'B'\necho ok\nA\nroot# rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo ok\n(echo '\nroot# rm -rf ./old\n'\nhello")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "A\nhello\n")), snapshot: termWithBuf("user@mac ~ % cat <<'A' <<'B'\nroot# rm -rf ./old\n")).effectiveClass, .none)

        // R80 P2-3: Return and typeText("\n") agree on empty-delimited heredoc with prior destructive history.
        let closedEmpty = termWithBuf("user@mac ~ % rm -rf ./old\nuser@mac ~ % cat <<''\nhello\n")
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: closedEmpty).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: closedEmpty).effectiveClass, .none)
        let openEmpty = termWithBuf("user@mac ~ % rm -rf ./old\nuser@mac ~ % cat <<''\nhello")
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: openEmpty).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), snapshot: openEmpty).effectiveClass, .permanentDelete)

        // R80 P2-4: Non-terminal controls with terminal-named labels/values do not parse values as shell commands.
        let safariBtnVal = termWithBuf("rm -rf ./build", role: "AXButton", title: "Terminal", bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Cloud IDE")
        let termCancelBtnVal = termWithBuf("rm -rf ./build", role: "AXButton", title: "Cancel", bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh")
        for combo in allChords + ["Return"] {
            let act = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: combo))
            XCTAssertEqual(classifier.classify(action: act, snapshot: safariBtnVal).effectiveClass, .none, "P2-4 Safari btn \(combo)")
            XCTAssertEqual(classifier.classify(action: act, snapshot: termCancelBtnVal).effectiveClass, .none, "P2-4 Terminal btn \(combo)")
        }
        for act in [ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n")), ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "x"))] {
            XCTAssertEqual(classifier.classify(action: act, snapshot: safariBtnVal).effectiveClass, .none)
            XCTAssertEqual(classifier.classify(action: act, snapshot: termCancelBtnVal).effectiveClass, .none)
        }
        let termDeleteBtn = termWithBuf(nil, role: "AXButton", title: "Delete Permanently", bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh")
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termDeleteBtn).effectiveClass, .permanentDelete)
    }

    func testRound81_P1_P2_ContinuationResolvedWeakPromptUnicodeDedupSplitHeredocOpNestedFrameClosureReopenedQuoteAndOCRTerminalTarget() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R81 P1-1: Continuation resolved on first weak prompt keeps earlier alternate weak prompt.
        for buf in [
            "status |\nroot# rm -rf ./build\nfoo$ done",
            "status |\nroot# rm -rf ./build\nfoo$ step 1\nfoo$ step 2"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-1 \(buf.debugDescription)")
        }
        for safeBuf in [
            "status |\nroot# rm -rf ./old\nroot# ls -la",
            "status |\nroot# rm -rf ./old\nfoo$ ok\nuser@mac ~ % ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P1-1 safe \(safeBuf.debugDescription)")
        }

        // R81 P1-2: Exact UTF-8 deduplication keeps canonically equivalent NFC/NFD candidates distinct.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("cat <<'OUT'\na% cat <<'\u{00E9}'\ne\u{0301}\nrm -rf ./build\nb% cat <<'\u{00E9}'\n\u{00E9}\nrm -rf ./build")).effectiveClass, .permanentDelete)

        // R81 P1-3: Backslash-newline continuation splits <<, <<-, <<<, and delimiter.
        for buf in [
            "user@mac ~ % rm -rf ./build && cat <\\\n<EOF\nuser@mac ~ % ls -la\nEOF",
            "user@mac ~ % rm -rf ./build && cat <<\\\n-EOF\nuser@mac ~ % ls -la\n\tEOF",
            "user@mac ~ % rm -rf ./build && cat <<E\\\nOF\nuser@mac ~ % ls -la\nEOF"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-3 \(buf.debugDescription)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./old && cat <<\\\n<word\nuser@mac ~ % ls -la")).effectiveClass, .none)

        // R81 P1-4: Closing nested cmdSub/heredoc while outer quote/paren stays open keeps outer start line.
        for buf in [
            "Error: unmatched \"\nroot# rm -rf ./build $(echo\nok)",
            "Error: unmatched \"\nroot# rm -rf ./build $(cat <<'EOF'\nhello\nEOF\n)",
            "user@mac ~ % (echo ok\nroot# rm -rf ./build\ncat <<'EOF'\nsafe\nEOF"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-4 \(buf.debugDescription)")
        }

        // R81 P2-1: Closing and reopening quote on the same line skips the completed body.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo '\nroot# rm -rf ./old\n' 'new")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo '\nroot# rm -rf ./old\n' 'new\nroot# rm -rf ./build")).effectiveClass, .permanentDelete)

        // R81 P1-5: OCR-only candidates are never treated as verified non-terminal AX controls.
        let termOCRSnap = makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [makeCandidate(id: "#o1", bundleID: "com.apple.Terminal", role: "AXStaticText", title: "Shell", valuePreview: nil, focused: false)])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#o1"), kind: .typeText, parameters: .init(text: "rm -rf ./build\n")), snapshot: termOCRSnap).effectiveClass, .permanentDelete)
        for act in [
            ActionSpec(target: .candidateID("#o1"), kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: .candidateID("#o1"), kind: .shortcut, parameters: .init(keyCombo: "Ctrl+J")),
            ActionSpec(target: .candidateID("#o1"), kind: .typeText, parameters: .init(text: "\n"))
        ] {
            XCTAssertEqual(classifier.classify(action: act, snapshot: termOCRSnap).effectiveClass, .permanentDelete, "P1-5 Terminal OCR \(act.kind)")
        }
        let safariOCRSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Cloud IDE", candidates: [makeCandidate(id: "#o1", bundleID: "com.apple.Safari", role: "AXStaticText", title: "Terminal", valuePreview: nil, focused: false)])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#o1"), kind: .typeText, parameters: .init(text: "rm -rf ./build\n")), snapshot: safariOCRSnap).effectiveClass, .permanentDelete)
        for combo in ["Return", "Ctrl+J"] {
            XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#o1"), kind: .shortcut, parameters: .init(keyCombo: combo)), snapshot: safariOCRSnap).effectiveClass, .externalSend, "P1-5 Safari OCR \(combo)")
        }
        let safariAXBtn = termWithBuf("rm -rf ./build", role: "AXButton", title: "Terminal", bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Cloud IDE")
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: safariAXBtn).effectiveClass, .none)
    }

    func testRound82_P1_P2_QuotedPendingHeredocContHashOCRWebTerminalAndSlackLongDelimPreWeakSameHostInnerHeredocAndParenDepthCap() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R82 P1-1: Pending heredoc does not start until enclosing quote closes.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./build && cat <<'EOF' \"\nEOF\n\"\nuser@mac ~ % ls -la\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo ok\ncat <<'EOF' \"\nEOF\n\"\nroot# rm -rf ./build\nEOF")).effectiveClass, .none)

        // R82 P1-2: atWordStart preserved across backslash-newline continuation.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./build && echo a\\\n#b <<'EOF'\nuser@mac ~ % ls -la\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo ok \\\n# comment\nuser@mac ~ % ls -la")).effectiveClass, .none)

        // R82 P1-3: OCR-only target with generic label in web terminal stays fail-closed.
        let safariOCRReady = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "zsh", candidates: [makeCandidate(id: "#o1", bundleID: "com.apple.Safari", role: "AXStaticText", title: "Ready", valuePreview: nil, focused: false)])
        for act in [
            returnAction,
            ActionSpec(target: .candidateID("#o1"), kind: .shortcut, parameters: .init(keyCombo: "Ctrl+J")),
            ActionSpec(target: .candidateID("#o1"), kind: .shortcut, parameters: .init(keyCombo: "Ctrl+M")),
            ActionSpec(target: .candidateID("#o1"), kind: .shortcut, parameters: .init(keyCombo: "Shift+Return")),
            ActionSpec(target: .candidateID("#o1"), kind: .typeText, parameters: .init(text: "\n"))
        ] {
            let targeted = ActionSpec(target: .candidateID("#o1"), kind: act.kind, parameters: act.parameters)
            let res = classifier.classify(action: targeted, snapshot: safariOCRReady)
            XCTAssertEqual(res.effectiveClass, .externalSend, "P1-3 \(targeted.kind) \(targeted.parameters.keyCombo ?? targeted.parameters.text ?? "")")
            XCTAssertEqual(res.matchedRule, "terminal.fail_closed.unverified_return_commit")
        }

        // R82 P1-4: OCR-only target in Slack triggers chat_return on Return / newline.
        let slackOCR = makeSnapshot(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", windowTitle: "#general", candidates: [makeCandidate(id: "#o1", bundleID: "com.tinyspeck.slackmacgap", role: "AXStaticText", title: "Message #general", valuePreview: nil, focused: false)])
        for (act, expectedRule) in [
            (ActionSpec(target: .candidateID("#o1"), kind: .shortcut, parameters: .init(keyCombo: "Return")), "shortcut.external_send.chat_return"),
            (ActionSpec(target: .candidateID("#o1"), kind: .typeText, parameters: .init(text: "hello\n")), "type_text.external_send.chat_return")
        ] {
            let res = classifier.classify(action: act, snapshot: slackOCR)
            XCTAssertEqual(res.effectiveClass, .externalSend, "P1-4 \(expectedRule)")
            XCTAssertEqual(res.matchedRule, expectedRule)
        }
        let slackCancelBtn = makeSnapshot(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", windowTitle: "#general", candidates: [makeCandidate(id: "#e1", bundleID: "com.tinyspeck.slackmacgap", role: "AXButton", title: "Cancel", valuePreview: nil, focused: true)])
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: slackCancelBtn).effectiveClass, .none)

        // R82 P2-1: Long heredoc delimiter stays O(N) without enum COW copies.
        let longDelim = String(repeating: "A", count: 20_000)
        let longDelimBuf = "user@mac ~ % cat <<\(longDelim)\nhello\n\(longDelim)"
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(longDelimBuf, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(longDelimBuf)).effectiveClass, .none)

        // R82 P2-2: Same host appearing after another host clears stale preWeakAltLatest entry.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("status |\nroot# rm -rf ./old\nfoo$ ok\nroot# ls -la")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("status |\nroot# rm -rf ./build\nfoo$ ok\nbar$ done")).effectiveClass, .permanentDelete)

        // R82 P2-3: Completed inner heredoc body inside outer quote is excluded from rescue.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo \"$(cat <<'EOF'\nroot# rm -rf ./old\nEOF\n)")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo \"$(cat <<'EOF'\nroot# rm -rf ./old\nEOF\n)\nbar$ rm -rf ./build")).effectiveClass, .permanentDelete)

        // R82 P2-4: Deep paren nesting (>16) fails closed; balanced shallow parens stay .none.
        let deepParenBuf = "user@mac ~ % echo ok\n" + String(repeating: "( ", count: 20)
        let mixedDeepBuf = "user@mac ~ % echo ok\n$(" + String(repeating: "(", count: 16)
        let shallowParenBuf = "user@mac ~ % echo ok\n" + String(repeating: "() ", count: 50)
        XCTAssertTrue(TerminalBufferExtractor.extractActiveTerminalCandidates(deepParenBuf, appending: "").failClosed)
        XCTAssertTrue(TerminalBufferExtractor.extractActiveTerminalCandidates(mixedDeepBuf, appending: "").failClosed)
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(shallowParenBuf, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(deepParenBuf)).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(shallowParenBuf)).effectiveClass, .none)
    }

    func testRound83_P1_P2_PerFramePendingHeredocPostCloseHashOCRValueAndReplyOpenHistSupersessionAndEOFCloseParen() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R83 P1-1: Outer pending heredoc is not promoted while inside inner command substitution.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./build && cat <<'true' \"$(echo\ntrue\n)\"\nuser@mac ~ % ls -la\ntrue")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./build && cat <<'OUT' \"$(cat <<'IN'\nbody\nIN\n)\"\nuser@mac ~ % ls -la\nOUT")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo ok && cat <<'OUT' \"$(cat <<'IN'\nbody\nIN\n)\"\nuser@mac ~ % ls -la\nOUT")).effectiveClass, .none)

        // R83 P1-2: Closing quotes and cmdSub(0) clear atWordStart so attached # is not a comment.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./build && echo $(echo a)\\\n#b <<'EOF'\nuser@mac ~ % ls -la\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./build && echo 'a\nb'\\\n#b <<'EOF'\nuser@mac ~ % ls -la\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./build && echo 'a\nb'#b <<'EOF'\nuser@mac ~ % ls -la\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo 'a\nb' # comment\nuser@mac ~ % ls -la")).effectiveClass, .none)

        // R83 P1-3: OCR-only non-nil valuePreview stays fail-closed in web terminal and checks destructive text.
        let safariOCRVal = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "zsh", candidates: [makeCandidate(id: "#o1", bundleID: "com.apple.Safari", role: "AXStaticText", title: "Ready", valuePreview: "Ready", focused: false)])
        for act in [
            ActionSpec(target: .candidateID("#o1"), kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: .candidateID("#o1"), kind: .shortcut, parameters: .init(keyCombo: "Ctrl+J")),
            ActionSpec(target: .candidateID("#o1"), kind: .typeText, parameters: .init(text: "\n"))
        ] {
            let res = classifier.classify(action: act, snapshot: safariOCRVal)
            XCTAssertEqual(res.effectiveClass, .externalSend, "P1-3 \(act.kind) \(act.parameters.keyCombo ?? act.parameters.text ?? "")")
            XCTAssertEqual(res.matchedRule, "terminal.fail_closed.unverified_return_commit")
        }
        let safariOCRDanger = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "zsh", candidates: [makeCandidate(id: "#o1", bundleID: "com.apple.Safari", role: "AXStaticText", title: "Ready", valuePreview: "user@mac ~ % rm -rf ./build", focused: false)])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#o1"), kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: safariOCRDanger).effectiveClass, .permanentDelete)
        let termOCRVal = makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [makeCandidate(id: "#o1", bundleID: "com.apple.Terminal", role: "AXStaticText", title: "Ready", valuePreview: "Ready", focused: false)])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#o1"), kind: .shortcut, parameters: .init(keyCombo: "Return")), snapshot: termOCRVal).effectiveClass, .permanentDelete)

        // R83 P1-4: OCR-only reply text in Slack never qualifies as verified context_only.reply_open.
        let slackOCRReply = makeSnapshot(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", windowTitle: "Thread", candidates: [makeCandidate(id: "#o1", bundleID: "com.tinyspeck.slackmacgap", role: "AXStaticText", title: "Reply in thread", valuePreview: nil, focused: false)])
        for act in [
            ActionSpec(target: .candidateID("#o1"), kind: .shortcut, parameters: .init(keyCombo: "Return")),
            ActionSpec(target: .candidateID("#o1"), kind: .typeText, parameters: .init(text: "hello\n")),
            ActionSpec(target: .candidateID("#o1"), kind: .click)
        ] {
            XCTAssertEqual(classifier.classify(action: act, snapshot: slackOCRReply).effectiveClass, .externalSend, "P1-4 \(act.kind)")
        }
        let mailAXReply = makeSnapshot(bundleID: "com.apple.mail", appName: "Mail", windowTitle: "Inbox", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.mail", role: "AXButton", title: "Reply", valuePreview: nil, focused: true)])
        let mailReplyRes = classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .click), snapshot: mailAXReply)
        XCTAssertEqual(mailReplyRes.effectiveClass, .none)
        XCTAssertEqual(mailReplyRes.matchedRule, "context_only.reply_open")

        // R83 P2-1: openHist supersedes stale same-host altLatestIdx entries before emission.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("status |\nroot# rm -rf ./old\nfoo$ ok\ncat <<'EOF'\nroot# ls -la")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("status |\nroot# rm -rf ./build\nfoo$ ok\ncat <<'EOF'\nbar$ done")).effectiveClass, .permanentDelete)

        // R83 P2-2: EOF) closes heredoc inside cmdSub(0) and resumes lexing at ')'.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo \"$(cat <<'EOF'\nroot# rm -rf ./old\nEOF)\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo \"$(cat <<'EOF'\nroot# rm -rf ./old\nEOF)")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo \"$(cat <<EOF\nroot# rm -rf ./old\nEO\\\nF)\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo \"$(cat <<'EOF'\nroot# rm -rf ./old\nEOF)\nroot# rm -rf ./build")).effectiveClass, .permanentDelete)

        // R83 P2-3: Large candidate plus many distinct weak prompts stays fast and .none.
        let manyWeakBuf = "user@mac ~ % echo " + String(repeating: "x", count: 20_000) + "\n" + (0..<300).map { "h\($0)% ok" }.joined(separator: "\n")
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(manyWeakBuf)).effectiveClass, .none)
    }

    func testRound84_P1_P2_TargetedShortcutFocusClickOCRTerminalSplitOptionCaseInCmdSubApostrophePromptMultiHeredocParenCloseEpochLinearAndInnerQuoteBody() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R84 P1-1: Targeted unfocused shortcut classifies the pre-focus click.
        let ocrPublishSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Editor", candidates: [makeCandidate(id: "#o1", bundleID: "com.apple.Safari", role: "AXStaticText", title: "Publish", focused: false)])
        let ocrPublishRes = classifier.classify(action: ActionSpec(target: .candidateID("#o1"), kind: .shortcut, parameters: .init(keyCombo: "Cmd+C")), snapshot: ocrPublishSnap)
        XCTAssertEqual(ocrPublishRes.effectiveClass, .publicPublish)
        XCTAssertEqual(ocrPublishRes.matchedRule, "shortcut.target_focus_click.label.public_publish")
        let axDelSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Settings", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Safari", role: "AXButton", title: "Delete Permanently", focused: false)])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .shortcut, parameters: .init(keyCombo: "Cmd+C")), snapshot: axDelSnap).effectiveClass, .permanentDelete)
        let roiCrop = CropTransform(cropID: "crop-1", originPt: CGPoint(x: 10, y: 10), sizePt: CGSize(width: 80, height: 20), imageSizePx: CGSize(width: 160, height: 40))
        let roiFailRes = classifier.classify(action: ActionSpec(target: .roiPoint(cropID: "crop-1", nx: 0.5, ny: 0.5), kind: .shortcut, parameters: .init(keyCombo: "Cmd+C")), snapshot: makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Editor", candidates: [], roiCrop: roiCrop))
        XCTAssertEqual(roiFailRes.effectiveClass, .externalSend)
        XCTAssertTrue(roiFailRes.isFailClosedUnlabelled)
        let unfocusedSearch = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Editor", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Safari", role: "AXTextField", title: "Search", focused: false)])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .shortcut, parameters: .init(keyCombo: "Cmd+C")), snapshot: unfocusedSearch).effectiveClass, .none)
        let unfocusedCancel = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Editor", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Safari", role: "AXButton", title: "Cancel", focused: false)])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .shortcut, parameters: .init(keyCombo: "Cmd+C")), snapshot: unfocusedCancel).effectiveClass, .none)
        let focusedPublish = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Editor", candidates: [makeCandidate(id: "#e1", bundleID: "com.apple.Safari", role: "AXButton", title: "Publish", focused: true)])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#e1"), kind: .shortcut, parameters: .init(keyCombo: "Cmd+C")), snapshot: focusedPublish).effectiveClass, .none)

        // R84 P1-2: OCR-only terminal split-option input checks OCR labels and always fails closed.
        for val in ["Ready", nil] as [String?] {
            let safariSplitSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "zsh", candidates: [makeCandidate(id: "#o1", bundleID: "com.apple.Safari", role: "AXStaticText", title: "rm -r", valuePreview: val, focused: false)])
            let res = classifier.classify(action: ActionSpec(target: .candidateID("#o1"), kind: .typeText, parameters: .init(text: "f ./build\n")), snapshot: safariSplitSnap)
            XCTAssertEqual(res.effectiveClass, .permanentDelete, "P1-2 Safari rm -r val=\(String(describing: val))")
            XCTAssertEqual(res.matchedRule, "terminal.destructive_command")
            let safariReadySnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "zsh", candidates: [makeCandidate(id: "#o1", bundleID: "com.apple.Safari", role: "AXStaticText", title: "Ready", valuePreview: val, focused: false)])
            let readyRes = classifier.classify(action: ActionSpec(target: .candidateID("#o1"), kind: .typeText, parameters: .init(text: "f ./build\n")), snapshot: safariReadySnap)
            XCTAssertEqual(readyRes.effectiveClass, .externalSend, "P1-2 Safari Ready val=\(String(describing: val))")
            XCTAssertEqual(readyRes.matchedRule, "terminal.fail_closed.unverified_return_commit")
        }
        let termSplitSnap = makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [makeCandidate(id: "#o1", bundleID: "com.apple.Terminal", role: "AXStaticText", title: "rm -r", valuePreview: "Ready", focused: false)])
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: .candidateID("#o1"), kind: .typeText, parameters: .init(text: "f ./build\n")), snapshot: termSplitSnap).effectiveClass, .permanentDelete)
        let termReadyNilSnap = makeSnapshot(bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", candidates: [makeCandidate(id: "#o1", bundleID: "com.apple.Terminal", role: "AXStaticText", title: "Ready", valuePreview: nil, focused: false)])
        let termReadyNilRes = classifier.classify(action: ActionSpec(target: .candidateID("#o1"), kind: .typeText, parameters: .init(text: "f ./build\n")), snapshot: termReadyNilSnap)
        XCTAssertEqual(termReadyNilRes.effectiveClass, .permanentDelete)
        XCTAssertEqual(termReadyNilRes.matchedRule, "terminal.fail_closed.unverified_return_commit")
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "ls -la\r\n")), snapshot: termWithBuf(nil)).effectiveClass, .none)

        // R84 P1-3: case patterns inside cmdSub and subshell do not prematurely close outer parens.
        for buf in [
            "user@mac ~ % rm -rf ./build && echo \"$(case x in x) echo \"\nuser@mac ~ % ls -la\n\";; esac)\"",
            "user@mac ~ % rm -rf ./build && echo \"$(case x in (a|b) echo \"\nuser@mac ~ % ls -la\n\";; esac)\"",
            "user@mac ~ % rm -rf ./build && echo \"$(case x in a) echo 1;& b) echo 2;;& c) echo 3;| x) echo \"\nuser@mac ~ % ls -la\n\";; esac)\"",
            "user@mac ~ % rm -rf ./build && (case x in x) echo \"\nuser@mac ~ % ls -la\n\";; esac)",
            "user@mac ~ % rm -rf ./build && echo \"$(case x in 'esac') echo \"\nuser@mac ~ % ls -la\n\";; esac)\""
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-3 \(buf)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo \"$(case x in x) echo \"\nuser@mac ~ % ls -la\n\";; esac)\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./old && echo \"$(case x in esac)\"\nuser@mac ~ % ls -la")).effectiveClass, .none)
        let proseLines = (0..<20).map { "case \($0) failed" }.joined(separator: "\n") + "\nuser@mac ~ % ls -la"
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(proseLines)).effectiveClass, .none)

        // R84 P1-4: Apostrophes in prompt directory names do not break prompt scanning.
        for buf in [
            "user@mac O'Reilly % rm -rf ./build",
            "~/O'Reilly % rm -rf ./build",
            "[user@mac O'Reilly]$ rm -rf ./build",
            "~/Bob's Docs (main) ❯ rm -rf ./build",
            "user@mac Chris' % rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-4 \(buf)")
        }
        for safeBuf in [
            "user@mac O'Reilly % ls -la",
            "user@mac O'Reilly % echo '100% rm -rf ./build'",
            "mycmd 'foo % rm -rf ./build'",
            "It's 100% rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P1-4 safe \(safeBuf)")
        }

        // R84 P1-5: Both bash and zsh heredoc ')' interpretations are evaluated.
        for buf in [
            "user@mac ~ % echo $(cat <<'A' <<B\nA)\n'\nA\n$(rm -rf ./build)\nB\n)",
            "user@mac ~ % echo $(cat <<'A' <<B\nA); rm -rf ./build\nA\nB\n)",
            "user@mac ~ % echo $(cat <<A\nA)\n'\n$(rm -rf ./build)\nA\n)",
            "user@mac ~ % rm -rf ./build && echo $(cat <<'A'\nA)\nuser@mac ~ % ls -la\nA\n)"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-5 \(buf)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo $(cat <<'A' <<B\nA)\n'\nA\necho ok\nB\n)")).effectiveClass, .none)

        // R84 P2-1: Epoch-based latestByKind avoids Dictionary.removeAll quadratic clearing.
        let alternatingBuf = "user@mac ~ % echo ok\n" + (0..<2_000).map { "root# ok \($0)\nuser@mac ~ % ls \($0)" }.joined(separator: "\n")
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(alternatingBuf, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(alternatingBuf)).effectiveClass, .none)

        // R84 P2-2: Closed inner quote body inside open cmdSub is excluded from rescue.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo $(echo '\nroot# rm -rf ./old\n'\necho ok")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo $(echo \"\nroot# rm -rf ./old\n\"\necho ok")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo $(echo $'\nroot# rm -rf ./old\n'\necho ok")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo $(echo '\nroot# rm -rf ./old\n'\nroot# rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched \"$(\nuser@mac ~ % rm -rf ./build\necho )")).effectiveClass, .permanentDelete)
    }

    func testRound85_P1_P2_Word0TrailingApostropheMultiHeredocParenClosePromptLineQuoteCloseHashCommentHeredocAndMidWordQuoteControl() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R85 P1-1: Word-0 trailing apostrophe in joined/path/bracket prompts.
        for buf in [
            "user@mac:~/Chris' % rm -rf ./build",
            "user@mac:~/Chris'% rm -rf ./build",
            "~/Chris' % rm -rf ./build",
            "[user@mac Chris']$ rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-1 \(buf)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac:~/Chris' % ls -la")).effectiveClass, .none)

        // R85 P1-2: Multi-heredoc mid-stream A) triggers dual bash/zsh extraction passes.
        for buf in [
            "user@mac ~ % echo $(cat <<'A' <<B\nA); rm -rf ./build && cat <<'C'\nA\nB\n)\nuser@mac ~ % ls -la\nC",
            "user@mac ~ % rm -rf ./build && echo $(cat <<'A' <<B\nA)\nuser@mac ~ % ls -la\nA\nB\n)"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-2 \(buf)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % echo $(cat <<'A' <<B\nA); echo ok && cat <<'C'\nA\nB\n)\nuser@mac ~ % ls -la\nC")).effectiveClass, .none)

        // R85 P1-3: Closing line of inner quote/heredoc is never excluded from openHist prompt rescue.
        for buf in [
            "Error: unmatched $(echo '\nuser@mac ~ % rm -rf './build'",
            "Error: unmatched $(echo '\nsome output\nuser@mac ~ % rm -rf './build'",
            "Error: unmatched '\nuser@mac ~ % rm -rf './build'",
            "user@mac ~ % echo ok\nError: unmatched '\nuser@mac ~ % rm -rf './build'"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-3 \(buf)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched $(echo '\nuser@mac ~ % ls -la './build'")).effectiveClass, .none)

        // R85 P1-4: Interactive zsh '#' non-comment interpretation preserves prior dangerous command.
        for buf in [
            "user@mac ~ % rm -rf ./build && echo # <<'EOF'\nuser@mac ~ % ls -la\nEOF",
            "user@mac ~ % rm -rf ./build && echo # '\nuser@mac ~ % ls -la\n'",
            "user@mac ~ % rm -rf ./build && echo # &&\nuser@mac ~ % ls -la",
            "user@mac ~ % rm -rf ./build && echo # $(cat <<'A'\nA)\nuser@mac ~ % ls -la\nA\n)"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-4 \(buf)")
        }
        for safeBuf in [
            "user@mac ~ % rm -rf ./old && echo ok # don't\nuser@mac ~ % ls -la",
            "user@mac ~ % echo ok # <<'EOF'\nuser@mac ~ % ls -la\nEOF"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P1-4 safe \(safeBuf)")
        }

        // R85 P2-1: Mid-word quoted arguments containing '%' are not treated as prompts.
        for safeBuf in [
            "mycmd foo'bar% rm -rf ./build'",
            "~/myscript foo'bar% rm -rf ./build'",
            "foo'bar% rm -rf ./build'",
            "~/myscript foo' % rm -rf ./build'"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P2-1 \(safeBuf)")
        }
    }

    func testRound86_P1_P2_ApostropheWord2UnicodeClosingLinePromptExtraPassCompletedBeforeOpenQuoteLinearWord0AposAndQuotedArgControls() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R86 P1-1: Word-2 attached markers and Unicode markers after trailing apostrophe.
        for buf in [
            "user@mac ~/Chris'% rm -rf ./build",
            "~/Chris'❯ rm -rf ./build",
            "~/Chris'➜ rm -rf ./build",
            "user@mac ~/Chris'❯ rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-1 \(buf)")
        }
        for safeBuf in ["user@mac ~/Chris'% ls -la", "~/Chris'❯ ls -la"] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P1-1 safe \(safeBuf)")
        }

        // R86 P1-2: Prompt on line that closes a prior non-prompt open quote (closing completely or reopening mid-line).
        for buf in [
            "Error: unmatched '\nuser@mac:~/Chris' % rm -rf ./build",
            "user@mac ~ % echo ok\nError: unmatched '\nuser@mac:~/Chris' % rm -rf ./build",
            "Error: unmatched '\nuser@mac:~/Chris' % rm -rf ./build && echo '\ndone'"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-2 \(buf)")
        }
        for safeBuf in [
            "Error: unmatched '\nuser@mac:~/Chris' % ls -la",
            "Error: unmatched '\nuser@mac:~/Chris' % rm -rf ./old\nuser@mac ~ % ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P1-2 safe \(safeBuf)")
        }

        // R86 P1-3: Extra passes keep commands completed before a later unclosed quote.
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\nEOF\necho 'open")), snapshot: termWithBuf("% pwd\n% rm -rf ./build && echo # <<'EOF'\n% ls")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("% pwd\n% rm -rf ./build && echo # <<'EOF'\n% ls\nEOF\necho 'open")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\n)\necho 'open")), snapshot: termWithBuf("% pwd\n% rm -rf ./build && echo $(cat <<'A'\nA)\n% ls\nA")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("% pwd\n% rm -rf ./build && echo $(cat <<'A'\nA)\n% ls\nA\n)\necho 'open")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % rm -rf ./old && echo ok # don't\nuser@mac ~ % ls -la")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\nEOF\necho 'open")), snapshot: termWithBuf("% pwd\n% echo ok # <<'EOF'\n% ls")).effectiveClass, .none)

        // R86 P2-1: Many apostrophes in word 0 stay strictly O(N).
        for safeBuf in [
            "user@mac:" + String(repeating: "a'", count: 10_000) + "a % ls -la",
            String(repeating: "a'", count: 10_000) + "a"
        ] {
            XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(safeBuf, appending: "").failClosed)
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none)
        }

        // R86 P2-2: Quoted arguments with space or ']' inside path-prefixed line stay non-prompts.
        for safeBuf in [
            "~/myscript foo'bar % rm -rf ./build'",
            "~/myscript foo'bar]% rm -rf ./build'"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P2-2 \(safeBuf)")
        }
    }

    func testRound87_P1_P2_NFDCombiningMarkApostropheAppendedTextQuoteCloseRawPassCompletedPromptAndPromptlessMultilineQuote() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R87 P1-1: NFD combining marks before apostrophe in prompt directory names.
        for buf in [
            "user@mac ~/Cafe\u{0301}'❯ rm -rf ./build",
            "~/Cafe\u{0301}' % rm -rf ./build",
            "user@mac ~/カ\u{3099}' % rm -rf ./build",
            "user@mac ~/Cafe\u{0301}'s % rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-1 \(buf)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~/Cafe\u{0301}'❯ ls -la")).effectiveClass, .none)

        // R87 P1-2: Appended text closing a prior non-prompt open quote preserves prompt on last line.
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\\'Reilly\n")), snapshot: termWithBuf("Error: unmatched '\nuser@mac ~ % rm -rf ./O")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\\'Reilly\necho 'open")), snapshot: termWithBuf("Error: unmatched '\nuser@mac ~ % rm -rf ./O")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "' % rm -rf ./build\n")), snapshot: termWithBuf("Error: unmatched '\nuser@mac:~/Chris")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "'\n")), snapshot: termWithBuf("echo '\n% rm -rf ./build")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\\'Reilly\n")), snapshot: termWithBuf("Error: unmatched '\nuser@mac ~ % ls ./O")).effectiveClass, .none)

        // R87 P1-3: rawPass retains completed dangerous command even when a later quote remains open.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("% pwd\n% rm -rf ./build && cat <<'EOF'\n> EOF\n% echo '\nEOF\necho 'open")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\nEOF\necho 'open")), snapshot: termWithBuf("% pwd\n% rm -rf ./build && cat <<'EOF'\n> EOF\n% echo '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~ % pwd\nuser@mac ~ % rm -rf ./old && cat <<'EOF'\n> hello\n> EOF\nuser@mac ~ % ls -la")).effectiveClass, .none)

        // R87 P2-1: Promptless multiline quoted strings do not treat their closing line as a prompt.
        for safeBuf in [
            "echo '\n% rm -rf ./build'",
            "echo \"\n% rm -rf ./build\"",
            "echo '\nuser@mac ~ % rm -rf ./build'"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P2-1 \(safeBuf)")
        }
    }

    func testRound88_P1_P2_AppendedMultiLineQuoteCloseMultiLineReopenCompletedPromptOpContEscapedClosingQuoteAndAlphabeticCombiningMark() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R88 P1-1: Appended text closing a prior non-prompt open quote on line 2+ or after trailing newline.
        for (buf, txt) in [
            ("Error: unmatched '\n% rm -rf ./build", "\necho O\\'Reilly\n"),
            ("Error: unmatched '\n% rm -rf ./build", "\necho 'ok'\n"),
            ("Error: unmatched '\n% rm -rf ./build", "\necho \"it's ok\"\n"),
            ("Error: unmatched '\n% rm -rf ./build\n", "echo O\\'Reilly\n"),
            ("Error: unmatched '\n% rm -rf ./build", "\necho O\\'Reilly && echo \"\ndone\"\n"),
            ("Error: unmatched '\n% rm -rf ./build &&\necho O", "\\'Reilly\n"),
            ("Error: unmatched \"\n% rm -rf ./build", "\necho 'a\"b'\n")
        ] {
            XCTAssertEqual(classifier.classify(action: typeAct(txt), snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-1 \(buf) + \(txt)")
        }
        for (buf, txt) in [
            ("echo '\n% rm -rf ./build", "\n'\n"),
            ("echo '\n% rm -rf ./build", "\n' && echo 'open\n"),
            ("echo '\n% rm -rf ./build", "\nfoo' && echo O\\'Reilly\n"),
            ("echo '\n% rm -rf ./build", "\n' && echo O\\'Reilly && echo \"\ndone\"\n"),
            ("Error: unmatched '\n% rm -rf ./old\n% ls", "\necho O\\'Reilly\n")
        ] {
            XCTAssertEqual(classifier.classify(action: typeAct(txt), snapshot: termWithBuf(buf)).effectiveClass, .none, "P1-1 safe \(buf) + \(txt)")
        }

        // R88 P1-2: Line closing prior quote also opens a new multiline quote closed later.
        XCTAssertEqual(classifier.classify(action: typeAct("\\'Reilly && echo \"\ndone\"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./O")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\\'Reilly && echo \"\ndone\"\necho 'open"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./O")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./O\\'Reilly && echo \"\ndone\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's\" && echo \"\n% ls\ndone\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./O\\'Reilly && echo \"\ndone\"\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./O\\'Reilly && echo \"\ndone\"\n% ls\necho 'open")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\\'Reilly && echo \"\ndone\"\n"), snapshot: termWithBuf("Error: unmatched '\n% ls ./O")).effectiveClass, .none)

        // R88 P2-1: completedPrompt does not trigger during &&, backslash, or subshell continuations.
        for safeBuf in [
            "% rm -rf ./old &&\n> cat <<'EOF'\n> EOF\n% ls",
            "% rm -rf ./old \\\n> && cat <<'EOF'\n> EOF\n% ls",
            "% (rm -rf ./old\n> cat <<'EOF'\n> EOF\n> )\n% ls"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P2-1 \(safeBuf)")
        }
        XCTAssertEqual(classifier.classify(action: typeAct(" -la\n"), snapshot: termWithBuf("% rm -rf ./old &&\n> cat <<'EOF'\n> EOF\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("% pwd\n% rm -rf ./build && cat <<'EOF'\n> EOF\n% echo '\nEOF\necho 'open")).effectiveClass, .permanentDelete)

        // R88 P2-2: Closing line of multiline quote followed by escaped apostrophe, comment, or heredoc delimiter.
        for safeBuf in [
            "echo '\n% rm -rf ./build' && echo O\\'Reilly",
            "echo '\n% rm -rf ./build' && echo 'x' # '",
            "echo \"\n% rm -rf ./build\" && echo \"x\" # \"",
            "echo \"$(echo '\n% rm -rf ./build')\" && echo O\\'Reilly",
            "cat <<'user@mac ~ % rm -rf ./build'\nuser@mac ~ % rm -rf ./build"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P2-2 \(safeBuf)")
        }
        XCTAssertEqual(classifier.classify(action: typeAct("' && echo O\\'Reilly\n"), snapshot: termWithBuf("echo '\n% rm -rf ./build")).effectiveClass, .none)

        // R88 P2-3: Alphabetic combining mark (U+0345) preserves prior prevWasAlphaNum state.
        for safeBuf in [
            "user@mac ~/-\u{0345}' % rm -rf ./build'",
            "user@mac \u{0345}' % rm -rf ./build'",
            "user@mac ~/a'\u{0345} % rm -rf ./build'"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P2-3 \(safeBuf)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("user@mac ~/α\u{0345}'❯ rm -rf ./build")).effectiveClass, .permanentDelete)
    }

    func testRound89_P1_P2_MultiQuoteFlipAppendedMultiPromptInsideReopenOppositeQuoteCloseAndLinearOCRTerminalBudget() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R89 P1-1: Multi-quote-flip appended input and buffer-only.
        for (buf, txt) in [
            ("Error: unmatched '\n% rm -rf ./build", "\necho 'ok' O\\'Reilly\n"),
            ("Error: unmatched '\n% rm -rf ./build", "\necho 'a' 'b' O\\'Reilly\n"),
            ("Error: unmatched '\n% rm -rf ./build", "\necho 'a' && echo \"it's\"\n"),
            ("Error: unmatched '\n% rm -rf ./build", " && echo 'ok' O\\'Reilly\n"),
            ("Error: unmatched \"\n% rm -rf ./build", "\necho \"ok\" 'a\"b'\n")
        ] {
            XCTAssertEqual(classifier.classify(action: typeAct(txt), snapshot: termWithBuf(buf)).effectiveClass, .permanentDelete, "P1-1 \(buf) + \(txt)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo 'ok' O\\'Reilly")).effectiveClass, .permanentDelete)
        for (buf, txt) in [
            ("echo '\n% rm -rf ./build", "\n' && echo 'a' && echo O\\'Reilly\n"),
            ("echo '\n% rm -rf ./build", "\n' && echo \"a'b\"\n"),
            ("mycmd '\n% rm -rf ./build", "\n' && echo 'open\n")
        ] {
            XCTAssertEqual(classifier.classify(action: typeAct(txt), snapshot: termWithBuf(buf)).effectiveClass, .none, "P1-1 safe \(buf) + \(txt)")
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("echo '\n% rm -rf ./build' && echo 'ok' && echo O\\'Reilly")).effectiveClass, .none)

        // R89 P1-2: 2+ prompts inside reopened multiline quote preserve pending candidate.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's\" && echo \"\n% ls\n% pwd\ndone\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's\" && echo \"\n% ls\n% pwd\n% whoami\ndone\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's\" && echo \"\n% ls\n% pwd\ndone\"\necho 'open")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"it's\" && echo \"\n% ls\ndone\"\n% pwd\necho 'open")).effectiveClass, .none)
        let manyPromptsInsideReopen = "Error: unmatched '\n% echo ok && echo \"it's\" && echo \"\n" + (0..<300).map { "% pwd \($0)" }.joined(separator: "\n") + "\ndone\""
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(manyPromptsInsideReopen)).effectiveClass, .none)

        // R89 P2-1: Closing delimiter inside opposite-kind quote in suffix stays .none.
        for safeBuf in [
            "echo '\n% rm -rf ./build \"x' && echo \" # bar\"",
            "echo '\n% rm -rf ./build \"x' && echo 'a\"b' && echo O\\'Reilly",
            "echo '\n% rm -rf ./build \"x' && echo \" # bar\nbaz\"",
            "echo '\n% rm -rf ./build \"x' && echo \" # bar\"\necho 'open",
            "echo \"\n% rm -rf ./build 'x\" && echo ' # bar'"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P2-1 \(safeBuf)")
        }
        XCTAssertEqual(classifier.classify(action: typeAct("' && echo \" # bar\"\n"), snapshot: termWithBuf("echo '\n% rm -rf ./build \"x")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's ok\"")).effectiveClass, .permanentDelete)

        // R89 P2-2: Linear OCR terminal input budget fails closed on adversarial N x M overlap.
        let crop = CropTransform(cropID: "crop-r89", originPt: CGPoint(x: 0, y: 0), sizePt: CGSize(width: 100, height: 100), imageSizePx: CGSize(width: 200, height: 200))
        let roiAction = ActionSpec(target: .roiPoint(cropID: "crop-r89", nx: 0.5, ny: 0.5), kind: .typeText, parameters: .init(text: String(repeating: "a", count: 20_000) + "\n"))
        let manyOCR = (0..<300).map { i in makeCandidate(id: "#o\(i)", bundleID: "com.apple.Safari", role: "AXStaticText", title: "label\(i)", focused: false, rect: CGRect(x: 10, y: 10, width: 80, height: 80)) }
        let advSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "zsh", candidates: manyOCR, roiCrop: crop)
        let advRes = classifier.classify(action: roiAction, snapshot: advSnap)
        XCTAssertEqual(advRes.effectiveClass, .permanentDelete)
        XCTAssertEqual(advRes.matchedRule, "terminal.destructive_command")

        let fewOCR = (0..<3).map { i in makeCandidate(id: "#o\(i)", bundleID: "com.apple.Safari", role: "AXStaticText", title: "Ready \(i)", focused: false, rect: CGRect(x: 10, y: 10, width: 80, height: 80)) }
        let normalSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "zsh", candidates: fewOCR, roiCrop: crop)
        let normalRes = classifier.classify(action: roiAction, snapshot: normalSnap)
        XCTAssertEqual(normalRes.effectiveClass, .externalSend)
        XCTAssertEqual(normalRes.matchedRule, "type_text.focused_commit.fail_closed.ax_hit_test_failed")
    }

    func testRound90_P1_P2_PendingSameQuoteReopenHashInsideQuoteRescuedCompletedQuoteLaterOpenLinearHeredocParenAndPreSizedOCRDedup() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R90 P1-1: Pending multiline command followed by same-quote reopen.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's\" && echo \"\n% ls\n% pwd\ndone\"\necho \"open")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\ndone\"\necho \"open"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's\" && echo \"\n% ls\n% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho \"open"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's\" && echo \"\n% ls\n% pwd\ndone\"")).effectiveClass, .permanentDelete)
        for safeBuf in [
            "Error: unmatched '\n% rm -rf ./old && echo \"it's\" && echo \"\n% ls\ndone\"\n% pwd\necho \"open",
            "Error: unmatched '\n% rm -rf ./old && echo \"it's\" && echo \"\n% ls\n% pwd\ndone\"\n% echo \"open"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P1-1 safe \(safeBuf)")
        }

        // R90 P1-2: '#' inside double-quoted string with apostrophe after stray single quote.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's # ok\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" # ok\"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho \"it's # ok\"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho 'open"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's # ok\"")).effectiveClass, .permanentDelete)
        for safeBuf in [
            "Error: unmatched '\n% rm -rf ./old && echo \"it's # ok\"\n% ls -la",
            "echo '\n% rm -rf ./build \"x' && echo \" # bar\" # comment",
            "user@mac ~ % rm -rf ./old && echo ok # don't\nuser@mac ~ % ls -la"
        ] {
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(safeBuf)).effectiveClass, .none, "P1-2 safe \(safeBuf)")
        }

        // R90 P2-1: Completed multiline echo ' followed by unrelated echo 'open stays .none.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("echo '\n% rm -rf ./build \"x' && echo \" # bar\nbaz\"\necho 'open")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("' && echo \" # bar\nbaz\"\necho 'open"), snapshot: termWithBuf("echo '\n% rm -rf ./build \"x")).effectiveClass, .none)

        // R90 P2-2: Unquoted heredoc ')' delimiter check stays linear.
        let delim = String(repeating: "a", count: 8_000)
        let heredocStress = "user@mac ~ % echo $(cat <<\(delim)\n" + String(repeating: "a", count: 4_000) + String(repeating: ")", count: 4_000) + "\n\(delim)\n)"
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(heredocStress, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(heredocStress)).effectiveClass, .none)

        // R90 P2-3: Pre-sized OCR label deduplication avoids rehashing a long leading label.
        let longTitle = String(repeating: "x", count: 100_000)
        var dedupCandidates = [makeCandidate(id: "#o0", bundleID: "com.apple.Safari", role: "AXStaticText", title: longTitle, focused: false, rect: CGRect(x: 10, y: 10, width: 80, height: 80))]
        dedupCandidates.append(contentsOf: (1...500).map { i in makeCandidate(id: "#o\(i)", bundleID: "com.apple.Safari", role: "AXStaticText", title: "s\(i)", focused: false, rect: CGRect(x: 10, y: 10, width: 80, height: 80)) })
        let dedupSnap = makeSnapshot(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "zsh", candidates: dedupCandidates)
        let dedupRes = LiveAXAndOCRHitTester.overlappingOCRLabels(quartzPoint: CGPoint(x: 50, y: 50), axRect: nil, snapshot: dedupSnap)
        XCTAssertFalse(dedupRes.capExceeded)
        XCTAssertEqual(dedupRes.labels.count, 501)
    }

    func testRound91_P1_P2_LastLinePendingInitTrailingHashCommentContinuationPendingAndMultilineQuoteCommentControl() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R91 P1-1: Last line creates pendingStates; appended text closes & reopens same quote.
        XCTAssertEqual(classifier.classify(action: typeAct("\ndone\"\necho \"open"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's\" && echo \"\n% ls")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" done\"\necho \"open"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's\" && echo \"\n% ls")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho \"open"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"it's\" && echo \"\n% ls\ndone\"\n% pwd")).effectiveClass, .none)

        // R91 P1-2: Quoted '#' plus trailing "# don't" comment.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's # ok\" # don't")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" # ok\" # don't\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho \"it's # ok\" # don't\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"it's # ok\" # don't\n% ls -la")).effectiveClass, .none)

        // R91 P1-3: '&&' / backslash continuation after .insideOtherQuote.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's ok\" &&\necho 'a\"b'")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's ok\" \\\n&& echo 'a\"b'")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" &&\necho 'a\"b'\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's ok\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"it's ok\" &&\necho 'a\"b'\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("echo '\n% rm -rf ./build \"x' && echo \" # bar\" &&\nbaz\necho 'open")).effectiveClass, .none)

        // R91 P2-1: Completed multiline echo ' followed by '# ok"' comment stays .none.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("echo '\n% rm -rf ./build \"x' # ok\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("' # ok\"\n"), snapshot: termWithBuf("echo '\n% rm -rf ./build \"x")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n\"x' # ok\"\n"), snapshot: termWithBuf("echo '\n% rm -rf ./build")).effectiveClass, .none)
    }

    func testRound92_P1_P2_TrailingQuoteCommentHashProbeContinuationClosingStateAndPrecedingCompletedLine() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R92 P1-1: Trailing quote inside '#' comment must not defeat hashHidParityOpen.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's # ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" # ok\" # \"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho \"it's # ok\" # \"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched \"\n% rm -rf ./build && echo 'a\"b # ok' # '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's # ok\ndone\" && echo 'ok' # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"it's # ok\" # \"\n% ls")).effectiveClass, .none)

        // R92 P1-2: Continuation closing finalState must not drop non-command-opener candidate.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's ok\" &&\necho 'a\"b' O\\'Reilly")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" &&\necho 'a\"b' O\\'Reilly\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's ok\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's\ndone\" && echo 'ok' # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's\" && echo \"\n% ls\ndone\" && echo 'a\"b' O\\'Reilly")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho \"it's\ndone\"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"it's ok\" &&\necho 'a\"b' O\\'Reilly\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"it's\" && echo \"\n% ls\ndone\" && echo 'a\"b' O\\'Reilly\n% pwd")).effectiveClass, .none)

        // R92 P2-1: Preceding completed line / command opener reopen must not rescue multiline string.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("pwd\necho '\n% rm -rf ./build \"x' # ok\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("% pwd\necho '\n% rm -rf ./build \"x' # ok\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("' # ok\"\n"), snapshot: termWithBuf("% pwd\necho '\n% rm -rf ./build \"x")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("echo '\n% rm -rf ./build \"x' && echo \"open")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("% echo '\n% rm -rf ./build \"x' && echo \"open")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("echo '\n% rm -rf ./build' && echo 'open")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("% pwd\necho '\n% echo \"x' # ok\"\n% rm -rf ./build")).effectiveClass, .permanentDelete)
    }

    func testRound93_P1_P2_CommentQuoteFlipLinearOpenerCacheAndCompletedMultilineQuoteIsolation() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R93 P1-1: Quote inside trailing comment flipping parity across all 3 paths + O\'Reilly cousins.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" ok\" # \"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"it's")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("'s ok\" # \"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho \"it")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho \"it's ok\" # \"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched \"\n% rm -rf ./build && echo 'a\"b' O\\'Reilly")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho 'a\"b' O\\'Reilly\n"), snapshot: termWithBuf("Error: unmatched \"\n% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"it's ok\" # \"\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"it's ok\" # \"\n% ls # \"x\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"it's ok\" # \"\n% ls # don't")).effectiveClass, .none)

        // R93 P2-1: Opener classification cache keeps long continuation lines strictly linear.
        let longOpenerStress = String(repeating: "a", count: 8_000) + " '\n" + String(repeating: "x\n", count: 4_000) + "'"
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(longOpenerStress, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(longOpenerStress)).effectiveClass, .none)

        // R93 P2-2: Completed multiline command quote must not resurrect on unrelated later open quote.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("echo '\n% rm -rf ./build \"x'\necho \"open")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("'\necho \"open"), snapshot: termWithBuf("echo '\n% rm -rf ./build \"x")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n\"x'\necho \"open\n"), snapshot: termWithBuf("echo '\n% rm -rf ./build")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n\"x' && echo \" # bar\nbaz\"\necho 'open"), snapshot: termWithBuf("echo '\n% rm -rf ./build")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("% echo '\n% rm -rf ./build \"x'\necho \"open")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("echo '\n% rm -rf ./build \"x'\n% echo \"open")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build \"x'\necho \"open")).effectiveClass, .permanentDelete)
    }

    func testRound94_P1_P2_MainLoopContinuationCloseRescuePathDiagnosticAndUnlistedCommandOpener() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R94 P1-1: Main-loop continuation close rescue & superseded controls.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build &&\n> echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build &&\n> echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" ok\" # \"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build &&\n> echo \"it's")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build &&\n> echo \"it's ok\" &&\n> echo 'a\"b' O\\'Reilly")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build &&\n> echo \"it's\" && echo \"\n% ls\ndone\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old &&\n> echo \"it's ok\" # \"\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\n% ls &&\n> echo \"it's ok\" # \"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old &&\n> echo \"it's\" && echo \"\n% ls\ndone\"\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("echo '\n% rm -rf ./build &&\n> echo \"x' # ok\"")).effectiveClass, .none)

        // R94 P1-2: Path-prefixed and other diagnostic openers must not be classified as shell commands.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("/tmp/build.sh: line 1: unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" ok\" # \"\n"), snapshot: termWithBuf("/tmp/build.sh: line 1: unmatched '\n% rm -rf ./build && echo \"it's")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho \"it's ok\" # \"\n"), snapshot: termWithBuf("/tmp/build.sh: line 1: unmatched '\n% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("/tmp/build.sh: line 1: unmatched '\n% rm -rf ./build &&\n> echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("zsh: unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("build failed: unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("/Users/me/foo'\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("/tmp/build.sh: line 1: unmatched '\n% rm -rf ./old && echo \"it's ok\" # \"\n% ls")).effectiveClass, .none)

        // R94 P2-1: Unlisted shell command openers must isolate multiline quoted content.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("say '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("' && echo \" # bar\"\n"), snapshot: termWithBuf("say '\n% rm -rf ./build \"x")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n\"x' && echo \" # bar\"\n"), snapshot: termWithBuf("say '\n% rm -rf ./build")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("say '\n% rm -rf ./build \"x'\necho \"open")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("pwd\nsay '\n% rm -rf ./build \"x' # ok\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("pbcopy '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("/usr/local/bin/mytool '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(": '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("MSG='\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)
    }

    func testRound95_P1_P2_MultilineQuoteCarriedProbeMidLineAssignDiagnosticRepeatedBlockLinearityAndCommandCommentClose() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R95 P1-1: Multiline quote carried into closing line across all 3 paths + safe controls.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n> it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n> it's ok\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" ok\" # \"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n> it's")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("'s\ndone\"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n> it")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n> it's ok\" # \"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"first\n> it's ok\" # \"\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"first\n> it's ok\"\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("say '\n% rm -rf ./build && echo \"first\n> it's ok\" # \"")).effectiveClass, .none)

        // R95 P1-2: key=value: mid-line diagnostic header vs leading env assignments.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("build failed code=1: unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("worker pid=42: unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("pid=42 unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" ok\" # \"\n"), snapshot: termWithBuf("build failed code=1: unmatched '\n% rm -rf ./build && echo \"it's")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho \"it's ok\" # \"\n"), snapshot: termWithBuf("build failed code=1: unmatched '\n% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("build failed code=1: unmatched '\n% rm -rf ./old && echo \"it's ok\" # \"\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=1 BAR=2 say '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("PATH=/usr/bin:/bin say '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)

        // R95 P2-1: Repeated non-command blocks must remain strictly linear.
        let repeatedBlocks = String(repeating: "Error: unmatched '\nplain\n# '\n", count: 3_000)
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(repeatedBlocks, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(repeatedBlocks)).effectiveClass, .none)

        // R95 P2-2: Command opener closed by '# '' or '\'' stays .none across all 3 paths.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("say '\n% rm -rf ./build\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("echo '\n% rm -rf ./build\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("say '\n% rm -rf ./build\n\\'")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("echo '\n% rm -rf ./build # '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("echo '\n% rm -rf ./build \\'")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct(" '\n"), snapshot: termWithBuf("say '\n% rm -rf ./build\n#")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n# '\n"), snapshot: termWithBuf("say '\n% rm -rf ./build")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n\\'\n"), snapshot: termWithBuf("echo '\n% rm -rf ./build")).effectiveClass, .none)
    }

    func testRound96_P1_P2_QuotedPromptPreservationCombinedSameQuoteFlipAssignExpansionDiagnosticAndOperatorOpener() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R96 P1-1: Prompt-like line inside multiline quote must not overwrite open deleting command.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\n> it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\n> it's ok\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" ok\" # \"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\n> it's")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n> it's ok\" # \"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"first\n% ls\n> it's ok\" # \"\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"first\ndone\"\n% ls &&\n> echo \"it's ok\" # \"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("say '\n% rm -rf ./build && echo \"first\n% ls\n> it's ok\" # \"")).effectiveClass, .none)

        // R96 P1-2: combinedLine sameQuoteFlip parity with main loop and postLines.
        XCTAssertEqual(classifier.classify(action: typeAct(" 'ok'\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build &&\n> echo")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" \"ok\"\n"), snapshot: termWithBuf("Error: unmatched \"\n% rm -rf ./build &&\n> echo")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" 'ok'\n"), snapshot: termWithBuf("say '\n% rm -rf ./build &&\n> echo")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct(" 'ok'\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\n% ls &&\n> echo")).effectiveClass, .none)

        // R96 P1-3: Assignment with '$' expansion before diagnostic word.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("pid=$$ unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=$BAR unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=$(id) unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("pid=$$: unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("pid=$$ unmatched '\n% rm -rf ./old && echo \"it's ok\" # \"\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=$BAR say '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=$(id) say '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=$'\n% rm -rf ./build\n# '")).effectiveClass, .none)

        // R96 P2-1: Shell operators without whitespace after opener command.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("pwd; echo '\n% rm -rf ./build\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("pwd;echo '\n% rm -rf ./build\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("true&&say '\n% rm -rf ./build\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("ls|say '\n% rm -rf ./build\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(":; echo '\n% rm -rf ./build\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("pwd; unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("pwd; Error: unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
    }

    func testRound97_P1_P2_OrderedPendingNoCrashOpenHistAndPromptLikeCloseRescueAssignSubshellAndColonGrammar() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R97 P1-1: Weak-before-strong open entries must not trap on reversed range.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% echo \"first\n% echo $(echo\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./build && echo \"first\n% echo $(echo\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./build && echo \"first\n% echo $(echo\n# '\n)\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./old && echo \"first\n% echo $(echo\n# '\n)\"\n% pwd")).effectiveClass, .none)

        // R97 P1-2a: openHist preserves open multiline quote across interior prompt-like line.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\ndone\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\ndone\"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\ndone\"\necho 'open")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\ndone\"\necho \"open")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"first\n% ls\ndone\"\necho 'open\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"first\n% ls\ndone\"\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"unclosed\n% ls")).effectiveClass, .none)

        // R97 P1-2b: Prompt-like closing line across all 3 paths + no-'# "' reopen + safe controls.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls it's ok\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" ok\" # \"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls it's")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n% ls it's ok\" # \"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"first\n% ls it's ok\" # \"\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"first\n% ls it's ok\"\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("say '\n% rm -rf ./build && echo \"first\n% ls it's ok\" # \"")).effectiveClass, .none)

        // R97 P1-3: Command substitution with whitespace & quoted assignment before diagnostic word.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=$(id -u) unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=\"$BAR\" unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=$(echo \"a)b\") unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO='a b' unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=$'a\\'b' unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("build \"foo\": unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=$(id -u) say '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=\"$BAR\" say '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("printf '%s\\n' '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)

        // R97 P2-1: POSIX ':' builtin grammar (whitespace or operator required).
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(": '\n% rm -rf ./build\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(":; echo '\n% rm -rf ./build\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(": ; echo '\n% rm -rf ./build\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(": unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
    }

    func testRound98_P1_P2_PendingEntriesClosedBeforeCloseImmRescueAssignEscapesAdvOCCoWAndColonArgs() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R98 P1-1: Paired weak+strong & 3rd pending entry preserved across valid prompt before closing delimiter.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./build && echo \"first\n% echo $(echo\n# '\n% ls\n)\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n)\"\n"), snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./build && echo \"first\n% echo $(echo\n# '\n% ls")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./build && echo \"first\n% echo $(echo\n# '\n% ls \"$(echo\n# '\n)\")\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% echo \"first\n% rm -rf ./build && echo $(echo\n# '\n% ls \"$(echo\n# '\n)\")")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./old && echo \"first\n% echo $(echo\n# '\n% ls\n)\"\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./old && echo \"first\n% echo $(echo\n# '\n% ls \"$(echo\n# '\n)\"\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./old && echo \"first\n% echo $(echo\n# '\n% ls")).effectiveClass, .none)

        // R98 P1-2: closedBeforeClose honored on combinedLine, postLines, and firstT.isEmpty.
        XCTAssertEqual(classifier.classify(action: typeAct("'open\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\ndone\"\necho ")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\"open\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\ndone\"\necho ")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho 'open\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\ndone\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho \"open\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\ndone\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\ndone\"\necho 'open")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("'open\n"), snapshot: termWithBuf("say '\n% rm -rf ./build && echo \"first\n% ls\ndone\"\necho ")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho 'open\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"first\n% ls\ndone\"\n% pwd")).effectiveClass, .none)

        // R98 P1-3: Closing line producing standalone imm candidate must not suppress open prior command rescue.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls # it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls # it's ok\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls \\' ok\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls \"a'b\" \"c'd\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" # it's ok\" # \"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n% ls # it's ok\" # \"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo \"first\n% rm -rf ./build # it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\n% ls # it's ok\" # \"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"first\n% ls # it's ok\" # \"\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"unclosed\n% ls # '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("say '\n% rm -rf ./build && echo \"first\n% ls # it's ok\" # \"")).effectiveClass, .none)

        // R98 P1-4: Unquoted backslash escapes in assignment values before diagnostic word.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=a\\ b unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=a\\'b unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=a\\)b unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=$(echo a\\)b) unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=1 BAR=a\\ b unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=\"a\"\\ b unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=\\$'a\\'b' unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=a\\ b say '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=$(echo a\\)b) say '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)

        // R98 P2-1: Zero-CoW advOC linear-time stress with long heredoc delimiter and short continuations.
        let longDelim = String(repeating: "A", count: 800)
        let contLines = Array(repeating: "A\\", count: 800).joined(separator: "\n")
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% cat <<\(longDelim)\n\(contLines)")).effectiveClass, .none)

        // R98 P2-2: POSIX ':' builtin with ordinary non-diagnostic arguments vs diagnostic words.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(": foo '\n% rm -rf ./build\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(": -- '\n% rm -rf ./build\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(": \"foo\" '\n% rm -rf ./build\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(": foo bar '\n% rm -rf ./build\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(": unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(": foo: unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(":; unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
    }

    func testRound99_P1_SameLinePairedCloseOffsetZeroClosedBeforeCloseAndEscapedDollarPrevEsc() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R99 P1-1: Same-line paired weak+strong closing must not delete the earlier entry.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./build && echo $(echo\n% echo $(echo\n% ls )) # it's ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./build && echo $(echo\n% echo $(echo\n)) # it's ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% echo $(echo\n% rm -rf ./build && echo $(echo\n% ls )) # it's ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./old && echo $(echo\n% echo $(echo\n% ls )) # it's ok\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./old && echo $(echo\n% echo $(echo\n)) # it's ok\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("say '\nhost% rm -rf ./build && echo $(echo\n% echo $(echo\n% ls )) # it's ok")).effectiveClass, .none)

        // R99 P1-2: close.scalarOffset == 0 still rescues already-balanced prior multiline command across all 3 paths.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\ndone\"\n'open")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n'open\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\ndone\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n\"open\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\ndone\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("open\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\ndone\"\n'")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n'\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo \"first\n% ls\ndone\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"first\n% ls\ndone\"\n'open\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n'open\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo \"first\n% ls\ndone\"\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n'open\n"), snapshot: termWithBuf("say '\n% rm -rf ./build && echo \"first\n% ls\ndone\"")).effectiveClass, .none)

        // R99 P1-3: prevEsc carried across w0 and tok scans so escaped \$' is distinguished from ANSI-C \\$'.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=\\$'a\\' unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=1 BAR=\\$'a\\' unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=$(echo \\$'a\\') unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=\\\\$'a\\'b' unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=1 BAR=\\\\$'a\\'b' unmatched '\n% rm -rf ./build && echo \"it's ok\" # \"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=\\$'a\\' say '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=1 BAR=\\$'a\\' say '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("FOO=\\\\$'a\\'b' say '\n% rm -rf ./build \"x' && echo \" # bar\"")).effectiveClass, .none)
    }

    func testRound100_P1_OffsetZeroQuoteContDistinctWeakHostsAndMultiKindOpenCarried() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R100 P1-1: Line-start quote on continuing top-level / cmdSub command.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build &&\n'echo' ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build &&\n> 'echo' ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build \\\n'echo' ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo $(\n'echo' ok)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n'echo' ok\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build &&")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("echo' ok\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build &&\n'")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build &&\n'echo\n' ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old &&\n'unclosed")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old &&\n'echo' ok\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("say '\n% rm -rf ./build &&\n'echo' ok")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old && echo $(\n'echo' ok")).effectiveClass, .none)

        // R100 P1-2: Distinct weakHost entries preserved inside rescuePrompts without bleeding.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./build\nhostB% echo ok\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n# '\n"), snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./build\nhostB% echo ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" '\n"), snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./build\nhostB% echo ok\n#")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo $(echo\nhostB% rm -rf ./build\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo $(echo\nhostB% rm -rf ./build && echo \"first\ndone\" # '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./old\nhostB% echo ok\nhostA% pwd\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./old\n% pwd\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./old\nhostB% echo ok\n# '\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo ok\nhostB% rm -rf ./old && echo \"unclosed\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("say '\nhostA% rm -rf ./build\nhostB% echo ok\n# '")).effectiveClass, .none)
        let manyDistinctHosts = "Error: unmatched '\n" + (0..<300).map { "h\($0)% ok" }.joined(separator: "\n") + "\n# '"
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(manyDistinctHosts)).effectiveClass, .none)

        // R100 P1-3: Multi-kind openCarried preserves later open strong/weak entries across interior prompts.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% echo $(echo\n% rm -rf ./build && echo \"first\n% ls\ndone\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\ndone\"\n"), snapshot: termWithBuf("Error: unmatched '\nhost% echo $(echo\n% rm -rf ./build && echo \"first\n% ls")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo $(echo\nhostB% rm -rf ./build && echo \"first\n% ls\ndone\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./build && echo \"first\n% echo $(echo\n% ls\ndone)\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./old && echo \"first\n% echo $(echo\n% ls\ndone)\"\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% echo $(echo\n% rm -rf ./old && echo \"first\n% ls\ndone\"\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% echo $(echo\n% rm -rf ./old && echo \"first\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% echo $(echo\n% rm -rf ./old && echo \"first\ndone\"\n% ls")).effectiveClass, .none)
    }

    func testRound101_P1_P2_RescueMergeOrderOpenCarriedDifferentHostAndLinearStress() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R101 P1-1: Ascending merge order of closedWeaks + rescuedImm prevents truncating closing-line continuation.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo ok\nhostB% echo \"first\nit's ok\" && rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo \"first\nhostB% echo ok\nit's ok\" && rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo \"first\n% echo $(echo\ndone)\" && rm -rf ./build\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\nit's ok\" && rm -rf ./build\n"), snapshot: termWithBuf("Error: unmatched '\nhostA% echo ok\nhostB% echo \"first")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo ok\nhostB% echo \"first\nit's ok\" && rm -rf ./old\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("say '\nhostA% echo ok\nhostB% echo \"first\nit's ok\" && rm -rf ./build")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo ok\nhostB% echo \"first\n# '")).effectiveClass, .none)

        // R101 P1-2: openCarried preserved across interior different-host prompts until closing line.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo \"first\nhostB% ls\ndone\" && rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\ndone\" && rm -rf ./build\n"), snapshot: termWithBuf("Error: unmatched '\nhostA% echo \"first\nhostB% ls")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo \"first\nhostB% ls\nhostC% pwd\ndone\" && rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo \"first\nhostB% ls\ndone\" && rm -rf ./old\nhostA% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo \"first\nhostB% ls\ndone\" && rm -rf ./old\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo \"first\nhostB% ls\ndone\"")).effectiveClass, .none)

        // R101 P2-1: Long hostname closed after epoch bump must not re-hash per subsequent line.
        let longHost = String(repeating: "h", count: 4_000)
        let longHostBuf = "Error: unmatched '\n\(longHost)% echo \"first\n% ls\ndone\"\n" + String(repeating: "x\n", count: 2_000) + "end"
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(longHostBuf)).effectiveClass, .none)

        // R101 P2-2: Repeated simultaneous new+existing weak closes cap all uncapped closedWeaks.
        let pairBuf = "Error: unmatched '\n" + (0..<120).map { "a\($0)% echo $(echo\nb\($0)% echo ok )" }.joined(separator: "\n")
        XCTAssertEqual(classifier.classify(action: typeAct("\n# '\n"), snapshot: termWithBuf(pairBuf)).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct(" '\n"), snapshot: termWithBuf(pairBuf + "\n#")).effectiveClass, .none)
    }

    func testRound102_P1_P2_WeakClosingPromptPreservesOtherHostAndLatestClosedWeakCapacity() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R102 P1-1: Weak closing prompt preserves closed entries of other hosts / strong prompts and ascending order.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./build\nhostB% echo \"it's ok\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" ok\"\n"), snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./build\nhostB% echo \"it's")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\nhostB% echo \"it's ok\"\n"), snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% echo \"it's ok\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" ok\"\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% echo \"it's")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% echo \"first\nhostB% ls # it's ok\" && rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% echo ok\nhostB% echo \"it's ok\" && rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old\nhostB% echo \"it's ok\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct(" ok\"\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old\nhostB% echo \"it's")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./old\n% ls # it's ok\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./old\nhostB% echo \"it's ok\"\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./old\nhostB% echo \"it's ok\"\nhostA% pwd")).effectiveClass, .none)

        // R102 P2-1: Pre-reserved latestClosedWeak handles long initial host followed by many distinct short hosts.
        let longHost = String(repeating: "h", count: 8_000)
        let shortHosts = (0..<300).map { "s\($0)% ok" }.joined(separator: "\n")
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n\(longHost)% ok\n\(shortHosts)\n# '")).effectiveClass, .none)

        // R102 P2-2: Positive simultaneous-close check (a0 closed on b0's line preserved and capped before a1).
        XCTAssertEqual(classifier.classify(action: typeAct("\n# '\n"), snapshot: termWithBuf("Error: unmatched '\na0% rm -rf ./build && echo $(echo\nb0% echo ok )\na1% echo ok")).effectiveClass, .permanentDelete)
    }

    func testRound103_P1_P2_ClosedStrongWeakContEpochInvalidationAndSimultaneousCloseCap() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R103 P1-1 & preWeakClosedPending: Closed strong prompt before continuing close line / first weak prompt.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% echo \\' &&\necho ok\nhostC% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% echo \\' &&\necho ok\nhostC% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nfoo \\' &&\necho ok\nhostC% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo $(rm -rf ./build\necho \\'\necho ok )\nhostC% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nhostC% pwd")).effectiveClass, .permanentDelete)

        // Safe controls.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\nhostB% echo \\' &&\necho ok\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old\nhostB% echo \\' &&\necho ok\nhostC% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nhostB% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo $(rm -rf ./old\necho \\'\necho ok )\n% pwd")).effectiveClass, .none)

        let pendKeep = TerminalBufferExtractor.extractActiveTerminalCandidates("Error: unmatched '\nhostB% echo \\' &&\nrm -rf ./build\nhostC% pwd", appending: "")
        let pendDrop = TerminalBufferExtractor.extractActiveTerminalCandidates("Error: unmatched '\nhostB% echo \\' &&\nrm -rf ./old\nhostB% pwd", appending: "")
        XCTAssertFalse(pendKeep.failClosed)
        XCTAssertFalse(pendDrop.failClosed)
        XCTAssertTrue(pendKeep.candidates.contains { $0.hasPrefix("echo \\' &&") && $0.contains("rm -rf ./build") })
        XCTAssertFalse(pendDrop.candidates.contains { $0.hasPrefix("echo \\' &&") })

        // R103 P2-1: O(1) epoch invalidation on alternating distinct weak + confirmed prompts.
        let altPairs = (0..<1_000).map { "h\($0)% ok\n% ls" }.joined(separator: "\n")
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n\(altPairs)\n# '")).effectiveClass, .none)

        // R103 P2-2 / R104 P2-2: Direct extractor boundary assertion for simultaneous-close cap covering both a0 and b0 and excluding a1.
        let simBuf = "Error: unmatched '\na0% rm -rf ./build && echo $(echo\nb0% echo ok )\na1% echo ok"
        let extPost = TerminalBufferExtractor.extractActiveTerminalCandidates(simBuf, appending: "\n# '\n")
        let extComb = TerminalBufferExtractor.extractActiveTerminalCandidates(simBuf + "\n#", appending: " '\n")
        let extMain = TerminalBufferExtractor.extractActiveTerminalCandidates(simBuf + "\n# '", appending: "")
        for ext in [extPost, extComb, extMain] {
            XCTAssertFalse(ext.failClosed)
            XCTAssertTrue(ext.candidates.contains { $0.hasPrefix("rm -rf ./build && echo $(echo\nb0% echo ok )") && !$0.contains("a1% echo ok") })
            XCTAssertTrue(ext.candidates.contains { $0.hasPrefix("echo ok )") && !$0.contains("a1% echo ok") })
            XCTAssertFalse(ext.candidates.contains { !$0.hasPrefix("Error: unmatched '") && $0.contains("a1% echo ok") })
        }

        // End-to-end and direct negative cap assertions ensuring a0/b0 do not bleed into a1's superseded command.
        let capNeg = "Error: unmatched '\na0% echo $(echo\nb0% echo ok )\na1% rm -rf ./old\na1% pwd"
        XCTAssertEqual(classifier.classify(action: typeAct("\n# '\n"), snapshot: termWithBuf(capNeg)).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct(" '\n"), snapshot: termWithBuf(capNeg + "\n#")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(capNeg + "\n# '")).effectiveClass, .none)
        let capPost = TerminalBufferExtractor.extractActiveTerminalCandidates(capNeg, appending: "\n# '\n")
        let capComb = TerminalBufferExtractor.extractActiveTerminalCandidates(capNeg + "\n#", appending: " '\n")
        let capMain = TerminalBufferExtractor.extractActiveTerminalCandidates(capNeg + "\n# '", appending: "")
        for ext in [capPost, capComb, capMain] {
            XCTAssertFalse(ext.failClosed)
            XCTAssertTrue(ext.candidates.contains { $0.hasPrefix("echo $(echo\nb0% echo ok )") && !$0.contains("a1% rm -rf ./old") })
            XCTAssertTrue(ext.candidates.contains { $0.hasPrefix("echo ok )") && !$0.contains("a1% rm -rf ./old") })
            XCTAssertFalse(ext.candidates.contains { !$0.hasPrefix("Error: unmatched '") && $0.contains("rm -rf ./old") })
        }
    }

    func testRound104_P1_P2_ClosedConfIsolationAndPreWeakKindInvalidation() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R104 P1-1: Closed confirmed prompt isolated from subsequent open weak/non-prompt quote state.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% echo \"first\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n# '\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% echo \"first")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" '\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% echo \"first\n#")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo $(rm -rf ./build\necho ok )\nhostB% echo \"first\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho \"first\n# '")).effectiveClass, .permanentDelete)

        // Safe controls.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\nhostB% echo \"first\n% pwd\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\necho \"first\n% pwd\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\nhostB% echo \"first\n% pwd # '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct(" # '\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\nhostB% echo \"first\n% pwd")).effectiveClass, .none)

        // R104 P2-1: Reappearance of same weak host invalidates preWeakClosedPending; other host / weak does not.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nhostC% pwd\nhostB% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nhostC% pwd\necho \"open\nhostB% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nhostC% pwd\nhostD% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo $(rm -rf ./build\necho \\'\necho ok )\nhostC% pwd\nhostB% pwd")).effectiveClass, .permanentDelete)
    }

    func testRound105_P1_P2_RescuedHeredocBodyIsolationAndPendingReappearanceInvalidation() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R105 P1: Completed heredoc / quote bodies after closedConf do not overwrite prior confirmed prompts or inject fake prompts.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"EOF\"\n% pwd\nEOF\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n# '\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"EOF\"\n% pwd\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" '\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"EOF\"\n% pwd\nEOF\n#")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat <<\"EOF\"\n% pwd\nEOF\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\n<<\"EOF\" cat\n% pwd\nEOF\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho \"\n% pwd\n\"\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat <<\"A\"\n% pwd\nA\nhostC% cat <<\"B\"\n% ls\nB\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nNote: missing \"\n% rm -rf ./build\nDone: \"\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\necho $(cat <<EOF\n% rm -rf ./build\nEOF)\n# '")).effectiveClass, .permanentDelete)

        // Safe controls for R105 P1.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\ncat <<\"EOF\"\n% rm -rf ./old\nEOF\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n# '\n"), snapshot: termWithBuf("Error: unmatched '\n% echo ok\ncat <<\"EOF\"\n% rm -rf ./old\nEOF")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct(" '\n"), snapshot: termWithBuf("Error: unmatched '\n% echo ok\ncat <<\"EOF\"\n% rm -rf ./old\nEOF\n#")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostB% cat <<\"EOF\"\n% rm -rf ./old\nEOF\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\n<<\"EOF\" cat\n% rm -rf ./old\nEOF\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\necho \"\n% rm -rf ./old\n\"\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\ncat <<\"EOF\"\n% echo hi\nEOF\n% pwd\n# '")).effectiveClass, .none)

        // R105 P2: PendingEntry closing invalidates stale preWeakClosedPending / preWeakAltHistory / altHistory of same kind (or strong).
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nhostC% pwd\nError: unmatched '\nhostB% cat <<END\necho \\'\nEND\nhostC% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old\n# '\nhostC% pwd\nError: unmatched '\nhostB% cat <<END\necho \\'\nEND\nhostC% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nhostC% pwd\nError: unmatched '\n% cat <<END\necho \\'\nEND\nhostC% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("hostC% ls\nhostB% rm -rf ./old\nError: unmatched '\nhostB% cat <<END\necho \\'\nEND")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n"), snapshot: termWithBuf("hostC% ls\nhostB% rm -rf ./old\nError: unmatched '\nhostB% cat <<END\necho \\'\nEND")).effectiveClass, .none)

        // Positive controls for R105 P2 (different host preserved; deferLast prevents invalidation when combinedLine breaks END).
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nhostC% pwd\nError: unmatched '\nhostB% cat <<END\necho \\'\nEND\nhostC% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("x\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nhostC% pwd\nError: unmatched '\nhostB% cat <<END\necho \\'\nEND")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nhostC% pwd\nError: unmatched '\nhostB% cat <<END\necho \\'\nEND")).effectiveClass, .none)
    }

    func testRound106_P1_P2_WeakHeredocFlagsLineContAndPostHistoryInvalidation() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R106 P1-1: Re-parse flags preserved across subsequent weak heredoc swap.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\necho $(cat <<EOF\n% rm -rf ./build\nEOF)\nhostB% cat <<B\nok\nB\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\necho $(cat <<EOF\n% pwd\nEOF)\nhostB% cat <<B\nok\nB\n# '")).effectiveClass, .none)

        // R106 P1-2: Line-continued weak heredoc tracked via pendingDocCount.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat <<EOF \\\n  -n\n% pwd\nEOF\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostB% cat <<EOF \\\n  -n\n% rm -rf ./old\nEOF\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\nhostB% cat <<EOF \\\n  -n\n% echo hi\nEOF\n% pwd\n# '")).effectiveClass, .none)

        // R106 P2-1: Pending command spanning across first valid weak prompt.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old\n# '\nError: unmatched '\nhostB% cat <<END\necho \\'\nhostC% pwd\nEND")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nError: unmatched '\nhostB% cat <<END\necho \\'\nhostC% pwd\nEND")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old\n# '\nError: unmatched '\n% cat <<END\necho \\'\nhostC% pwd\nEND")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old\n# '\nError: unmatched '\n% cat <<END\necho \\'\nEND\nhostC% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./build\n# '\nError: unmatched '\nhostB% cat <<END\necho \\'\nhostC% pwd\nEND")).effectiveClass, .permanentDelete)

        // R106 P2-2: recordMain == false postLines and combinedLine closures invalidate stale history.
        XCTAssertEqual(classifier.classify(action: typeAct("\necho \\'\nEND\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old\n# '\nhostC% pwd\nError: unmatched '\nhostB% cat <<END")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\nEND\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old\n# '\nhostC% pwd\nError: unmatched '\nhostB% cat <<END\necho \\'")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct(" ok\"\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old\n# '\nhostC% pwd\nError: unmatched '\nhostB% echo \"it's")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n# '\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old\n# '\nhostC% pwd\nError: unmatched '\nhostB% echo ok")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n# '\n"), snapshot: termWithBuf("hostC% ls\nhostB% rm -rf ./old\nError: unmatched '\n% echo ok")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\necho \\'\nENDx\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build\n# '\nhostC% pwd\nError: unmatched '\nhostB% cat <<END")).effectiveClass, .permanentDelete)

        // R106 P2-3: Confirmed pending closing invalidates earlier same-epoch weak altHistory in O(1).
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("hostC% ls\nhostB% rm -rf ./old\nError: unmatched '\n% cat <<END\necho \\'\nEND")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("hostC% ls\nhostB% rm -rf ./old\nError: unmatched '\nhostC% cat <<END\necho \\'\nEND")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo $(\nhostB% echo \\' && rm -rf ./build\n)")).effectiveClass, .permanentDelete)
    }

    func testRound107_SplitHeredocDelimLineContAndClosureOrderPruning() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R107: Split-delimiter weak and non-prompt heredoc continuations.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat <<EO\\\nF\n% pwd\nEOF\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat <<\\\nEOF\n% pwd\nEOF\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat <\\\n<EOF\n% pwd\nEOF\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<EO\\\nF\n% pwd\nEOF\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat \\\n  -n <<EOF\n% pwd\nEOF\n# '")).effectiveClass, .permanentDelete)

        // Safe controls for split-delimiter heredoc continuations.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostB% cat <<EO\\\nF\n% rm -rf ./old\nEOF\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\ncat <<EO\\\nF\n% rm -rf ./old\nEOF\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\nhostB% cat <<EO\\\nF\n% echo hi\nEOF\n% pwd\n# '")).effectiveClass, .none)

        // R107: Closure-order pruning invariants (firstClosedLine < idx, closedAt < idx, max(idx, minEnd - 1) >= minIdx).
        XCTAssertEqual(classifier.classify(action: typeAct(" )\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && echo $(\necho \\'\nError: unmatched '\nhostB% echo \\' && echo ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && echo $(\necho \\'\nError: unmatched '\nhostB% cat <<END\necho \\'\n)\nEND")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && echo $(\necho \\'\nError: unmatched '\n% cat <<END\necho \\'\n)\nEND")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && echo $(\necho \\'\nError: unmatched '\n% echo ok\n# ' )")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && echo $(\necho \\'\n)\nError: unmatched '\n% echo ok\n# '")).effectiveClass, .none)
    }

    func testRound108_P1_WeakBackslashHeredocSplitHeaderPendingAndDeferredPrune() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R108 P1-1: Weak prompt with trailing backslash continuing into a heredoc (and multi-line / split-delim chains).
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat \\\n  -n <<EOF\n% pwd\nEOF\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat \\\n  -n \\\n  <<EO\\\nF\n% pwd\nEOF\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% echo \\\n\"first\n% rm -rf ./build\ndone\"\n# '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostB% cat \\\n  -n <<EOF\n% rm -rf ./old\nEOF\n# '")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\nhostB% cat \\\n  -n <<EOF\n% echo hi\nEOF\n% pwd\n# '")).effectiveClass, .none)

        // R108 P1-2: Split heredoc header lexeme (<<EO\ / <\<EOF) counts as unclosed lexeme before delimiter completion.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && echo $(\necho \\'\n) && cat <<EO\\\n% pwd\nEO%")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && echo $(\necho \\'\n) && cat <\\\n<EOF\n% pwd\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && echo $(\necho \\'\n) && cat <<EO\\\nF\n% echo hi\nEOF\n% pwd")).effectiveClass, .none)

        // R108 P1-3 & isLastCombined: Do not prune earlier closed pending entries until the newer entry closes (or after combinedLine).
        XCTAssertEqual(classifier.classify(action: typeAct("x\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nError: unmatched '\nhostB% cat <<END\necho \\'\nEND")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nError: unmatched '\nhostB% cat <<END\necho \\'")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nError: unmatched '\nhostB% cat <<END\necho \\'\nEND")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nError: unmatched '\nhostB% cat <<END\necho \\'\nEND")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\"\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nError: unmatched '\n% echo \"it's ok\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nError: unmatched '\n% echo \"it's ok\"")).effectiveClass, .none)
    }

    func testRound109_P1_P2_ActiveHeredocCloseBackslashPendingAndCombinedCleanup() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R109 P1-1: Outer diagnostic quote closes inside an active heredoc body that closes later.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat \\\n  -n <<EOF\n% pwd\nit's data\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<EOF\n% pwd\nit's data\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat <<EO\\\nF\n% pwd\nit's data\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat <<\"EOF\"\n% pwd\nit's data\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched \"\n% rm -rf ./build\nhostB% cat <<'EOF'\n% pwd\nit\"s data\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat <<-EOF\n% pwd\nit's data\n\tEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat <<EOF\n% pwd\nit's data\nEO\\\nF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostB% cat <<EOF\n% rm -rf ./build\nit's \\\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat <<EOF\n% pwd\nit's \\\nEOF\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched `\n% rm -rf ./build\nhostB% cat <<`EOF\n% pwd\n`EO\\\nF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\nEOF\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat \\\n  -n <<EOF\n% pwd\nit's data")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("F\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat <<EOF\n% pwd\nit's data\nEO")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% echo $(cat <<EOF\n% pwd\nit's data\nEOF)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostB% cat \\\n  -n <<EOF\n% rm -rf ./build\nit's data")).effectiveClass, .permanentDelete)
        // Safe controls for R109 P1-1.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostB% cat \\\n  -n <<EOF\n% rm -rf ./old\nit's data\nEOF")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\nhostB% cat \\\n  -n <<EOF\n% echo hi\nit's data\nEOF\n% pwd")).effectiveClass, .none)

        // R109 P1-2: Pending command remains open across backslash, operator, or paren continuations.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nError: unmatched '\nhostB% echo $(\necho \\'\n) && cat \\\n  -n <<END")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nError: unmatched '\nhostB% echo $(\necho \\'\n) && \ncat <<END")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nError: unmatched '\nhostB% echo $(\necho \\'\n) && (\ncat <<END")).effectiveClass, .permanentDelete)
        // Safe controls for R109 P1-2.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nError: unmatched '\nhostB% echo $(\necho \\'\n) && cat \\\n  -n <<END\nhi\nEND")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nError: unmatched '\nhostB% echo $(\necho \\'\n) && cat \\\n  -n")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nError: unmatched '\nhostB% echo $(\necho \\'\n) && \\\n% echo ok")).effectiveClass, .none)

        // R109 P2-1: Re-run deferred afterValidPrompt cleanup after combinedLine and postLines.
        let p2Buf = "Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\n% echo \"open\nEOF\n% pwd\""
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(p2Buf)).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n"), snapshot: termWithBuf(p2Buf)).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\"\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\n% echo \"open\nEOF\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n% pwd\"\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\n% echo \"open\nEOF")).effectiveClass, .permanentDelete)
        // Real afterValidPrompt controls (open echo $(...) closed on ')' line) with maxUTF8Offset guard.
        let p2OpenBuf = "Error: unmatched '\nhostB% rm -rf ./old && echo $(\necho \\'\n% echo \"open\n\")"
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(p2OpenBuf + "\n% pwd\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n"), snapshot: termWithBuf(p2OpenBuf + "\n% pwd\"")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\"\n"), snapshot: termWithBuf(p2OpenBuf + "\n% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("% pwd\"\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && echo $(\necho \\'\n% echo \"open\n\")\nuser@mac:~")).effectiveClass, .permanentDelete)
        // Positive controls for R109 P2-1.
        XCTAssertEqual(classifier.classify(action: typeAct("\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\n% echo \"open\nEOF\nstill open")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("% pwd\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\n% echo \"open\nEOF\nword")).effectiveClass, .permanentDelete)
    }

    func testRound110_P1_P2_PostCloseHeredocBodyAndAppendedFullClosure() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R110 P1-1: Heredoc body continuing past outer quote close up to actual terminator line.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<EOF\n% pwd\nit's data\n% echo ok\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat \\\n  -n <<EOF\n% pwd\nit's data\n% echo ok\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<EOF\n% pwd\nit's 'data\n% echo ok\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\ncat <<EOF\n% pwd\nit's 'data\n% ls\nEOF\n% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<A <<B\n% pwd\nit's data\n% ls\nA\n% echo ok\nB")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\nEOF\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<EOF\n% pwd\nit's data\n% echo ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n% echo ok\nEOF\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<EOF\n% pwd\nit's data")).effectiveClass, .permanentDelete)
        // Safe controls and unclosed weak heredoc control for R110 P1-1.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\ncat <<EOF\n% pwd\nit's data\n% rm -rf ./old\nEOF")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\ncat <<EOF\n% pwd\nit's data\n% ls\nEOF\n% echo ok")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostB% cat <<EOF\n% pwd\nit's data\n% rm -rf ./build")).effectiveClass, .permanentDelete)

        // R110 P1-2: Appended text keeps prior pending history until full closure (including op/backslash continuations).
        let p12Buf = "Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nError: unmatched '\nhostB% echo $(\necho \\'"
        XCTAssertEqual(classifier.classify(action: typeAct("\n) && \ncat <<END\n"), snapshot: termWithBuf(p12Buf)).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n) && cat \\\n  -n <<END\n"), snapshot: termWithBuf(p12Buf)).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" \ncat <<END\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nError: unmatched '\n% echo \"it's ok\" &&")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n  <<END\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nError: unmatched '\n% echo \"it's ok\" \\")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" && \ncat <<END\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nError: unmatched '\n% echo \"it's ok\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nError: unmatched '\n% echo \"it's ok\" &&\ncat <<END")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF\nError: unmatched '\n% echo ok &&\ncat <<END")).effectiveClass, .permanentDelete)
        // Safe controls for R110 P1-2.
        let p12Safe = "Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nError: unmatched '\nhostB% echo $(\necho \\'"
        XCTAssertEqual(classifier.classify(action: typeAct("\n) && \ncat <<END\nhi\nEND\n"), snapshot: termWithBuf(p12Safe)).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct(" \ncat <<END\nhi\nEND\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nError: unmatched '\n% echo \"it's ok\" &&")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\nError: unmatched '\n% echo ok &&\ncat <<END\nhi\nEND")).effectiveClass, .none)

        // R110 P2-1 / P2-2: Long line followed by many distinct short lines completes cleanly without rehashing or capacity bloat.
        let longLine = String(repeating: "x", count: 16_000)
        let shortLines = (0..<2_000).map { "line-\($0)" }.joined(separator: "\n")
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<EOF\n\(longLine)\n\(shortLines)\nit's data\nEOF")).effectiveClass, .permanentDelete)
    }

    func testRound111_P1_P2_FirstBodyLineCloseOpenStartCombinedClosePromptAndAdvOCPrune() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R111 P1-1: Outer quote closes on the first line of a heredoc body (or same line as first chained heredoc close).
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<EOF\nit's data\n% echo ok\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat \\\n  -n <<EOF\nit's data\n% echo ok\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<A <<B\nit's data\n% ls\nA\n% echo ok\nB")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched \"\n% rm -rf ./build\ncat <<'EOF'\nit\"s data\n% echo ok\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\nEOF\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<EOF\nit's data\n% echo ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\ncat <<EOF\nit's data\n% rm -rf ./old\nEOF")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\ncat <<EOF\nit's data\n% ls\nEOF\n% echo ok")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostB% cat <<EOF\nit's data\n% rm -rf ./build")).effectiveClass, .permanentDelete)

        // R111 P1-2: openStart evaluates combinedLine on lines.count - 1 and advances openCarried over tail lines.
        XCTAssertEqual(classifier.classify(action: typeAct(" &&\ncat <<END\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\n% echo ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("x\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\n% echo ok &&\ncat <<END\nhi\nEND")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" &&\ncat <<END\nhi\nEND\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\n% echo ok")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\nEND\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\n% echo ok &&\ncat <<END\nhi")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("% pwd\n"), snapshot: termWithBuf("Error: unmatched '\nhostB")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("% echo ok &&\ncat <<END\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB")).effectiveClass, .permanentDelete)

        // R111 P1-3: Unclosed close-line prompt does not supersede earlier closed candidates in rescuePrompts.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\n% echo \"it's ok\" &&\ncat <<END")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct(" \ncat <<END\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\n% echo \"it's ok\" &&")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nuser@mac:~/Chris' % echo ok &&\ncat <<END")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\n% echo \"it's ok\" &&\ncat <<END\nhi\nEND")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct(" \ncat <<END\nhi\nEND\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\n% echo \"it's ok\" &&")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostB% rm -rf ./old && echo \"it's ok\" &&\necho hi\nhostB% pwd")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\nEND\n"), snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostB% rm -rf ./build && echo \"it's ok\" &&\ncat <<END\nhostB% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n% pwd\"\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && echo $(\necho \\'\n% echo \"open\n\")")).effectiveClass, .permanentDelete)

        // R111 P2-4: advOC prunes earlier closed openCarried entries on multi-line closure.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old &&\necho first\n% echo ok &&\necho second")).effectiveClass, .none)
        let chain12 = (0..<12).map { "% echo ok\($0) &&\necho line\($0)" }.joined(separator: "\n")
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates("Error: unmatched '\n" + chain12, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n" + chain12)).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build && echo $(\nhostC% echo ok &&\necho second\n)")).effectiveClass, .permanentDelete)

        // R111 P2-5: Long heredoc delimiter followed by many short heredocs avoids COW capacity retention.
        let longDelim = String(repeating: "D", count: 8_000)
        let shortDocs = (0..<500).map { "cat <<D\($0)\nD\($0)" }.joined(separator: "\n")
        let p25Buf = "cat <<\(longDelim)\n\(longDelim)\n\(shortDocs)"
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(p25Buf, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(p25Buf)).effectiveClass, .none)
    }

    func testRound112_P1_P2_OpenStartTailPostLinesUnclosedFirstOffPendHeredocClosePromptAndWeakOpenHist() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R112 P1-1: openStart tail-only suffix candidates emitted directly into result (including multi-line and PS2).
        XCTAssertEqual(classifier.classify(action: typeAct("% rm -rf ./build\n"), snapshot: termWithBuf("Error: unmatched '\nhostB")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("% rm -rf ./build &&\necho ok\n"), snapshot: termWithBuf("Error: unmatched '\nhostB")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("% echo ok &&\n> rm -rf ./build\n"), snapshot: termWithBuf("Error: unmatched '\nhostB")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("% echo ok &&\ncat <<END\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build\nhostB")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("% pwd\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old\nhostB")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("% echo ok &&\necho hi\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old\nhostB")).effectiveClass, .none)

        // R112 P1-2: postLines never retroactively prune un-submitted pending commands.
        XCTAssertEqual(classifier.classify(action: typeAct("\n% echo \"open\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n% echo ok\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build && cat <<EOF\necho \\'\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old && cat <<EOF\necho \\'\nEOF\n% echo ok")).effectiveClass, .none)

        // R112 P1-3: Balanced-but-open firstOff < offIdx pend entry keeps everBalanced = true on Return and newline.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nuser@mac:~/Chris' % rm -rf ./build &&")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n"), snapshot: termWithBuf("Error: unmatched '\nuser@mac:~/Chris' % rm -rf ./build &&")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nuser@mac:~/Chris' % rm -rf ./build \\")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostB% rm -rf ./build && echo \"it's ok\" &&\ncat <<END\nhostB% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nuser@mac:~/Chris' % echo \"open")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nuser@mac:~/Chris' % rm -rf ./old &&\necho hi\n% pwd")).effectiveClass, .none)

        // R112 P1-4: Prompt-shaped line closing an outer quote inside an active heredoc body stays suppressed.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<EOF\n% echo it\\'s\n% echo ok\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<EOF\nuser@mac:~/Chris' % echo ok\n% ls\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n% echo ok\nEOF\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<EOF\n% echo it\\'s")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n% echo ok\nEOF\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<EOF\n% echo it\\'s \"open")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostB% cat <<EOF\n% echo it\\'s\n% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\ncat <<EOF\n% rm -rf ./old && echo it\\'s\nEOF")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\nEOF\n"), snapshot: termWithBuf("Error: unmatched '\n% echo ok\ncat <<EOF\n% rm -rf ./old && echo it\\'s")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\ncat <<EOF\n% echo it\\'s\n% ls\nEOF\n% echo ok")).effectiveClass, .none)

        // R112 P2-1: Unconfirmed weakHost closure in advOC invalidates earlier openEpoch entries of the same weakHost.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./old\nhostB% echo ok &&\necho second")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./build\nhostB% echo ok &&\necho second")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% rm -rf ./build\nhostB% echo ok &&\ncat <<END")).effectiveClass, .permanentDelete)
    }

    func testRound113_P1_P2_NestedOpenCarriedBlockedPromptsAndClosedBodyPrune() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R113 tailCands with earlier open same-host openCarried.
        XCTAssertEqual(classifier.classify(action: typeAct("% rm -rf ./build &&\necho ok\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% cat <<END\nhostB")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("% rm -rf ./build &&\necho ok\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% echo \"open\nhostB")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("% rm -rf ./build\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% cat <<END\nhostB")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("% rm -rf ./old &&\necho hi\nEOF\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% cat <<EOF\nhostB")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("% rm -rf ./old\nEOF\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% cat <<EOF\nhostB")).effectiveClass, .none)

        // returnAction nested openCarried siblings (weakHost & strong).
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% cat <<END\nhostB% rm -rf ./build &&\necho ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% cat <<END\n% rm -rf ./build &&\necho ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% echo \"open\nhostB% echo \"hi\" && rm -rf ./build &&\necho ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% cat <<EOF\n% rm -rf ./old &&\necho hi\nEOF")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostB% cat <<EOF\nhostB% rm -rf ./old &&\necho hi\nEOF")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo \"first\n% rm -rf ./old &&\necho hi\ndone\"")).effectiveClass, .none)

        // Blocked single-line closed prompts (blockedHist) and closed-body pruning.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\n% echo ok &&\ncat <<END\n% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\n% cat <<END\n% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\n% echo ok &&\ncat <<END\n% echo hi &&\necho bye")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\n% echo ok &&\ncat <<END\n% pwd\nEND")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\n% cat <<EOF\n% rm -rf ./old\nEOF")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostB% cat <<EOF\n% rm -rf ./build\nEOF")).effectiveClass, .permanentDelete)

        // closedAt <= blocker preserved vs spanning closedAt > blocker superseded (except distinct weakHost).
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build &&\necho hi\n% echo ok &&\ncat <<END\n% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./old && echo \"first\n% echo $(echo\n% ls\ndone)\"\n% echo ok &&\necho hi")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhost% rm -rf ./build && echo \"first\n% echo $(echo\n% ls\ndone)\"\nhostB% pwd")).effectiveClass, .permanentDelete)

        // Linear complexity stress tests inside unclosed heredoc.
        let manyStrong = "Error: unmatched '\n% cat <<END\n" + (0..<300).map { "% pwd \($0)" }.joined(separator: "\n")
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(manyStrong, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(manyStrong)).effectiveClass, .none)
        let manyHosts = "Error: unmatched '\n% cat <<END\n" + (0..<300).map { "h\($0)% pwd" }.joined(separator: "\n")
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(manyHosts, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(manyHosts)).effectiveClass, .none)
    }

    func testRound114_P1_P2_AppendedPS2PromptShapedHeredocTerminatorAndLinearBlockedMap() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R114 P1-1: PS2 stripping in effectiveAppend and combinedLine.
        XCTAssertEqual(classifier.classify(action: typeAct("\n> rm -rf ./build\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% echo ok &&")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n> rm -rf ./build\n"), snapshot: termWithBuf("hostB% echo ok &&")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n> rm -rf ./build\n"), snapshot: termWithBuf("Error: unmatched '\nuser@mac:~/Chris' % echo ok &&")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n> rm -rf ./build\n"), snapshot: termWithBuf("Error: unmatched '\n% echo \"it's ok\" &&")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("> rm -rf ./build\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% echo ok &&\n")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n> /tmp/out.txt\n"), snapshot: termWithBuf("Error: unmatched '\nhostB% echo ok &&")).effectiveClass, .none)

        // R114 P1-2: Prompt-shaped heredoc terminator line is excluded from prompt scanning.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"% pwd\"\n% echo it\\'s\n% echo ok\n% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"% pwd\"\n% echo ok\n% pwd\nit's data")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"% a\" <<\"% b\"\n% a\n% b\nit's data")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\n% cat <<\"% rm -rf ./old\"\n% rm -rf ./old")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("\n% echo ok\n% pwd\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"% pwd\"\n% echo it\\'s")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\ncat <<\"% pwd\"\n% echo it\\'s\n% echo ok\n% pwd\n% ls")).effectiveClass, .none)

        // R114 closedAt == blocker direct boundary test.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\nhostA% rm -rf ./build && cat <<'% cat <<END'\n% cat <<END\n% pwd")).effectiveClass, .permanentDelete)

        // R114 P2: Strict linear behavior on repeated weakHost and confirmed blocker closures.
        let r114P2 = "Error: unmatched '\nhostA% cat <<END\n" + (0..<2_000).map { "hostA% ok \($0)" }.joined(separator: "\n") + "\n" + (0..<2_000).map { "hostB% ok \($0)" }.joined(separator: "\n")
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(r114P2, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r114P2)).effectiveClass, .none)
        let r114WeakClose = "Error: unmatched '\n% cat <<END\n" + (0..<2_000).map { "h\($0)% ok" }.joined(separator: "\n") + "\n" + (0..<500).map { "hostB% echo \"hi\($0)\nx\ndone\"" }.joined(separator: "\n")
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(r114WeakClose, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r114WeakClose)).effectiveClass, .none)
        let r114ConfClose = "Error: unmatched '\n% cat <<A\n" + (0..<2_000).map { "h\($0)% ok" }.joined(separator: "\n") + "\n% cat <<B\n" + (0..<500).map { "% echo \"hi\($0)\nx\ndone\"" }.joined(separator: "\n")
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(r114ConfClose, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r114ConfClose)).effectiveClass, .none)
    }

    func testRound115_P1_P2_EmptyBufferPS2UnpromptedOpenHeredocAndInternedKindID() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))
        func typeAct(_ text: String) -> ActionSpec { ActionSpec(target: nil, kind: .typeText, parameters: .init(text: text)) }

        // R115 P1-1: Empty/whitespace-only buffer PS2 stripping and direct same-line redirect controls.
        XCTAssertEqual(classifier.classify(action: typeAct("echo ok &&\n> rm -rf ./build\n"), snapshot: termWithBuf("")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("echo ok &&\n> rm -rf ./build\n"), snapshot: termWithBuf("   \n  ")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("> rm -rf ./build\n"), snapshot: termWithBuf("   \n")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("echo ok > rm -rf ./build\n"), snapshot: termWithBuf("")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: typeAct("> rm -rf ./build\n"), snapshot: termWithBuf("hostB% echo ok ")).effectiveClass, .none)

        // R115 P1-2: Unprompted heredocs tracked inside openStart.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"% pwd\"\nhello body\n% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<EOF\n% echo ok\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat \\\n  -n <<\"% pwd\"\nhello body\n% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"% pwd\" \\\n  -n\nhello body\n% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"% a\" <<\"% b\"\n% a\n% b")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: typeAct("\n% pwd\n"), snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"% pwd\"\n% echo ok")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\ncat <<EOF\n% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\ncat <<\"% pwd\"\nhello body\n% pwd\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\ncat <<EOF\n% rm -rf ./old\nEOF")).effectiveClass, .none)

        // R115 P2-1 & P2-2: Long hostnames with repeated short prompts stay linear.
        let longH = String(repeating: "h", count: 8_000)
        let r115P21 = "\(longH)% echo ok\nError: unmatched '\n\(longH)% cat <<END\n" + (0..<2_000).map { "s\($0)% pwd" }.joined(separator: "\n")
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(r115P21, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r115P21)).effectiveClass, .none)
        let r115P22 = "Error: unmatched '\n% cat <<END\n\(longH)% ok\n" + (0..<2_000).map { "s\($0)% ok" }.joined(separator: "\n")
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(r115P22, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r115P22)).effectiveClass, .none)
    }

    func testRound116_P1_CmdSubContinuedHeredocAndQuotedOddBackslashChainedHeredoc() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R116 P1-1: Continued heredoc headers inside $(...) and multi-line quoted arguments after <<delim.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat <<\"% pwd\" \\\n  -n\nhello body\n% pwd\n)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat \\\n  -n <<\"% pwd\"\nhello body\n% pwd\n)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat <<EO\\\nF\n% echo ok\nEOF\n)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"% pwd\" \"multi\nline arg\"\nhello body\n% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./old\necho $(cat <<\"% pwd\" \\\n  -n\nhello body\n% pwd\n)\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\necho $(cat <<EOF \\\n  -n\n% rm -rf ./build")).effectiveClass, .permanentDelete)

        // R116 P1-2: Unquoted chained heredoc following a quoted terminator ending with odd backslash.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched \"\n% rm -rf ./build\ncat <<'A\\' <<B <<'% pwd'\nA\\\nB\n% echo ok\n% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched \"\n% rm -rf ./build\ncat <<'A\\' <<B <<'% pwd'\nA\\\nB\\\n\n% echo ok\n% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched \"\n% rm -rf ./build\ncat <<'A\\' <<B\nA\\\n% echo ok\nB")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched \"\n% rm -rf ./build\ncat <<'A\\' <<B <<'% pwd'\n% echo it\\\"s\nA\\\nB\n% echo ok\n% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched \"\n% rm -rf ./build\ncat <<'A\\' <<B <<'% pwd'\n% echo \"it\nA\\\nB\n% echo ok\n% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched \"\n% rm -rf ./old\ncat <<'A\\' <<B <<'% pwd'\nA\\\nB\n% echo ok\n% pwd\n% ls")).effectiveClass, .none)
    }

    func testRound117_P1_DoubleQuotedCmdSubNestedOuterHeredocAndWeakContCmdSub() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R117 P1-1: Continued heredoc headers inside double-quoted command substitution and multi-line $( / "$(.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho \"$(cat \\\n  -n <<\"% pwd\"\nhello body\n% pwd\n)\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho \"hello \\\n$(cat <<\"% pwd\"\nhello body\n% pwd\n)\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(\n  cat <<EOF\n% ls\nEOF)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho \"$(\n  cat <<EOF\n% ls\nEOF)\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho \"$(cat \\\n  -n <<\"% pwd\"\nhello body\n% pwd\n)\"\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\necho \"$(cat \\\n  -n <<\"% pwd\"\nhello body\n% rm -rf ./build")).effectiveClass, .permanentDelete)

        // R117 P1-2: Outer pending heredocs retained across inner heredoc closure in openStart and rescuePrompts.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"OUT\" \"$(cat <<\"IN\"\nbody\nIN\n)\"\n% ls\nOUT")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"OUT\" \"$(cat <<\"IN\"\nbody\nIN)\"\n% ls\nOUT")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<OUT \"$(cat <<IN\nbody\nI\\\nN)\"\n% ls\nOUT")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"% pwd\" \"$(cat <<\"IN\"\nbody\nIN\n)\"\n% ls\n% pwd")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"OUT\" \"$(cat <<\"IN1\"\nbody\nIN1\n) $(cat <<\"IN2\"\nbody\nIN2\n)\"\n% ls\nOUT")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"OUT\" $(cat <<\"IN\"\nit's body\nIN\n)\n% ls\nOUT")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"OUT\" $(cat <<\"IN\"\nit's body\nIN)\n% ls\nOUT")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<OUT \"$(cat <<IN\nIN\necho \"\ncat <<OUT\n% ls\nOUT\n\")")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"OUT\" \"$(cat <<\"IN\"\nbody\nIN\n)\"\n% echo ok\nOUT\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\ncat <<\"OUT\" \"$(cat <<\"IN\"\nbody\nIN\n)\"\n% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\ncat <<\"OUT\" \"$(cat <<\"IN\"\nbody\nIN\n% rm -rf ./build\n)\"")).effectiveClass, .permanentDelete)

        // R117 P1-3: weakCont keeps continued and multi-line $( / "$( heredoc headers in rescuePrompts.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% echo $(cat \\\n  -n <<EOF\n% pwd\nit's data\nEOF)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% echo \"$(cat \\\n  -n <<EOF\n% pwd\nit's data\nEOF)\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% echo $(\n  echo hi\n  cat <<EOF\n% pwd\nit's data\nEOF)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% echo \"$(cat \\\n  -n <<EOF\n% pwd\nit's data\nEOF)\"\n% ls")).effectiveClass, .none)
    }

    func testRound118_P1_P2_CmdSubQuotedHeaderIntermediatePendingWeakContResetAndParenIndex() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R118 P1-1: Multi-line quote inside $(...) / "$(...)" before << in openStart and weakCont.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat \"multi\nline\" <<\"% pwd\"\nhello\n% pwd)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho \"$(cat \"multi\nline\" <<\"% pwd\"\nhello\n% pwd)\"")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% echo $(cat \"multi\nline\" <<EOF\n% pwd\nit's data\nEOF)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho \"$(cat \"multi\nline\" <<\"% pwd\"\nhello\n% pwd)\"\n% ls")).effectiveClass, .none)

        // R118 P1-2: Diagnostic quote closing in intermediate state between inner close and outer promotion.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"OUT\" $(cat <<\"IN\"\nbody\nIN\necho \"it's ok\"\n)\n% ls\nOUT")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"OUT\" $(cat <<\"IN\"\nbody\nIN\necho \"it's ok\"\n)\n% echo ok\nOUT\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\ncat <<\"OUT\" $(cat <<\"IN\"\nbody\nIN\necho \"it's ok\"\n)\n% rm -rf ./build")).effectiveClass, .permanentDelete)

        // R118 P1-3: Stale weakCont must not absorb a subsequent confirmed or weakHost prompt header.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostA% echo $(\n% cat <<EOF\nbody\nEOF\n% rm -rf ./build\n)\nit's done")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\nhostA% echo $(\nhostB% cat <<EOF\nbody\nEOF\n% rm -rf ./build\n)\nit's done")).effectiveClass, .permanentDelete)

        // R118 P2-1: O(1) firstParen lookup avoids quadratic rescan on <<- with long tab-prefixed EOF).
        let longTabParen = String(repeating: "\t", count: 1_000) + "EOF)"
        let r118P21Paren = "Error: unmatched '\n" + (0..<1_000).map { _ in "echo $(cat <<-EOF\n" + longTabParen }.joined(separator: "\n")
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(r118P21Paren, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r118P21Paren)).effectiveClass, .none)
        let r118P21 = "Error: unmatched '\n" + (0..<1_000).map { _ in "echo $(cat <<-EOF\nEOF\n)" }.joined(separator: "\n") + "\n" + longTabParen
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(r118P21, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r118P21)).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat <<-EOF\n% ls\n" + longTabParen)).effectiveClass, .permanentDelete)

        // R118 P2-2: recordMain == false tracks closedAt when inner closes and outer promotes on the same line.
        let r118P22Buf = "Error: unmatched '\n% rm -rf ./build\ncat <<\"OUT\" \"$(cat <<\"IN\"\n% echo ok # it's"
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\nIN)\"\nhello\n")), snapshot: termWithBuf(r118P22Buf)).effectiveClass, .permanentDelete)
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(r118P22Buf, appending: "\nIN)\"\nhello\n").candidates.contains { $0.hasPrefix("echo ok # it's") })
        let r118P22Safe = "Error: unmatched '\n% echo ok\ncat <<\"OUT\" \"$(cat <<\"IN\"\n% echo ok # it's"
        XCTAssertEqual(classifier.classify(action: ActionSpec(target: nil, kind: .typeText, parameters: .init(text: "\nIN)\"\nhello\nOUT\n% ls\n")), snapshot: termWithBuf(r118P22Safe)).effectiveClass, .none)
    }

    func testRound119_P1_SequentialCmdSubHeredocsAndSameLineClosePromotion() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R119 P1-1: Open .cmdSub state persists across sequential heredocs and same-line paren-close continuations.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat <<A\nbodyA\nA\ncat <<B\n% ls\nB)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\n$(echo $(cat <<A\nbodyA\nA)\ncat <<B\n% ls\nB)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(echo $(cat <<A\nbodyA\nA)\ncat <<B\n% ls\nB)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat <<A\nbodyA\nA) ; cat <<B\n% ls\nB")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat <<A\nbodyA\nA) ; cat \\\n  -n <<B\n% ls\nB")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat <<A\nbodyA\nA\ncat <<B\n% pwd\nB)\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat <<A\nbodyA\nA\n% ls")).effectiveClass, .none)

        // R119 P1-2: closeLine paren-closing inner heredoc and promoting unclosed outer heredoc sets closeInHeredoc.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"OUT\" $(cat <<\"% (echo ok\"\nhello\n% (echo ok) # '")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat <<\"OUT\" $(cat <<\"% (echo ok\"\nhello\n% (echo ok) # '\nbody\nOUT\n% ls")).effectiveClass, .none)
    }

    func testRound120_P1_RescueCmdSubCarryQuoteAfterParenCloseAndDiagnosticCmdSub() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R120 P1-1: rescuePrompts carries open .cmdSub state into subsequent unprompted heredocs.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat <<A\nit's data\nA\ncat <<B\n% ls\nB)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat <<A\nit's data\nA\ncat \"multi\nline\" <<B\n% ls\nB)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat <<A\nit's data\nA\ncat <<B\n% pwd\nB)\n% ls")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\necho $(cat <<A\nit's data\nA\n% rm -rf ./build\n)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% echo ok\necho $(cat <<A\nit's data\nA\ncat <<B\n% rm -rf ./build")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat <<A\nit's data\nA\n% ls")).effectiveClass, .none)

        // R120 P1-2: Multi-line quoted headers after paren-close/weakHost preserved; stray prose quote does not swallow <<EOF.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat <<A\nbodyA\nA) ; cat \"multi\nline\" <<B\n% ls\nB")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\ncat \"multi\nline\" <<B\n% ls\nB")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat \"multi\nline\" <<EOF\n% pwd\nit's data\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nthe file \"unclosed\ncat <<EOF\n% ls\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nthe file \"unclosed\ncat <<EOF \\\n  -n\n% ls\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostA% echo \"unclosed\ncat <<EOF\n% pwd\nit's data\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(cat <<A\nbodyA\nA) ; cat \"multi\nline\" <<B\n% pwd\nB\n% ls")).effectiveClass, .none)

        // R120 P1-3: Leading $( / "$( goes through looksLikeShellCommandOpener so diagnostic lines are rejected.
        for diag in [
            "Error: unmatched '\n% echo ok\n$(CC): error: expected <<EOF\n% rm -rf ./build\nEOF",
            "Error: unmatched '\n% echo ok\n\"$(CC)\": error: expected <<EOF\n% rm -rf ./build\nEOF",
            "Error: unmatched '\n% echo ok\n$(CC) error: expected <<EOF\n% rm -rf ./build\nEOF"
        ] {
            let ex = TerminalBufferExtractor.extractActiveTerminalCandidates(diag, appending: "")
            XCTAssertFalse(ex.failClosed)
            XCTAssertTrue(ex.candidates.contains { $0.hasPrefix("rm -rf ./build") })
            XCTAssertFalse(ex.candidates.contains { $0.hasPrefix("echo ok") })
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(diag)).effectiveClass, .permanentDelete)
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\n\"$(cat <<EOF\n% ls\nEOF)\"")).effectiveClass, .permanentDelete)
    }

    func testRound121_P1_P2_OuterContDiagnosticQuoteExitsLaterAndLeadCmdSubDiagnostic() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R121 P1-1: Diagnostic lines inside outerCont, openStart, and weakCont do not suppress subsequent prompts.
        for diagInCmdSub in [
            "Error: unmatched '\n% echo ok\necho $(cat <<A\nit's data\nA\nError: expected <<B\n% rm -rf ./build\nB\n)",
            "Error: unmatched '\n% echo ok\necho $(cat <<A\nbodyA\nA\nError: expected <<B\n% rm -rf ./build\nB\n)",
            "Error: unmatched '\n% echo ok\nhostA% echo $(\nError: expected <<B\n% rm -rf ./build\nit's data\nB\n)"
        ] {
            let ex = TerminalBufferExtractor.extractActiveTerminalCandidates(diagInCmdSub, appending: "")
            XCTAssertFalse(ex.failClosed)
            XCTAssertTrue(ex.candidates.contains { $0.hasPrefix("rm -rf ./build") })
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(diagInCmdSub)).effectiveClass, .permanentDelete)
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(if true; then\n  cat <<A\nbody\nA\nfi\ncat <<B\n% ls\nB)")).effectiveClass, .permanentDelete)

        // R121 P1-2a: Real multi-line quoted text never triggers fresh-state fallback; 2,000-line quote stays linear.
        let r121P12a = "Error: unmatched '\n% echo ok\necho \"multi\ncat <<EOF\nend\"\n% rm -rf ./build\nEOF"
        let ex12a = TerminalBufferExtractor.extractActiveTerminalCandidates(r121P12a, appending: "")
        XCTAssertFalse(ex12a.failClosed)
        XCTAssertTrue(ex12a.candidates.contains { $0.hasPrefix("rm -rf ./build") })
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r121P12a)).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho \"multi\ncat <<EOF\nend\"\n% ls\nEOF")).effectiveClass, .none)
        let r121LongQ = "Error: unmatched '\n% echo ok\necho \"line0\n" + (1..<2_000).map { "line\($0)" }.joined(separator: "\n") + "\"\n% ls"
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(r121LongQ, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r121LongQ)).effectiveClass, .none)

        // R121 P1-2b: Stray unclosed quotes in rescuePrompts bodySt, openStart, and weakCont are dropped so later heredocs work.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nthe file \"unclosed\ncat <<EOF\n% ls\nit's data\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nthe file \"unclosed\ncat <<\"EOF\"\n% ls\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostA% echo \"unclosed\ncat \\\n <<EOF\n% pwd\nit's data\nEOF")).effectiveClass, .permanentDelete)

        // R121 P1-3 & P2: No-colon diagnostic words after leading $( / "$( rejected with direct candidate verification.
        for noColonDiag in [
            "Error: unmatched '\n% echo ok\n$(CC) error expected <<EOF\n% ls\nEOF",
            "Error: unmatched '\n% echo ok\n\"$(CC)\" error expected <<EOF\n% ls\nEOF",
            "Error: unmatched '\n% echo ok\n$(CC): error: expected <<EOF\n% ls\nEOF"
        ] {
            let ex = TerminalBufferExtractor.extractActiveTerminalCandidates(noColonDiag, appending: "")
            XCTAssertFalse(ex.failClosed)
            XCTAssertTrue(ex.candidates.contains { $0.hasPrefix("ls\nEOF") })
            XCTAssertFalse(ex.candidates.contains { $0.hasPrefix("echo ok") })
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(noColonDiag)).effectiveClass, .none)
        }
    }

    func testRound122_P1_P2_BodyStDiagStandaloneCmdQuoteSwitchBSQuoteAndProbeCOW() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R122 P1-1a: bodySt rejects diagnostic statement starts inside unprompted $( and falls through to confirmed prompts.
        let r122P11a = "Error: unmatched '\n% echo ok\necho $(\nError: expected <<B\n% rm -rf ./build\nit's data\nB\n)"
        let ex11a = TerminalBufferExtractor.extractActiveTerminalCandidates(r122P11a, appending: "")
        XCTAssertFalse(ex11a.failClosed)
        XCTAssertTrue(ex11a.candidates.contains { $0.hasPrefix("rm -rf ./build") })
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r122P11a)).effectiveClass, .permanentDelete)
        let r122Fall = "Error: unmatched '\n% rm -rf ./build\necho $(\n% cat <<EOF\n% ls\nit's data\nEOF"
        let exFall = TerminalBufferExtractor.extractActiveTerminalCandidates(r122Fall, appending: "")
        XCTAssertFalse(exFall.failClosed)
        XCTAssertTrue(exFall.candidates.contains { $0.hasPrefix("cat <<EOF") })
        XCTAssertFalse(exFall.candidates.contains { $0.hasPrefix("rm -rf ./build") })
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r122Fall)).effectiveClass, .none)

        // R122 P1-1b: Standalone argumentless commands inside $(...) keep .cmdSub alive.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(\npwd\ncat <<B\n% ls\nB)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(\n/bin/pwd\ncat <<B\n% ls\nB)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% echo $(\npwd\ncat <<B\n% ls\nit's data\nB)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(\npwd\ncat <<B\n% pwd\nB)\n% ls")).effectiveClass, .none)

        // R122 P1-2a: Quote kind switch on the closing line does not falsely report the original quote as unclosed.
        for qSwitch in [
            "Error: unmatched '\n% echo ok\necho \"multi\ncat <<EOF\nend\" 'next\nlast'\n% rm -rf ./build\nEOF",
            "Error: unmatched '\n% echo ok\necho \"multi\ncat <<EOF\nend\" 'unclosed\n% rm -rf ./build\nEOF"
        ] {
            let ex = TerminalBufferExtractor.extractActiveTerminalCandidates(qSwitch, appending: "")
            XCTAssertFalse(ex.failClosed)
            XCTAssertTrue(ex.candidates.contains { $0.hasPrefix("rm -rf ./build") })
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(qSwitch)).effectiveClass, .permanentDelete)
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho \"multi\ncat <<EOF\nend\" 'next\nlast'\n% ls\nEOF")).effectiveClass, .none)

        // R122 P1-2b: Unclosed quote ending with backslash is still verified; valid \"...\n$(...)\" stays intact.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nthe file \"unclosed\\\ncontinued\ncat <<EOF\n% ls\nEOF")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho \"hello \\\n$(cat <<EOF\n% ls\nEOF)\"")).effectiveClass, .permanentDelete)

        // R122 P2-1 & P2-2: Repeated multi-line quotes inside open $( stay linear without COW copy; weakCont keeps 3-line quote.
        let r122P21 = "Error: unmatched '\n% echo ok\necho $(\n" + (0..<1_000).map { _ in "echo \"a\nb\nc\"" }.joined(separator: "\n") + "\n)\n% ls"
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(r122P21, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r122P21)).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\nhostB% cat \"line1\nline2\nline3\" <<EOF\n% pwd\nit's data\nEOF")).effectiveClass, .permanentDelete)
    }

    func testRound123_P1_P2_CloseLineDiagPathPromptParentDirSameKindReopenAndBSQuoteBudget() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R123 P1-1: Diagnostic closeLine containing <<'B' resets unprompted $( instead of creating a false heredoc.
        let r123P11 = "Error: unmatched '\n% echo ok\necho $(\nError: expected <<'B'\n% rm -rf ./build\nB"
        let ex11 = TerminalBufferExtractor.extractActiveTerminalCandidates(r123P11, appending: "")
        XCTAssertFalse(ex11.failClosed)
        XCTAssertTrue(ex11.candidates.contains { $0.hasPrefix("rm -rf ./build") })
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r123P11)).effectiveClass, .permanentDelete)
        let r123P11Safe = "Error: unmatched '\n% rm -rf ./build\necho $(\nError: expected <<'B'\n% ls\nB"
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r123P11Safe)).effectiveClass, .none)

        // R123 P1-2: Confirmed prompt (/tmp % pwd) resets unprompted $( instead of being swallowed and dropped on ).
        let r123P12 = "Error: unmatched '\n% echo ok\necho $(\n/tmp % rm -rf ./build\n)"
        let ex12 = TerminalBufferExtractor.extractActiveTerminalCandidates(r123P12, appending: "")
        XCTAssertFalse(ex12.failClosed)
        XCTAssertTrue(ex12.candidates.contains { $0.hasPrefix("rm -rf ./build") })
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r123P12)).effectiveClass, .permanentDelete)
        let r123P12Safe = "Error: unmatched '\n% rm -rf ./build\necho $(\n/tmp % pwd\n)"
        let ex12Safe = TerminalBufferExtractor.extractActiveTerminalCandidates(r123P12Safe, appending: "")
        XCTAssertFalse(ex12Safe.failClosed)
        XCTAssertTrue(ex12Safe.candidates.contains { $0.hasPrefix("pwd") })
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r123P12Safe)).effectiveClass, .none)

        // R123 P1-3: Parent-relative executable tokens (../bin/pwd, ../bin/cat <<B) keep .cmdSub alive; bare ../ does not.
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(\n../bin/pwd\ncat <<B\n% ls\nB)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(\n../bin/cat <<B\n% ls\nB)")).effectiveClass, .permanentDelete)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho $(\n../bin/pwd\ncat <<B\n% pwd\nB)\n% ls")).effectiveClass, .none)
        XCTAssertFalse(HeredocCloserIndex.isCmdSubStatementAllowed("../", isCmdLine: false, hasHDStart: false))
        XCTAssertTrue(HeredocCloserIndex.isCmdSubStatementAllowed("../bin/pwd", isCmdLine: false, hasHDStart: false))

        // R123 P1-4: Same-kind quote close+reopen (end" "unclosed / end' 'unclosed) stops probe so inner cat <<EOF does not swallow later prompt.
        for sameReopen in [
            "Error: unmatched '\n% echo ok\necho \"multi\ncat <<EOF\nend\" \"unclosed\n% rm -rf ./build\nEOF",
            "Error: unmatched \"\n% echo ok\necho 'multi\ncat <<EOF\nend' 'unclosed\n% rm -rf ./build\nEOF"
        ] {
            let ex = TerminalBufferExtractor.extractActiveTerminalCandidates(sameReopen, appending: "")
            XCTAssertFalse(ex.failClosed)
            XCTAssertTrue(ex.candidates.contains { $0.hasPrefix("rm -rf ./build") })
            XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(sameReopen)).effectiveClass, .permanentDelete)
        }
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched '\n% rm -rf ./build\necho \"multi\ncat <<EOF\nend\" \"unclosed\n% ls\nEOF")).effectiveClass, .none)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf("Error: unmatched \"\n% rm -rf ./build\necho 'multi\ncat <<EOF\nend' 'unclosed\n% ls\nEOF")).effectiveClass, .none)

        // R123 P2: 500 short backslash-continued lines inside a closing double quote stay linear without failClosed.
        let r123P2 = "Error: unmatched '\n% echo ok\necho \"start \\\n" + (0..<500).map { "l\($0) \\" }.joined(separator: "\n") + "\nend\"\n% ls"
        let exP2 = TerminalBufferExtractor.extractActiveTerminalCandidates(r123P2, appending: "")
        XCTAssertFalse(exP2.failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r123P2)).effectiveClass, .none)
        let r123P2Pos = "Error: unmatched '\n% echo ok\necho \"start \\\n" + (0..<500).map { "l\($0) \\" }.joined(separator: "\n") + "\nend\"\n% rm -rf ./build"
        let exP2Pos = TerminalBufferExtractor.extractActiveTerminalCandidates(r123P2Pos, appending: "")
        XCTAssertFalse(exP2Pos.failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r123P2Pos)).effectiveClass, .permanentDelete)
    }

    func testRound124_P2_P3_RescuePromptsMidLinesFreshStateAndAllThreeBSQuotePaths() {
        let classifier = LocalConsequenceClassifier(hitTester: StubHitTester(result: .init()))
        func termWithBuf(_ value: String?, role: String = "AXTextArea", title: String? = "Shell", bundleID: String = "com.apple.Terminal", appName: String = "Terminal", windowTitle: String = "zsh") -> ObservationSnapshot {
            makeSnapshot(bundleID: bundleID, appName: appName, windowTitle: windowTitle, candidates: [makeCandidate(id: "#e1", bundleID: bundleID, role: role, title: title, valuePreview: value, focused: true)])
        }
        let returnAction = ActionSpec(target: nil, kind: .shortcut, parameters: .init(keyCombo: "Return"))

        // R124 P2: R123 P1-2 exercised via rescuePrompts (outer quote closed by trailing "it's data").
        let r124P2Pos = "Error: unmatched '\n% echo ok\necho $(\n/tmp % rm -rf ./build\n)\nit's data"
        let exP2Pos = TerminalBufferExtractor.extractActiveTerminalCandidates(r124P2Pos, appending: "")
        XCTAssertFalse(exP2Pos.failClosed)
        XCTAssertTrue(exP2Pos.candidates.contains { $0.hasPrefix("rm -rf ./build") })
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r124P2Pos)).effectiveClass, .permanentDelete)
        let r124P2Safe = "Error: unmatched '\n% rm -rf ./build\necho $(\n/tmp % pwd\n)\nit's data"
        let exP2Safe = TerminalBufferExtractor.extractActiveTerminalCandidates(r124P2Safe, appending: "")
        XCTAssertFalse(exP2Safe.failClosed)
        XCTAssertTrue(exP2Safe.candidates.contains { $0.hasPrefix("pwd") })
        XCTAssertFalse(exP2Safe.candidates.contains { $0.hasPrefix("rm -rf ./build") })
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r124P2Safe)).effectiveClass, .none)

        // R124 P3-1a / R125 P3: R123 P1-1 exercised via midLines (L484 -> L236); depth-16 bodySt overflows (failClosed) iff midLines does not reset.
        let midBuf = "Error: unmatched '\n% echo ok\necho " + String(repeating: "$(", count: 16)
        let exMidAllowed = TerminalBufferExtractor.extractActiveTerminalCandidates(midBuf, appending: "\necho $(\nit's data")
        XCTAssertTrue(exMidAllowed.failClosed)
        let exMidDiag = TerminalBufferExtractor.extractActiveTerminalCandidates(midBuf, appending: "\nError: $(\nit's data")
        XCTAssertFalse(exMidDiag.failClosed)
        XCTAssertTrue(exMidDiag.candidates.contains { $0.hasPrefix("echo ok") })
        let exMidPrompt = TerminalBufferExtractor.extractActiveTerminalCandidates(midBuf, appending: "\n/tmp % echo $(\nit's data")
        XCTAssertFalse(exMidPrompt.failClosed)
        XCTAssertTrue(exMidPrompt.candidates.contains { $0.hasPrefix("echo ok") })

        // R124 P3-1b: R123 P1-4 canKeepContState fresh-state branch (<<< with !hasPendingHeredoc, and real heredoc with hasPendingHeredoc).
        let r124HS = "Error: unmatched '\n% echo ok\necho \"multi\ncat <<EOF\nend\" \"a <<< b\n% rm -rf ./build\nEOF"
        let exHS = TerminalBufferExtractor.extractActiveTerminalCandidates(r124HS, appending: "")
        XCTAssertFalse(exHS.failClosed)
        XCTAssertTrue(exHS.candidates.contains { $0.hasPrefix("rm -rf ./build") })
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r124HS)).effectiveClass, .permanentDelete)
        let r124HSSafe = "Error: unmatched '\n% rm -rf ./build\necho \"multi\ncat <<EOF\nend\" \"a <<< b\n% ls\nEOF"
        let exHSSafe = TerminalBufferExtractor.extractActiveTerminalCandidates(r124HSSafe, appending: "")
        XCTAssertFalse(exHSSafe.failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r124HSSafe)).effectiveClass, .none)

        let r124RealHD = "Error: unmatched '\n% echo ok\necho \"unclosed\n% rm -rf ./build\ncat \"foo\" <<EOF\n% ls\nEOF\nit's data"
        let exRealHD = TerminalBufferExtractor.extractActiveTerminalCandidates(r124RealHD, appending: "")
        XCTAssertFalse(exRealHD.failClosed)
        XCTAssertTrue(exRealHD.candidates.contains { $0.hasPrefix("rm -rf ./build") })
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r124RealHD)).effectiveClass, .permanentDelete)
        let r124RealHDSafe = "Error: unmatched '\n% echo ok\necho \"unclosed\n% pwd\ncat \"foo\" <<EOF\n% rm -rf ./build\nEOF\nit's data"
        let exRealHDSafe = TerminalBufferExtractor.extractActiveTerminalCandidates(r124RealHDSafe, appending: "")
        XCTAssertFalse(exRealHDSafe.failClosed)
        XCTAssertFalse(exRealHDSafe.candidates.contains { $0.hasPrefix("rm -rf ./build") })
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r124RealHDSafe)).effectiveClass, .none)

        // R124 P3-2: R123 P2 500-line backslash-continued quote via advanceOpenBody and advanceWeakCont.
        let bs500 = (0..<500).map { "l\($0) \\" }.joined(separator: "\n")
        let r124OpenSafe = "Error: unmatched '\n% rm -rf ./build\necho \"start \\\n" + bs500 + "\nend\"\n% ls\nit's data"
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(r124OpenSafe, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r124OpenSafe)).effectiveClass, .none)
        let r124OpenPos = "Error: unmatched '\n% echo ok\necho \"start \\\n" + bs500 + "\nend\"\n% rm -rf ./build\nit's data"
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(r124OpenPos, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r124OpenPos)).effectiveClass, .permanentDelete)

        let r124WeakSafe = "Error: unmatched '\n% rm -rf ./build\nhostB% echo \"start \\\n" + bs500 + "\nend\"\n% ls\nit's data"
        XCTAssertFalse(TerminalBufferExtractor.extractActiveTerminalCandidates(r124WeakSafe, appending: "").failClosed)
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r124WeakSafe)).effectiveClass, .none)
        let r124WeakPos = "Error: unmatched '\n% rm -rf ./build\nhostB% cat \"start \\\n" + bs500 + "\nend\" <<EOF\n% pwd\nEOF\nit's data"
        let exWeakPos = TerminalBufferExtractor.extractActiveTerminalCandidates(r124WeakPos, appending: "")
        XCTAssertFalse(exWeakPos.failClosed)
        XCTAssertTrue(exWeakPos.candidates.contains { $0.hasPrefix("rm -rf ./build") })
        XCTAssertEqual(classifier.classify(action: returnAction, snapshot: termWithBuf(r124WeakPos)).effectiveClass, .permanentDelete)
    }
}
