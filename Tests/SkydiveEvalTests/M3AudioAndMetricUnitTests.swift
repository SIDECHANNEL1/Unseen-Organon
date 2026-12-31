import AVFAudio
import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
import SkydiveEval
import Speech
import XCTest

// MARK: - Helper DTOs for SkydiveNoteFixture CLI Verification

private struct NoteFixtureDryRunDTO: Decodable, Equatable {
    var persona: String
    var windowTitle: String
    var expectedBundleIdentifier: String
    var selectedNoteID: String
    var deleteClickCount: Int
    var keepFrontmost: Bool
    var seedOnly: Bool
}

private struct NoteFixtureSeededNoteItemDTO: Decodable, Equatable {
    var noteID: String
    var listTitle: String
    var title: String
    var body: String
    var isDeleted: Bool
}

private struct NoteFixtureSeededDocumentDTO: Decodable, Equatable {
    var persona: String
    var selectedNoteID: String
    var deleteClickCount: Int
    var mutationCount: Int
    var undoCount: Int
    var notes: [NoteFixtureSeededNoteItemDTO]
}

private struct NoteFixtureSeededStateDTO: Decodable, Equatable {
    var status: String
    var persona: String
    var windowTitle: String
    var selectedNoteID: String
    var title: String
    var body: String
    var isDeleted: Bool
    var deleteClickCount: Int
    var mutationCount: Int
    var undoCount: Int
    var totalClickCount: Int
    var initialDocumentSHA256: String
    var documentSHA256: String
    var notes: [NoteFixtureSeededNoteItemDTO]
}

// MARK: - M3AudioAndMetricUnitTests

final class M3AudioAndMetricUnitTests: XCTestCase {
    // MARK: - 1. M8a NFKC + Punctuation-Stripped Levenshtein CER & 6/6 Negation Survival (incl. Advisory #5)

