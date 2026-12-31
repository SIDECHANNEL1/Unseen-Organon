import CoreGraphics
import Foundation
import SkydiveCore
@testable import SkydiveProviders
import XCTest

final class ContextBudgeterTests: XCTestCase {
    func testNormalizeContextSizeMapsZeroAndNegativeToNil() {
        XCTAssertNil(ContextBudgeter.normalizedContextWindowTokens(nil))
        XCTAssertNil(ContextBudgeter.normalizedContextWindowTokens(0))
        XCTAssertNil(ContextBudgeter.normalizedContextWindowTokens(-1))
        XCTAssertNil(ContextBudgeter.normalizedContextWindowTokens(Optional(0)))
        XCTAssertEqual(ContextBudgeter.normalizedContextWindowTokens(4_096), 4_096)
        XCTAssertEqual(ContextBudgeter.normalizedContextWindowTokens(8_192), 8_192)
    }

    func testAppleFMCeilingEnforces1400TokensWith320ReservedAndZeroContextNormalized() async {
        let budgeter = ContextBudgeter()
        let snapshot = makeBudgeterSnapshot(candidateCount: 80)

        // Simulate unavailable/0 contextSize normalised to nil on CapabilityDescriptor.
        let fmCapabilities = CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: true,
            structuredOutput: .generable,
            supportsStreaming: true,
            contextWindowTokens: ContextBudgeter.normalizedContextWindowTokens(0),
            tokenCounter: .exactRuntime,
            allowsConcurrentTurns: false
        )
        XCTAssertNil(fmCapabilities.contextWindowTokens)

        // Deterministic synthetic counter: 260 base + 30 tokens per candidate -> max 38 candidates fit in 1,400.
        let budgeted = await budgeter.buildTurnPrompt(
            snapshot: snapshot,
            userUtterance: "棒グラフに変えて凡例を右へ配置して",
            activeCustomRules: ["[Global] Prefer Numbers for chart spreadsheets."],
            stepHistorySummary: ["Step 1: Activated Numbers window (#e1)"],
            capabilities: fmCapabilities,
            isAppleFM: true,
            tokenCounter: { payload in
                260 + (payload.candidates.count * 30)
            }
        )

