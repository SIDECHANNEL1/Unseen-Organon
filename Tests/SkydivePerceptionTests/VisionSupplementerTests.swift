import CoreGraphics
import CoreText
import Foundation
import SkydiveCore
import SkydivePerception
import XCTest
import os

// MARK: - Deterministic Test Doubles for VisionSupplementer

private final class RecordingTextRecognizer: TextRecognizing, Sendable {
    struct CallRecord: Sendable, Equatable {
        let widthPx: Int
        let heightPx: Int
    }

    struct State: Sendable {
        var calls: [CallRecord] = []
        var scriptedBoxes: [RecognizedTextBox]
        var nextError: (any Error)?
    }

    private let state: OSAllocatedUnfairLock<State>

    init(
        boxes: [RecognizedTextBox] = [],
        error: (any Error)? = nil
    ) {
        self.state = OSAllocatedUnfairLock(
            initialState: State(scriptedBoxes: boxes, nextError: error)
        )
    }

    func calls() -> [CallRecord] {
        state.withLock { $0.calls }
    }

    func setNextError(_ error: (any Error)?) {
        state.withLock { $0.nextError = error }
    }

    func setBoxes(_ boxes: [RecognizedTextBox]) {
        state.withLock { $0.scriptedBoxes = boxes }
    }

    func recognizeText(in cgImage: CGImage) async throws -> [RecognizedTextBox] {
        let (boxes, maybeError) = state.withLock { mutable -> ([RecognizedTextBox], (any Error)?) in
            mutable.calls.append(CallRecord(widthPx: cgImage.width, heightPx: cgImage.height))
            return (mutable.scriptedBoxes, mutable.nextError)
        }
        if let err = maybeError {
            throw err
        }
        return boxes
    }
}

/// Gate-controlled async recognizer measuring exact concurrent in-flight execution and cancellation.
private actor GateControlledRecognizer: TextRecognizing {
    private(set) var currentInFlight: Int = 0
    private(set) var maxObservedInFlight: Int = 0
    private(set) var startedImageWidths: [Int] = []
    private(set) var cancelledImageWidths: [Int] = []

    private var firstCallEnteredContinuation: CheckedContinuation<Void, Never>?
    private var hasSignaledFirstEntry = false
    private var releaseGate: CheckedContinuation<Void, Never>?

    func waitForFirstCallToEnter() async {
        if hasSignaledFirstEntry {
            return
        }
        await withCheckedContinuation { cont in
            firstCallEnteredContinuation = cont
        }
    }

    func releaseBlockedCallIfAny() {
        let cont = releaseGate
        releaseGate = nil
        cont?.resume()
    }

    func recognizeText(in cgImage: CGImage) async throws -> [RecognizedTextBox] {
        let width = cgImage.width
        currentInFlight += 1
        if currentInFlight > maxObservedInFlight {
            maxObservedInFlight = currentInFlight
        }
        startedImageWidths.append(width)

        defer {
            currentInFlight -= 1
        }

        // First call (width == 601) suspends until cancelled by a newer epoch.
        if width == 601 {
            hasSignaledFirstEntry = true
            let entryWaiter = firstCallEnteredContinuation
            firstCallEnteredContinuation = nil
            entryWaiter?.resume()

            await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled {
                        cont.resume()
                    } else {
                        self.releaseGate = cont
                    }
                }
            } onCancel: {
                Task {
                    await self.releaseBlockedCallIfAny()
                }
            }
        }

        if Task.isCancelled {
            cancelledImageWidths.append(width)
            throw CancellationError()
        }

        return [
            RecognizedTextBox(
                text: "EpochForWidth-\(width)",
                confidence: 0.99,
                visionBottomLeftNormalizedRect: CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.1)
            )
        ]
    }
}

// MARK: - VisionSupplementerTests

final class VisionSupplementerTests: XCTestCase {
    func testThreeWayTriggerPolicySparseAXPartialSnapshotMissingTermAndExplicitInspection() async throws {
        let richControls = Self.makeActionableButtons(
            titles: [
                "グラフの種類",
                "折れ線",
                "棒グラフ",
                "円グラフ",
                "凡例の配置",
                "上",
                "下",
                "右"
            ]
        )
        let richSnapshot = ObservationSnapshot(
            epoch: 1,
            capturedAtContinuousTicks: 100,
            frontmostPID: 400,
            windowID: 10,
            isPartialSnapshot: false,
            candidates: richControls,
            windowBoundsQuartzPt: CGRect(x: 0, y: 0, width: 800, height: 600)
        )

        // 0. >= 8 actionable AX elements + non-partial + all terms matched + no force inspection -> empty triggers.
        let noTriggers = VisionSupplementer.evaluateTriggers(
            axSnapshot: richSnapshot,
            userUtterance: "棒グラフにして凡例を下へ",
            forceRegionInspection: false
        )
        XCTAssertTrue(noTriggers.isEmpty)

        // Verify supplement() skips recognizer completely when no trigger fires.
        let spy = RecordingTextRecognizer(boxes: [
            RecognizedTextBox(
                text: "Unused",
                confidence: 1.0,
                visionBottomLeftNormalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.1)
            )
        ])
        let supplementer = VisionSupplementer(recognizer: spy)
        let dummyImg = try Self.makeSolidCGImage(widthPx: 400, heightPx: 300)
        let crop = CropTransform(
            cropID: "win",
            originPt: .zero,
            sizePt: CGSize(width: 800, height: 600),
            imageSizePx: CGSize(width: 400, height: 300)
        )
        let skipped = await supplementer.supplement(
            axSnapshot: richSnapshot,
            windowOrROICGImage: dummyImg,
            cropTransform: crop,
            lumaGridHash64x36: 0x1111,
            userUtterance: "棒グラフにして凡例を下へ",
            forceRegionInspection: false
        )
        XCTAssertTrue(skipped.triggerReasons.isEmpty)
        XCTAssertEqual(spy.calls().count, 0)
        XCTAssertEqual(skipped.mergedCandidates, richControls)

        // (a1) < 8 actionable controls (even when padded with non-actionable AXStaticText labels) -> .sparseOrPartialAX.
        var sparsePlusStatic = Array(richControls.prefix(5))
        for idx in 1...6 {
            sparsePlusStatic.append(
                CandidateElement(
                    id: "#e\(5 + idx)",
                    snapshotEpoch: 1,
                    pid: 400,
                    windowID: 10,
                    role: "AXStaticText",
                    title: "Paragraph \(idx)",
                    screenRectPt: CGRect(x: 20, y: CGFloat(300 + idx * 20), width: 200, height: 18)
                )
            )
        }
        let sparseSnapshot = ObservationSnapshot(
            epoch: 2,
            capturedAtContinuousTicks: 200,
            frontmostPID: 400,
            windowID: 10,
            isPartialSnapshot: false,
            candidates: sparsePlusStatic
        )
        XCTAssertEqual(VisionSupplementer.actionableAXCandidateCount(in: sparseSnapshot), 5)
        XCTAssertTrue(
            VisionSupplementer.evaluateTriggers(
                axSnapshot: sparseSnapshot,
                userUtterance: "棒グラフ",
                forceRegionInspection: false
            ).contains(.sparseOrPartialAX)
        )

        // (a2) >= 8 actionable controls, but `isPartialSnapshot == true` -> .sparseOrPartialAX.
        var partialSnapshot = richSnapshot
        partialSnapshot.isPartialSnapshot = true
        XCTAssertEqual(
            VisionSupplementer.evaluateTriggers(
                axSnapshot: partialSnapshot,
                userUtterance: "棒グラフ",
                forceRegionInspection: false
            ),
            [.sparseOrPartialAX]
        )

        // (b) >= 8 actionable controls, but user references terms absent from all AX labels -> .utteranceTermAbsentFromAX.
        let missingJATriggers = VisionSupplementer.evaluateTriggers(
            axSnapshot: richSnapshot,
            userUtterance: "売上高 Export CSV をクリックして",
            forceRegionInspection: false
        )
        XCTAssertEqual(missingJATriggers, [.utteranceTermAbsentFromAX])

