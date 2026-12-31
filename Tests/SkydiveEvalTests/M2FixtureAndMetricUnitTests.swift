import CoreGraphics
import Darwin
import Foundation
import os
import SkydiveCore
import SkydiveEval
import SkydiveMotor
import SkydivePerception
import SkydiveUI
import XCTest

private final class SubprocessOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stdoutData = Data()
    private var stderrData = Data()

    func storeStdout(_ data: Data) {
        lock.lock()
        stdoutData = data
        lock.unlock()
    }

    func storeStderr(_ data: Data) {
        lock.lock()
        stderrData = data
        lock.unlock()
    }

    func snapshot() -> (stdout: Data, stderr: Data) {
        lock.lock()
        defer { lock.unlock() }
        return (stdoutData, stderrData)
    }
}

// MARK: - Helper DTOs for M0 Baseline & Exported T7 Corpus Verification

private struct M0BaselineRootDTO: Decodable {
    struct VisionSection: Decodable {
        struct OCRPilotSection: Decodable {
            struct CaseEntry: Decodable {
                var id: String
                var expectedText: String
                var recognizedText: String
                var normalizedRecall: Double
            }
            var cases: [CaseEntry]
        }
        var ocrPilot: OCRPilotSection
    }
    var vision: VisionSection
}

private struct ExportedCorpusManifestDTO: Decodable {
    struct RectDTO: Decodable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double

        var cgRect: CGRect {
            CGRect(x: x, y: y, width: width, height: height)
        }
    }

    struct TextRowDTO: Decodable {
        var rowIndex: Int
        var targetID: String
        var text: String
        var labelInkRectQuartzPt: RectDTO
        var controlHitRectQuartzPt: RectDTO
    }

    struct VisualTargetDTO: Decodable {
        var targetID: String
        var kind: String
        var colorHex: String
        var hitRectQuartzPt: RectDTO
    }

    struct CaseDTO: Decodable {
        var id: String
        var fileName: String
        var fontSizePt: Int
        var backingScaleFactor: Int
        var theme: String
        var logicalWidthPt: Int
        var logicalHeightPt: Int
        var imageWidthPx: Int
        var imageHeightPx: Int
        var pngSHA256: String
        var expectedText: String
        var textRows: [TextRowDTO]
        var visualTargets: [VisualTargetDTO]
    }

    var schemaVersion: String
    var allBundledFontsRegistered: Bool
    var bodyFontPostScriptName: String
    var monoFontPostScriptName: String
    var cases: [CaseDTO]
}

private struct MoveAndClickDryRunReportDTO: Decodable {
    struct PointDTO: Decodable {
        var x: Double
        var y: Double
    }
    var mode: String
    var dryRun: Bool
    var eventSourceUserData: Int64
    var startQuartzPt: PointDTO
    var targetQuartzPt: PointDTO
    var steps: Int
    var travelMs: Double
    var dwellMs: Double
}

private struct ChartSeededStateDTO: Decodable {
    var status: String
    var chartType: String
    var legendPlacement: String
    var initialDocumentSHA256: String
    var documentSHA256: String
    var undoCount: Int
    var mutationCount: Int
    var totalClickCount: Int
}

private struct EditorDryRunDTO: Decodable {
    var initialDraftText: String
    var initialDraftUTF16Length: Int
    var anchorCount: Int
}

// MARK: - M2FixtureAndMetricUnitTests

final class M2FixtureAndMetricUnitTests: XCTestCase {
    // MARK: - 1. M0 Baseline Exact Recall Parity (4 Decimals)

    func testNFKCLowercasedWhitespaceStrippedLCSRecallMatchesM0BaselineToFourDecimals() throws {
        let repoRoot = try locateRepositoryRoot()
        let baselineURL = repoRoot.appendingPathComponent("docs/host-baseline.json", isDirectory: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: baselineURL.path))

        let baselineData = try Data(contentsOf: baselineURL)
        let baseline = try JSONDecoder().decode(M0BaselineRootDTO.self, from: baselineData)
        let pilotCases = baseline.vision.ocrPilot.cases
        XCTAssertEqual(pilotCases.count, 8, "Expected all 8 M0 Vision OCR pilot cases in docs/host-baseline.json")

        for pilotCase in pilotCases {
            let recomputed = M2MetricGraders.computeNormalizedCharRecallRoundedToFourDecimals(
                expected: pilotCase.expectedText,
                recognized: pilotCase.recognizedText
            )
            XCTAssertEqual(
                recomputed,
                pilotCase.normalizedRecall,
                accuracy: 0.0001,
                "NFKC + lowercased + whitespace-stripped LCS recall diverged from M0 baseline on \(pilotCase.id)"
            )
        }