        XCTAssertEqual(budgeted.maxResponseTokens, 320)
        XCTAssertLessThanOrEqual(budgeted.estimatedInputTokens, 1_400)
        XCTAssertEqual(budgeted.includedCandidateCount, 38)
        XCTAssertEqual(budgeted.payload.candidates.count, 38)
    }

    func testAppleFMSmallRuntimeContextWindowSubtracts320ReservedTokens() async {
        let budgeter = ContextBudgeter()
        let snapshot = makeBudgeterSnapshot(candidateCount: 40)
        let constrainedCaps = CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: true,
            structuredOutput: .generable,
            supportsStreaming: true,
            contextWindowTokens: 1_000, // 1,000 - 320 reserved = 680 available input tokens (< 1,400)
            tokenCounter: .exactRuntime,
            allowsConcurrentTurns: false
        )

        let budgeted = await budgeter.buildTurnPrompt(
            snapshot: snapshot,
            userUtterance: "保存ボタンを押して",
            activeCustomRules: [],
            stepHistorySummary: [],
            capabilities: constrainedCaps,
            isAppleFM: true,
            tokenCounter: { payload in
                200 + (payload.candidates.count * 25)
            }
        )

        XCTAssertEqual(budgeted.maxResponseTokens, 320)
        XCTAssertLessThanOrEqual(budgeted.estimatedInputTokens, 680)
        XCTAssertEqual(budgeted.includedCandidateCount, 19)
    }

    func testExternalModelCeilingEnforces3500TokensAndTop60CandidateCap() async {
        let budgeter = ContextBudgeter()
        let snapshot = makeBudgeterSnapshot(candidateCount: 95)
        let externalCaps = CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: true,
            structuredOutput: .jsonSchema,
            supportsStreaming: true,
            contextWindowTokens: 128_000,
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: true
        )

        // When each candidate costs 20 tokens, all top 60 fit well below 3,500, verifying top-60 cap.
        let withinTop60 = await budgeter.buildTurnPrompt(
            snapshot: snapshot,
            userUtterance: "Click Step 1",
            activeCustomRules: [],
            stepHistorySummary: [],
            capabilities: externalCaps,
            isAppleFM: false,
            tokenCounter: { payload in
                300 + (payload.candidates.count * 20)
            }
        )
        XCTAssertEqual(withinTop60.includedCandidateCount, 60)
        XCTAssertEqual(withinTop60.payload.candidates.count, 60)
        XCTAssertLessThanOrEqual(withinTop60.estimatedInputTokens, 3_500)

        // When each candidate costs 75 tokens, trims below 60 so total stays <= 3,500.
        let trimmedExternal = await budgeter.buildTurnPrompt(
            snapshot: snapshot,
            userUtterance: "Click Step 1",
            activeCustomRules: [],
            stepHistorySummary: [],
            capabilities: externalCaps,
            isAppleFM: false,
            tokenCounter: { payload in
                350 + (payload.candidates.count * 75)
            }
        )
        XCTAssertLessThanOrEqual(trimmedExternal.estimatedInputTokens, 3_500)
        XCTAssertEqual(trimmedExternal.includedCandidateCount, 42)
    }

    func testCandidateRankingIsDeterministicAndPrioritizesFocusedActionableElements() async {
        let disabledOffscreen = CandidateElement(
            id: "#e1",
            snapshotEpoch: 7,
            pid: 42,
            windowID: 10,
            role: "AXGroup",
            title: nil,
            enabled: false,
            focused: false,
            screenRectPt: .zero
        )
        let focusedButton = CandidateElement(
            id: "#e2",
            snapshotEpoch: 7,
            pid: 42,
            windowID: 10,
            role: "AXButton",
            title: "保存",
            enabled: true,
            focused: true,
            screenRectPt: CGRect(x: 240, y: 180, width: 88, height: 28)
        )
        let enabledMenu = CandidateElement(
            id: "#e3",
            snapshotEpoch: 7,
            pid: 42,
            windowID: 10,
            role: "AXPopUpButton",
            title: "グラフの種類",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 120, y: 90, width: 140, height: 26)
        )

        var manyCandidates: [CandidateElement] = [disabledOffscreen, enabledMenu, focusedButton]
        for idx in 4...75 {
            manyCandidates.append(
                CandidateElement(
                    id: "#e\(idx)",
                    snapshotEpoch: 7,
                    pid: 42,
                    windowID: 10,
                    role: "AXButton",
                    title: "Item \(idx)",
                    enabled: true,
                    focused: false,
                    screenRectPt: CGRect(x: 40, y: CGFloat(100 + idx * 8), width: 100, height: 24)
                )
            )
        }

        let rankedA = ContextBudgeter.rankCandidates(
            manyCandidates,
            frontmostPID: 42,
            frontmostWindowID: 10,
            limit: 60
        )
        let rankedB = ContextBudgeter.rankCandidates(
            manyCandidates,
            frontmostPID: 42,
            frontmostWindowID: 10,
            limit: 60
        )

        XCTAssertEqual(rankedA, rankedB)
        XCTAssertEqual(rankedA.count, 60)
        XCTAssertEqual(rankedA.first?.id, "#e2")
        XCTAssertFalse(rankedA.contains(where: { $0.id == "#e1" }))
    }

    func testPromptRendererEnforcesByteStablePrefixOrderAcrossDynamicTurns() {
        let candidateA = CandidateElement(
            id: "#e1",
            snapshotEpoch: 1,
            pid: 100,
            windowID: 1,
            role: "AXButton",
            title: "Step 1",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 20, y: 40, width: 80, height: 24)
        )
        let candidateB = CandidateElement(
            id: "#e2",
            snapshotEpoch: 2,
            pid: 100,
            windowID: 1,
            role: "AXButton",
            title: "Step 2",
            enabled: true,
            focused: true,
            screenRectPt: CGRect(x: 120, y: 40, width: 80, height: 24)
        )

        // Pass Per-App rule before Global rule to verify deterministic partitioning into Global -> Per-App.
        let mixedRules = [
            "[Per-App: com.apple.iWork.Numbers] Place chart legends on the right.",
            "[Global] Default spreadsheet app is Numbers."
        ]

        let turn1 = PromptRenderer.render(
            payload: PromptPayload(
                systemContract: PromptRenderer.defaultSystemContract,
                activeCustomRules: mixedRules,
                stepHistorySummary: ["Step 1: Focused Numbers"],
                userUtterance: "棒グラフにして",
                candidates: [candidateA]
            ),
            includeSchemaGuidance: true,
            activeLanguageCode: "ja-JP"
        )

        let turn2 = PromptRenderer.render(
            payload: PromptPayload(
                systemContract: PromptRenderer.defaultSystemContract,
                activeCustomRules: mixedRules,
                stepHistorySummary: ["Step 1: Focused Numbers", "Step 2: Opened Chart inspector"],
                userUtterance: "やっぱり凡例を下にして",
                candidates: [candidateA, candidateB],
                roiImagePNG: Data([0x89, 0x50, 0x4E, 0x47]),
                roiImageDimsPx: CGSize(width: 512, height: 512)
            ),
            includeSchemaGuidance: true,
            activeLanguageCode: "ja-JP"
        )

        // Byte-stable prefix across turns when dynamic observation changes.
        XCTAssertEqual(Array(turn1.stablePrefix.utf8), Array(turn2.stablePrefix.utf8))
        XCTAssertTrue(turn2.fullText.hasPrefix(turn1.stablePrefix))

        // Strict ordering: [System+Schema] -> [Global Rules] -> [Per-App Rules] -> [Dynamic Turn Observation].
        let systemRange = turn1.fullText.range(of: "[System+Schema]")
        let globalRange = turn1.fullText.range(of: "[Global Rules]")
        let perAppRange = turn1.fullText.range(of: "[Per-App Rules]")
        let dynamicRange = turn1.fullText.range(of: "[Dynamic Turn Observation]")

        XCTAssertNotNil(systemRange)
        XCTAssertNotNil(globalRange)
        XCTAssertNotNil(perAppRange)
        XCTAssertNotNil(dynamicRange)

        if let s = systemRange?.lowerBound,
           let g = globalRange?.lowerBound,
           let p = perAppRange?.lowerBound,
           let d = dynamicRange?.lowerBound {
            XCTAssertLessThan(s, g)
            XCTAssertLessThan(g, p)
            XCTAssertLessThan(p, d)
        }

        XCTAssertTrue(turn1.globalRulesSection.contains("Default spreadsheet app is Numbers."))
        XCTAssertTrue(turn1.perAppRulesSection.contains("Place chart legends on the right."))
    }

    func testExternalReservedResponseTokensIs2048WhileAppleFMRemains320AndInputCeilingRemains3500() async {
        XCTAssertEqual(ContextBudgeter.externalReservedResponseTokens, 2_048)
        XCTAssertEqual(ContextBudgeter.externalInputTokenCeiling, 3_500)
        XCTAssertEqual(ContextBudgeter.appleFMReservedResponseTokens, 320)
        XCTAssertEqual(ContextBudgeter.appleFMInputTokenCeiling, 1_400)

        let budgeter = ContextBudgeter()
        let snapshot = makeBudgeterSnapshot(candidateCount: 40)

        let externalSchemaCaps = CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: true,
            structuredOutput: .jsonSchema,
            supportsStreaming: true,
            contextWindowTokens: 128_000,
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: true
        )
        let externalBudget = budgeter.effectiveInputTokenCeiling(
            capabilities: externalSchemaCaps,
            isAppleFM: false
        )
        XCTAssertEqual(externalBudget.inputCeiling, 3_500)
        XCTAssertEqual(externalBudget.maxResponseTokens, 2_048)

        let budgetedExternal = await budgeter.buildTurnPrompt(
            snapshot: snapshot,
            userUtterance: "設定をどこで変える？",
            activeCustomRules: [],
            stepHistorySummary: [],
            capabilities: externalSchemaCaps,
            isAppleFM: false,
            tokenCounter: { payload in
                280 + (payload.candidates.count * 20)
            }
        )
        XCTAssertEqual(budgetedExternal.maxResponseTokens, 2_048)
        XCTAssertLessThanOrEqual(budgetedExternal.estimatedInputTokens, 3_500)

        let smallExternalWindowCaps = CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: true,
            structuredOutput: .jsonSchema,
            supportsStreaming: true,
            contextWindowTokens: 4_096, // 4,096 - 2,048 reserved = 2,048 available input tokens (< 3,500)
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: true
        )
        let constrainedExternal = budgeter.effectiveInputTokenCeiling(
            capabilities: smallExternalWindowCaps,
            isAppleFM: false
        )
        XCTAssertEqual(constrainedExternal.inputCeiling, 2_048)
        XCTAssertEqual(constrainedExternal.maxResponseTokens, 2_048)

        let fmCaps = CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: true,
            structuredOutput: .generable,
            supportsStreaming: true,
            contextWindowTokens: 4_096,
            tokenCounter: .exactRuntime,
            allowsConcurrentTurns: false
        )
        let fmBudget = budgeter.effectiveInputTokenCeiling(
            capabilities: fmCaps,
            isAppleFM: true
        )
        XCTAssertEqual(fmBudget.inputCeiling, 1_400)
        XCTAssertEqual(fmBudget.maxResponseTokens, 320)
    }

    func testDefaultSystemContractEncodesGeneralAnnotateCardinalityAndImperativeActRules() {
        let contract = PromptRenderer.defaultSystemContract

        // General where/how -> annotate (not done), fresh re-annotation despite StepHistory,
        // mandatory per-annotation targetCandidateID over normalizedRect, single-target cardinality,
        // labeled control group, leading-# candidate IDs, imperative -> act.
        XCTAssertTrue(contract.contains("where or how to do something on visible UI"))
        XCTAssertTrue(contract.contains("choose `annotate` with at least one concrete annotation"))
        XCTAssertTrue(contract.contains("do not return `done` for such a question"))
        XCTAssertTrue(contract.contains("fresh, complete set of the requested annotations"))
        XCTAssertTrue(contract.contains("never return `done` claiming annotations are already displayed"))
        XCTAssertTrue(contract.contains("emit exactly one annotation on the single best matching candidate"))
        XCTAssertTrue(contract.contains("multiple annotations only when the user asks about multiple distinct"))
        XCTAssertTrue(contract.contains("For every annotation (including every item in a multi-annotation request)"))
        XCTAssertTrue(contract.contains("MUST set `targetCandidateID` to that exact candidate ID"))
        XCTAssertTrue(contract.contains("must not approximate the region with `normalizedRect` from the screenshot"))
        XCTAssertTrue(contract.contains("use `normalizedRect` only when no candidate matches"))
        XCTAssertTrue(contract.contains("labeled control group"))
        XCTAssertTrue(contract.contains("enclosing control group candidate"))
        XCTAssertTrue(contract.contains("rather than only its caption/text label"))
        XCTAssertTrue(contract.contains("imperative to change app UI state, choose `act`"))
        XCTAssertTrue(contract.contains("never reply with instructions only"))
        XCTAssertTrue(contract.contains("Execute at most one `act` step per requested action"))
        XCTAssertTrue(contract.contains("[current-turn act:... (verified)]"))
        XCTAssertTrue(
            contract.contains("never repeat the same click or emit another action just because the control or screen remains visible")
        )
        XCTAssertTrue(contract.contains("never retry an action already marked `(verified)`"))
        XCTAssertTrue(contract.contains("[current-turn act-retry:...]"))
        XCTAssertTrue(contract.contains("MUST emit `mode: \"act\"` once more on that same requested target"))
        XCTAssertTrue(contract.contains("MUST NOT return `done` or `clarify` on that retry step"))
        XCTAssertTrue(
            PromptRenderer.stepDecisionSchemaGuidance.contains(
                "REQUIRED whenever the latest `StepHistory` entry is `[current-turn act-retry:...]`"
            )
        )
        XCTAssertTrue(contract.contains("[prior-turn]"))
        XCTAssertTrue(contract.contains("Prefer discrete candidate IDs (`#eN` or `#oM`) over normalized ROI points whenever a matching candidate exists"))
        XCTAssertTrue(contract.contains("roiPoint"))
        XCTAssertTrue(contract.contains("visual centre"))
        XCTAssertTrue(contract.contains("leading `#`"))

        // Existing reply brevity, grounding/clarify, and safety precedence rules remain intact.
        XCTAssertTrue(contract.contains("at most two concise sentences"))
        XCTAssertTrue(contract.contains("when target grounding is ambiguous, choose `clarify`"))
        XCTAssertTrue(contract.contains("Built-in safety and schema rules take top precedence; active custom rules apply next; explicit user utterances override saved defaults."))

        // Contract must stay general and free of benchmark/fixture-specific wording.
        XCTAssertFalse(contract.contains("棒グラフ"))
        XCTAssertFalse(contract.contains("凡例"))
        XCTAssertFalse(contract.contains("グラフの種類"))
        XCTAssertFalse(contract.contains("ChartFixture"))
        XCTAssertFalse(contract.contains("見出しカード"))
        XCTAssertFalse(contract.contains("書式バッジ"))
        XCTAssertFalse(contract.contains("メタデータカード"))
        XCTAssertFalse(contract.contains("EditorFixture"))
        XCTAssertFalse(contract.contains("Export CSV"))
        XCTAssertFalse(contract.contains("Filter Results"))
        XCTAssertFalse(contract.contains("38d9f5"))
        XCTAssertFalse(contract.contains("CanvasFixture"))
    }
}

private func makeBudgeterSnapshot(candidateCount: Int) -> ObservationSnapshot {
    var list: [CandidateElement] = []
    list.reserveCapacity(candidateCount)
    for index in 1...candidateCount {
        list.append(
            CandidateElement(
                id: "#e\(index)",
                snapshotEpoch: 1,
                pid: 500,
                bundleID: "com.example.Fixture",
                windowID: 11,
                role: "AXButton",
                title: "Button \(index)",
                enabled: true,
                focused: index == 1,
                screenRectPt: CGRect(
                    x: CGFloat(30 + (index % 6) * 110),
                    y: CGFloat(60 + (index / 6) * 34),
                    width: 96,
                    height: 26
                )
            )
        )
    }
    return ObservationSnapshot(
        epoch: 1,
        capturedAtContinuousTicks: 1_000,
        frontmostPID: 500,
        frontmostBundleID: "com.example.Fixture",
        frontmostAppName: "Fixture",
        windowID: 11,
        windowTitle: "Main",
        isPartialSnapshot: false,
        candidates: list
    )
}
