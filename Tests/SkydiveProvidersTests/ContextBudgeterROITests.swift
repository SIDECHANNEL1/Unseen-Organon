import CoreGraphics
import Foundation
import SkydiveCore
@testable import SkydiveProviders
import XCTest

final class ContextBudgeterROITests: XCTestCase {
    func testIncludesROIImagePNGWithin1400TokenAppleFMCeilingAndEvictsPriorTurnImages() async {
        let budgeter = ContextBudgeter()
        let fmCapabilities = CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: true,
            structuredOutput: .generable,
            supportsStreaming: true,
            contextWindowTokens: 4_096,
            tokenCounter: .exactRuntime,
            allowsConcurrentTurns: false
        )

        let turn1PNG = makeSyntheticValidPNGHeaderData(
            width: 800,
            height: 600,
            payloadTag: "TURN_1_ROI_PNG_PAYLOAD"
        )
        let turn1Crop = CropTransform(
            cropID: "roi_current",
            originPt: CGPoint(x: 100, y: 80),
            sizePt: CGSize(width: 400, height: 300),
            imageSizePx: CGSize(width: 800, height: 600)
        )

        // Baseline without ROI image: 260 + 30 * N <= 1,400 -> 38 candidates fit.
        let snapshotWithoutImage = makeROIBudgetSnapshot(
            epoch: 1,
            candidateCount: 80,
            roiCrop: nil,
            roiImagePNG: nil
        )
        let syntheticCounter: @Sendable (PromptPayload) async -> Int = { payload in
            let imageCost = ContextBudgeter.estimateImageTokens(
                hasROIImage: payload.roiImagePNG != nil,
                roiImageDimsPx: payload.roiImageDimsPx
            )
            return 260 + (payload.candidates.count * 30) + imageCost
        }

        let baselineNoImage = await budgeter.buildTurnPrompt(
            snapshot: snapshotWithoutImage,
            userUtterance: "グラフの種類をどこで変える？",
            activeCustomRules: [],
            stepHistorySummary: [],
            capabilities: fmCapabilities,
            isAppleFM: true,
            tokenCounter: syntheticCounter
        )
        XCTAssertNil(baselineNoImage.payload.roiImagePNG)
        XCTAssertEqual(baselineNoImage.includedCandidateCount, 38)
        XCTAssertLessThanOrEqual(baselineNoImage.estimatedInputTokens, 1_400)

        // Turn 1 WITH 800x600 ROI image (+163 tokens): 260 + 163 + 30 * N <= 1,400 -> trims to 32 candidates.
        let turn1Snapshot = makeROIBudgetSnapshot(
            epoch: 1,
            candidateCount: 80,
            roiCrop: turn1Crop,
            roiImagePNG: turn1PNG
        )
        let turn1Budgeted = await budgeter.buildTurnPrompt(
            snapshot: turn1Snapshot,
            userUtterance: "グラフの種類をどこで変える？",
            activeCustomRules: [],
            stepHistorySummary: ["[act:axPerformPress] #e1"],
            capabilities: fmCapabilities,
            isAppleFM: true,
            tokenCounter: syntheticCounter
        )

        XCTAssertEqual(turn1Budgeted.maxResponseTokens, 320)
        XCTAssertLessThanOrEqual(turn1Budgeted.estimatedInputTokens, 1_400)
        XCTAssertEqual(turn1Budgeted.payload.roiImagePNG, turn1PNG)
        XCTAssertEqual(turn1Budgeted.payload.roiImageDimsPx, CGSize(width: 800, height: 600))
        XCTAssertEqual(turn1Budgeted.includedCandidateCount, 32)
        XCTAssertLessThan(turn1Budgeted.includedCandidateCount, baselineNoImage.includedCandidateCount)

        let turn1Rendered = PromptRenderer.render(payload: turn1Budgeted.payload)
        XCTAssertTrue(
            turn1Rendered.dynamicObservationSection.contains("ROIImage: attached (label=roi_current, sizePx=800x600)")
        )

        // Turn 2 (non-visual follow-up): prior ROI image MUST be evicted completely, including any data:image URI in history.
        let turn2Snapshot = makeROIBudgetSnapshot(
            epoch: 2,
            candidateCount: 20,
            roiCrop: nil,
            roiImagePNG: nil
        )
        let turn2History = [
            "[annotate] Highlighted chart type control data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAUA",
            "[act:cgMouseClick] #e2"
        ]
        let turn2Budgeted = await budgeter.buildTurnPrompt(
            snapshot: turn2Snapshot,
            userUtterance: "保存ボタンを押して",
            activeCustomRules: [],
            stepHistorySummary: turn2History,
            capabilities: fmCapabilities,
            isAppleFM: true,
            tokenCounter: syntheticCounter
        )

        XCTAssertNil(turn2Budgeted.payload.roiImagePNG)
        XCTAssertNil(turn2Budgeted.payload.roiImageDimsPx)
        XCTAssertLessThanOrEqual(turn2Budgeted.estimatedInputTokens, 1_400)
        for line in turn2Budgeted.payload.stepHistorySummary {
            XCTAssertFalse(line.contains("data:image/"))
            XCTAssertFalse(line.contains("iVBORw0KGgo"))
        }
        XCTAssertEqual(
            turn2Budgeted.payload.stepHistorySummary.first,
            "[annotate] Highlighted chart type control"
        )
        let turn2Rendered = PromptRenderer.render(payload: turn2Budgeted.payload)
        XCTAssertTrue(turn2Rendered.dynamicObservationSection.contains("ROIImage: none"))