        // (c) Explicit region/retry inspection -> .explicitRegionInspection.
        let explicitTriggers = VisionSupplementer.evaluateTriggers(
            axSnapshot: richSnapshot,
            userUtterance: "棒グラフ",
            forceRegionInspection: true
        )
        XCTAssertEqual(explicitTriggers, [.explicitRegionInspection])
    }

    func testBilingualUIAliasesTypedValuePayloadExclusionAndCustomCanvasMissingTermPreservation() {
        // 1. Bilingual EN/JA alias matching on >= 8 actionable English chart controls.
        let englishChartSnapshot = ObservationSnapshot(
            epoch: 1,
            capturedAtContinuousTicks: 100,
            frontmostPID: 400,
            windowID: 10,
            isPartialSnapshot: false,
            candidates: Self.makeActionableButtons(
                titles: [
                    "Chart Type",
                    "Line",
                    "Bar",
                    "Area",
                    "Legend",
                    "Top",
                    "Bottom",
                    "Right",
                    "Left"
                ]
            ),
            windowBoundsQuartzPt: CGRect(x: 0, y: 0, width: 800, height: 600)
        )

        XCTAssertEqual(VisionSupplementer.extractUtteranceContentTerms(from: "やっぱり右"), ["右"])
        XCTAssertTrue(
            VisionSupplementer.evaluateTriggers(
                axSnapshot: englishChartSnapshot,
                userUtterance: "やっぱり右",
                forceRegionInspection: false
            ).isEmpty
        )

        XCTAssertEqual(
            VisionSupplementer.extractUtteranceContentTerms(from: "今回はレジェンドを右にして"),
            ["レジェンド", "右"]
        )
        XCTAssertTrue(
            VisionSupplementer.evaluateTriggers(
                axSnapshot: englishChartSnapshot,
                userUtterance: "今回はレジェンドを右にして",
                forceRegionInspection: false
            ).isEmpty
        )

        for chartUtterance in [
            "やはり棒グラフにして凡例を上へ",
            "折れ線グラフで判例を左にして",
            "面グラフにして凡例を下へ"
        ] {
            XCTAssertTrue(
                VisionSupplementer.evaluateTriggers(
                    axSnapshot: englishChartSnapshot,
                    userUtterance: chartUtterance,
                    forceRegionInspection: false
                ).isEmpty,
                "Expected bilingual alias match without OCR trigger for '\(chartUtterance)'"
            )
        }

        // 2. Typed-value replacement payload exclusion on >= 8 actionable Note controls (JA & EN).
        let japaneseNoteSnapshot = ObservationSnapshot(
            epoch: 2,
            capturedAtContinuousTicks: 200,
            frontmostPID: 401,
            windowID: 11,
            isPartialSnapshot: false,
            candidates: Self.makeActionableButtons(
                titles: [
                    "買い物リスト",
                    "テストメモ",
                    "新規作成",
                    "削除",
                    "保存",
                    "タイトル",
                    "本文",
                    "検索"
                ]
            ),
            windowBoundsQuartzPt: CGRect(x: 0, y: 0, width: 800, height: 600)
        )

        let unquotedNegatedEdit = "テストメモを開いて、あ、やっぱり削除しないでタイトルだけ完了に変えて"
        let unquotedTerms = VisionSupplementer.extractUtteranceContentTerms(from: unquotedNegatedEdit)
        XCTAssertTrue(unquotedTerms.contains("テストメモ"))
        XCTAssertTrue(unquotedTerms.contains("削除"))
        XCTAssertTrue(unquotedTerms.contains("タイトル"))
        XCTAssertFalse(unquotedTerms.contains("完了"), "Typed replacement value '完了' must not be treated as an existing UI label")
        XCTAssertTrue(
            VisionSupplementer.evaluateTriggers(
                axSnapshot: japaneseNoteSnapshot,
                userUtterance: unquotedNegatedEdit,
                forceRegionInspection: false
            ).isEmpty
        )

        let quotedTitleEdit = "メモアプリでタイトルを『定例メモ』に変えて"
        let quotedTerms = VisionSupplementer.extractUtteranceContentTerms(from: quotedTitleEdit)
        XCTAssertTrue(quotedTerms.contains("タイトル"))
        XCTAssertFalse(quotedTerms.contains("定例メモ"), "Quoted replacement payload '定例メモ' must not trigger missing-term OCR")
        XCTAssertTrue(
            VisionSupplementer.evaluateTriggers(
                axSnapshot: japaneseNoteSnapshot,
                userUtterance: quotedTitleEdit,
                forceRegionInspection: false
            ).isEmpty
        )

        let englishNoteSnapshot = ObservationSnapshot(
            epoch: 3,
            capturedAtContinuousTicks: 300,
            frontmostPID: 402,
            windowID: 12,
            isPartialSnapshot: false,
            candidates: Self.makeActionableButtons(
                titles: [
                    "Shopping List",
                    "Notes",
                    "New",
                    "Delete",
                    "Save",
                    "Title",
                    "Body",
                    "Search"
                ]
            ),
            windowBoundsQuartzPt: CGRect(x: 0, y: 0, width: 800, height: 600)
        )
        XCTAssertTrue(
            VisionSupplementer.evaluateTriggers(
                axSnapshot: englishNoteSnapshot,
                userUtterance: quotedTitleEdit,
                forceRegionInspection: false
            ).isEmpty
        )
        XCTAssertTrue(
            VisionSupplementer.evaluateTriggers(
                axSnapshot: japaneseNoteSnapshot,
                userUtterance: "タイトルに「完了」と入力して保存",
                forceRegionInspection: false
            ).isEmpty
        )

        // 3. Missing custom-canvas terms ("売上高 Export CSV をクリックして" and T7 canvas labels) still trigger [.utteranceTermAbsentFromAX].
        XCTAssertEqual(
            VisionSupplementer.evaluateTriggers(
                axSnapshot: englishChartSnapshot,
                userUtterance: "売上高 Export CSV をクリックして",
                forceRegionInspection: false
            ),
            [.utteranceTermAbsentFromAX]
        )
        XCTAssertEqual(
            VisionSupplementer.evaluateTriggers(
                axSnapshot: japaneseNoteSnapshot,
                userUtterance: "売上高 Export CSV をクリックして",
                forceRegionInspection: false
            ),
            [.utteranceTermAbsentFromAX]
        )
        for t7Prompt in [
            "キャンバス上の「ファイル Export CSV」をクリックしてください。",
            "Click the control labeled \"検索 Filter Results\".",
            "「保存して閉じる Save」をクリックしてください。",
            "「売上高 2026 Q4 Revenue」をクリックしてください。"
        ] {
            XCTAssertEqual(
                VisionSupplementer.evaluateTriggers(
                    axSnapshot: englishChartSnapshot,
                    userUtterance: t7Prompt,
                    forceRegionInspection: false
                ),
                [.utteranceTermAbsentFromAX],
                "Expected T7 custom-canvas prompt '\(t7Prompt)' to preserve [.utteranceTermAbsentFromAX]"
            )
        }
    }

    func testDownscalesInputsOver1024PxLongestEdgeBeforeRecognition() async throws {
        // 1. Sub-cap 1x canvas (520x276 px) stays untouched.
        let small520 = try Self.makeSolidCGImage(widthPx: 520, heightPx: 276)
        let untouched = VisionSupplementer.downscaleForOCRIfNeeded(small520)
        XCTAssertEqual(untouched.width, 520)
        XCTAssertEqual(untouched.height, 276)
        XCTAssertTrue(untouched === small520)

        // 2. Exact T7-M8b 2x sizes (1040x552 -> 1024x544, 1040x624 -> 1024x614 per M2_PLAN.md §3.4).
        let canvas12pt2x = try Self.makeSolidCGImage(widthPx: 1_040, heightPx: 552)
        let capped12pt2x = VisionSupplementer.downscaleForOCRIfNeeded(canvas12pt2x)
        XCTAssertEqual(capped12pt2x.width, 1_024)
        XCTAssertEqual(capped12pt2x.height, 544)

        let canvas16pt2x = try Self.makeSolidCGImage(widthPx: 1_040, heightPx: 624)
        let capped16pt2x = VisionSupplementer.downscaleForOCRIfNeeded(canvas16pt2x)
        XCTAssertEqual(capped16pt2x.width, 1_024)
        XCTAssertEqual(capped16pt2x.height, 614)

        // 3. Full-display 2x Retina input (3024x1964 px) downscales to <= 1,024 px before calling recognizer,
        //    while CropTransform maps normalized Vision boxes back to full-display Quartz points.
        let fullRetina = try Self.makeSolidCGImage(widthPx: 3_024, heightPx: 1_964)
        let spy = RecordingTextRecognizer(boxes: [
            RecognizedTextBox(
                text: "Export CSV",
                confidence: 0.98,
                visionBottomLeftNormalizedRect: CGRect(x: 0.25, y: 0.20, width: 0.50, height: 0.10)
            )
        ])
        let supplementer = VisionSupplementer(recognizer: spy)
        let emptyAX = ObservationSnapshot(
            epoch: 1,
            capturedAtContinuousTicks: 500,
            frontmostPID: 500,
            windowID: 77,
            windowBoundsQuartzPt: CGRect(x: 100, y: 50, width: 1_512, height: 982)
        )
        let fullCrop = CropTransform(
            cropID: "ocr_frame",
            originPt: CGPoint(x: 100, y: 50),
            sizePt: CGSize(width: 1_512, height: 982),
            imageSizePx: CGSize(width: 3_024, height: 1_964)
        )

        let result = await supplementer.supplement(
            axSnapshot: emptyAX,
            windowOrROICGImage: fullRetina,
            cropTransform: fullCrop,
            lumaGridHash64x36: 0xABCD,
            userUtterance: "Export CSV"
        )

        XCTAssertEqual(spy.calls(), [RecordingTextRecognizer.CallRecord(widthPx: 1_024, heightPx: 665)])
        XCTAssertEqual(result.standaloneOCRCount, 1)
        let emitted = try XCTUnwrap(result.mergedCandidates.first)
        XCTAssertEqual(emitted.id, "#o1")
        // Vision bottom-left y=0.20, h=0.10 -> top-left y=0.70 -> 50 + 0.70 * 982 = 737.4
        XCTAssertEqual(emitted.screenRectPt.origin.x, 100.0 + 0.25 * 1_512.0, accuracy: 1e-6)
        XCTAssertEqual(emitted.screenRectPt.origin.y, 50.0 + 0.70 * 982.0, accuracy: 1e-6)
    }

    func testSingleInFlightLatestWinsCancelsSupersededEpochOCR() async throws {
        let gatedRecognizer = GateControlledRecognizer()
        let supplementer = VisionSupplementer(recognizer: gatedRecognizer)

        let imgEpoch1 = try Self.makeSolidCGImage(widthPx: 601, heightPx: 400)
        let imgEpoch2 = try Self.makeSolidCGImage(widthPx: 602, heightPx: 400)
        let imgEpoch3 = try Self.makeSolidCGImage(widthPx: 603, heightPx: 400)

        let makeSnap: @Sendable (UInt64) -> ObservationSnapshot = { epoch in
            ObservationSnapshot(
                epoch: epoch,
                capturedAtContinuousTicks: epoch * 1_000,
                frontmostPID: 777,
                windowID: 88,
                windowBoundsQuartzPt: CGRect(x: 0, y: 0, width: 600, height: 400)
            )
        }
        let makeCrop: @Sendable (Int) -> CropTransform = { width in
            CropTransform(
                cropID: "ocr",
                originPt: .zero,
                sizePt: CGSize(width: 600, height: 400),
                imageSizePx: CGSize(width: width, height: 400)
            )
        }

        let task1 = Task {
            await supplementer.supplement(
                axSnapshot: makeSnap(1),
                windowOrROICGImage: imgEpoch1,
                cropTransform: makeCrop(601),
                lumaGridHash64x36: 0x1001,
                userUtterance: "Epoch 1"
            )
        }

        // Wait until epoch 1 is actively inside `recognizeText`.
        await gatedRecognizer.waitForFirstCallToEnter()

        // Fire epoch 2 and epoch 3 back-to-back so epoch 1 is cancelled and latest epoch 3 wins.
        let task2 = Task {
            await supplementer.supplement(
                axSnapshot: makeSnap(2),
                windowOrROICGImage: imgEpoch2,
                cropTransform: makeCrop(602),
                lumaGridHash64x36: 0x1002,
                userUtterance: "Epoch 2"
            )
        }
        await Task.yield()
        let task3 = Task {
            await supplementer.supplement(
                axSnapshot: makeSnap(3),
                windowOrROICGImage: imgEpoch3,
                cropTransform: makeCrop(603),
                lumaGridHash64x36: 0x1003,
                userUtterance: "Epoch 3"
            )
        }

        let res1 = await task1.value
        let res2 = await task2.value
        let res3 = await task3.value

        let maxInFlight = await gatedRecognizer.maxObservedInFlight
        let cancelledWidths = await gatedRecognizer.cancelledImageWidths
        XCTAssertEqual(maxInFlight, 1, "At most 1 OCR recognition task may execute concurrently")
        XCTAssertTrue(cancelledWidths.contains(601), "Superseded epoch 1 task must be cancelled")

        // Superseded epoch 1 produces 0 fabricated OCR candidates and 0 false error banners.
        XCTAssertEqual(res1.standaloneOCRCount, 0)
        XCTAssertNil(res1.recognitionErrorDescription)
        XCTAssertNil(res2.recognitionErrorDescription)

        // Latest epoch 3 wins cleanly with #o1 stamped at epoch 3.
        XCTAssertEqual(res3.standaloneOCRCount, 1)
        XCTAssertNil(res3.recognitionErrorDescription)
        XCTAssertEqual(res3.mergedCandidates.first?.id, "#o1")
        XCTAssertEqual(res3.mergedCandidates.first?.snapshotEpoch, 3)
        XCTAssertEqual(res3.mergedCandidates.first?.title, "EpochForWidth-603")

        // Any late-arriving stale epoch (< 3) is dropped without calling recognizer.
        let startedBeforeStale = await gatedRecognizer.startedImageWidths.count
        let staleRes = await supplementer.supplement(
            axSnapshot: makeSnap(2),
            windowOrROICGImage: imgEpoch2,
            cropTransform: makeCrop(602),
            lumaGridHash64x36: 0x9999,
            userUtterance: "Late stale epoch"
        )
        let startedAfterStale = await gatedRecognizer.startedImageWidths.count
        XCTAssertEqual(startedAfterStale, startedBeforeStale)
        XCTAssertEqual(staleRes.standaloneOCRCount, 0)
    }

    func testOCRCacheHitSkipsRecognizerAndInvalidatesOnLumaHashChange() async throws {
        let spy = RecordingTextRecognizer(boxes: [
            RecognizedTextBox(
                text: "保存して閉じる",
                confidence: 0.99,
                visionBottomLeftNormalizedRect: CGRect(x: 0.10, y: 0.20, width: 0.30, height: 0.10)
            )
        ])
        let supplementer = VisionSupplementer(recognizer: spy, maxCacheEntries: 16)
        let image = try Self.makeSolidCGImage(widthPx: 520, heightPx: 312)
        let bounds = CGRect(x: 200, y: 120, width: 520, height: 312)
        let crop = CropTransform(
            cropID: "ocr",
            originPt: bounds.origin,
            sizePt: bounds.size,
            imageSizePx: CGSize(width: 520, height: 312)
        )

        let snapEpoch1 = ObservationSnapshot(
            epoch: 1,
            capturedAtContinuousTicks: 100,
            frontmostPID: 500,
            windowID: 42,
            windowBoundsQuartzPt: bounds
        )
        let first = await supplementer.supplement(
            axSnapshot: snapEpoch1,
            windowOrROICGImage: image,
            cropTransform: crop,
            lumaGridHash64x36: 0xCAFE_0001,
            userUtterance: "保存"
        )
        XCTAssertFalse(first.cacheHit)
        XCTAssertEqual(spy.calls().count, 1)
        XCTAssertEqual(first.mergedCandidates.first?.snapshotEpoch, 1)

        // Same (windowID, quantizedBounds, lumaHash) on epoch 2 -> cache hit, 0 extra recognizer calls, restamped epoch 2.
        let snapEpoch2 = ObservationSnapshot(
            epoch: 2,
            capturedAtContinuousTicks: 200,
            frontmostPID: 500,
            windowID: 42,
            windowBoundsQuartzPt: CGRect(x: 200.2, y: 119.9, width: 520.1, height: 312.2)
        )
        let second = await supplementer.supplement(
            axSnapshot: snapEpoch2,
            windowOrROICGImage: image,
            cropTransform: crop,
            lumaGridHash64x36: 0xCAFE_0001,
            userUtterance: "保存"
        )
        XCTAssertTrue(second.cacheHit)
        XCTAssertEqual(spy.calls().count, 1)
        XCTAssertEqual(second.mergedCandidates.first?.id, "#o1")
        XCTAssertEqual(second.mergedCandidates.first?.snapshotEpoch, 2)

        // Changed luma hash invalidates cache -> calls recognizer again.
        let snapEpoch3 = ObservationSnapshot(
            epoch: 3,
            capturedAtContinuousTicks: 300,
            frontmostPID: 500,
            windowID: 42,
            windowBoundsQuartzPt: bounds
        )
        let third = await supplementer.supplement(
            axSnapshot: snapEpoch3,
            windowOrROICGImage: image,
            cropTransform: crop,
            lumaGridHash64x36: 0xCAFE_0002,
            userUtterance: "保存"
        )
        XCTAssertFalse(third.cacheHit)
        XCTAssertEqual(spy.calls().count, 2)

        // Fill beyond 16 entries and verify LRU cap == 16.
        for extra in 0..<20 {
            let snapN = ObservationSnapshot(
                epoch: UInt64(10 + extra),
                capturedAtContinuousTicks: UInt64(1_000 + extra),
                frontmostPID: 500,
                windowID: 42,
                windowBoundsQuartzPt: bounds
            )
            _ = await supplementer.supplement(
                axSnapshot: snapN,
                windowOrROICGImage: image,
                cropTransform: crop,
                lumaGridHash64x36: UInt64(0x9000 + extra),
                userUtterance: "保存"
            )
        }
        let cachedCount = await supplementer.cachedEntryCount()
        XCTAssertEqual(cachedCount, 16)
    }

    func testIoUMergeAtPointFiveEnrichesAXCandidateAndEmitsStandaloneOCRCandidates() async throws {
        // Window bounds: (0, 0, 1000, 1000) so normalized [0,1] maps cleanly 1:1000 in Quartz points.
        let bounds = CGRect(x: 0, y: 0, width: 1_000, height: 1_000)
        let crop = CropTransform(
            cropID: "win",
            originPt: .zero,
            sizePt: bounds.size,
            imageSizePx: CGSize(width: 1_000, height: 1_000)
        )

        // #e1: icon-only unlabeled AXButton at Quartz (100, 100, 200, 100).
        // #e2: titled AXButton "Save" at Quartz (400, 100, 200, 100).
        let axUnlabeled = CandidateElement(
            id: "#e1",
            snapshotEpoch: 5,
            pid: 321,
            bundleID: "app.skydive.canvas",
            windowID: 9,
            role: "AXButton",
            title: nil,
            screenRectPt: CGRect(x: 100, y: 100, width: 200, height: 100)
        )
        let axTitled = CandidateElement(
            id: "#e2",
            snapshotEpoch: 5,
            pid: 321,
            bundleID: "app.skydive.canvas",
            windowID: 9,
            role: "AXButton",
            title: "Save",
            screenRectPt: CGRect(x: 400, y: 100, width: 200, height: 100)
        )

        // Vision bottom-left Y for Quartz y=100..200 (h=100 in 1000) is `1.0 - 0.20 = 0.80`, height `0.10`.
        // 1. Box A at Quartz (100, 100, 120, 100) -> IoU with #e1 = 12000 / 20000 = 0.60 >= 0.50 (merges into #e1.title).
        // 2. Box B at Quartz (400, 100, 200, 100) -> IoU with #e2 = 1.00 >= 0.50 (enriches #e2.descriptionText).
        // 3. Box C at Quartz (100, 100, 70, 100)  -> IoU with #e1 = 7000 / 20000 = 0.35 < 0.50 (emits standalone!).
        // 4. Box D lower on canvas at Quartz (150, 500, 180, 40) -> Vision bottom-left y = 1.0 - 0.54 = 0.46, h = 0.04 (emits standalone!).
        let recognizer = RecordingTextRecognizer(boxes: [
            RecognizedTextBox(
                text: "凡例を下へ",
                confidence: 0.96,
                visionBottomLeftNormalizedRect: CGRect(x: 0.15, y: 0.46, width: 0.18, height: 0.04)
            ),
            RecognizedTextBox(
                text: "グラフの種類",
                confidence: 0.99,
                visionBottomLeftNormalizedRect: CGRect(x: 0.10, y: 0.80, width: 0.12, height: 0.10)
            ),
            RecognizedTextBox(
                text: "保存して閉じる",
                confidence: 0.98,
                visionBottomLeftNormalizedRect: CGRect(x: 0.40, y: 0.80, width: 0.20, height: 0.10)
            ),
            RecognizedTextBox(
                text: "SubBadge",
                confidence: 0.92,
                visionBottomLeftNormalizedRect: CGRect(x: 0.10, y: 0.80, width: 0.07, height: 0.10)
            )
        ])

        let supplementer = VisionSupplementer(recognizer: recognizer)
        let image = try Self.makeSolidCGImage(widthPx: 1_000, heightPx: 1_000)
        let snapshot = ObservationSnapshot(
            epoch: 5,
            capturedAtContinuousTicks: 500,
            frontmostPID: 321,
            frontmostBundleID: "app.skydive.canvas",
            windowID: 9,
            candidates: [axUnlabeled, axTitled],
            windowBoundsQuartzPt: bounds
        )

        let result = await supplementer.supplement(
            axSnapshot: snapshot,
            windowOrROICGImage: image,
            cropTransform: crop,
            lumaGridHash64x36: 0x4444,
            userUtterance: "凡例"
        )

        XCTAssertEqual(result.mergedIntoAXCount, 2)
        XCTAssertEqual(result.standaloneOCRCount, 2)
        XCTAssertEqual(result.mergedCandidates.count, 4)

        // #e1 acquired title from IoU=0.60 OCR box; #e2 preserved title "Save" and appended descriptionText.
        XCTAssertEqual(result.mergedCandidates[0].id, "#e1")
        XCTAssertEqual(result.mergedCandidates[0].title, "グラフの種類")
        XCTAssertEqual(result.mergedCandidates[1].id, "#e2")
        XCTAssertEqual(result.mergedCandidates[1].title, "Save")
        XCTAssertEqual(result.mergedCandidates[1].descriptionText, "保存して閉じる")

        // Standalone OCR candidates sorted top-to-bottom: SubBadge (y=100) -> #o1, 凡例を下へ (y=500) -> #o2.
        let o1 = result.mergedCandidates[2]
        let o2 = result.mergedCandidates[3]
        XCTAssertEqual(o1.id, "#o1")
        XCTAssertEqual(o1.role, "OCRText")
        XCTAssertEqual(o1.title, "SubBadge")
        XCTAssertEqual(o1.windowID, 9)
        XCTAssertEqual(o1.pid, 321)

        XCTAssertEqual(o2.id, "#o2")
        XCTAssertEqual(o2.role, "OCRText")
        XCTAssertEqual(o2.title, "凡例を下へ")
        XCTAssertEqual(o2.screenRectPt.origin.x, 150.0, accuracy: 1e-6)
        XCTAssertEqual(o2.screenRectPt.origin.y, 500.0, accuracy: 1e-6)
    }

    func testContainedDuplicateOCRLinesMergeIntoTitledAXCardsWhilePreservingSubBadgesBroadContainersAndCanvasOCR() async throws {
        let bounds = CGRect(x: 0, y: 0, width: 1_000, height: 1_000)
        let crop = CropTransform(
            cropID: "win",
            originPt: .zero,
            sizePt: bounds.size,
            imageSizePx: CGSize(width: 1_000, height: 1_000)
        )
        let image = try Self.makeSolidCGImage(widthPx: 1_000, heightPx: 1_000)
        let visionRect: (CGFloat, CGFloat, CGFloat, CGFloat) -> CGRect = { qx, qy, qw, qh in
            CGRect(
                x: qx / 1_000.0,
                y: 1.0 - ((qy + qh) / 1_000.0),
                width: qw / 1_000.0,
                height: qh / 1_000.0
            )
        }

        // (a) Contained OCR lines (~160x16 pt, IoU ~ 0.163 < 0.50) inside titled 280x56 AXGroup cards
        //     merge into the SMALLEST-area matching AX card with standaloneOCRCount == 0.
        let parentRowGroup = CandidateElement(
            id: "#e1",
            snapshotEpoch: 10,
            pid: 410,
            bundleID: "app.skydive.editorfixture",
            windowID: 21,
            role: "AXGroup",
            title: "見出し: 四半期レビュー / 書式バッジ: Markdown UTF-8",
            descriptionText: nil,
            screenRectPt: CGRect(x: 40, y: 80, width: 620, height: 80)
        )
        let headingCard = CandidateElement(
            id: "#e2",
            snapshotEpoch: 10,
            pid: 410,
            bundleID: "app.skydive.editorfixture",
            windowID: 21,
            role: "AXGroup",
            title: "見出し: 四半期レビュー",
            descriptionText: "見出し: 四半期レビュー — Anchor 1 (Circle Target)",
            screenRectPt: CGRect(x: 50, y: 90, width: 280, height: 56)
        )
        let formatBadgeCard = CandidateElement(
            id: "#e3",
            snapshotEpoch: 10,
            pid: 410,
            bundleID: "app.skydive.editorfixture",
            windowID: 21,
            role: "AXGroup",
            title: "書式バッジ: Markdown UTF-8",
            descriptionText: nil,
            screenRectPt: CGRect(x: 360, y: 90, width: 280, height: 56)
        )

        let cardOCRBoxes = [
            RecognizedTextBox(
                text: "見出し：四半期レビュー",
                confidence: 0.99,
                visionBottomLeftNormalizedRect: visionRect(62, 98, 160, 16)
            ),
            RecognizedTextBox(
                text: "Anchor 1 (Circle Target)",
                confidence: 0.98,
                visionBottomLeftNormalizedRect: visionRect(62, 118, 164, 14)
            ),
            RecognizedTextBox(
                text: "書式バッジ: Markdown UTF-8",
                confidence: 0.99,
                visionBottomLeftNormalizedRect: visionRect(372, 98, 168, 16)
            ),
            RecognizedTextBox(
                text: "書式バッジ: Markdown UTF-8 — Anchor 2",
                confidence: 0.97,
                visionBottomLeftNormalizedRect: visionRect(372, 118, 180, 14)
            )
        ]
        // Verify precondition: inner 160x16 box has IoU ~ 0.163 < 0.50 against the 280x56 AX card.
        let sampleInnerIoU = headingCard.screenRectPt.intersectionOverUnion(
            with: CGRect(x: 62, y: 98, width: 160, height: 16)
        )
        XCTAssertLessThan(sampleInnerIoU, VisionSupplementer.axMergeIoUThreshold)

        let cardSupplementer = VisionSupplementer(recognizer: RecordingTextRecognizer(boxes: cardOCRBoxes))
        let cardSnapshot = ObservationSnapshot(
            epoch: 10,
            capturedAtContinuousTicks: 1_000,
            frontmostPID: 410,
            frontmostBundleID: "app.skydive.editorfixture",
            windowID: 21,
            candidates: [parentRowGroup, headingCard, formatBadgeCard],
            windowBoundsQuartzPt: bounds
        )
        let cardResult = await cardSupplementer.supplement(
            axSnapshot: cardSnapshot,
            windowOrROICGImage: image,
            cropTransform: crop,
            lumaGridHash64x36: 0xA001,
            userUtterance: "見出しとバッジを注釈して"
        )
        XCTAssertEqual(cardResult.mergedIntoAXCount, 4)
        XCTAssertEqual(cardResult.standaloneOCRCount, 0)
        XCTAssertEqual(cardResult.mergedCandidates.map(\.id), ["#e1", "#e2", "#e3"])
        // Already-contained lines do not duplicate descriptionText; smallest-area #e3 (not larger #e1) gets richer line.
        XCTAssertNil(cardResult.mergedCandidates[0].descriptionText)
        XCTAssertEqual(
            cardResult.mergedCandidates[1].descriptionText,
            "見出し: 四半期レビュー — Anchor 1 (Circle Target)"
        )
        XCTAssertEqual(
            cardResult.mergedCandidates[2].descriptionText,
            "書式バッジ: Markdown UTF-8 — Anchor 2"
        )

        // (b) Unrelated sub-badge OCR text inside an unlabeled AX element (even when that unlabeled element
        //     acquires an OCR title via IoU >= 0.50 in the same pass) or inside a differently titled AX element
        //     MUST emit standalone #oM.
        let unlabeledGroup = CandidateElement(
            id: "#e1",
            snapshotEpoch: 11,
            pid: 410,
            bundleID: "app.skydive.editorfixture",
            windowID: 21,
            role: "AXGroup",
            title: nil,
            descriptionText: nil,
            screenRectPt: CGRect(x: 50, y: 200, width: 280, height: 56)
        )
        let differentlyTitledGroup = CandidateElement(
            id: "#e2",
            snapshotEpoch: 11,
            pid: 410,
            bundleID: "app.skydive.editorfixture",
            windowID: 21,
            role: "AXGroup",
            title: "メタデータ: 未保存ドラフト",
            descriptionText: "Anchor 3 (Box Target)",
            screenRectPt: CGRect(x: 360, y: 200, width: 280, height: 56)
        )
        let subBadgeBoxes = [
            // IoU = (220 * 50) / (280 * 56) = 0.7015 >= 0.50 -> enriches unlabeled #e1.title in this pass.
            RecognizedTextBox(
                text: "パネル状態 DraftBadge",
                confidence: 0.99,
                visionBottomLeftNormalizedRect: visionRect(54, 203, 220, 50)
            ),
            // Contained inside #e1 (IoU ~ 0.122 < 0.50) and even substrings the newly acquired OCR title,
            // but #e1 had NO pre-OCR AX title/description -> must still emit standalone!
            RecognizedTextBox(
                text: "DraftBadge",
                confidence: 0.95,
                visionBottomLeftNormalizedRect: visionRect(64, 210, 120, 16)
            ),
            // Contained inside differently titled #e2 -> must emit standalone!
            RecognizedTextBox(
                text: "未同期サブバッジ",
                confidence: 0.96,
                visionBottomLeftNormalizedRect: visionRect(374, 210, 128, 16)
            )
        ]
        let subBadgeSupplementer = VisionSupplementer(recognizer: RecordingTextRecognizer(boxes: subBadgeBoxes))
        let subBadgeSnapshot = ObservationSnapshot(
            epoch: 11,
            capturedAtContinuousTicks: 1_100,
            frontmostPID: 410,
            frontmostBundleID: "app.skydive.editorfixture",
            windowID: 21,
            candidates: [unlabeledGroup, differentlyTitledGroup],
            windowBoundsQuartzPt: bounds
        )
        let subBadgeResult = await subBadgeSupplementer.supplement(
            axSnapshot: subBadgeSnapshot,
            windowOrROICGImage: image,
            cropTransform: crop,
            lumaGridHash64x36: 0xA002,
            userUtterance: "未同期サブバッジ"
        )
        XCTAssertEqual(subBadgeResult.mergedIntoAXCount, 1)
        XCTAssertEqual(subBadgeResult.standaloneOCRCount, 2)
        XCTAssertEqual(subBadgeResult.mergedCandidates[0].title, "パネル状態 DraftBadge")
        let emittedSubBadges = subBadgeResult.mergedCandidates.filter(\.isOCRCandidate)
        XCTAssertEqual(emittedSubBadges.map(\.id), ["#o1", "#o2"])
        XCTAssertEqual(emittedSubBadges.compactMap(\.title), ["DraftBadge", "未同期サブバッジ"])

        // (c) OCR text inside broad container roles (AXWindow, AXWebArea, AXScrollArea, AXSplitGroup, AXApplication)
        //     even with matching original title/descriptionText still emits standalone #oM.
        let broadWindow = CandidateElement(
            id: "#e1",
            snapshotEpoch: 12,
            pid: 410,
            bundleID: "app.skydive.editorfixture",
            windowID: 21,
            role: "AXWindow",
            title: "見出し: 四半期レビュー",
            descriptionText: "書式バッジ: Markdown UTF-8",
            screenRectPt: CGRect(x: 0, y: 0, width: 900, height: 700)
        )
        let broadWebArea = CandidateElement(
            id: "#e2",
            snapshotEpoch: 12,
            pid: 410,
            bundleID: "app.skydive.editorfixture",
            windowID: 21,
            role: "AXWebArea",
            title: "見出し: 四半期レビュー",
            descriptionText: "書式バッジ: Markdown UTF-8",
            screenRectPt: CGRect(x: 20, y: 40, width: 800, height: 600)
        )
        let broadScrollArea = CandidateElement(
            id: "#e3",
            snapshotEpoch: 12,
            pid: 410,
            bundleID: "app.skydive.editorfixture",
            windowID: 21,
            role: "AXScrollArea",
            title: "見出し: 四半期レビュー",
            screenRectPt: CGRect(x: 30, y: 50, width: 700, height: 500)
        )
        let broadBoxes = [
            RecognizedTextBox(
                text: "見出し: 四半期レビュー",
                confidence: 0.99,
                visionBottomLeftNormalizedRect: visionRect(60, 100, 160, 16)
            ),
            RecognizedTextBox(
                text: "書式バッジ: Markdown UTF-8",
                confidence: 0.99,
                visionBottomLeftNormalizedRect: visionRect(60, 140, 168, 16)
            )
        ]
        let broadSupplementer = VisionSupplementer(recognizer: RecordingTextRecognizer(boxes: broadBoxes))
        let broadSnapshot = ObservationSnapshot(
            epoch: 12,
            capturedAtContinuousTicks: 1_200,
            frontmostPID: 410,
            frontmostBundleID: "app.skydive.editorfixture",
            windowID: 21,
            candidates: [broadWindow, broadWebArea, broadScrollArea],
            windowBoundsQuartzPt: bounds
        )
        let broadResult = await broadSupplementer.supplement(
            axSnapshot: broadSnapshot,
            windowOrROICGImage: image,
            cropTransform: crop,
            lumaGridHash64x36: 0xA003,
            userUtterance: "四半期レビュー",
            forceRegionInspection: true
        )
        XCTAssertEqual(broadResult.mergedIntoAXCount, 0)
        XCTAssertEqual(broadResult.standaloneOCRCount, 2)
        XCTAssertEqual(
            broadResult.mergedCandidates.filter(\.isOCRCandidate).compactMap(\.title),
            ["見出し: 四半期レビュー", "書式バッジ: Markdown UTF-8"]
        )

        // (d) Canvas OCR without matching AX cards emits 100% of OCR boxes as standalone #oM.
        let canvasBoxes = [
            RecognizedTextBox(
                text: "概要サマリー Summary",
                confidence: 0.98,
                visionBottomLeftNormalizedRect: visionRect(48, 80, 180, 16)
            ),
            RecognizedTextBox(
                text: "売上チャート Revenue",
                confidence: 0.98,
                visionBottomLeftNormalizedRect: visionRect(48, 132, 180, 16)
            ),
            RecognizedTextBox(
                text: "エクスポート Export CSV",
                confidence: 0.99,
                visionBottomLeftNormalizedRect: visionRect(48, 184, 196, 16)
            )
        ]
        let canvasSupplementer = VisionSupplementer(recognizer: RecordingTextRecognizer(boxes: canvasBoxes))
        let canvasSnapshot = ObservationSnapshot(
            epoch: 13,
            capturedAtContinuousTicks: 1_300,
            frontmostPID: 512,
            frontmostBundleID: "app.skydive.canvasfixture",
            windowID: 33,
            candidates: [],
            windowBoundsQuartzPt: bounds
        )
        let canvasResult = await canvasSupplementer.supplement(
            axSnapshot: canvasSnapshot,
            windowOrROICGImage: image,
            cropTransform: crop,
            lumaGridHash64x36: 0xA004,
            userUtterance: "Export CSV"
        )
        XCTAssertEqual(canvasResult.mergedIntoAXCount, 0)
        XCTAssertEqual(canvasResult.standaloneOCRCount, 3)
        XCTAssertEqual(canvasResult.mergedCandidates.map(\.id), ["#o1", "#o2", "#o3"])
    }

    func testVisionRecognizerThrowPopulatesErrorAndNeverEmitsGarbage() async throws {
        struct SimulatedVisionFailure: LocalizedError {
            var errorDescription: String? { "ANE recognition backend failed" }
        }

        let existingButton = CandidateElement(
            id: "#e1",
            snapshotEpoch: 7,
            pid: 99,
            windowID: 12,
            role: "AXButton",
            title: "Close",
            screenRectPt: CGRect(x: 20, y: 20, width: 60, height: 24)
        )
        let snapshot = ObservationSnapshot(
            epoch: 7,
            capturedAtContinuousTicks: 700,
            frontmostPID: 99,
            windowID: 12,
            candidates: [existingButton],
            windowBoundsQuartzPt: CGRect(x: 0, y: 0, width: 600, height: 400)
        )
        let crop = CropTransform(
            cropID: "win",
            originPt: .zero,
            sizePt: CGSize(width: 600, height: 400),
            imageSizePx: CGSize(width: 600, height: 400)
        )
        let image = try Self.makeSolidCGImage(widthPx: 600, heightPx: 400)

        let recognizer = RecordingTextRecognizer(
            boxes: [
                RecognizedTextBox(
                    text: "Recovered Label",
                    confidence: 0.99,
                    visionBottomLeftNormalizedRect: CGRect(x: 0.3, y: 0.3, width: 0.3, height: 0.1)
                )
            ],
            error: SimulatedVisionFailure()
        )
        let supplementer = VisionSupplementer(recognizer: recognizer)

        let failedResult = await supplementer.supplement(
            axSnapshot: snapshot,
            windowOrROICGImage: image,
            cropTransform: crop,
            lumaGridHash64x36: 0xDEAD,
            userUtterance: "Recovered Label"
        )

        XCTAssertFalse(failedResult.cacheHit)
        XCTAssertEqual(failedResult.mergedIntoAXCount, 0)
        XCTAssertEqual(failedResult.standaloneOCRCount, 0)
        XCTAssertEqual(failedResult.mergedCandidates, [existingButton])
        let errDesc = try XCTUnwrap(failedResult.recognitionErrorDescription)
        XCTAssertTrue(errDesc.contains("ANE recognition backend failed"))

        // Failures must never be cached: clearing the error allows the next epoch with the same hash to succeed.
        recognizer.setNextError(nil)
        var retrySnapshot = snapshot
        retrySnapshot.epoch = 8
        let recovered = await supplementer.supplement(
            axSnapshot: retrySnapshot,
            windowOrROICGImage: image,
            cropTransform: crop,
            lumaGridHash64x36: 0xDEAD,
            userUtterance: "Recovered Label"
        )
        XCTAssertNil(recovered.recognitionErrorDescription)
        XCTAssertFalse(recovered.cacheHit)
        XCTAssertEqual(recovered.standaloneOCRCount, 1)
        XCTAssertEqual(recovered.mergedCandidates.last?.title, "Recovered Label")
    }

    func testLiveVisionTextRecognizerReadsSyntheticBilingualENJABitmapOver1024PxCap() async throws {
        // Render a 1280x720 px (> 1,024 px cap -> exercises live 1024x576 downscale + VNRecognizeTextRequest .accurate)
        // synthetic UI canvas at 2x Retina (640x360 Quartz pt) with 3 bilingual EN+JA control rows.
        let logicalSizePt = CGSize(width: 640, height: 360)
        let scale = 2
        let lines = [
            "グラフの種類: 棒グラフ",
            "検索 Filter Results",
            "保存して閉じる Save"
        ]
        let syntheticBitmap = try Self.renderSyntheticBilingualCanvas(
            lines: lines,
            logicalSizePt: logicalSizePt,
            scale: scale
        )
        XCTAssertEqual(syntheticBitmap.cgImage.width, 1_280)
        XCTAssertEqual(syntheticBitmap.cgImage.height, 720)

        let windowOriginPt = CGPoint(x: 100, y: 80)
        let crop = CropTransform(
            cropID: "live_synthetic",
            originPt: windowOriginPt,
            sizePt: logicalSizePt,
            imageSizePx: CGSize(width: 1_280, height: 720)
        )
        let emptyCanvasSnapshot = ObservationSnapshot(
            epoch: 1,
            capturedAtContinuousTicks: 1_000,
            frontmostPID: 650,
            frontmostBundleID: "app.skydive.canvasfixture",
            windowID: 300,
            candidates: [],
            windowBoundsQuartzPt: CGRect(origin: windowOriginPt, size: logicalSizePt)
        )

        let liveSupplementer = VisionSupplementer(recognizer: LiveVisionTextRecognizer())
        let result = await liveSupplementer.supplement(
            axSnapshot: emptyCanvasSnapshot,
            windowOrROICGImage: syntheticBitmap.cgImage,
            cropTransform: crop,
            lumaGridHash64x36: 0xBEEF_1234,
            userUtterance: "棒グラフ"
        )

        XCTAssertNil(result.recognitionErrorDescription)
        XCTAssertGreaterThanOrEqual(result.standaloneOCRCount, 3)

        let combinedRecognized = result.mergedCandidates
            .compactMap(\.title)
            .joined(separator: " ")
            .precomposedStringWithCompatibilityMapping
            .lowercased()

        XCTAssertTrue(combinedRecognized.contains("棒グラフ"), "Expected Japanese '棒グラフ' in \(combinedRecognized)")
        XCTAssertTrue(combinedRecognized.contains("filter"), "Expected English 'filter' in \(combinedRecognized)")
        XCTAssertTrue(combinedRecognized.contains("save"), "Expected English 'save' in \(combinedRecognized)")

        // Verify top-to-bottom Quartz ordering and bounded row Y-coordinates inside the window.
        for candidate in result.mergedCandidates {
            XCTAssertTrue(candidate.isOCRCandidate)
            XCTAssertTrue(
                CGRect(origin: windowOriginPt, size: logicalSizePt)
                    .insetBy(dx: -4, dy: -4)
                    .contains(candidate.centerPointPt),
                "OCR candidate \(candidate) center must fall inside window Quartz bounds"
            )
        }
    }

    func testSmallFont12PtGlyphInkBoxRefinementRaisesIoUAbove065AndMergesSameLineBilingualSubRuns() async throws {
        let rows = [
            "概要サマリー Summary",
            "売上チャート Revenue",
            "エクスポート Export CSV",
            "検索 Filter Results"
        ]
        let logicalSize = CGSize(width: 520, height: 312)

        // 1. Verify glyph-ink refinement across all four 12 pt configs (1x/2x x Light/Dark),
        //    both from bloated synthetic CNN line boxes (~0.54 pre-refinement IoU) and live Vision OCR.
        for scale in [1, 2] {
            for isDark in [false, true] {
                let rendered = try Self.renderSmallFont12PtCanvasWithTypographicInkBounds(
                    lines: rows,
                    logicalSizePt: logicalSize,
                    scale: scale,
                    isDark: isDark
                )

                // Bloated vertical line boxes (+4.8 pt top, +5.8 pt bottom -> ~24 pt tall vs ~13.3 pt ink).
                let bloatedBoxes: [RecognizedTextBox] = rendered.inkRectsLocalQuartzPt.enumerated().map { idx, inkRect in
                    let paddedQuartz = CGRect(
                        x: max(0, inkRect.minX - 2.0),
                        y: max(0, inkRect.minY - 4.8),
                        width: min(logicalSize.width - max(0, inkRect.minX - 2.0), inkRect.width + 4.0),
                        height: inkRect.height + 10.6
                    )
                    let normMinX = paddedQuartz.minX / logicalSize.width
                    let normWidth = paddedQuartz.width / logicalSize.width
                    let normHeight = paddedQuartz.height / logicalSize.height
                    let normBottomLeftY = 1.0 - (paddedQuartz.maxY / logicalSize.height)
                    return RecognizedTextBox(
                        text: rows[idx],
                        confidence: 0.96,
                        visionBottomLeftNormalizedRect: CGRect(
                            x: normMinX,
                            y: normBottomLeftY,
                            width: normWidth,
                            height: normHeight
                        )
                    )
                }

                let crop = CropTransform(
                    cropID: "m8b_12pt_\(scale)x_\(isDark ? "dark" : "light")",
                    originPt: .zero,
                    sizePt: logicalSize,
                    imageSizePx: CGSize(width: rendered.cgImage.width, height: rendered.cgImage.height)
                )

                for (idx, rawBox) in bloatedBoxes.enumerated() {
                    let rawQuartz = CoordinateMapper.quartzRect(
                        fromVisionNormalizedRect: rawBox.visionBottomLeftNormalizedRect,
                        in: crop
                    )
                    XCTAssertLessThan(
                        rawQuartz.intersectionOverUnion(with: rendered.inkRectsLocalQuartzPt[idx]),
                        0.60,
                        "Precondition: bloated 12 pt box should start below the 0.65 M8b gate"
                    )
                }

                let refined = VisionSupplementer.refineRecognizedBoxesToGlyphInk(
                    bloatedBoxes,
                    in: rendered.cgImage
                )
                XCTAssertEqual(refined.count, rows.count)
                for (idx, refinedBox) in refined.enumerated() {
                    let refinedQuartz = CoordinateMapper.quartzRect(
                        fromVisionNormalizedRect: refinedBox.visionBottomLeftNormalizedRect,
                        in: crop
                    )
                    let expectedInk = rendered.inkRectsLocalQuartzPt[idx]
                    let iou = refinedQuartz.intersectionOverUnion(with: expectedInk)
                    XCTAssertGreaterThanOrEqual(
                        iou,
                        0.72,
                        "Expected refined 12 pt (\(scale)x, dark=\(isDark)) row \(idx) IoU >= 0.72, got \(iou)"
                    )
                    let dx = Double(refinedQuartz.midX - expectedInk.midX)
                    let dy = Double(refinedQuartz.midY - expectedInk.midY)
                    XCTAssertLessThanOrEqual(
                        (dx * dx + dy * dy).squareRoot(),
                        2.5
                    )
                }

                // Also verify live Vision recognition + glyph-ink refinement + same-line merge on 12 pt canvases.
                let liveSupplementer = VisionSupplementer(recognizer: LiveVisionTextRecognizer())
                let liveSnapshot = ObservationSnapshot(
                    epoch: 1,
                    capturedAtContinuousTicks: 100,
                    frontmostPID: 501,
                    frontmostBundleID: "app.skydive.canvas-fixture",
                    windowID: 44,
                    candidates: [],
                    windowBoundsQuartzPt: CGRect(origin: .zero, size: logicalSize)
                )
                let liveMerged = await liveSupplementer.supplement(
                    axSnapshot: liveSnapshot,
                    windowOrROICGImage: rendered.cgImage,
                    cropTransform: crop,
                    lumaGridHash64x36: UInt64(scale * 10 + (isDark ? 1 : 0)),
                    userUtterance: "Export CSV"
                )
                XCTAssertGreaterThanOrEqual(liveMerged.standaloneOCRCount, rows.count)
                for expectedInk in rendered.inkRectsLocalQuartzPt {
                    let bestIoU = liveMerged.mergedCandidates
                        .filter(\.isOCRCandidate)
                        .map { $0.screenRectPt.intersectionOverUnion(with: expectedInk) }
                        .max() ?? 0.0
                    XCTAssertGreaterThanOrEqual(
                        bestIoU,
                        0.68,
                        "Live 12 pt (\(scale)x, dark=\(isDark)) OCR box IoU \(bestIoU) must exceed 0.65 gate"
                    )
                }
            }
        }

        // 2. Verify split same-line bilingual sub-runs ("検索" + "Filter Results") merge into a single #o1 candidate.
        let mergeCrop = CropTransform(
            cropID: "merge_test",
            originPt: CGPoint(x: 100, y: 200),
            sizePt: CGSize(width: 500, height: 300),
            imageSizePx: CGSize(width: 1_000, height: 600)
        )
        let splitCjk = RecognizedTextBox(
            text: "検索",
            confidence: 0.94,
            visionBottomLeftNormalizedRect: CGRect(x: 48.0 / 500.0, y: 1.0 - (154.0 / 300.0), width: 32.0 / 500.0, height: 14.0 / 300.0)
        )
        let splitLatin = RecognizedTextBox(
            text: "Filter Results",
            confidence: 0.97,
            visionBottomLeftNormalizedRect: CGRect(x: 86.0 / 500.0, y: 1.0 - (155.0 / 300.0), width: 92.0 / 500.0, height: 14.0 / 300.0)
        )
        let separateRow = RecognizedTextBox(
            text: "Export CSV",
            confidence: 0.98,
            visionBottomLeftNormalizedRect: CGRect(x: 48.0 / 500.0, y: 1.0 - (204.0 / 300.0), width: 84.0 / 500.0, height: 14.0 / 300.0)
        )

        let mergeSupplementer = VisionSupplementer(
            recognizer: RecordingTextRecognizer(boxes: [splitLatin, separateRow, splitCjk])
        )
        let mergeImage = try Self.makeSolidCGImage(widthPx: 1_000, heightPx: 600)
        let mergeSnapshot = ObservationSnapshot(
            epoch: 3,
            capturedAtContinuousTicks: 300,
            frontmostPID: 777,
            frontmostBundleID: "app.skydive.canvas-fixture",
            windowID: 55,
            candidates: [],
            windowBoundsQuartzPt: CGRect(x: 100, y: 200, width: 500, height: 300)
        )
        let mergedOutcome = await mergeSupplementer.supplement(
            axSnapshot: mergeSnapshot,
            windowOrROICGImage: mergeImage,
            cropTransform: mergeCrop,
            lumaGridHash64x36: 0xABCD_5678,
            userUtterance: "検索 Filter Results"
        )
        XCTAssertEqual(mergedOutcome.standaloneOCRCount, 2)
        XCTAssertEqual(mergedOutcome.mergedCandidates.first?.id, "#o1")
        XCTAssertEqual(mergedOutcome.mergedCandidates.first?.title, "検索 Filter Results")
        if let unionRect = mergedOutcome.mergedCandidates.first?.screenRectPt {
            XCTAssertEqual(unionRect.minX, 148.0, accuracy: 0.5)
            XCTAssertEqual(unionRect.maxX, 278.0, accuracy: 0.5)
            XCTAssertEqual(unionRect.minY, 340.0, accuracy: 0.5)
            XCTAssertEqual(unionRect.maxY, 355.0, accuracy: 0.5)
        }

        // 3. Verify overlapping distinct same-line boxes (negative gap `right.minX - left.maxX < 0`,
        //    including chained overlaps where box 1 maxX == box 3 minX) stay separate and never collapse.
        let overlappingToolbarBoxes = (1...6).map { idx in
            RecognizedTextBox(
                text: "ToolbarItem\(idx)",
                confidence: 0.99,
                visionBottomLeftNormalizedRect: CGRect(
                    x: 0.05 * CGFloat(idx),
                    y: 0.90,
                    width: 0.10,
                    height: 0.05
                )
            )
        }
        let overlapCrop = CropTransform(
            cropID: "overlap_toolbar",
            originPt: CGPoint(x: 100, y: 80),
            sizePt: CGSize(width: 800, height: 600),
            imageSizePx: CGSize(width: 1_600, height: 1_200)
        )
        let overlapSupplementer = VisionSupplementer(
            recognizer: RecordingTextRecognizer(boxes: overlappingToolbarBoxes)
        )
        let overlapImage = try Self.makeSolidCGImage(widthPx: 1_600, heightPx: 1_200)
        let overlapSnapshot = ObservationSnapshot(
            epoch: 4,
            capturedAtContinuousTicks: 400,
            frontmostPID: 778,
            frontmostBundleID: "app.skydive.canvas-fixture",
            windowID: 56,
            candidates: [],
            windowBoundsQuartzPt: CGRect(x: 100, y: 80, width: 800, height: 600)
        )
        let overlapOutcome = await overlapSupplementer.supplement(
            axSnapshot: overlapSnapshot,
            windowOrROICGImage: overlapImage,
            cropTransform: overlapCrop,
            lumaGridHash64x36: 0xABCD_9999,
            userUtterance: "ToolbarItem1"
        )
        XCTAssertEqual(overlapOutcome.standaloneOCRCount, 6)
        XCTAssertEqual(
            overlapOutcome.mergedCandidates.map(\.title),
            (1...6).map { "ToolbarItem\($0)" }
        )
    }

    // MARK: - Helpers

    private static func makeActionableButtons(titles: [String]) -> [CandidateElement] {
        titles.enumerated().map { idx, title in
            CandidateElement(
                id: "#e\(idx + 1)",
                snapshotEpoch: 1,
                pid: 400,
                windowID: 10,
                role: "AXButton",
                title: title,
                enabled: true,
                focused: false,
                screenRectPt: CGRect(x: 40, y: CGFloat(40 + idx * 36), width: 160, height: 28)
            )
        }
    }

    private static func makeSolidCGImage(widthPx: Int, heightPx: Int) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: widthPx,
                height: heightPx,
                bitsPerComponent: 8,
                bytesPerRow: widthPx * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        return try XCTUnwrap(ctx.makeImage())
    }

    private static func renderSyntheticBilingualCanvas(
        lines: [String],
        logicalSizePt: CGSize,
        scale: Int
    ) throws -> (cgImage: CGImage, rowRectsLocalQuartzPt: [CGRect]) {
        let widthPx = Int(logicalSizePt.width) * scale
        let heightPx = Int(logicalSizePt.height) * scale
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: widthPx,
                height: heightPx,
                bitsPerComponent: 8,
                bytesPerRow: widthPx * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))

        let bgColor = try XCTUnwrap(CGColor(colorSpace: colorSpace, components: [13.0 / 255.0, 19.0 / 255.0, 26.0 / 255.0, 1.0]))
        let cardColor = try XCTUnwrap(CGColor(colorSpace: colorSpace, components: [21.0 / 255.0, 31.0 / 255.0, 43.0 / 255.0, 1.0]))
        let textColor = try XCTUnwrap(CGColor(colorSpace: colorSpace, components: [234.0 / 255.0, 247.0 / 255.0, 255.0 / 255.0, 1.0]))

        ctx.setFillColor(bgColor)
        ctx.fill(CGRect(origin: .zero, size: logicalSizePt))

        let fontSizePt: CGFloat = 18.0
        let font = CTFontCreateUIFontForLanguage(.system, fontSizePt, "ja" as CFString)
            ?? CTFontCreateWithName("HiraginoSans-W3" as CFString, fontSizePt, nil)
        let descent = CTFontGetDescent(font)
        let cardHeight: CGFloat = 44.0
        let rowStep: CGFloat = 72.0
        let topPadding: CGFloat = 40.0

        var localQuartzRects: [CGRect] = []

        for (index, line) in lines.enumerated() {
            let quartzTopY = topPadding + CGFloat(index) * rowStep
            let cgBottomY = logicalSizePt.height - quartzTopY - cardHeight
            let cgCardRect = CGRect(x: 32.0, y: cgBottomY, width: logicalSizePt.width - 64.0, height: cardHeight)

            ctx.setFillColor(cardColor)
            ctx.fill(cgCardRect)

            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: textColor
            ]
            if let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, line as CFString, attrs as CFDictionary) {
                let ctLine = CTLineCreateWithAttributedString(attrStr)
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: 48.0, y: cgBottomY + 12.0 + descent)
                CTLineDraw(ctLine, ctx)
            }

            localQuartzRects.append(
                CGRect(x: 32.0, y: quartzTopY, width: logicalSizePt.width - 64.0, height: cardHeight)
            )
        }

        return (try XCTUnwrap(ctx.makeImage()), localQuartzRects)
    }

    private static func renderSmallFont12PtCanvasWithTypographicInkBounds(
        lines: [String],
        logicalSizePt: CGSize,
        scale: Int,
        isDark: Bool
    ) throws -> (cgImage: CGImage, inkRectsLocalQuartzPt: [CGRect]) {
        let widthPx = Int(logicalSizePt.width) * scale
        let heightPx = Int(logicalSizePt.height) * scale
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: widthPx,
                height: heightPx,
                bitsPerComponent: 8,
                bytesPerRow: widthPx * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))

        let bgComponents: [CGFloat] = isDark
            ? [13.0 / 255.0, 19.0 / 255.0, 26.0 / 255.0, 1.0]
            : [246.0 / 255.0, 248.0 / 255.0, 251.0 / 255.0, 1.0]
        let cardComponents: [CGFloat] = isDark
            ? [22.0 / 255.0, 32.0 / 255.0, 44.0 / 255.0, 1.0]
            : [255.0 / 255.0, 255.0 / 255.0, 255.0 / 255.0, 1.0]
        let textComponents: [CGFloat] = isDark
            ? [234.0 / 255.0, 247.0 / 255.0, 255.0 / 255.0, 1.0]
            : [20.0 / 255.0, 28.0 / 255.0, 38.0 / 255.0, 1.0]

        let bgColor = try XCTUnwrap(CGColor(colorSpace: colorSpace, components: bgComponents))
        let cardColor = try XCTUnwrap(CGColor(colorSpace: colorSpace, components: cardComponents))
        let textColor = try XCTUnwrap(CGColor(colorSpace: colorSpace, components: textComponents))

        ctx.setFillColor(bgColor)
        ctx.fill(CGRect(origin: .zero, size: logicalSizePt))

        let fontSizePt: CGFloat = 12.0
        let font = CTFontCreateUIFontForLanguage(.system, fontSizePt, "ja" as CFString)
            ?? CTFontCreateWithName("HiraginoSans-W3" as CFString, fontSizePt, nil)
        let latinFont = CTFontCreateUIFontForLanguage(.system, fontSizePt, "en" as CFString) ?? font
        let capHeight = CTFontGetCapHeight(latinFont)
        let latinDescent = CTFontGetDescent(latinFont)

        let cardHeight: CGFloat = 38.0
        let rowStep: CGFloat = 52.0
        let topPadding: CGFloat = 46.0
        var inkRectsQuartz: [CGRect] = []

        for (index, line) in lines.enumerated() {
            let quartzTopY = topPadding + CGFloat(index) * rowStep
            let cgBottomY = logicalSizePt.height - quartzTopY - cardHeight
            let cgCardRect = CGRect(x: 16.0, y: cgBottomY, width: 232.0, height: cardHeight)

            ctx.setFillColor(cardColor)
            ctx.fill(cgCardRect)

            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: textColor
            ]
            let attrStr = try XCTUnwrap(
                CFAttributedStringCreate(kCFAllocatorDefault, line as CFString, attrs as CFDictionary)
            )
            let ctLine = CTLineCreateWithAttributedString(attrStr)
            let baselineX: CGFloat = 28.0
            let baselineY: CGFloat = cgBottomY + 12.0 + latinDescent
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: baselineX, y: baselineY)
            CTLineDraw(ctLine, ctx)

            let glyphBounds = CTLineGetBoundsWithOptions(ctLine, .useGlyphPathBounds)
            let minRelY = min(glyphBounds.minY, -latinDescent)
            let maxRelY = max(glyphBounds.maxY, capHeight)
            let cgInkRect = CGRect(
                x: baselineX + glyphBounds.minX,
                y: baselineY + minRelY,
                width: glyphBounds.width,
                height: maxRelY - minRelY
            )
            inkRectsQuartz.append(
                CGRect(
                    x: cgInkRect.minX,
                    y: logicalSizePt.height - cgInkRect.maxY,
                    width: cgInkRect.width,
                    height: cgInkRect.height
                )
            )
        }

        return (try XCTUnwrap(ctx.makeImage()), inkRectsQuartz)
    }
}