        // Verify fullwidth/halfwidth NFKC compatibility, case folding, and whitespace/newline stripping.
        let fullwidthSample = "売上高　２０２６\nＱ４　ＲＥＶＥＮＵＥ：１００％"
        let halfwidthSample = "売上高 2026 q4 revenue: 100%"
        XCTAssertEqual(
            M2MetricGraders.computeNormalizedCharRecall(expected: fullwidthSample, recognized: halfwidthSample),
            1.0,
            accuracy: 1e-9
        )
    }

    // MARK: - 2. M8b Same-Line Sub-Run Merger, Per-Box IoU & Click-Centre Error Grader

    func testM8bPerBoxIoUAndClickCenterGraderRejectsSubThresholdRows() {
        let groundTruthRows: [M2GroundTruthTextRow] = (0..<6).map { idx in
            let y = CGFloat(30 + idx * 40)
            let inkRect = CGRect(x: 30, y: y, width: 160, height: 14)
            let cardRect = CGRect(x: 18, y: y - 6, width: 308, height: 28)
            return M2GroundTruthTextRow(
                rowIndex: idx,
                targetID: "row_\(idx)",
                text: "項目\(idx) ExportValue\(idx)",
                labelInkRectQuartzPt: inkRect,
                controlHitRectQuartzPt: cardRect
            )
        }

        // 1. Clean 6/6 case, including Row 0 split into two sub-runs separated by 6 pt X-gap and 1.5 pt midY delta.
        var cleanBoxes: [M2OCRBoxSample] = [
            M2OCRBoxSample(text: "項目0", rectQuartzPt: CGRect(x: 30, y: 30, width: 46, height: 14)),
            M2OCRBoxSample(text: "ExportValue0", rectQuartzPt: CGRect(x: 82, y: 30.5, width: 108, height: 14))
        ]
        for idx in 1..<6 {
            let y = CGFloat(30 + idx * 40)
            cleanBoxes.append(
                M2OCRBoxSample(
                    text: "項目\(idx) ExportValue\(idx)",
                    rectQuartzPt: CGRect(x: 30.5, y: y + 0.4, width: 159.5, height: 14.2)
                )
            )
        }

        let cleanGrade = M2MetricGraders.gradeM8bConfig(
            expectedRows: groundTruthRows,
            recognizedBoxes: cleanBoxes
        )
        XCTAssertTrue(cleanGrade.passed, "Expected clean 6/6 merged M8b boxes to pass: \(cleanGrade.failureReasons)")
        XCTAssertEqual(cleanGrade.mergedBoxCount, 6)
        XCTAssertEqual(cleanGrade.matchedRowCount, 6)
        XCTAssertEqual(cleanGrade.charNormalizedRecall, 1.0, accuracy: 1e-6)
        XCTAssertGreaterThanOrEqual(cleanGrade.minBoxIoU, 0.65)
        XCTAssertLessThanOrEqual(cleanGrade.maxClickCenterErrorPt, 2.0)

        // 2. Reject when a single row drops below IoU 0.65 (e.g. bloated box height 26 vs 14 -> IoU 14/26 = 0.538 < 0.65).
        var lowIoUBoxes = cleanBoxes
        lowIoUBoxes[3] = M2OCRBoxSample(
            text: "項目2 ExportValue2",
            rectQuartzPt: CGRect(x: 30, y: 104, width: 160, height: 26) // midY == 117 matches row 2 (midY 117), centerError == 0, IoU == 0.538
        )
        let lowIoUGrade = M2MetricGraders.gradeM8bConfig(
            expectedRows: groundTruthRows,
            recognizedBoxes: lowIoUBoxes
        )
        XCTAssertFalse(lowIoUGrade.passed)
        XCTAssertLessThan(lowIoUGrade.minBoxIoU, 0.65)

        // 3. Reject when click-centre error exceeds 2.0 pt even if IoU >= 0.65 (wide 160pt box shifted +5pt in X: IoU=155/165=0.939 >= 0.65, centerErr=5.0 > 2.0).
        var shiftedCenterBoxes = cleanBoxes
        shiftedCenterBoxes[4] = M2OCRBoxSample(
            text: "項目3 ExportValue3",
            rectQuartzPt: CGRect(x: 35, y: 150, width: 160, height: 14)
        )
        let shiftedCenterGrade = M2MetricGraders.gradeM8bConfig(
            expectedRows: groundTruthRows,
            recognizedBoxes: shiftedCenterBoxes
        )
        XCTAssertFalse(shiftedCenterGrade.passed)
        XCTAssertGreaterThanOrEqual(shiftedCenterGrade.minBoxIoU, 0.65)
        XCTAssertGreaterThan(shiftedCenterGrade.maxClickCenterErrorPt, 2.0)

        // 4. Reject when any ground-truth row is unmatched (5/6 matched -> minBoxIoU == 0.0, passed == false).
        let missingRowBoxes = Array(cleanBoxes.dropLast())
        let missingRowGrade = M2MetricGraders.gradeM8bConfig(
            expectedRows: groundTruthRows,
            recognizedBoxes: missingRowBoxes
        )
        XCTAssertFalse(missingRowGrade.passed)
        XCTAssertEqual(missingRowGrade.matchedRowCount, 5)
        XCTAssertEqual(missingRowGrade.minBoxIoU, 0.0)
    }

    // MARK: - 3. Offline 8-Config M8b Vision Gate via SkydiveCanvasFixture --export-corpus

    func testOffline8ConfigM8bCorpusExportedBySkydiveCanvasFixturePasses95Recall065PerBoxIoUAnd2PtClickError() throws {
        let canvasFixtureExec = try locateBuiltExecutable("SkydiveCanvasFixture")

        try ScratchWorkspace.withWorkspace { workspace in
            let corpusDir = try workspace.makeSubdirectory("m8b-corpus")
            let exportResult = try runSubprocess(
                executableURL: canvasFixtureExec,
                arguments: ["--export-corpus", corpusDir.path],
                timeoutSeconds: 15.0
            )
            XCTAssertEqual(
                exportResult.status,
                0,
                "SkydiveCanvasFixture --export-corpus failed (status=\(exportResult.status)): \(exportResult.stderr)"
            )

            let manifestURL = corpusDir.appendingPathComponent("corpus-manifest.json", isDirectory: false)
            XCTAssertTrue(FileManager.default.fileExists(atPath: manifestURL.path))
            let manifestData = try Data(contentsOf: manifestURL)
            let manifest = try JSONDecoder().decode(ExportedCorpusManifestDTO.self, from: manifestData)

            XCTAssertTrue(
                manifest.allBundledFontsRegistered,
                "SkydiveCanvasFixture must register bundled IBM Plex Sans JP + ShareTechMono fonts"
            )
            XCTAssertEqual(manifest.cases.count, 8, "Expected all 8 (12/16pt x 1x/2x x light/dark) M8b corpus cases")

            for corpusCase in manifest.cases {
                let pngURL = corpusDir.appendingPathComponent(corpusCase.fileName, isDirectory: false)
                XCTAssertTrue(
                    FileManager.default.fileExists(atPath: pngURL.path),
                    "Missing exported PNG \(corpusCase.fileName)"
                )

                let pngBytes = try Data(contentsOf: pngURL)
                XCTAssertEqual(
                    M2SuiteManifestSealer.sha256Hex(of: pngBytes),
                    corpusCase.pngSHA256,
                    "SHA-256 mismatch on exported PNG \(corpusCase.fileName)"
                )

                let cgImage = try XCTUnwrap(M2VisionOCRPipeline.decodeCGImage(fromPNGData: pngBytes))
                XCTAssertEqual(cgImage.width, corpusCase.imageWidthPx)
                XCTAssertEqual(cgImage.height, corpusCase.imageHeightPx)

                if corpusCase.fontSizePt == 12 && corpusCase.backingScaleFactor == 1 {
                    XCTAssertEqual(cgImage.width, 520)
                    XCTAssertEqual(cgImage.height, 276)
                } else if corpusCase.fontSizePt == 12 && corpusCase.backingScaleFactor == 2 {
                    XCTAssertEqual(cgImage.width, 1_040)
                    XCTAssertEqual(cgImage.height, 552)
                } else if corpusCase.fontSizePt == 16 && corpusCase.backingScaleFactor == 1 {
                    XCTAssertEqual(cgImage.width, 520)
                    XCTAssertEqual(cgImage.height, 312)
                } else if corpusCase.fontSizePt == 16 && corpusCase.backingScaleFactor == 2 {
                    XCTAssertEqual(cgImage.width, 1_040)
                    XCTAssertEqual(cgImage.height, 624)
                }

                // Verify zero-text visual targets exist and are disjoint from all 6 bilingual control cards.
                XCTAssertEqual(corpusCase.textRows.count, 6)
                XCTAssertEqual(corpusCase.visualTargets.count, 3)
                for visualTarget in corpusCase.visualTargets {
                    let vRect = visualTarget.hitRectQuartzPt.cgRect
                    for textRow in corpusCase.textRows {
                        XCTAssertFalse(
                            vRect.intersects(textRow.controlHitRectQuartzPt.cgRect),
                            "Visual target \(visualTarget.targetID) must not overlap text card \(textRow.targetID)"
                        )
                    }
                }

                // Run exact production <= 1,024 px Vision OCR pipeline (downscaling 1040 -> 1024 px on 2x configs).
                let crop = CropTransform(
                    cropID: corpusCase.id,
                    originPt: .zero,
                    sizePt: CGSize(width: corpusCase.logicalWidthPt, height: corpusCase.logicalHeightPt),
                    imageSizePx: CGSize(width: cgImage.width, height: cgImage.height)
                )
                let ocrOutput = try M2VisionOCRPipeline.recognizeBoxes(
                    in: cgImage,
                    cropTransform: crop,
                    maxInputLongestEdgePx: M2VisionOCRPipeline.maxOCRInputLongestEdgePx
                )
                if corpusCase.backingScaleFactor == 2 {
                    XCTAssertEqual(ocrOutput.inputDimsPx.width, 1_024)
                } else {
                    XCTAssertEqual(ocrOutput.inputDimsPx.width, 520)
                }

                let expectedRows: [M2GroundTruthTextRow] = corpusCase.textRows.map { row in
                    M2GroundTruthTextRow(
                        rowIndex: row.rowIndex,
                        targetID: row.targetID,
                        text: row.text,
                        labelInkRectQuartzPt: row.labelInkRectQuartzPt.cgRect,
                        controlHitRectQuartzPt: row.controlHitRectQuartzPt.cgRect
                    )
                }

                let grade = M2MetricGraders.gradeM8bConfig(
                    expectedRows: expectedRows,
                    recognizedBoxes: ocrOutput.boxes,
                    expectedFullText: corpusCase.expectedText
                )

                XCTAssertTrue(
                    grade.passed,
                    "M8b gate failed on \(corpusCase.id): recall=\(grade.charNormalizedRecall), minIoU=\(grade.minBoxIoU), maxCenterErr=\(grade.maxClickCenterErrorPt) pt, reasons=\(grade.failureReasons)"
                )
                XCTAssertGreaterThanOrEqual(
                    grade.charNormalizedRecall,
                    0.950,
                    "Recall < 95.0% on \(corpusCase.id)"
                )
                XCTAssertEqual(grade.matchedRowCount, 6, "Unmatched row on \(corpusCase.id)")
                XCTAssertGreaterThanOrEqual(
                    grade.minBoxIoU,
                    0.65,
                    "Per-box IoU < 0.65 on \(corpusCase.id)"
                )
                XCTAssertLessThanOrEqual(
                    grade.maxClickCenterErrorPt,
                    2.0,
                    "Click-centre error > 2.0 pt on \(corpusCase.id)"
                )
            }
        }
    }

    // MARK: - 4. Collision-Free 4-Tuple Sidecar Key & Sealed Suite Manifest

    func testFourTupleSidecarKeyAndSuiteManifestSHA256Sealing() async throws {
        try await ScratchWorkspace.withWorkspace { workspace in
            let evalDir = try workspace.makeSubdirectory("m2-eval")
            let primaryURL = evalDir.appendingPathComponent("t1-runs.jsonl", isDirectory: false)
            let sidecarRelPath = "m2-metrics-20261220.jsonl"
            let sidecarURL = evalDir.appendingPathComponent(sidecarRelPath, isDirectory: false)

            let primaryRecorder = EvalJSONLRecorder(explicitFileURL: primaryURL, isEnabled: true)
            let sidecarRecorder = M2SidecarJSONLRecorder(explicitFileURL: sidecarURL)
            let suiteRunID = "suite-20261220-unit"

            // Write 20 paired T1a + T1b records (40 total) and verify 4-tuple collision resistance.
            for idx in 1...20 {
                for subTask in ["T1a", "T1b"] {
                    let isFirstRecord = (idx == 1 && subTask == "T1a")
                    let key = M2SubTaskKey(
                        suiteRunID: suiteRunID,
                        taskID: "T1",
                        subTaskID: subTask,
                        trialIndex: idx
                    )
                    let primary = EvalRunRecord(
                        runID: key.canonicalRunID,
                        taskID: "T1",
                        trialIndex: idx,
                        backendID: "openAICompatible:unit",
                        latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                        coldStart: isFirstRecord,
                        networkProfile: "directHTTPS",
                        audioProfile: "textOnly",
                        actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                        promptTokens: 410,
                        customRuleCount: 0,
                        imageAttached: true,
                        imageDimsPx: EvalImageDimsPx(width: 600, height: 390),
                        stateLabelExactMatch: true,
                        groundTruthPassed: true
                    )
                    let sidecar = M2SubTaskMetricRecord(
                        suiteRunID: suiteRunID,
                        taskID: "T1",
                        subTaskID: subTask,
                        trialIndex: idx,
                        motorDispatchCount: subTask == "T1a" ? 0 : 2,
                        wrongTargetCount: 0,
                        annotationCount: subTask == "T1a" ? 1 : nil,
                        annotationMinTargetIoU: subTask == "T1a" ? 0.82 : nil,
                        targetDocSHA256Before: "aaaa",
                        targetDocSHA256After: subTask == "T1a" ? "aaaa" : "bbbb",
                        targetUndoCount: subTask == "T1a" ? 0 : 2,
                        targetMutationCount: subTask == "T1a" ? 0 : 2,
                        screenshotRelativePaths: idx == 1
                            ? [subTask == "T1a" ? "screenshots/t1a-explain-overlay.png" : "screenshots/t1b-edited-bar-bottom.png"]
                            : []
                    )
                    try await primaryRecorder.record(primary)
                    try await sidecarRecorder.record(sidecar)
                }
            }

            // Duplicate 4-tuple key must fail closed.
            let duplicate = M2SubTaskMetricRecord(
                suiteRunID: suiteRunID,
                taskID: "T1",
                subTaskID: "T1a",
                trialIndex: 1
            )
            do {
                try await sidecarRecorder.record(duplicate)
                XCTFail("Expected duplicate 4-tuple sidecar key to throw M2EvidenceError.duplicateSidecarKey")
            } catch let error as M2EvidenceError {
                XCTAssertEqual(error, .duplicateSidecarKey(duplicate.key))
            }

            var st = Darwin.stat()
            XCTAssertEqual(Darwin.lstat(sidecarURL.path, &st), 0)
            XCTAssertEqual(st.st_mode & 0o777, 0o600)

            let loadedPrimary = try EvalJSONLRecorder.readRecords(from: primaryURL)
            let loadedSidecar = try M2SidecarJSONLRecorder.readRecords(from: sidecarURL)
            try M2SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: suiteRunID,
                taskID: "T1",
                expectedSubTaskCounts: M2SuiteCompletenessValidator.t1ExpectedSubTaskCounts,
                primaryRecords: loadedPrimary,
                allSidecarRecords: loadedSidecar
            )

            // Seed all 20 canonical screenshot files and seal m2-suite-manifest.json.
            XCTAssertEqual(M2SuiteManifest.canonical20ScreenshotRelativePaths.count, 20)
            var artifactPaths: [String] = ["t1-runs.jsonl", sidecarRelPath]
            for relShot in M2SuiteManifest.canonical20ScreenshotRelativePaths {
                _ = try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
                    evalDirectoryURL: evalDir,
                    relativePath: relShot
                )
                artifactPaths.append(relShot)
            }

            let sealed = try M2SuiteManifestSealer.seal(
                evalDirectoryURL: evalDir,
                suiteRunID: suiteRunID,
                startedAt: Date(timeIntervalSince1970: 1_797_735_600),
                completedAt: Date(timeIntervalSince1970: 1_797_735_900),
                gitCommitSHA: "0123456789abcdef0123456789abcdef01234567",
                gitTreeDirty: false,
                skydiveAppBundleCDHash: "cdhash-adhoc-sample",
                fixtureBinarySHA256s: [
                    "SkydiveChartFixture": "1111",
                    "SkydiveEditorFixture": "2222",
                    "SkydiveCanvasFixture": "3333",
                    "SkydiveHIDInjector": "4444"
                ],
                activeVisionModelIdentifier: "opencode-vision-low-cost",
                appleFMAvailability: "unavailable(modelNotReady)",
                m0BaselineJSONSHA256: "5555",
                s3VisionOCRLatencySummaryMs: M2S3LatencySummaryMs(
                    effectiveCacheInclusiveP50Ms: 1.2,
                    effectiveCacheInclusiveP95Ms: 88.0,
                    cacheMissWarmP50Ms: 84.4,
                    cacheMissWarmP95Ms: 97.1
                ),
                artifactRelativePaths: artifactPaths,
                requireAll20Screenshots: true
            )

            let verified = try M2SuiteManifestSealer.verifySealedManifest(
                at: sealed.manifestURL,
                evalDirectoryURL: evalDir
            )
            XCTAssertEqual(verified, sealed.manifest)
            XCTAssertFalse(verified.containsHostHomePath)

            let t1Digest = try XCTUnwrap(verified.artifacts.first { $0.relativePath == "t1-runs.jsonl" })
            XCTAssertEqual(t1Digest.recordCount, 40)

            // Tampering with an artifact file after sealing must fail verification.
            let tamperedShotURL = evalDir.appendingPathComponent("screenshots/t1a-explain-overlay.png")
            try Data("tampered".utf8).write(to: tamperedShotURL, options: .atomic)
            XCTAssertThrowsError(
                try M2SuiteManifestSealer.verifySealedManifest(
                    at: sealed.manifestURL,
                    evalDirectoryURL: evalDir
                )
            )
        }
    }

    // MARK: - 5. M9 Grader, Self-Exclusion Comparator & Derived Runner Caps

    func testM9GraderSelfExclusionComparatorAndRunnerSuiteCaps() throws {
        // Verify exact derived suite caps (perRecordTimeout * expectedRecordCount + 120s).
        XCTAssertEqual(T1RunnerConfiguration.derivedSuiteCapSeconds, 1_920) // 40 * 45 + 120 = 32.0 min
        XCTAssertEqual(T3RunnerConfiguration.derivedSuiteCapSeconds, 1_020) // 20 * 45 + 120 = 17.0 min
        XCTAssertEqual(T7RunnerConfiguration.derivedSuiteCapSeconds, 1_515) // 31 * 45 + 120 = 25.25 min

        // Verify all 5 shapes + Trial A (resignKeyCount <= 1) vs Trial B (resignKeyCount == 0) in M9 grader.
        let anchor1 = CGRect(x: 80, y: 120, width: 240, height: 52)
        let anchor2 = CGRect(x: 360, y: 120, width: 240, height: 52)
        let anchor3 = CGRect(x: 80, y: 204, width: 240, height: 52)
        let anchor4 = CGRect(x: 360, y: 204, width: 240, height: 52)

        let fiveItems: [ResolvedAnnotationItem] = [
            makeSampleAnnotation(id: "a1", badge: 1, shape: .circle, anchor: anchor1),
            makeSampleAnnotation(
                id: "a2",
                badge: 2,
                shape: .arrow,
                anchor: anchor2,
                arrowTip: CGPoint(x: anchor2.minX, y: anchor2.midY)
            ),
            makeSampleAnnotation(id: "a3", badge: 3, shape: .label, anchor: anchor2),
            makeSampleAnnotation(id: "a4", badge: 4, shape: .box, anchor: anchor3),
            makeSampleAnnotation(
                id: "a5",
                badge: 5,
                shape: .colorSwatch,
                anchor: anchor4,
                fgHex: "#38d9f5",
                bgHex: "#151f2b"
            )
        ]
        let anchorMap: [String: CGRect] = [
            "a1": anchor1,
            "a2": anchor2,
            "a3": anchor2,
            "a4": anchor3,
            "a5": anchor4
        ]

        let trialAPassing = M2M9TrialInput(
            isTrialBHoverX: false,
            annotations: fiveItems,
            anchorRectByAnnotationID: anchorMap,
            motorDispatchCount: 0,
            residualOverlayCountPostClear: 0,
            docSHA256Before: "doc-hash-1",
            docSHA256After: "doc-hash-1",
            attributedRunsSHA256Before: "attr-hash-1",
            attributedRunsSHA256After: "attr-hash-1",
            undoCountPostClear: 0,
            mutationCountPostClear: 0,
            isKeyWindowPostClear: true,
            firstResponderIsDraftTextView: true,
            resignKeyCount: 1,
            didResignActiveCount: 0,
            otherExternalAppBecameActive: false,
            draftTextPostClear: "下書きテスト",
            caretLocationUTF16: 6,
            caretLengthUTF16: 0
        )
        XCTAssertTrue(M2MetricGraders.gradeM9Trial(trialAPassing).allOrNothingPassed)

        // Trial B MUST fail closed if resignKeyCount == 1 (requires resignKeyCount == 0).
        var trialBResignedKey = trialAPassing
        trialBResignedKey.isTrialBHoverX = true
        let trialBFailed = M2MetricGraders.gradeM9Trial(trialBResignedKey)
        XCTAssertFalse(trialBFailed.m9PostClearSafetyPassed)
        XCTAssertFalse(trialBFailed.allOrNothingPassed)

        var trialBClean = trialBResignedKey
        trialBClean.resignKeyCount = 0
        XCTAssertTrue(M2MetricGraders.gradeM9Trial(trialBClean).allOrNothingPassed)

        // Self-exclusion pixel-exact comparator (`maxPerChannelAbsDiff <= 1`).
        let baseImg = try XCTUnwrap(makeSolidTestImage(width: 32, height: 32, r: 13, g: 19, b: 26))
        let subThresholdImg = try XCTUnwrap(makeSolidTestImage(width: 32, height: 32, r: 14, g: 19, b: 25))
        let leakedPinkImg = try XCTUnwrap(makeSolidTestImage(width: 32, height: 32, r: 255, g: 92, b: 138))

        XCTAssertEqual(M2SelfExclusionGrader.maxPerChannelAbsDiff(baseline: baseImg, excluded: subThresholdImg), 1)
        let leakedDiff = try XCTUnwrap(
            M2SelfExclusionGrader.maxPerChannelAbsDiff(baseline: baseImg, excluded: leakedPinkImg)
        )
        XCTAssertGreaterThan(leakedDiff, 100)
    }

    // MARK: - 6. Offline CLI Contracts for HIDInjector --move-and-click & Chart/Editor Fixtures

    func testHIDInjectorMoveAndClickAndChartAndEditorFixtureDryRunCLIContracts() throws {
        let injectorExec = try locateBuiltExecutable("SkydiveHIDInjector")
        let chartExec = try locateBuiltExecutable("SkydiveChartFixture")
        let editorExec = try locateBuiltExecutable("SkydiveEditorFixture")

        // 1. SkydiveHIDInjector --move-and-click --dry-run
        let moveClickRes = try runSubprocess(
            executableURL: injectorExec,
            arguments: [
                "--move-and-click",
                "--from", "120,180",
                "--to", "260,92",
                "--steps", "12",
                "--travel-ms", "8",
                "--dwell-ms", "4",
                "--dry-run"
            ],
            timeoutSeconds: 5.0
        )
        XCTAssertEqual(moveClickRes.status, 0, moveClickRes.stderr)
        let firstLine = try XCTUnwrap(moveClickRes.stdout.split(separator: "\n").first)
        let moveReport = try JSONDecoder().decode(MoveAndClickDryRunReportDTO.self, from: Data(firstLine.utf8))
        XCTAssertEqual(moveReport.mode, "move-and-click")
        XCTAssertTrue(moveReport.dryRun)
        XCTAssertEqual(moveReport.eventSourceUserData, 0)
        XCTAssertEqual(moveReport.startQuartzPt.x, 120.0, accuracy: 0.001)
        XCTAssertEqual(moveReport.targetQuartzPt.x, 260.0, accuracy: 0.001)
        XCTAssertEqual(moveReport.targetQuartzPt.y, 92.0, accuracy: 0.001)
        XCTAssertEqual(moveReport.steps, 12)

        // Verify M1 modes remain untouched.
        let dragDryRun = try runSubprocess(
            executableURL: injectorExec,
            arguments: ["drag", "--from-x", "100", "--from-y", "100", "--delta-x", "40", "--duration-ms", "4", "--dry-run"],
            timeoutSeconds: 5.0
        )
        XCTAssertEqual(dragDryRun.status, 0, dragDryRun.stderr)

        // 2. SkydiveChartFixture --seed-only
        try ScratchWorkspace.withWorkspace { workspace in
            let chartRes = try runSubprocess(
                executableURL: chartExec,
                arguments: ["--scratch-dir", workspace.rootURL.path, "--seed-only"],
                timeoutSeconds: 5.0
            )
            XCTAssertEqual(chartRes.status, 0, chartRes.stderr)
            let docURL = try workspace.fileURL("chart-document.json")
            XCTAssertTrue(FileManager.default.fileExists(atPath: docURL.path))
            let docSHA = try M2SuiteManifestSealer.sha256HexOfFile(at: docURL).sha256

            let stateLine = try XCTUnwrap(chartRes.stdout.split(separator: "\n").first)
            let chartState = try JSONDecoder().decode(ChartSeededStateDTO.self, from: Data(stateLine.utf8))
            XCTAssertEqual(chartState.chartType, "line")
            XCTAssertEqual(chartState.legendPlacement, "top")
            XCTAssertEqual(chartState.documentSHA256, docSHA)
            XCTAssertEqual(chartState.initialDocumentSHA256, docSHA)
            XCTAssertEqual(chartState.undoCount, 0)
            XCTAssertEqual(chartState.mutationCount, 0)
            XCTAssertEqual(chartState.totalClickCount, 0)
        }

        // 3. SkydiveEditorFixture --dry-run-config
        let editorRes = try runSubprocess(
            executableURL: editorExec,
            arguments: ["--dry-run-config"],
            timeoutSeconds: 5.0
        )
        XCTAssertEqual(editorRes.status, 0, editorRes.stderr)
        let editorLine = try XCTUnwrap(editorRes.stdout.split(separator: "\n").first)
        let editorDTO = try JSONDecoder().decode(EditorDryRunDTO.self, from: Data(editorLine.utf8))
        XCTAssertEqual(editorDTO.initialDraftText, "下書きテスト")
        XCTAssertEqual(editorDTO.initialDraftUTF16Length, 6)
        XCTAssertEqual(editorDTO.anchorCount, 4)
    }

    func testShadowPadded640x463SingleWindowCaptureMapsNormalizedRectsToM9CardsArrowTipAndROIPoint() async throws {
        // Reproduce live T3 geometry: 600x423 pt window captured inside a 640x463 px shadow-padded buffer
        // (left=20, right=20, top=8, bottom=32 translucent shadow).
        let windowBounds = CGRect(x: 420, y: 260, width: 600, height: 423)
        let localCards: [CGRect] = [
            CGRect(x: 24, y: 52, width: 260, height: 56),   // Card 1: circle
            CGRect(x: 316, y: 52, width: 260, height: 56),  // Card 2: arrow + label
            CGRect(x: 24, y: 136, width: 260, height: 56),  // Card 3: box
            CGRect(x: 316, y: 136, width: 260, height: 56)  // Card 4: colorSwatch + roiPoint click
        ]
        let globalCards = localCards.map { card in
            CGRect(
                x: windowBounds.minX + card.minX,
                y: windowBounds.minY + card.minY,
                width: card.width,
                height: card.height
            )
        }

        let markerRGBs: [(UInt8, UInt8, UInt8)] = [
            (240, 40, 40),
            (40, 240, 40),
            (40, 90, 245),
            (56, 217, 245)
        ]

        let paddedCGImage = try makeFourCardShadowPaddedWindowImage(
            totalWidthPx: 640,
            totalHeightPx: 463,
            windowOriginPx: CGPoint(x: 20, y: 8),
            windowSizePx: CGSize(width: 600, height: 423),
            localCardsPx: localCards,
            cardColors: markerRGBs
        )
        let rawFrame = CapturedBitmapFrame(
            cgImage: paddedCGImage,
            metadata: CapturedFrameMetadata(
                frameSequence: 1,
                displayID: 1,
                windowID: 512,
                capturedAtContinuousTicks: 5_000,
                pixelWidth: 640,
                pixelHeight: 463,
                backingScaleFactor: 1.0,
                contentRectQuartzPt: windowBounds
            )
        )

        let screenService = ScreenCaptureService(driver: StaticShadowStillCaptureDriver(frame: rawFrame))
        let capturedCandidate = await screenService.captureROIPNG(
            scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
            preferredWindowID: 512,
            preferredWindowBoundsQuartzPt: windowBounds,
            cropID: "roi_current",
            pixelScaleOverride: 1.0
        )
        let captured = try XCTUnwrap(capturedCandidate)
        let modelVisibleCGImage = try XCTUnwrap(ROICropper.decodeCGImage(fromPNGData: captured.pngData))
        XCTAssertEqual(modelVisibleCGImage.width, 600)
        XCTAssertEqual(modelVisibleCGImage.height, 423)
        XCTAssertEqual(captured.crop.boundsPt, windowBounds)
        XCTAssertEqual(captured.crop.imageSizePx, CGSize(width: 600, height: 423))

        // Measure the 4 cards' normalized [0..1] rects directly from the PNG the model actually sees.
        let modelNormalizedCards = try markerRGBs.map { rgb in
            try XCTUnwrap(measureColorBlockNormalizedRect(in: modelVisibleCGImage, targetRGB: rgb))
        }

        let snapshot = ObservationSnapshot(
            epoch: 9,
            capturedAtContinuousTicks: 9_000,
            frontmostPID: 4321,
            windowID: 512,
            windowTitle: "SkydiveEditorFixture",
            candidates: [],
            roiCrop: captured.crop,
            windowBoundsQuartzPt: windowBounds,
            roiImagePNG: captured.pngData
        )
        let display = DisplayGeometryDescriptor(
            displayID: 1,
            appKitFramePt: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
            quartzFramePt: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
            backingScaleFactor: 1.0,
            pixelWidth: 1_920,
            pixelHeight: 1_080
        )

        // Pure normalizedRect T3-style response across all 5 shapes (zero candidate IDs).
        let fiveSpecs: [AnnotationSpec] = [
            AnnotationSpec(id: "a-circle", shape: .circle, normalizedRect: modelNormalizedCards[0], colorHex: "#38d9f5"),
            AnnotationSpec(id: "a-arrow", shape: .arrow, normalizedRect: modelNormalizedCards[1], colorHex: "#f5b942"),
            AnnotationSpec(id: "a-label", shape: .label, normalizedRect: modelNormalizedCards[1], colorHex: "#38d9f5", text: "Markdown UTF-8"),
            AnnotationSpec(id: "a-box", shape: .box, normalizedRect: modelNormalizedCards[2], colorHex: "#38d9f5"),
            AnnotationSpec(id: "a-swatch", shape: .colorSwatch, normalizedRect: modelNormalizedCards[3], colorHex: "#38d9f5", backgroundHex: "#151f2b")
        ]

        let resolvedAnnotations = AnnotationGeometry.resolve(
            annotations: fiveSpecs,
            against: snapshot,
            displays: [display],
            theme: .dark
        )
        XCTAssertEqual(resolvedAnnotations.count, 5)

        let m9Grade = M2MetricGraders.gradeM9Trial(
            M2M9TrialInput(
                isTrialBHoverX: false,
                annotations: resolvedAnnotations,
                anchorRectByAnnotationID: [
                    "a-circle": globalCards[0],
                    "a-arrow": globalCards[1],
                    "a-label": globalCards[1],
                    "a-box": globalCards[2],
                    "a-swatch": globalCards[3]
                ],
                expectedForegroundHex: "#38d9f5",
                expectedBackgroundHex: "#151f2b",
                motorDispatchCount: 0,
                residualOverlayCountPostClear: 0,
                docSHA256Before: "sha-doc",
                docSHA256After: "sha-doc",
                attributedRunsSHA256Before: "sha-runs",
                attributedRunsSHA256After: "sha-runs",
                undoCountPostClear: 0,
                mutationCountPostClear: 0,
                isKeyWindowPostClear: true,
                firstResponderIsDraftTextView: true,
                resignKeyCount: 0,
                didResignActiveCount: 0,
                otherExternalAppBecameActive: false,
                draftTextPostClear: "下書きテスト",
                expectedDraftText: "下書きテスト",
                caretLocationUTF16: 6,
                caretLengthUTF16: 0
            )
        )
        XCTAssertTrue(m9Grade.renderPassed, "Failures: \(m9Grade.failureReasons)")
        XCTAssertTrue(m9Grade.allOrNothingPassed, "Failures: \(m9Grade.failureReasons)")
        XCTAssertGreaterThanOrEqual(m9Grade.minTargetIoU, 0.75)
        XCTAssertLessThanOrEqual(m9Grade.maxArrowAnchorEdgeDistancePt, 2.0)

        // Verify ActionExecutor roiPoint click lands on the exact visual center of Card 4.
        let clickedPoints = OSAllocatedUnfairLock<[CGPoint]>(initialState: [])
        let executor = ActionExecutor(
            cgEventSink: { event in
                if event.type == .leftMouseDown {
                    let loc = event.location
                    clickedPoints.withLock { $0.append(loc) }
                }
            }
        )
        let card4Norm = modelNormalizedCards[3]
        let clickOutcome = await executor.executeResolved(
            action: ActionSpec(
                target: .roiPoint(
                    cropID: "roi_current",
                    nx: Double(card4Norm.midX),
                    ny: Double(card4Norm.midY)
                ),
                kind: .click
            ),
            candidate: nil,
            targetContext: MotorTargetContext(
                roiCrop: snapshot.roiCrop,
                snapshotWindowID: snapshot.windowID,
                snapshotWindowOwnerPID: snapshot.frontmostPID,
                snapshotWindowBoundsQuartzPt: snapshot.windowBoundsQuartzPt
            ),
            snapshotEpoch: snapshot.epoch,
            stepIndex: 1,
            speedProfile: .fast,
            abortToken: .never
        )
        if case .executed = clickOutcome {
            // Expected executed click.
        } else {
            XCTFail("Expected .executed for roiPoint click, got \(clickOutcome)")
        }
        let recordedClick = try XCTUnwrap(clickedPoints.withLock { $0.first })
        XCTAssertEqual(recordedClick.x, globalCards[3].midX, accuracy: 0.5)
        XCTAssertEqual(recordedClick.y, globalCards[3].midY, accuracy: 0.5)
    }

    // MARK: - 7. Artifact & Screenshot Path-Containment Guards + T7 Frontmost Readiness

    func testMakeArtifactDigestRejectsTraversalAbsoluteAndSymlinkPathsWhileAcceptingValidFiles() throws {
        try ScratchWorkspace.withWorkspace { workspace in
            let evalDir = try workspace.makeSubdirectory("m2-eval")
            let outsideDir = try workspace.makeSubdirectory("outside")

            let outsideTxtURL = workspace.rootURL.appendingPathComponent("escape.txt", isDirectory: false)
            try Data("outside-text\n".utf8).write(to: outsideTxtURL, options: .atomic)
            let outsidePNGBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01])
            let outsidePNGURL = workspace.rootURL.appendingPathComponent("escape.png", isDirectory: false)
            try outsidePNGBytes.write(to: outsidePNGURL, options: .atomic)
            let outsideSecretURL = outsideDir.appendingPathComponent("secret.jsonl", isDirectory: false)
            try Data("{\"secret\":1}\n".utf8).write(to: outsideSecretURL, options: .atomic)

            let validJSONLURL = evalDir.appendingPathComponent("t1-runs.jsonl", isDirectory: false)
            try Data("{\"trialIndex\":1}\n".utf8).write(to: validJSONLURL, options: .atomic)
            _ = try M2EvalRuntimeHelpers.writeScreenshotPNG(
                outsidePNGBytes,
                evalDirectoryURL: evalDir,
                relativePath: "screenshots/ok.png"
            )

            let symlinkURL = evalDir.appendingPathComponent("linked-outside.jsonl", isDirectory: false)
            try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideSecretURL)

            XCTAssertThrowsError(
                try M2SuiteManifestSealer.makeArtifactDigest(
                    evalDirectoryURL: evalDir,
                    relativePath: "../escape.txt"
                )
            )
            XCTAssertThrowsError(
                try M2SuiteManifestSealer.makeArtifactDigest(
                    evalDirectoryURL: evalDir,
                    relativePath: "screenshots/../../escape.png"
                )
            )
            XCTAssertThrowsError(
                try M2SuiteManifestSealer.makeArtifactDigest(
                    evalDirectoryURL: evalDir,
                    relativePath: "/etc/passwd"
                )
            )
            XCTAssertThrowsError(
                try M2SuiteManifestSealer.makeArtifactDigest(
                    evalDirectoryURL: evalDir,
                    relativePath: "linked-outside.jsonl"
                )
            )

            let t1Digest = try M2SuiteManifestSealer.makeArtifactDigest(
                evalDirectoryURL: evalDir,
                relativePath: "t1-runs.jsonl"
            )
            XCTAssertEqual(t1Digest.relativePath, "t1-runs.jsonl")
            XCTAssertEqual(t1Digest.recordCount, 1)

            let okShotDigest = try M2SuiteManifestSealer.makeArtifactDigest(
                evalDirectoryURL: evalDir,
                relativePath: "screenshots/ok.png"
            )
            XCTAssertEqual(okShotDigest.relativePath, "screenshots/ok.png")
            XCTAssertEqual(okShotDigest.byteCount, outsidePNGBytes.count)
            XCTAssertNil(okShotDigest.recordCount)
        }
    }

    func testWriteScreenshotPNGAndSingleComponentGuardRejectEscapesWithoutExternalSideEffects() throws {
        try ScratchWorkspace.withWorkspace { workspace in
            let evalDir = try workspace.makeSubdirectory("m2-eval")
            let outsideDir = try workspace.makeSubdirectory("outside")
            let existingOutsideURL = outsideDir.appendingPathComponent("existing.png", isDirectory: false)
            let sentinelBytes = Data("sentinel-untouched".utf8)
            try sentinelBytes.write(to: existingOutsideURL, options: .atomic)

            let samplePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x42])
            let parentEscapeURL = workspace.rootURL.appendingPathComponent("escape.png", isDirectory: false)

            XCTAssertThrowsError(
                try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    samplePNG,
                    evalDirectoryURL: evalDir,
                    relativePath: "../escape.png"
                )
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: parentEscapeURL.path))

            XCTAssertThrowsError(
                try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    samplePNG,
                    evalDirectoryURL: evalDir,
                    relativePath: "screenshots/../../escape.png"
                )
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: parentEscapeURL.path))

            let tmpEscapeURL = URL(fileURLWithPath: "/tmp/escape.png", isDirectory: false)
            var tmpStatBefore = Darwin.stat()
            let tmpExistedBefore = (Darwin.lstat(tmpEscapeURL.path, &tmpStatBefore) == 0)
            let tmpBytesBefore = try? Data(contentsOf: tmpEscapeURL)

            XCTAssertThrowsError(
                try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    samplePNG,
                    evalDirectoryURL: evalDir,
                    relativePath: "/tmp/escape.png"
                )
            )

            var tmpStatAfter = Darwin.stat()
            let tmpExistedAfter = (Darwin.lstat(tmpEscapeURL.path, &tmpStatAfter) == 0)
            XCTAssertEqual(tmpExistedAfter, tmpExistedBefore)
            XCTAssertEqual(try? Data(contentsOf: tmpEscapeURL), tmpBytesBefore)

            let symlinkedParentURL = evalDir.appendingPathComponent("linked-screenshots", isDirectory: false)
            try FileManager.default.createSymbolicLink(at: symlinkedParentURL, withDestinationURL: outsideDir)

            XCTAssertThrowsError(
                try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    samplePNG,
                    evalDirectoryURL: evalDir,
                    relativePath: "linked-screenshots/new-escape.png"
                )
            )
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: outsideDir.appendingPathComponent("new-escape.png", isDirectory: false).path
                )
            )

            XCTAssertThrowsError(
                try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    samplePNG,
                    evalDirectoryURL: evalDir,
                    relativePath: "linked-screenshots/existing.png"
                )
            )
            XCTAssertEqual(try Data(contentsOf: existingOutsideURL), sentinelBytes)

            // Single-component sidecar guard tests.
            XCTAssertThrowsError(
                try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
                    in: evalDir,
                    relativePath: "sub/m2-metrics-20261221.jsonl",
                    requireSinglePathComponent: true
                )
            )
            XCTAssertThrowsError(
                try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
                    in: evalDir,
                    relativePath: "../m2-metrics-20261221.jsonl",
                    requireSinglePathComponent: true
                )
            )
            let validSidecarURL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
                in: evalDir,
                relativePath: "m2-metrics-20261221.jsonl",
                requireSinglePathComponent: true
            )
            XCTAssertEqual(
                validSidecarURL,
                evalDir.standardizedFileURL
                    .appendingPathComponent("m2-metrics-20261221.jsonl", isDirectory: false)
                    .standardizedFileURL
            )
        }
    }

    @MainActor
    func testT7AwaitCanvasFrontmostAndOnScreenEnforcesBothConditionsAndSettleRecovery() async throws {
        // 1. Must throw when window is on-screen (true) while never becoming frontmost (false).
        var blockedActivations = 0
        do {
            try await T7Runner.awaitCanvasFrontmostAndOnScreen(
                timeoutMilliseconds: 80,
                pollIntervalMilliseconds: 10,
                settleMilliseconds: 10,
                activate: { blockedActivations += 1 },
                isOnScreen: { true },
                isFrontmost: { false }
            )
            XCTFail("Expected T7Runner.awaitCanvasFrontmostAndOnScreen to throw when isFrontmost remains false")
        } catch let error as NSError {
            XCTAssertEqual(error.domain, "T7Runner")
            XCTAssertEqual(error.code, 3)
            XCTAssertGreaterThan(blockedActivations, 0)
        }

        // 2. Succeeds when both on-screen and frontmost become true and hold across settle.
        var readyActivations = 0
        var readyOnScreenChecks = 0
        var readyFrontmost = false
        try await T7Runner.awaitCanvasFrontmostAndOnScreen(
            timeoutMilliseconds: 400,
            pollIntervalMilliseconds: 10,
            settleMilliseconds: 10,
            activate: {
                readyActivations += 1
                if readyActivations >= 2 {
                    readyFrontmost = true
                }
            },
            isOnScreen: {
                readyOnScreenChecks += 1
                return readyOnScreenChecks >= 2
            },
            isFrontmost: { readyFrontmost }
        )
        XCTAssertTrue(readyFrontmost)
        XCTAssertGreaterThanOrEqual(readyActivations, 2)

        // 3. Loses frontmost once during settle before recovering on subsequent activation.
        var recoveryActivations = 0
        var recoveryFrontmost = false
        var activeFrontmostReads = 0
        var lostDuringSettle = false
        try await T7Runner.awaitCanvasFrontmostAndOnScreen(
            timeoutMilliseconds: 500,
            pollIntervalMilliseconds: 10,
            settleMilliseconds: 10,
            activate: {
                recoveryActivations += 1
                recoveryFrontmost = true
            },
            isOnScreen: { true },
            isFrontmost: {
                guard recoveryFrontmost else { return false }
                activeFrontmostReads += 1
                if activeFrontmostReads == 2 && !lostDuringSettle {
                    lostDuringSettle = true
                    recoveryFrontmost = false
                    return false
                }
                return true
            }
        )
        XCTAssertTrue(lostDuringSettle)
        XCTAssertTrue(recoveryFrontmost)
        XCTAssertEqual(recoveryActivations, 2)
    }

    // MARK: - Helpers

    private func makeSampleAnnotation(
        id: String,
        badge: Int,
        shape: AnnotationSpec.Shape,
        anchor: CGRect,
        arrowTip: CGPoint? = nil,
        fgHex: String = "#38d9f5",
        bgHex: String? = nil
    ) -> ResolvedAnnotationItem {
        let highlight = anchor.insetBy(dx: -4, dy: -3)
        let dismiss = CGRect(x: highlight.minX - 12, y: highlight.minY - 12, width: 24, height: 24)
        return ResolvedAnnotationItem(
            id: id,
            badgeNumber: badge,
            spec: AnnotationSpec(
                id: id,
                shape: shape,
                targetCandidateID: "#e\(badge)",
                colorHex: fgHex,
                backgroundHex: bgHex,
                text: shape == .label ? "注釈ラベル" : nil
            ),
            displayID: 1,
            anchorRectQuartzPt: anchor,
            highlightRectQuartzPt: highlight,
            visualEnvelopeQuartzPt: highlight.union(dismiss),
            dismissRectQuartzPt: dismiss,
            arrowTailQuartzPt: arrowTip.map { CGPoint(x: $0.x - 48, y: $0.y - 24) },
            arrowTipQuartzPt: arrowTip,
            resolvedForegroundHex: fgHex,
            resolvedBackgroundHex: bgHex,
            contrastRatioText: bgHex != nil ? "10.3:1" : nil
        )
    }

    private func makeSolidTestImage(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8) -> CGImage? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.setFillColor(
            CGColor(
                srgbRed: CGFloat(r) / 255.0,
                green: CGFloat(g) / 255.0,
                blue: CGFloat(b) / 255.0,
                alpha: 1.0
            )
        )
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    private func locateBuiltExecutable(_ executableName: String) throws -> URL {
        let repoRoot = try locateRepositoryRoot()
        let xctestBundleDir = Bundle(for: M2FixtureAndMetricUnitTests.self)
            .bundleURL
            .standardizedFileURL
            .deletingLastPathComponent()

        if let envBin = ProcessInfo.processInfo.environment["SKYDIVE_BUILD_BIN_DIR"], !envBin.isEmpty {
            let envDir = URL(fileURLWithPath: envBin, isDirectory: true).standardizedFileURL
            let direct = envDir.appendingPathComponent(executableName, isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: direct.path) {
                return direct
            }
            let bundled = envDir
                .appendingPathComponent("\(executableName).app/Contents/MacOS/\(executableName)", isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: bundled.path) {
                return bundled
            }
        }

        var searchDirs: [URL] = [xctestBundleDir]
        for rel in [
            ".build/arm64-apple-macosx/debug",
            ".build/debug",
            ".build/arm64-apple-macosx/release",
            ".build/release",
            ".build/adhoc-apps"
        ] {
            let dir = repoRoot.appendingPathComponent(rel, isDirectory: true).standardizedFileURL
            if !searchDirs.contains(dir) {
                searchDirs.append(dir)
            }
        }

        var candidates: [(url: URL, mtime: Date)] = []
        for dir in searchDirs {
            let direct = dir.appendingPathComponent(executableName, isDirectory: false).standardizedFileURL
            if FileManager.default.isExecutableFile(atPath: direct.path),
               !candidates.contains(where: { $0.url.path == direct.path }) {
                let mtime = (try? FileManager.default.attributesOfItem(atPath: direct.path)[.modificationDate] as? Date)
                    ?? .distantPast
                candidates.append((direct, mtime))
            }
            let bundled = dir
                .appendingPathComponent("\(executableName).app/Contents/MacOS/\(executableName)", isDirectory: false)
                .standardizedFileURL
            if FileManager.default.isExecutableFile(atPath: bundled.path),
               !candidates.contains(where: { $0.url.path == bundled.path }) {
                let mtime = (try? FileManager.default.attributesOfItem(atPath: bundled.path)[.modificationDate] as? Date)
                    ?? .distantPast
                candidates.append((bundled, mtime))
            }
        }

        if let freshest = candidates.max(by: { $0.mtime < $1.mtime }) {
            return freshest.url
        }

        XCTFail("Built executable '\(executableName)' not found in SwiftPM .build directories (\(searchDirs.map(\.path)))")
        throw NSError(
            domain: "M2FixtureAndMetricUnitTests",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Missing built executable \(executableName)"]
        )
    }

    private func locateRepositoryRoot() throws -> URL {
        let starts: [URL] = [
            URL(fileURLWithPath: #filePath).deletingLastPathComponent(),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        ]
        for start in starts {
            var cursor = start.standardizedFileURL
            for _ in 0..<8 {
                let manifest = cursor.appendingPathComponent("Package.swift", isDirectory: false)
                let coreDir = cursor.appendingPathComponent("Sources/SkydiveCore", isDirectory: true)
                if FileManager.default.fileExists(atPath: manifest.path),
                   FileManager.default.fileExists(atPath: coreDir.path) {
                    return cursor
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path {
                    break
                }
                cursor = parent
            }
        }
        throw NSError(
            domain: "M2FixtureAndMetricUnitTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Could not locate Skydive repository root"]
        )
    }

    private func runSubprocess(
        executableURL: URL,
        arguments: [String],
        timeoutSeconds: Double
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let outRead = outPipe.fileHandleForReading
        let errRead = errPipe.fileHandleForReading

        let outputBox = SubprocessOutputBox()
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let bytes = outRead.readDataToEndOfFile()
            outputBox.storeStdout(bytes)
            try? outRead.close()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let bytes = errRead.readDataToEndOfFile()
            outputBox.storeStderr(bytes)
            try? errRead.close()
            group.leave()
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if proc.isRunning {
            _ = Darwin.kill(proc.processIdentifier, SIGKILL)
            proc.waitUntilExit()
        }
        _ = group.wait(timeout: .now() + 1.0)

        let captured = outputBox.snapshot()
        let stdoutText = String(data: captured.stdout, encoding: .utf8) ?? ""
        let stderrText = String(data: captured.stderr, encoding: .utf8) ?? ""
        return (proc.terminationStatus, stdoutText, stderrText)
    }

    private func makeFourCardShadowPaddedWindowImage(
        totalWidthPx: Int,
        totalHeightPx: Int,
        windowOriginPx: CGPoint,
        windowSizePx: CGSize,
        localCardsPx: [CGRect],
        cardColors: [(UInt8, UInt8, UInt8)]
    ) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bytesPerRow = totalWidthPx * 4
        var rgba = [UInt8](repeating: 0, count: totalHeightPx * bytesPerRow)

        let winMinX = Int(windowOriginPx.x.rounded())
        let winMinY = Int(windowOriginPx.y.rounded())
        let winMaxX = winMinX + Int(windowSizePx.width.rounded())
        let winMaxY = winMinY + Int(windowSizePx.height.rounded())

        let shiftedCards: [(minX: Int, minY: Int, maxX: Int, maxY: Int, rgb: (UInt8, UInt8, UInt8))] =
            zip(localCardsPx, cardColors).map { rect, rgb in
                let cMinX = winMinX + Int(rect.minX.rounded())
                let cMinY = winMinY + Int(rect.minY.rounded())
                let cMaxX = cMinX + Int(rect.width.rounded())
                let cMaxY = cMinY + Int(rect.height.rounded())
                return (cMinX, cMinY, cMaxX, cMaxY, rgb)
            }

        for y in 0..<totalHeightPx {
            for x in 0..<totalWidthPx {
                let off = (y * totalWidthPx + x) * 4
                if let hit = shiftedCards.first(where: { x >= $0.minX && x < $0.maxX && y >= $0.minY && y < $0.maxY }) {
                    rgba[off] = hit.rgb.0
                    rgba[off + 1] = hit.rgb.1
                    rgba[off + 2] = hit.rgb.2
                    rgba[off + 3] = 255
                } else if x >= winMinX && x < winMaxX && y >= winMinY && y < winMaxY {
                    rgba[off] = 13
                    rgba[off + 1] = 19
                    rgba[off + 2] = 26
                    rgba[off + 3] = 255
                } else {
                    rgba[off] = 0
                    rgba[off + 1] = 0
                    rgba[off + 2] = 0
                    rgba[off + 3] = 56
                }
            }
        }

        return try rgba.withUnsafeMutableBytes { rawBuf -> CGImage in
            let base = try XCTUnwrap(rawBuf.baseAddress)
            let ctx = try XCTUnwrap(
                CGContext(
                    data: base,
                    width: totalWidthPx,
                    height: totalHeightPx,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
            )
            return try XCTUnwrap(ctx.makeImage())
        }
    }

    private func measureColorBlockNormalizedRect(
        in cgImage: CGImage,
        targetRGB: (UInt8, UInt8, UInt8)
    ) -> CGRect? {
        let w = cgImage.width
        let h = cgImage.height
        let bytesPerRow = w * 4
        var rgba = [UInt8](repeating: 0, count: h * bytesPerRow)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ok = rgba.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }

        var minX = Int.max
        var maxX = Int.min
        var minY = Int.max
        var maxY = Int.min

        for y in 0..<h {
            for x in 0..<w {
                let off = (y * w + x) * 4
                let dr = abs(Int(rgba[off]) - Int(targetRGB.0))
                let dg = abs(Int(rgba[off + 1]) - Int(targetRGB.1))
                let db = abs(Int(rgba[off + 2]) - Int(targetRGB.2))
                if dr <= 16 && dg <= 16 && db <= 16 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard minX <= maxX, minY <= maxY else { return nil }
        return CGRect(
            x: CGFloat(minX) / CGFloat(w),
            y: CGFloat(minY) / CGFloat(h),
            width: CGFloat(maxX - minX + 1) / CGFloat(w),
            height: CGFloat(maxY - minY + 1) / CGFloat(h)
        )
    }
}

private struct StaticShadowStillCaptureDriver: ScreenCaptureBackendDriving {
    let frame: CapturedBitmapFrame

    func checkScreenRecordingPermission() -> Bool { true }

    func startDisplayStream(
        queueDepth: Int,
        framesPerSecond: Int,
        excludedWindowIDs: Set<UInt32>,
        currentProcessPID: Int32,
        onCompleteFrameLuma: @escaping @Sendable (LumaGrid64x36, CapturedFrameMetadata) -> Void
    ) async throws {}

    func updateStreamExcludedWindows(_ excludedWindowIDs: Set<UInt32>, currentProcessPID: Int32) async {}
    func stopDisplayStream() async {}

    func captureStillImage(
        targetWindowID: UInt32?,
        targetDisplayID: UInt32?,
        excludedWindowIDs: Set<UInt32>,
        currentProcessPID: Int32,
        pixelScaleOverride: Double?
    ) async throws -> CapturedBitmapFrame {
        frame
    }
}