        // Turn 3 (512x512 retry ROI image without explicit CropTransform -> parses IHDR dimensions & replaces old image).
        let turn3RetryPNG = makeSyntheticValidPNGHeaderData(
            width: 512,
            height: 512,
            payloadTag: "TURN_3_TIGHT_512_RETRY"
        )
        let turn3Snapshot = makeROIBudgetSnapshot(
            epoch: 3,
            candidateCount: 15,
            roiCrop: nil,
            roiImagePNG: turn3RetryPNG
        )
        let turn3Budgeted = await budgeter.buildTurnPrompt(
            snapshot: turn3Snapshot,
            userUtterance: "もう一度棒グラフを選択して",
            activeCustomRules: [],
            stepHistorySummary: turn2Budgeted.payload.stepHistorySummary,
            capabilities: fmCapabilities,
            isAppleFM: true,
            tokenCounter: syntheticCounter
        )

        XCTAssertEqual(turn3Budgeted.payload.roiImagePNG, turn3RetryPNG)
        XCTAssertNotEqual(turn3Budgeted.payload.roiImagePNG, turn1PNG)
        XCTAssertEqual(turn3Budgeted.payload.roiImageDimsPx, CGSize(width: 512, height: 512))
        XCTAssertLessThanOrEqual(turn3Budgeted.estimatedInputTokens, 1_400)
    }

    func testStripsROIImagePNGWhenBackendAcceptsStillImagesIsFalse() async {
        let budgeter = ContextBudgeter()
        let textOnlyCapabilities = CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: false,
            structuredOutput: .jsonSchema,
            supportsStreaming: true,
            contextWindowTokens: 8_192,
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: true
        )

        let pngBytes = makeSyntheticValidPNGHeaderData(
            width: 1_024,
            height: 640,
            payloadTag: "MUST_BE_STRIPPED_ON_TEXT_ONLY_BACKEND"
        )
        let crop = CropTransform(
            cropID: "roi_current",
            originPt: CGPoint(x: 40, y: 40),
            sizePt: CGSize(width: 512, height: 320),
            imageSizePx: CGSize(width: 1_024, height: 640)
        )
        let snapshot = makeROIBudgetSnapshot(
            epoch: 4,
            candidateCount: 12,
            roiCrop: crop,
            roiImagePNG: pngBytes
        )

        let budgeted = await budgeter.buildTurnPrompt(
            snapshot: snapshot,
            userUtterance: "Click Export CSV",
            activeCustomRules: [],
            stepHistorySummary: [],
            capabilities: textOnlyCapabilities,
            isAppleFM: false,
            tokenCounter: { payload in
                ContextBudgeter.estimateTokensHeuristically(for: payload)
            }
        )

        XCTAssertNil(budgeted.payload.roiImagePNG)
        XCTAssertNil(budgeted.payload.roiImageDimsPx)
        XCTAssertEqual(budgeted.includedCandidateCount, 12)
        XCTAssertLessThanOrEqual(budgeted.estimatedInputTokens, 3_500)

        let rendered = PromptRenderer.render(payload: budgeted.payload)
        XCTAssertTrue(rendered.dynamicObservationSection.contains("ROIImage: none"))
    }
}

private func makeSyntheticValidPNGHeaderData(
    width: UInt32,
    height: UInt32,
    payloadTag: String
) -> Data {
    var bytes: [UInt8] = [
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, // PNG signature
        0x00, 0x00, 0x00, 0x0D,                         // IHDR length (13)
        0x49, 0x48, 0x44, 0x52,                         // "IHDR"
        UInt8((width >> 24) & 0xFF),
        UInt8((width >> 16) & 0xFF),
        UInt8((width >> 8) & 0xFF),
        UInt8(width & 0xFF),
        UInt8((height >> 24) & 0xFF),
        UInt8((height >> 16) & 0xFF),
        UInt8((height >> 8) & 0xFF),
        UInt8(height & 0xFF),
        0x08, 0x06, 0x00, 0x00, 0x00                    // 8-bit RGBA
    ]
    bytes.append(contentsOf: payloadTag.utf8)
    return Data(bytes)
}

private func makeROIBudgetSnapshot(
    epoch: UInt64,
    candidateCount: Int,
    roiCrop: CropTransform?,
    roiImagePNG: Data?
) -> ObservationSnapshot {
    var list: [CandidateElement] = []
    if candidateCount > 0 {
        list.reserveCapacity(candidateCount)
        for index in 1...candidateCount {
            list.append(
                CandidateElement(
                    id: "#e\(index)",
                    snapshotEpoch: epoch,
                    pid: 600,
                    bundleID: "app.skydive.chart-fixture",
                    windowID: 21,
                    role: "AXButton",
                    title: "Control \(index)",
                    enabled: true,
                    focused: index == 1,
                    screenRectPt: CGRect(
                        x: CGFloat(24 + (index % 6) * 108),
                        y: CGFloat(64 + (index / 6) * 32),
                        width: 96,
                        height: 26
                    )
                )
            )
        }
    }
    return ObservationSnapshot(
        epoch: epoch,
        capturedAtContinuousTicks: epoch * 1_000,
        frontmostPID: 600,
        frontmostBundleID: "app.skydive.chart-fixture",
        frontmostAppName: "SkydiveChartFixture",
        windowID: 21,
        windowTitle: "売上グラフ",
        isPartialSnapshot: false,
        candidates: list,
        roiCrop: roiCrop,
        windowBoundsQuartzPt: CGRect(x: 80, y: 60, width: 640, height: 480),
        roiImagePNG: roiImagePNG
    )
}