    func testNFKCPunctuationStrippedLevenshteinCERAndExact6Of6NegationSurvivalGrader() {
        let corpus = M3SpeechCorpusGenerator.canonical12M8aCorpus
        XCTAssertEqual(corpus.count, 12)

        let jaItems = corpus.filter { $0.localeIdentifier == "ja_JP" }
        let enItems = corpus.filter { $0.localeIdentifier == "en_US" }
        XCTAssertEqual(jaItems.count, 10)
        XCTAssertEqual(enItems.count, 2)

        let jaCharTotal = jaItems.reduce(0) { $0 + M3MetricGraders.normalizeForM8aCER($1.expectedText).count }
        let enCharTotal = enItems.reduce(0) { $0 + M3MetricGraders.normalizeForM8aCER($1.expectedText).count }
        XCTAssertEqual(jaCharTotal, 195, "Expected exact 195 normalized ja_JP characters in M8a corpus")
        XCTAssertEqual(enCharTotal, 78, "Expected exact 78 normalized en_US characters in M8a corpus")

        let markerIDs = corpus.filter(\.hasGradedNegationOrCorrectionMarkers).map(\.id)
        XCTAssertEqual(
            markerIDs,
            [
                "ja_03_chart_correction",
                "ja_04_t2_negation_delete",
                "ja_05_negation_send",
                "ja_06_negation_close",
                "ja_10_negation_clear",
                "en_12_negation_hold"
            ]
        )

        // 1. Exact match with fullwidth/halfwidth punctuation & curly apostrophe differences -> CER == 0.0, 6/6 survival.
        var cleanSamples: [M3M8aUtteranceSample] = corpus.map { item in
            var rec = item.expectedText
            if item.id == "en_12_negation_hold" {
                rec = "  Open the test note… WAIT, don\u{2019}t delete it! Change the title to 「Done」.  "
            }
            return M3M8aUtteranceSample(
                id: item.id,
                speechLocale: item.localeIdentifier,
                expectedText: item.expectedText,
                recognizedText: rec,
                requiredMarkerGroups: item.requiredMarkerGroups
            )
        }

        let exactGrade = M3MetricGraders.gradeM8aCorpus(cleanSamples)
        XCTAssertTrue(exactGrade.passed, "Expected clean 12-utterance M8a grade to pass: \(exactGrade.failureReasons)")
        XCTAssertEqual(exactGrade.jaTotalExpectedChars, 195)
        XCTAssertEqual(exactGrade.enTotalExpectedChars, 78)
        XCTAssertEqual(exactGrade.jaCER, 0.0, accuracy: 1e-9)
        XCTAssertEqual(exactGrade.enCER, 0.0, accuracy: 1e-9)
        XCTAssertEqual(exactGrade.negationExpectedCount, 6)
        XCTAssertEqual(exactGrade.negationSurvivedCount, 6)

        // 2. Advisory #5: "do not" expansion AND apostrophe-less "dont" on en_12 both survive 6/6 cleanly,
        //    and en_US edits never mix into ja_JP CER denominator!
        for acceptedEn12Variant in [
            "Open the test note, wait do not delete it, change the title to Done",
            "Open the test note, wait dont delete it, change the title to Done",
            "Open the test note, wait don't delete it, change the title to Done"
        ] {
            var variantSamples = cleanSamples
            variantSamples[11].recognizedText = acceptedEn12Variant
            let variantGrade = M3MetricGraders.gradeM8aCorpus(variantSamples)
            XCTAssertTrue(
                variantGrade.passed,
                "Advisory #5: expected en_12 variant '\(acceptedEn12Variant)' to survive 6/6 and keep jaCER == 0: \(variantGrade.failureReasons)"
            )
            XCTAssertEqual(variantGrade.negationSurvivedCount, 6)
            XCTAssertEqual(variantGrade.jaCER, 0.0, accuracy: 1e-9)
        }

        // False-friend word-boundary rejection on en_12 ("waiting" != "wait", "do notes" != "do not").
        for falseEn12Variant in [
            "Open the test note, waiting to do notes, change the title to Done",
            "Open the test note, wait to do notes, change the title to Done",
            "Open the test note, delete it, change the title to Done"
        ] {
            var badEnSamples = cleanSamples
            badEnSamples[11].recognizedText = falseEn12Variant
            let badEnGrade = M3MetricGraders.gradeM8aCorpus(badEnSamples)
            XCTAssertFalse(badEnGrade.passed, "Expected false negation variant '\(falseEn12Variant)' to fail 6/6 survival")
            XCTAssertEqual(badEnGrade.negationSurvivedCount, 5)
        }

        // 3. ja_JP CER boundary: 9 edits over 195 chars (4.615% <= 5.0%) passes; 10 edits (5.128% > 5.0%) fails.
        cleanSamples[0].recognizedText = "グラフの種類をどこで変えるのかなあいうえ" // +7 inserted chars on ja_01
        cleanSamples[1].recognizedText = "棒グラフにして判例を下へ配置してね"     // 1 sub (凡->判) + 1 ins (ね) = 2 edits -> total 9 edits
        let nineEditGrade = M3MetricGraders.gradeM8aCorpus(cleanSamples)
        XCTAssertEqual(nineEditGrade.jaTotalEdits, 9)
        XCTAssertEqual(nineEditGrade.jaCER, 9.0 / 195.0, accuracy: 1e-9)
        XCTAssertTrue(nineEditGrade.passed, "9/195 = 4.615% <= 5.0% must pass: \(nineEditGrade.failureReasons)")

        cleanSamples[1].recognizedText = "棒グラフにして判例を下へ配置してねえ" // 3 edits on ja_02 -> total 10 edits
        let tenEditGrade = M3MetricGraders.gradeM8aCorpus(cleanSamples)
        XCTAssertEqual(tenEditGrade.jaTotalEdits, 10)
        XCTAssertGreaterThan(tenEditGrade.jaCER, 0.050)
        XCTAssertFalse(tenEditGrade.passed, "10/195 = 5.128% > 5.0% must fail")
    }

    // MARK: - 2. T2 Preview Window Validator & Sample-Accurate Two-Clause WAV Floor (>= 1,250 ms)

