import CoreGraphics
import Foundation
import SkydiveCore
import SkydiveOrchestrator
import XCTest

final class TurnInspectorBufferTests: XCTestCase {
    private func makeEntry(
        index: Int,
        turnID: UUID = UUID(),
        rules: [String] = [],
        roiBytes: Data? = nil,
        dims: CGSize? = nil,
        promptTokens: Int = 120
    ) -> TurnInspectorEntry {
        TurnInspectorEntry(
            turnID: turnID,
            timestamp: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index)),
            backendBrainLabel: "Apple FM -> This Mac",
            systemContractText: "System Contract v1",
            activeCustomRules: rules,
            activeCustomRuleCount: rules.count,
            userTranscript: "Turn \(index)",
            candidateRowsSent: ["#e\(index) AXButton 'Step \(index)' [100,200 80x32]"],
            imageAttached: roiBytes != nil,
            roiImagePNG: roiBytes,
            imageDimsPx: dims,
            promptTokens: promptTokens
        )
    }

    func testFiveTurnCapacityEvictsOldestEntriesInFIFOOrder() {
        var buffer = TurnInspectorBuffer()
        XCTAssertEqual(buffer.capacity, 5)
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(buffer.count, 0)
        XCTAssertNil(buffer.latestEntry)

        let allEntries = (1...7).map { makeEntry(index: $0, promptTokens: $0 * 100) }
        for entry in allEntries {
            buffer.record(entry)
        }

        XCTAssertEqual(buffer.count, 5)
        XCTAssertFalse(buffer.isEmpty)
        XCTAssertNil(buffer.entry(for: allEntries[0].turnID))
        XCTAssertNil(buffer.entry(for: allEntries[1].turnID))
        XCTAssertEqual(
            buffer.entries.map(\.userTranscript),
            ["Turn 3", "Turn 4", "Turn 5", "Turn 6", "Turn 7"]
        )
        XCTAssertEqual(buffer.latestEntry, allEntries[6])
    }

    func testUpdatingExistingTurnIDInPlaceDoesNotEvictOlderEntries() {
        var buffer = TurnInspectorBuffer()
        let entries = (1...5).map { makeEntry(index: $0, promptTokens: 100) }
        for entry in entries {
            buffer.record(entry)
        }

        buffer.updatePromptTokens(384, for: entries[2].turnID)
        XCTAssertEqual(buffer.count, 5)
        XCTAssertEqual(buffer.entry(for: entries[0].turnID)?.userTranscript, "Turn 1")
        XCTAssertEqual(buffer.entry(for: entries[2].turnID)?.promptTokens, 384)

        var updatedFifth = entries[4]
        updatedFifth.promptTokens = 512
        buffer.record(updatedFifth)
        XCTAssertEqual(buffer.count, 5)
        XCTAssertEqual(buffer.entries.first?.turnID, entries[0].turnID)
        XCTAssertEqual(buffer.latestEntry?.promptTokens, 512)
    }

    func testPreservesCustomRulesROIImageAndClearsVolatileMemory() {
        var buffer = TurnInspectorBuffer()
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let entry = makeEntry(
            index: 1,
            rules: ["Default notes app is Notes", "Legend on right"],
            roiBytes: pngHeader,
            dims: CGSize(width: 640, height: 480),
            promptTokens: 640
        )
        buffer.record(entry)

        XCTAssertEqual(buffer.count, 1)
        XCTAssertEqual(buffer.latestEntry?.activeCustomRules, ["Default notes app is Notes", "Legend on right"])
        XCTAssertEqual(buffer.latestEntry?.activeCustomRuleCount, 2)
        XCTAssertEqual(buffer.latestEntry?.imageAttached, true)
        XCTAssertEqual(buffer.latestEntry?.roiImagePNG, pngHeader)
        XCTAssertEqual(buffer.latestEntry?.imageDimsPx, CGSize(width: 640, height: 480))

        buffer.clear()
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(buffer.count, 0)
        XCTAssertNil(buffer.latestEntry)
        XCTAssertTrue(buffer.entries.isEmpty)
    }

    func testFormatCandidateRowIncludesIdentifierRoleTitleStateAndRoundedQuartzRect() {
        let candidate = CandidateElement(
            id: "#e14",
            snapshotEpoch: 3,
            pid: 4242,
            bundleID: "com.example.grid",
            windowID: 17,
            role: "AXButton",
            subrole: "AXCloseButton",
            title: "Step 1",
            valuePreview: "active",
            enabled: false,
            focused: true,
            screenRectPt: CGRect(x: 159.6, y: 220.2, width: 80.4, height: 31.8)
        )

        let formatted = TurnInspectorBuffer.formatCandidateRow(candidate)
        XCTAssertEqual(
            formatted,
            "#e14 AXButton (AXCloseButton) 'Step 1' value='active' disabled focused [160,220 80x32]"
        )
    }

    func testScrubInactiveCustomRulesImmediatelyPrunesDisabledEditedAndDeletedRulesAcrossBufferedTurns() {
        var buffer = TurnInspectorBuffer()
        let globalRule = "[Global] Default note app is SkydiveNoteFixtureA"
        let chartRule = "[Per-App: app.skydive.chart-fixture] Place chart legends on the top unless specified"
        let editorRule = "[Per-App: app.skydive.editor-fixture] Keep paragraphs concise"

        buffer.record(makeEntry(index: 1, rules: [globalRule, chartRule]))
        buffer.record(makeEntry(index: 2, rules: [globalRule, editorRule]))
        buffer.record(makeEntry(index: 3, rules: [chartRule]))

        // Disabling `chartRule` immediately scrubs it from Turns 1 and 3 while keeping active rules intact.
        buffer.scrubInactiveCustomRules(retainingActiveFormattedRules: [globalRule, editorRule])
        XCTAssertEqual(buffer.entries[0].activeCustomRules, [globalRule])
        XCTAssertEqual(buffer.entries[0].activeCustomRuleCount, 1)
        XCTAssertEqual(buffer.entries[1].activeCustomRules, [globalRule, editorRule])
        XCTAssertEqual(buffer.entries[1].activeCustomRuleCount, 2)
        XCTAssertEqual(buffer.entries[2].activeCustomRules, [])
        XCTAssertEqual(buffer.entries[2].activeCustomRuleCount, 0)

        // Editing `globalRule` text replaces its active formatted string, scrubbing the old version immediately.
        let editedGlobalRule = "[Global] Default note app is SkydiveNoteFixtureB"
        buffer.scrubInactiveCustomRules(retainingActiveFormattedRules: [editedGlobalRule])
        XCTAssertTrue(buffer.entries.allSatisfy { $0.activeCustomRules.isEmpty && $0.activeCustomRuleCount == 0 })
    }
}
