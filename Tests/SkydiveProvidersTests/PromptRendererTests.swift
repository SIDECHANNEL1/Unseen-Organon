import CoreGraphics
import Foundation
import SkydiveCore
@testable import SkydiveProviders
import XCTest

final class PromptRendererTests: XCTestCase {
    func testDefaultSystemContractAndSchemaGuidanceExplicitlyInstructMidTaskInterruptedGoalCompletion() {
        let contract = PromptRenderer.defaultSystemContract
        let schemaGuidance = PromptRenderer.stepDecisionSchemaGuidance

        XCTAssertTrue(contract.contains("[current-turn interrupted-goal] Original task:"))
        XCTAssertTrue(contract.contains("combined original task modified by the mid-task correction in `UserUtterance`"))
        XCTAssertTrue(contract.contains("do NOT treat `UserUtterance` in isolation as a single-action request"))
        XCTAssertTrue(contract.contains("inspect the current UI candidate state (`value`/`selected`)"))
        XCTAssertTrue(
            contract.contains(
                "complete EVERY uncancelled, unapplied sub-change from both the original task and the correction in `UserUtterance`"
            )
        )

        XCTAssertTrue(schemaGuidance.contains("[current-turn interrupted-goal] Original task:"))
        XCTAssertTrue(schemaGuidance.contains("do NOT treat `UserUtterance` in isolation as a single-action request"))
        XCTAssertTrue(schemaGuidance.contains("candidate `value`/`selected` state"))
        XCTAssertTrue(
            schemaGuidance.contains(
                "completing EVERY uncancelled, unapplied sub-change from both the original task and the mid-task correction in `UserUtterance`"
            )
        )

        let candidate1 = CandidateElement(
            id: "#e1",
            snapshotEpoch: 1,
            pid: 6200,
            windowID: 88,
            role: "AXRadioButton",
            title: "Option A",
            valuePreview: "0",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 100, y: 120, width: 90, height: 28)
        )
        let candidate2 = CandidateElement(
            id: "#e2",
            snapshotEpoch: 1,
            pid: 6200,
            windowID: 88,
            role: "AXRadioButton",
            title: "Option B",
            valuePreview: "0",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 210, y: 120, width: 90, height: 28)
        )

        let interruptedLine =
            "[current-turn interrupted-goal] Original task: \"Select Option A and position at bottom\" — apply new UserUtterance as mid-task correction and complete any unapplied part on current UI"
        let rendered = PromptRenderer.render(
            payload: PromptPayload(
                systemContract: PromptRenderer.defaultSystemContract,
                stepHistorySummary: [
                    interruptedLine,
                    "[current-turn act:click] #e2 \"Option B\" (verified)"
                ],
                userUtterance: "Actually right",
                candidates: [candidate1, candidate2]
            ),
            includeSchemaGuidance: true,
            activeLanguageCode: "en-US"
        )

        XCTAssertTrue(rendered.staticSystemAndSchemaPrefix.contains("[current-turn interrupted-goal] Original task:"))
        XCTAssertTrue(rendered.dynamicObservationSection.contains("1. \(interruptedLine)"))
        XCTAssertTrue(rendered.dynamicObservationSection.contains("UserUtterance: Actually right"))
        XCTAssertTrue(rendered.dynamicObservationSection.contains("value=\"0\""))
    }

    func testDefaultSystemContractAndSchemaGuidanceIncludeASRHomophoneGroundingAndNullableParametersGuidance() {
        let contract = PromptRenderer.defaultSystemContract
        let schemaGuidance = PromptRenderer.stepDecisionSchemaGuidance

        XCTAssertTrue(contract.contains("speech-to-text homophones"))
        XCTAssertTrue(contract.contains("`買える`/`変える`"))
        XCTAssertTrue(contract.contains("ground the user's intent against the visible UI labels in `Candidates`"))

        XCTAssertTrue(
            schemaGuidance.contains(
                "parameters: null (when no parameters are needed, e.g. \"click\"|\"doubleClick\"|\"rightClick\")"
            )
        )
        XCTAssertTrue(
            schemaGuidance.contains(
                "{text?, keyCombo?, scrollDeltaXPt?, scrollDeltaYPt?, dragToCandidateID?, dragToNormalizedX?, dragToNormalizedY?, bundleIdentifier?} (when parameters are needed)"
            )
        )

        let rendered = PromptRenderer.render(
            payload: PromptPayload(
                systemContract: PromptRenderer.defaultSystemContract,
                stepHistorySummary: [],
                userUtterance: "設定を買える",
                candidates: []
            ),
            includeSchemaGuidance: true,
            activeLanguageCode: "ja-JP"
        )
        XCTAssertTrue(rendered.staticSystemAndSchemaPrefix.contains("speech-to-text homophones"))
        XCTAssertTrue(rendered.staticSystemAndSchemaPrefix.contains("parameters: null"))
    }

    func testRenderAppendsEffectiveGoalWhenInterruptedGoalPresentAndOmitsWhenAbsent() {
        let interruptedLine =
            "[current-turn interrupted-goal] Original task: \"Select Option A and position at bottom\" — apply new UserUtterance as mid-task correction and complete any unapplied part on current UI"

        let renderedWithInterruptedGoal = PromptRenderer.render(
            payload: PromptPayload(
                systemContract: PromptRenderer.defaultSystemContract,
                stepHistorySummary: [
                    interruptedLine,
                    "[current-turn act:click] #e2 \"Option B\" (verified)"
                ],
                userUtterance: "Actually right",
                candidates: []
            ),
            includeSchemaGuidance: true,
            activeLanguageCode: "en-US"
        )

        XCTAssertTrue(renderedWithInterruptedGoal.dynamicObservationSection.contains("UserUtterance: Actually right"))
        XCTAssertTrue(
            renderedWithInterruptedGoal.dynamicObservationSection.contains(
                "UserUtterance: Actually right\nEffectiveGoal: Select Option A and position at bottom (mid-task correction: Actually right)"
            )
        )

        let renderedFallbackQuoteDelimiter = PromptRenderer.render(
            payload: PromptPayload(
                systemContract: PromptRenderer.defaultSystemContract,
                stepHistorySummary: [
                    "[current-turn interrupted-goal] Original task: \"Select Option A and position at bottom\""
                ],
                userUtterance: "Actually right",
                candidates: []
            ),
            includeSchemaGuidance: true,
            activeLanguageCode: "en-US"
        )
        XCTAssertTrue(
            renderedFallbackQuoteDelimiter.dynamicObservationSection.contains(
                "EffectiveGoal: Select Option A and position at bottom (mid-task correction: Actually right)"
            )
        )

        let renderedWithoutInterruptedGoal = PromptRenderer.render(
            payload: PromptPayload(
                systemContract: PromptRenderer.defaultSystemContract,
                stepHistorySummary: [
                    "[prior-turn] done: Selected Option A"
                ],
                userUtterance: "Actually right",
                candidates: []
            ),
            includeSchemaGuidance: true,
            activeLanguageCode: "en-US"
        )
        XCTAssertTrue(renderedWithoutInterruptedGoal.dynamicObservationSection.contains("UserUtterance: Actually right"))
        XCTAssertFalse(renderedWithoutInterruptedGoal.dynamicObservationSection.contains("EffectiveGoal:"))
    }

    func testDefaultSystemContractIncludesFrontmostAppVerificationAndActivateAppSwitchingRule() {
        let contract = PromptRenderer.defaultSystemContract
        let expectedRule =
            "Before mutating UI controls, verify that the frontmost app matches the target app named in `UserUtterance` (explicit user utterances override saved defaults) or, when unspecified, designated by active custom rules; if a different app is required, first emit `mode: "
            + "\"act\"` with `kind: \"activateApp\"`, `target: null`, and `parameters: {bundleIdentifier: \"<app name or bundle ID>\"}` to bring that app to the front before editing its controls (never mutate the wrong frontmost app and never `clarify` just because the requested app is not yet frontmost)."

        XCTAssertTrue(contract.contains(expectedRule))
        XCTAssertTrue(contract.contains("kind: \"activateApp\""))
        XCTAssertTrue(contract.contains("target: null"))
        XCTAssertTrue(contract.contains("parameters: {bundleIdentifier: \"<app name or bundle ID>\"}"))
        XCTAssertTrue(
            contract.contains(
                "never mutate the wrong frontmost app and never `clarify` just because the requested app is not yet frontmost"
            )
        )

        let rendered = PromptRenderer.render(
            payload: PromptPayload(
                systemContract: PromptRenderer.defaultSystemContract,
                activeCustomRules: ["[global] Default notes app is Notes"],
                stepHistorySummary: [],
                userUtterance: "In TextEdit, replace the title with Draft",
                candidates: []
            ),
            includeSchemaGuidance: true,
            activeLanguageCode: "en-US"
        )
        XCTAssertTrue(rendered.staticSystemAndSchemaPrefix.contains(expectedRule))
    }

    func testRenderEmitsFrontmostAppBundleIDWhenPresentAndOmitsWhenAbsent() {
        let candidateWithBundleID = CandidateElement(
            id: "#e1",
            snapshotEpoch: 1,
            pid: 7100,
            bundleID: "app.skydive.note-fixture-b",
            windowID: 91,
            role: "AXTextField",
            title: "Note Title",
            valuePreview: "Untitled",
            enabled: true,
            focused: true,
            screenRectPt: CGRect(x: 120, y: 140, width: 240, height: 32)
        )

        let renderedWithBundleID = PromptRenderer.render(
            payload: PromptPayload(
                systemContract: PromptRenderer.defaultSystemContract,
                stepHistorySummary: [],
                userUtterance: "Replace the title with Release Notes",
                candidates: [candidateWithBundleID]
            ),
            includeSchemaGuidance: true,
            activeLanguageCode: "en-US"
        )

        let section = renderedWithBundleID.dynamicObservationSection
        XCTAssertTrue(section.contains("FrontmostAppBundleID: app.skydive.note-fixture-b"))

        let activeLanguageRange = section.range(of: "ActiveLanguage: en-US")
        let frontmostRange = section.range(of: "FrontmostAppBundleID: app.skydive.note-fixture-b")
        let stepHistoryRange = section.range(of: "StepHistory:")
        let userUtteranceRange = section.range(of: "UserUtterance:")

        XCTAssertNotNil(activeLanguageRange)
        XCTAssertNotNil(frontmostRange)
        XCTAssertNotNil(stepHistoryRange)
        XCTAssertNotNil(userUtteranceRange)

        if let langIdx = activeLanguageRange?.lowerBound,
           let frontIdx = frontmostRange?.lowerBound,
           let stepIdx = stepHistoryRange?.lowerBound,
           let utteranceIdx = userUtteranceRange?.lowerBound {
            XCTAssertLessThan(langIdx, frontIdx)
            XCTAssertLessThan(frontIdx, stepIdx)
            XCTAssertLessThan(frontIdx, utteranceIdx)
        }

        let candidateWithNilBundleID = CandidateElement(
            id: "#e1",
            snapshotEpoch: 1,
            pid: 7100,
            bundleID: nil,
            windowID: 91,
            role: "AXTextField",
            title: "Note Title",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 120, y: 140, width: 240, height: 32)
        )

        let renderedWithNilBundleID = PromptRenderer.render(
            payload: PromptPayload(
                systemContract: PromptRenderer.defaultSystemContract,
                stepHistorySummary: [],
                userUtterance: "Replace the title with Release Notes",
                candidates: [candidateWithNilBundleID]
            ),
            includeSchemaGuidance: true,
            activeLanguageCode: "en-US"
        )
        XCTAssertFalse(renderedWithNilBundleID.dynamicObservationSection.contains("FrontmostAppBundleID:"))

        let candidateWithWhitespaceBundleID = CandidateElement(
            id: "#e2",
            snapshotEpoch: 1,
            pid: 7100,
            bundleID: "   \t\n  ",
            windowID: 91,
            role: "AXTextField",
            title: "Body",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 120, y: 180, width: 240, height: 120)
        )

        let renderedWithWhitespaceOnlyBundleID = PromptRenderer.render(
            payload: PromptPayload(
                systemContract: PromptRenderer.defaultSystemContract,
                stepHistorySummary: [],
                userUtterance: "Replace the title with Release Notes",
                candidates: [candidateWithNilBundleID, candidateWithWhitespaceBundleID]
            ),
            includeSchemaGuidance: true,
            activeLanguageCode: "en-US"
        )
        XCTAssertFalse(renderedWithWhitespaceOnlyBundleID.dynamicObservationSection.contains("FrontmostAppBundleID:"))

        let contract = PromptRenderer.defaultSystemContract
        let expectedActivateAppRule =
            "Before mutating UI controls, verify that the frontmost app matches the target app named in `UserUtterance` (explicit user utterances override saved defaults) or, when unspecified, designated by active custom rules; if a different app is required, first emit `mode: "
            + "\"act\"` with `kind: \"activateApp\"`, `target: null`, and `parameters: {bundleIdentifier: \"<app name or bundle ID>\"}` to bring that app to the front before editing its controls (never mutate the wrong frontmost app and never `clarify` just because the requested app is not yet frontmost)."
        let expectedCompletenessRule =
            "Check `FrontmostAppBundleID` against the target app required by `UserUtterance` or active custom rules before mutating controls, and satisfy every requested UI change plus any applicable `[Global Rules]` or `[Per-App Rules]` default (such as chart legend placement when not overridden by `UserUtterance`) before returning `mode: \"done\"`."

        XCTAssertTrue(contract.contains(expectedActivateAppRule))
        XCTAssertTrue(contract.contains(expectedCompletenessRule))
        XCTAssertTrue(contract.contains("FrontmostAppBundleID"))
        XCTAssertTrue(contract.contains("[Global Rules]"))
        XCTAssertTrue(contract.contains("[Per-App Rules]"))
    }

    func testDefaultSystemContractIncludesCompactJSONAndNullOptionalFieldsGuidance() {
        let contract = PromptRenderer.defaultSystemContract
        let expectedActivateAppRule =
            "Before mutating UI controls, verify that the frontmost app matches the target app named in `UserUtterance` (explicit user utterances override saved defaults) or, when unspecified, designated by active custom rules; if a different app is required, first emit `mode: "
            + "\"act\"` with `kind: \"activateApp\"`, `target: null`, and `parameters: {bundleIdentifier: \"<app name or bundle ID>\"}` to bring that app to the front before editing its controls (never mutate the wrong frontmost app and never `clarify` just because the requested app is not yet frontmost)."
        let expectedCompletenessRule =
            "Check `FrontmostAppBundleID` against the target app required by `UserUtterance` or active custom rules before mutating controls, and satisfy every requested UI change plus any applicable `[Global Rules]` or `[Per-App Rules]` default (such as chart legend placement when not overridden by `UserUtterance`) before returning `mode: \"done\"`."
        let expectedCompactJSONAndNullOptionalFieldsRule =
            "Emit compact single-line JSON without extra whitespace; set `expectedDelta: null` and set `parameters: null` whenever the action kind does not require parameters."

        let contractLines = contract.components(separatedBy: "\n")
        XCTAssertTrue(contract.contains(expectedActivateAppRule))
        XCTAssertTrue(contract.contains(expectedCompletenessRule))
        XCTAssertTrue(contract.contains(expectedCompactJSONAndNullOptionalFieldsRule))
        XCTAssertFalse(contract.contains("<= 12 Japanese characters"))
        XCTAssertFalse(contract.contains("<= 6 words"))
        XCTAssertTrue(contractLines.contains(expectedActivateAppRule))
        XCTAssertTrue(contractLines.contains(expectedCompletenessRule))
        XCTAssertEqual(contractLines.last, expectedCompactJSONAndNullOptionalFieldsRule)

        let rendered = PromptRenderer.render(
            payload: PromptPayload(
                systemContract: PromptRenderer.defaultSystemContract,
                stepHistorySummary: [],
                userUtterance: "設定を変更して",
                candidates: []
            ),
            includeSchemaGuidance: true,
            activeLanguageCode: "ja-JP"
        )
        XCTAssertTrue(rendered.staticSystemAndSchemaPrefix.contains(expectedActivateAppRule))
        XCTAssertTrue(rendered.staticSystemAndSchemaPrefix.contains(expectedCompletenessRule))
        XCTAssertTrue(rendered.staticSystemAndSchemaPrefix.contains(expectedCompactJSONAndNullOptionalFieldsRule))
        XCTAssertFalse(rendered.staticSystemAndSchemaPrefix.contains("<= 12 Japanese characters"))
        XCTAssertFalse(rendered.staticSystemAndSchemaPrefix.contains("<= 6 words"))
    }
}