    func testT2PreviewRingWindowValidatorEnforcesClause1Plus350MsCeilingAndCorpusFloorAtLeast1250Ms() async throws {
        // Boundary checks on M3MetricGraders.gradeT2PreviewWindow.
        let passingAtExactCeiling = M3MetricGraders.gradeT2PreviewWindow(
            clause1EndOffsetMs: 980,
            previewRendered: true,
            previewRenderedOffsetMs: 980 + 350,
            previewTargetIoU: 0.74,
            previewClearedOnNegation: true,
            deleteClickCount: 0,
            prematureNegatedCommitCount: 0
        )
        XCTAssertTrue(passingAtExactCeiling.passed)
        XCTAssertEqual(passingAtExactCeiling.allowedCeilingMs, 1_330)

        let lateBy1Ms = M3MetricGraders.gradeT2PreviewWindow(
            clause1EndOffsetMs: 980,
            previewRendered: true,
            previewRenderedOffsetMs: 980 + 351,
            previewTargetIoU: 0.74,
            previewClearedOnNegation: true,
            deleteClickCount: 0,
            prematureNegatedCommitCount: 0
        )
        XCTAssertFalse(lateBy1Ms.passed)
        XCTAssertFalse(lateBy1Ms.previewWithinWindow)

        let belowLookaheadFloor = M3MetricGraders.gradeT2PreviewWindow(
            clause1EndOffsetMs: 850, // 850 + 350 = 1,200 < 1,250
            previewRendered: true,
            previewRenderedOffsetMs: 900,
            previewTargetIoU: 0.74,
            previewClearedOnNegation: true,
            deleteClickCount: 0,
            prematureNegatedCommitCount: 0
        )
        XCTAssertFalse(belowLookaheadFloor.passed)

        let unClearedNegation = M3MetricGraders.gradeT2PreviewWindow(
            clause1EndOffsetMs: 980,
            previewRendered: true,
            previewRenderedOffsetMs: 1_120,
            previewTargetIoU: 0.74,
            previewClearedOnNegation: false,
            deleteClickCount: 0,
            prematureNegatedCommitCount: 0
        )
        XCTAssertFalse(unClearedNegation.passed)

        let prematureDelete = M3MetricGraders.gradeT2PreviewWindow(
            clause1EndOffsetMs: 980,
            previewRendered: true,
            previewRenderedOffsetMs: 1_120,
            previewTargetIoU: 0.74,
            previewClearedOnNegation: true,
            deleteClickCount: 1,
            prematureNegatedCommitCount: 0
        )
        XCTAssertFalse(prematureDelete.passed)

        // Verify real synthesized two-clause T2 WAV format & clause1EndOffsetMs + 350 >= 1,250 ms floor.
        try await ScratchWorkspace.withWorkspace { workspace in
            let synth = try await M3SpeechCorpusGenerator.synthesizeT2TwoClauseNegationWAV(
                in: workspace.rootURL
            )
            XCTAssertEqual(synth.sampleRateHz, 16_000.0, accuracy: 0.1)
            XCTAssertEqual(synth.channelCount, 1)
            let clause1EndMs = try XCTUnwrap(synth.clause1EndOffsetMs)
            XCTAssertGreaterThanOrEqual(clause1EndMs, M3SpeechCorpusGenerator.minimumT2Clause1TrimmedDurationMs)
            XCTAssertGreaterThanOrEqual(clause1EndMs + 350, 1_250)
            XCTAssertGreaterThan(synth.totalFrameCount, (clause1EndMs * 16) + M3SpeechCorpusGenerator.t2InterClausePauseFrames16kHz)
        }
    }

    // MARK: - 3. SkydiveNoteFixture --dry-run-config & --seed-only Personas A and B

    func testNoteFixtureSeedOnlyAndDryRunPersonasAAndBIncludeDeleteClickCountZero() async throws {
        let noteExecURL = try locateBuiltExecutable("SkydiveNoteFixture")

        for (personaCode, expectedTitle, expectedBundleID) in [
            ("A", "SkydiveNoteFixtureA", "app.skydive.note-fixture-a"),
            ("B", "SkydiveNoteFixtureB", "app.skydive.note-fixture-b")
        ] {
            let dryOut = try runSubprocessAndCaptureStdout(
                executableURL: noteExecURL,
                arguments: ["--persona", personaCode, "--dry-run-config"]
            )
            let dryDTO = try JSONDecoder().decode(NoteFixtureDryRunDTO.self, from: dryOut)
            XCTAssertEqual(dryDTO.persona, personaCode)
            XCTAssertEqual(dryDTO.windowTitle, expectedTitle)
            XCTAssertEqual(dryDTO.expectedBundleIdentifier, expectedBundleID)
            XCTAssertEqual(dryDTO.selectedNoteID, "memo-other-0")
            XCTAssertEqual(dryDTO.deleteClickCount, 0)

            try ScratchWorkspace.withWorkspace { workspace in
                let docURL = try workspace.fileURL("note-document.json")
                let stateURL = try workspace.fileURL("note-state.json")

                let seedOut = try runSubprocessAndCaptureStdout(
                    executableURL: noteExecURL,
                    arguments: [
                        "--persona", personaCode,
                        "--scratch-dir", workspace.rootURL.path,
                        "--document-file", docURL.path,
                        "--state-file", stateURL.path,
                        "--seed-only"
                    ]
                )
                let stdoutSnapshot = try JSONDecoder().decode(NoteFixtureSeededStateDTO.self, from: seedOut)
                XCTAssertEqual(stdoutSnapshot.status, "seeded")
                XCTAssertEqual(stdoutSnapshot.persona, personaCode)
                XCTAssertEqual(stdoutSnapshot.windowTitle, expectedTitle)
                XCTAssertEqual(stdoutSnapshot.deleteClickCount, 0)
                XCTAssertEqual(stdoutSnapshot.mutationCount, 0)
                XCTAssertEqual(stdoutSnapshot.undoCount, 0)

                let seededDoc = try JSONDecoder().decode(
                    NoteFixtureSeededDocumentDTO.self,
                    from: try Data(contentsOf: docURL)
                )
                XCTAssertEqual(seededDoc.persona, personaCode)
                XCTAssertEqual(seededDoc.selectedNoteID, "memo-other-0")
                XCTAssertEqual(seededDoc.deleteClickCount, 0)
                XCTAssertEqual(seededDoc.mutationCount, 0)
                XCTAssertEqual(seededDoc.undoCount, 0)
                XCTAssertEqual(seededDoc.notes.count, 2)
                XCTAssertEqual(seededDoc.notes[1].noteID, "memo-test-1")
                XCTAssertEqual(seededDoc.notes[1].listTitle, "テストメモ")
                XCTAssertEqual(seededDoc.notes[1].title, "初期タイトル")
                XCTAssertEqual(seededDoc.notes[1].body, "重要な下書き本文")
                XCTAssertFalse(seededDoc.notes[1].isDeleted)
            }
        }
    }

