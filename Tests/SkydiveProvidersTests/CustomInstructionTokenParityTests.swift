import CoreGraphics
import Foundation
import SkydiveCore
import SkydiveProviders
import XCTest

final class CustomInstructionTokenParityTests: XCTestCase {
    func testCoreCustomInstructionTokenEstimatorMatchesContextBudgeterEstimateTextTokensBitForBit() {
        let corpus: [String] = [
            "",
            " ",
            "\n\t  ",
            "[Global] Default note app is SkydiveNoteFixtureA",
            "[Per-App: app.skydive.chart-fixture] Place chart legends on the top unless specified",
            "グラフの凡例は常に上部に配置すること。",
            "今回はレジェンドを右にして (explicit user override) — 100% local!",
            "한국어 테스트 mixed with 日本語 and ASCII 12345",
            "Café naïve résumé — non-ASCII Latin-1 & punctuation",
            String(repeating: "a", count: 1),
            String(repeating: "a", count: 680),
            String(repeating: "Prefer concise ISO-8601 chart labels; ", count: 16),
            String(repeating: "Prefer concise ISO-8601 chart labels; ", count: 22),
            String(repeating: "あ", count: 210)
        ]

        for sample in corpus {
            XCTAssertEqual(
                CustomInstructionTokenEstimator.estimateTextTokens(sample),
                ContextBudgeter.estimateTextTokens(sample),
                "Token estimator mismatch on sample of length \(sample.count)"
            )
        }

        // Verify exact pinned T9d overflow token arithmetic from M3_PLAN.md §5.3.4 & AUDIT_M3_PLAN.md:
        let pinnedASCIIOverflowBody = String(repeating: "Prefer concise ISO-8601 chart labels; ", count: 22)
        XCTAssertEqual(pinnedASCIIOverflowBody.count, 836)
        let asciiOverflowRule = CustomInstructionRule(
            scope: .allApps,
            instructionText: pinnedASCIIOverflowBody,
            isEnabled: true
        )
        XCTAssertEqual(asciiOverflowRule.formattedPromptRuleLine.utf8.count, 844)
        XCTAssertEqual(CustomInstructionTokenEstimator.estimateRuleCostTokens(asciiOverflowRule), 228)
        XCTAssertEqual(
            ContextBudgeter.estimateTextTokens(asciiOverflowRule.formattedPromptRuleLine) + 2,
            228
        )

        let pinnedCJKOverflowBody = String(repeating: "あ", count: 210)
        XCTAssertEqual(pinnedCJKOverflowBody.count, 210)
        XCTAssertEqual(pinnedCJKOverflowBody.utf8.count, 630)
        let cjkOverflowRule = CustomInstructionRule(
            scope: .allApps,
            instructionText: pinnedCJKOverflowBody,
            isEnabled: true
        )
        XCTAssertEqual(cjkOverflowRule.formattedPromptRuleLine.utf8.count, 639)
        XCTAssertEqual(CustomInstructionTokenEstimator.estimateRuleCostTokens(cjkOverflowRule), 246)
        XCTAssertEqual(
            ContextBudgeter.estimateTextTokens(cjkOverflowRule.formattedPromptRuleLine) + 2,
            246
        )
    }

    func testPromptRendererPreservesFullValid200TokenASCIICustomRulesWithout400CharTruncation() async {
        XCTAssertEqual(PromptRenderer.maxCustomRuleLineCharacters, 1_024)

        // Construct a valid > 400-character (683-character raw / 692-character formatted) ASCII rule that fits <= 200 tokens.
        let longValidGlobalBody = String(repeating: "Prefer ISO-8601 dates and concise chart axis titles; ", count: 12)
            + "keep legend top-aligned unless user overrides."
        XCTAssertGreaterThan(longValidGlobalBody.count, 650)

        let globalRule = CustomInstructionRule(
            scope: .allApps,
            instructionText: longValidGlobalBody,
            isEnabled: true
        )
        let globalCost = CustomInstructionTokenEstimator.estimateRuleCostTokens(globalRule)
        XCTAssertLessThanOrEqual(globalCost, CustomInstructionRule.hardTokenBudgetCap)
        XCTAssertGreaterThan(globalRule.formattedPromptRuleLine.count, 650)

        // Also verify a valid > 400-character Per-App rule in isolation (<= 200 tokens).
        let longValidPerAppBody = String(repeating: "Use compact monospace data labels on every bar series; ", count: 11)
            + "avoid extra gridlines."
        let perAppRule = CustomInstructionRule(
            scope: .perApp(bundleIdentifier: "app.skydive.chart-fixture"),
            instructionText: longValidPerAppBody,
            isEnabled: true
        )
        let perAppCost = CustomInstructionTokenEstimator.estimateRuleCostTokens(perAppRule)
        XCTAssertLessThanOrEqual(perAppCost, CustomInstructionRule.hardTokenBudgetCap)
        XCTAssertGreaterThan(perAppRule.formattedPromptRuleLine.count, 600)

        // 1. Partitioning & rendering preserve every character without 400-char `"…"` truncation.
        let partitionedGlobal = PromptRenderer.partitionCustomRules([globalRule.formattedPromptRuleLine])
        XCTAssertEqual(partitionedGlobal.globalRules, [globalRule.formattedPromptRuleLine])
        XCTAssertFalse(partitionedGlobal.globalRules[0].contains("…"))

        let partitionedPerApp = PromptRenderer.partitionCustomRules([perAppRule.formattedPromptRuleLine])
        XCTAssertEqual(partitionedPerApp.perAppRules, [perAppRule.formattedPromptRuleLine])
        XCTAssertFalse(partitionedPerApp.perAppRules[0].contains("…"))

        let budgeter = ContextBudgeter()
        let snapshot = ObservationSnapshot(
            epoch: 1,
            capturedAtContinuousTicks: 100,
            frontmostPID: 4000,
            frontmostBundleID: "app.skydive.chart-fixture"
        )
        let capabilities = CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: true,
            structuredOutput: .jsonSchema,
            supportsStreaming: true,
            contextWindowTokens: 32_768,
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: true
        )

        let budgetedGlobal = await budgeter.buildTurnPrompt(
            snapshot: snapshot,
            userUtterance: "Update chart",
            activeCustomRules: [globalRule.formattedPromptRuleLine],
            stepHistorySummary: [],
            capabilities: capabilities,
            isAppleFM: false,
            tokenCounter: { payload in
                ContextBudgeter.estimateTokensHeuristically(for: payload)
            }
        )
        XCTAssertEqual(budgetedGlobal.payload.activeCustomRules, [globalRule.formattedPromptRuleLine])

        let renderedGlobal = PromptRenderer.render(payload: budgetedGlobal.payload)
        XCTAssertTrue(renderedGlobal.globalRulesSection.contains("1. \(globalRule.formattedPromptRuleLine)"))
        XCTAssertFalse(renderedGlobal.globalRulesSection.contains("…"))

        let renderedPerApp = PromptRenderer.render(
            payload: PromptPayload(
                systemContract: PromptRenderer.defaultSystemContract,
                activeCustomRules: [perAppRule.formattedPromptRuleLine],
                stepHistorySummary: [],
                userUtterance: "Update chart",
                candidates: []
            )
        )
        XCTAssertTrue(renderedPerApp.perAppRulesSection.contains("1. \(perAppRule.formattedPromptRuleLine)"))
        XCTAssertFalse(renderedPerApp.perAppRulesSection.contains("…"))
    }
}