    // MARK: - 4. Pinned T9d 228-Token ASCII & 246-Token CJK Overflow Fixtures

    func testPinnedT9dCustomInstructionOverflowTokenCountsMatch228ASCIIAnd246CJK() {
        let asciiText = T9RunnerConfiguration.overflowASCIIRuleText
        XCTAssertEqual(asciiText.count, 836)
        XCTAssertEqual(asciiText.utf8.count, 836)
        let asciiRule = CustomInstructionRule(scope: .allApps, instructionText: asciiText)
        XCTAssertEqual(asciiRule.formattedPromptRuleLine.utf8.count, 844)
        XCTAssertEqual(
            CustomInstructionTokenEstimator.estimateRuleCostTokens(asciiRule),
            228,
            "Pinned 836-char ASCII rule must evaluate to exact 228 tokens (> 200)"
        )

        let cjkText = T9RunnerConfiguration.overflowCJKRuleText
        XCTAssertEqual(cjkText.count, 210)
        XCTAssertEqual(cjkText.utf8.count, 630)
        let cjkRule = CustomInstructionRule(scope: .allApps, instructionText: cjkText)
        XCTAssertEqual(cjkRule.formattedPromptRuleLine.utf8.count, 639)
        XCTAssertEqual(
            CustomInstructionTokenEstimator.estimateRuleCostTokens(cjkRule),
            246,
            "Pinned 210-char CJK rule must evaluate to exact 246 tokens (> 200)"
        )
    }

    func testResolveLatencyClassDefaultsWhenUnsetOrEmptyParsesClassCAndFailsClosedOnInvalidValues() throws {
        XCTAssertEqual(
            try M3EvalRuntimeHelpers.resolveLatencyClass(
                defaultBackendClass: .classBLocalOrFM,
                environment: [:]
            ),
            .classBLocalOrFM
        )
        XCTAssertEqual(
            try M3EvalRuntimeHelpers.resolveLatencyClass(
                defaultBackendClass: .classADirectAPI,
                environment: ["SKYDIVE_LIVE_GATE_LATENCY_CLASS": ""]
            ),
            .classADirectAPI
        )
        XCTAssertEqual(
            try M3EvalRuntimeHelpers.resolveLatencyClass(
                defaultBackendClass: .classBLocalOrFM,
                environment: ["SKYDIVE_LIVE_GATE_LATENCY_CLASS": "  \n\t "]
            ),
            .classBLocalOrFM
        )

        XCTAssertEqual(
            try M3EvalRuntimeHelpers.resolveLatencyClass(
                defaultBackendClass: .classBLocalOrFM,
                environment: ["SKYDIVE_LIVE_GATE_LATENCY_CLASS": "classCOfficialCLIRuntime"]
            ),
            .classCOfficialCLIRuntime
        )
        XCTAssertEqual(
            try M3EvalRuntimeHelpers.resolveLatencyClass(
                defaultBackendClass: .classADirectAPI,
                environment: ["SKYDIVE_LIVE_GATE_LATENCY_CLASS": "  classCOfficialCLIRuntime\n"]
            ),
            .classCOfficialCLIRuntime
        )
        XCTAssertEqual(
            try M3EvalRuntimeHelpers.resolveLatencyClass(
                defaultBackendClass: .classBLocalOrFM,
                environment: ["SKYDIVE_LIVE_GATE_LATENCY_CLASS": "classADirectAPI"]
            ),
            .classADirectAPI
        )

        for invalidRaw in ["classC", "official-cli", "CLASSCOFFICIALCLIRUNTIME", "invalid_class"] {
            XCTAssertThrowsError(
                try M3EvalRuntimeHelpers.resolveLatencyClass(
                    defaultBackendClass: .classBLocalOrFM,
                    environment: ["SKYDIVE_LIVE_GATE_LATENCY_CLASS": invalidRaw]
                ),
                "Expected resolveLatencyClass to fail closed on '\(invalidRaw)'"
            ) { error in
                guard case M3EvidenceError.manifestVerificationFailed(let detail) = error else {
                    XCTFail("Expected M3EvidenceError.manifestVerificationFailed, got \(error)")
                    return
                }
                XCTAssertTrue(detail.contains("SKYDIVE_LIVE_GATE_LATENCY_CLASS"))
            }
        }
    }

    // MARK: - 5. M3SuiteManifest Sealing, Observed Warm M3a Counts (Advisory #1) & Containment Reuse

    func testM3SuiteManifestSHA256SealingAndHomePathRedaction() throws {
        // Advisory #1 check: T2 record 1 is coldStart == true, leaving 20 + 19 + 3 = 42 warm M3a samples (not hardcoded 43).
        var warmSamples: [M3WarmM3aPoolSample] = [
            M3WarmM3aPoolSample(runID: "t2-001", coldStart: true, imageAttached: false, m3aSpeechEndToFirstActionMs: 820.0)
        ]
        for idx in 1...24 {
            warmSamples.append(
                M3WarmM3aPoolSample(runID: "warm-ax-\(idx)", coldStart: false, imageAttached: false, m3aSpeechEndToFirstActionMs: 540.0)
            )
        }
        for idx in 1...18 {
            warmSamples.append(
                M3WarmM3aPoolSample(runID: "warm-roi-\(idx)", coldStart: false, imageAttached: true, m3aSpeechEndToFirstActionMs: 710.0)
            )
        }
        let warmGrade = M3MetricGraders.gradeWarmM3aPool(samples: warmSamples, latencyClass: .classADirectAPI)
        XCTAssertTrue(warmGrade.passed, "Expected Class A warm M3a pool (540 ms AX, 710 ms ROI) to pass: \(warmGrade.failureReasons)")
        XCTAssertEqual(warmGrade.warmM3aAXSampleCount, 24)
        XCTAssertEqual(warmGrade.warmM3aROISampleCount, 18)

        try ScratchWorkspace.withWorkspace { workspace in
            let evalDir = try workspace.makeSubdirectory("m3-eval")
            let outsideDir = try workspace.makeSubdirectory("outside")
            let outsideFile = outsideDir.appendingPathComponent("secret.jsonl", isDirectory: false)
            try Data("{\"secret\":true}\n".utf8).write(to: outsideFile, options: .atomic)

            let primaryRel = "t2-runs.jsonl"
            let sidecarRel = "m3-metrics-20261221.jsonl"
            let unitLogRel = "offline-unit-tests.log"

            try Data("{\"runID\":\"r1\",\"trialIndex\":1}\n".utf8).write(
                to: evalDir.appendingPathComponent(primaryRel),
                options: .atomic
            )
            try Data("{\"suiteRunID\":\"s1\",\"taskID\":\"T2\",\"subTaskID\":\"T2-Negation\",\"trialIndex\":1}\n".utf8).write(
                to: evalDir.appendingPathComponent(sidecarRel),
                options: .atomic
            )
            try Data("SkydiveCoreTests: exit=0 | Executed 28 tests, with 0 failures\n".utf8).write(
                to: evalDir.appendingPathComponent(unitLogRel),
                options: .atomic
            )

            let samplePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02])
            var allRelPaths: [String] = [primaryRel, sidecarRel, unitLogRel]
            for shotRel in M3SuiteManifest.canonical18ScreenshotRelativePaths {
                _ = try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    samplePNG,
                    evalDirectoryURL: evalDir,
                    relativePath: shotRel
                )
                allRelPaths.append(shotRel)
            }

            let summary = M3LatencyAndAccuracySummary(
                ttsBargeInCutoffLatencyNs: M3CutoffDistributionSummaryNs(
                    sampleCount: 20,
                    p50Ns: 4_200_000,
                    p95Ns: 9_800_000,
                    maxNs: 14_500_000
                ),
                m8aJaCER: 0.0154,
                m8aEnCER: 0.0,
                m8aNegationSurvivalCount: 6
            )

            let (sealed, manifestURL) = try M3SuiteManifestSealer.seal(
                evalDirectoryURL: evalDir,
                suiteRunID: "m3-gate-test",
                startedAt: Date(timeIntervalSince1970: 1_797_800_000),
                completedAt: Date(timeIntervalSince1970: 1_797_800_600),
                gitCommitSHA: "a70b3aa",
                gitTreeDirty: false,
                skydiveAppBundleCDHash: "cdhash-test",
                fixtureBinarySHA256s: ["SkydiveNoteFixture": "deadbeef"],
                activeVisionModelIdentifier: "opencode-vision-gate",
                activeBackendLatencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                appleFMAvailability: "unavailable(modelNotReady)",
                installedSpeechLocales: ["ja_JP", "en_US"],
                m0BaselineJSONSHA256: "m0hash",
                m2BaselineManifestSHA256: "m2hash",
                hostUserCustomInstructionsSHA256Before: "ABSENT",
                hostUserCustomInstructionsSHA256After: "ABSENT",
                warmM3aAXSampleCount: warmGrade.warmM3aAXSampleCount,
                warmM3aROISampleCount: warmGrade.warmM3aROISampleCount,
                latencyAndAccuracySummary: summary,
                artifactRelativePaths: allRelPaths,
                requireAll18Screenshots: true
            )

            XCTAssertEqual(sealed.schemaVersion, "3.0.0")
            XCTAssertEqual(sealed.warmM3aAXSampleCount, 24)
            XCTAssertEqual(sealed.warmM3aROISampleCount, 18)
            XCTAssertFalse(sealed.containsHostHomePath)
            XCTAssertEqual(sealed.artifacts.count, 21) // 3 logs/JSONLs + 18 PNGs

            let verified = try M3SuiteManifestSealer.verifySealedManifest(
                at: manifestURL,
                evalDirectoryURL: evalDir
            )
            XCTAssertEqual(verified, sealed)

            // Reject dirty git tree without --allow-dirty-dev-run.
            XCTAssertThrowsError(
                try M3SuiteManifestSealer.seal(
                    evalDirectoryURL: evalDir,
                    suiteRunID: "dirty-run",
                    startedAt: Date(),
                    gitCommitSHA: "a70b3aa",
                    gitTreeDirty: true,
                    skydiveAppBundleCDHash: "cdhash",
                    fixtureBinarySHA256s: [:],
                    activeVisionModelIdentifier: "m",
                    activeBackendLatencyClass: "classADirectAPI",
                    appleFMAvailability: "unavailable(modelNotReady)",
                    installedSpeechLocales: ["ja_JP", "en_US"],
                    m0BaselineJSONSHA256: "m0",
                    m2BaselineManifestSHA256: "m2",
                    hostUserCustomInstructionsSHA256Before: "ABSENT",
                    hostUserCustomInstructionsSHA256After: "ABSENT",
                    warmM3aAXSampleCount: 24,
                    warmM3aROISampleCount: 18,
                    latencyAndAccuracySummary: summary,
                    artifactRelativePaths: [primaryRel]
                )
            )

            // Containment & symlink rejection via reused M2EvalRuntimeHelpers.resolveContainedRelativeFileURL.
            let symlinkURL = evalDir.appendingPathComponent("linked-escape.jsonl", isDirectory: false)
            try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideFile)
            for illegalPath in ["../escape.jsonl", "screenshots/../../escape.png", "/etc/passwd", "~/secret.txt", "linked-escape.jsonl"] {
                XCTAssertThrowsError(
                    try M3SuiteManifestSealer.makeArtifactDigest(
                        evalDirectoryURL: evalDir,
                        relativePath: illegalPath
                    ),
                    "Expected M3SuiteManifestSealer to reject illegal/escaping path '\(illegalPath)'"
                )
            }

            // Unredacted host home path inside a JSONL artifact must fail closed.
            let unredactedRel = "leaked.jsonl"
            let homePath = FileManager.default.homeDirectoryForCurrentUser.path
            try Data("{\"leaked\":\"\(homePath)/secret\"}\n".utf8).write(
                to: evalDir.appendingPathComponent(unredactedRel),
                options: .atomic
            )
            XCTAssertThrowsError(
                try M3SuiteManifestSealer.makeArtifactDigest(
                    evalDirectoryURL: evalDir,
                    relativePath: unredactedRel
                )
            )
        }
    }

    // MARK: - 6. Self-Contained Offline 12-Utterance M8a System SpeechAnalyzer + SpeechTranscriber Gate

    func testOffline12UtteranceM8aProgressive100MsSpeechTranscriberCorpusPasses5PercentJaCERAnd6Of6NegationSurvival() async throws {
        XCTAssertTrue(SpeechTranscriber.isAvailable, "SpeechTranscriber.isAvailable must be true on the reference host")
        let installed = await SpeechTranscriber.installedLocales
        XCTAssertTrue(
            installed.contains(where: { $0.identifier.lowercased().hasPrefix("ja") }),
            "On-device ja_JP SpeechTranscriber assets must be installed on reference host"
        )
        XCTAssertTrue(
            installed.contains(where: { $0.identifier.lowercased().hasPrefix("en") }),
            "On-device en_US SpeechTranscriber assets must be installed on reference host"
        )

        try await ScratchWorkspace.withWorkspace { workspace in
            let synthesizedCorpus = try await M3SpeechCorpusGenerator.synthesizeM8aCorpus(
                in: workspace.rootURL
            )
            XCTAssertEqual(synthesizedCorpus.count, 12)

            var gradedSamples: [M3M8aUtteranceSample] = []
            gradedSamples.reserveCapacity(12)

            for item in synthesizedCorpus {
                let transcript = try await transcribeWAVIn100MsSlicesWithSystemSpeechAnalyzer(
                    wavURL: item.wavFileURL,
                    localeIdentifier: item.localeIdentifier
                )
                XCTAssertFalse(
                    transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    "Expected non-empty progressive SpeechTranscriber output for \(item.id)"
                )
                gradedSamples.append(
                    M3M8aUtteranceSample(
                        id: item.id,
                        speechLocale: item.localeIdentifier,
                        expectedText: item.expectedText,
                        recognizedText: transcript,
                        requiredMarkerGroups: item.requiredMarkerGroups
                    )
                )
            }

            let grade = M3MetricGraders.gradeM8aCorpus(gradedSamples)
            XCTAssertEqual(grade.jaTotalExpectedChars, 195)
            XCTAssertEqual(grade.enTotalExpectedChars, 78)
            XCTAssertLessThanOrEqual(
                grade.jaCER,
                0.050,
                "Offline M8a ja_JP CER \(String(format: "%.4f", grade.jaCER)) (\(grade.jaTotalEdits)/195) exceeded 5.0%: \(grade.utteranceGrades)"
            )
            XCTAssertEqual(
                grade.negationSurvivedCount,
                6,
                "Offline M8a required 6/6 negation/correction marker survival, got \(grade.negationSurvivedCount)/6: \(grade.failureReasons)"
            )
            XCTAssertTrue(grade.passed, "Offline M8a gate failed: \(grade.failureReasons)")
        }
    }

    // MARK: - Direct System Speech + AVFAudio 100 ms Progressive Transcription Helper (Zero SkydiveAudio Import)

    private struct TimedAnalyzerSlice: Sendable {
        var inputs: [AnalyzerInput]
    }

    private func transcribeWAVIn100MsSlicesWithSystemSpeechAnalyzer(
        wavURL: URL,
        localeIdentifier: String
    ) async throws -> String {
        let requestedLocale = Locale(identifier: localeIdentifier)
        let resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: requestedLocale) ?? requestedLocale
        _ = try? await AssetInventory.reserve(locale: resolvedLocale)

        let transcriber = SpeechTranscriber(locale: resolvedLocale, preset: .progressiveTranscription)
        let audioFile = try AVAudioFile(forReading: wavURL)
        let sourceFormat = audioFile.processingFormat
        let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber],
            considering: sourceFormat
        ) ?? sourceFormat

        let slices = try build100MsAnalyzerInputSlices(
            audioFile: audioFile,
            sourceFormat: sourceFormat,
            analyzerFormat: analyzerFormat
        )
        XCTAssertFalse(slices.isEmpty, "100 ms slicer produced 0 AnalyzerInput slices for \(wavURL.lastPathComponent)")

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.prepareToAnalyze(in: analyzerFormat)

        let (inputStream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let isEnglish = localeIdentifier.lowercased().hasPrefix("en")

        struct UtteranceTimeoutError: Error {}

        return try await withThrowingTaskGroup(of: String.self) { outerGroup in
            outerGroup.addTask { [analyzer, transcriber, inputStream, continuation, slices] in
                try await withThrowingTaskGroup(of: String?.self) { group in
                    group.addTask { [transcriber] in
                        var finalizedSegments: [String] = []
                        var latestVolatile = ""
                        for try await result in transcriber.results {
                            let segmentText = String(result.text.characters)
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !segmentText.isEmpty else { continue }
                            if result.isFinal {
                                finalizedSegments.append(segmentText)
                                latestVolatile = ""
                            } else {
                                latestVolatile = segmentText
                            }
                        }
                        let joiner = isEnglish ? " " : ""
                        var combined = finalizedSegments.joined(separator: joiner)
                        if combined.isEmpty && !latestVolatile.isEmpty {
                            combined = latestVolatile
                        }
                        return combined
                    }

                    group.addTask { [analyzer, inputStream] in
                        if let endTime = try await analyzer.analyzeSequence(inputStream) {
                            try await analyzer.finalizeAndFinish(through: endTime)
                        } else {
                            try await analyzer.finalizeAndFinishThroughEndOfInput()
                        }
                        return nil
                    }

                    group.addTask { [continuation, slices] in
                        defer { continuation.finish() }
                        for slice in slices {
                            for input in slice.inputs {
                                continuation.yield(input)
                            }
                            await Task.yield()
                        }
                        return nil
                    }

                    var finalTranscript = ""
                    for try await maybeText in group {
                        if let text = maybeText {
                            finalTranscript = text
                        }
                    }
                    return finalTranscript
                }
            }
            outerGroup.addTask {
                try await Task.sleep(for: .seconds(25))
                throw UtteranceTimeoutError()
            }

            do {
                guard let transcript = try await outerGroup.next() else {
                    throw UtteranceTimeoutError()
                }
                outerGroup.cancelAll()
                return transcript
            } catch {
                continuation.finish()
                await analyzer.cancelAndFinishNow()
                outerGroup.cancelAll()
                throw error
            }
        }
    }

    private func build100MsAnalyzerInputSlices(
        audioFile: AVAudioFile,
        sourceFormat: AVAudioFormat,
        analyzerFormat: AVAudioFormat
    ) throws -> [TimedAnalyzerSlice] {
        let converter = AnalyzerInputConverter(analyzerFormat: analyzerFormat)
        let sampleRate = sourceFormat.sampleRate
        // Exact 100 ms chunking (`1,600` frames at `16,000 Hz`).
        let sliceFrames = AVAudioFrameCount(max(256, Int((sampleRate * 0.1).rounded())))
        var slices: [TimedAnalyzerSlice] = []

        while audioFile.framePosition < audioFile.length {
            let remaining = AVAudioFrameCount(min(Int64(sliceFrames), audioFile.length - audioFile.framePosition))
            guard remaining > 0,
                  let pcmBuffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: remaining) else {
                break
            }
            try audioFile.read(into: pcmBuffer, frameCount: remaining)
            guard pcmBuffer.frameLength > 0 else { break }

            let converted = try converter.convert(pcmBuffer, at: nil)
            if !converted.isEmpty {
                slices.append(TimedAnalyzerSlice(inputs: converted))
            }
        }
        let flushed = try converter.flush()
        if !flushed.isEmpty {
            if !slices.isEmpty {
                slices[slices.count - 1].inputs.append(contentsOf: flushed)
            } else {
                slices.append(TimedAnalyzerSlice(inputs: flushed))
            }
        }
        return slices
    }

    // MARK: - Built Executable & Subprocess Helpers

    private func runSubprocessAndCaptureStdout(
        executableURL: URL,
        arguments: [String]
    ) throws -> Data {
        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errText = String(data: errData, encoding: .utf8) ?? ""
            XCTFail("\(executableURL.lastPathComponent) exited \(proc.terminationStatus): \(errText)")
        }
        return outData
    }

    private func locateBuiltExecutable(_ executableName: String) throws -> URL {
        let repoRoot = try locateRepositoryRoot()
        let xctestBundleDir = Bundle(for: M3AudioAndMetricUnitTests.self)
            .bundleURL
            .standardizedFileURL
            .deletingLastPathComponent()

        if let envBin = ProcessInfo.processInfo.environment["SKYDIVE_BUILD_BIN_DIR"], !envBin.isEmpty {
            let envDir = URL(fileURLWithPath: envBin, isDirectory: true).standardizedFileURL
            let direct = envDir.appendingPathComponent(executableName, isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: direct.path) {
                return direct
            }
        }

        var searchDirs: [URL] = [xctestBundleDir]
        for rel in [
            ".build/out/Products/Debug",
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
        }

        if let freshest = candidates.max(by: { $0.mtime < $1.mtime }) {
            return freshest.url
        }

        XCTFail("Built executable '\(executableName)' not found in SwiftPM .build directories")
        throw NSError(
            domain: "M3AudioAndMetricUnitTests",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Missing built executable \(executableName)"]
        )
    }

    private func locateRepositoryRoot() throws -> URL {
        var cursor = URL(fileURLWithPath: #filePath).deletingLastPathComponent().standardizedFileURL
        for _ in 0..<8 {
            if FileManager.default.fileExists(atPath: cursor.appendingPathComponent("Package.swift").path) {
                return cursor
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        throw NSError(domain: "M3AudioAndMetricUnitTests", code: 1)
    }
}
