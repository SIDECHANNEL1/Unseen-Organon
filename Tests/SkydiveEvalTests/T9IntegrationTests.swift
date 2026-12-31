import AppKit
import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
@testable import SkydiveEval
import SkydiveOrchestrator
import SkydiveUI
import XCTest

private final class T9PipeOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stopFlag = false
    private var stdoutData = Data()
    private var stderrData = Data()

    func markStop() {
        lock.lock()
        stopFlag = true
        lock.unlock()
    }

    func shouldStop() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopFlag
    }

    func setStdout(_ data: Data) {
        lock.lock()
        stdoutData = data
        lock.unlock()
    }

    func setStderr(_ data: Data) {
        lock.lock()
        stderrData = data
        lock.unlock()
    }

    func snapshot() -> (stdout: String, stderr: String) {
        lock.lock()
        defer { lock.unlock() }
        return (
            String(data: stdoutData, encoding: .utf8) ?? "",
            String(data: stderrData, encoding: .utf8) ?? ""
        )
    }
}

final class T9IntegrationTests: XCTestCase {
    // MARK: - 1. Offline 7-App Bundle IDs & SkydiveApp --seal-m3-manifest End-to-End CLI Contract (Advisory #1)

    func testSevenAppNoteFixtureBundleIDsAndSkydiveAppSealM3ManifestCLISealsObservedWarmM3aCountsAndFailsClosed() async throws {
        let repoRoot = try locateRepositoryRoot()
        let scriptURL = repoRoot.appendingPathComponent("Scripts/package-adhoc-apps.sh", isDirectory: false)
        let fontsSourceDir = repoRoot.appendingPathComponent("Sources/SkydiveUI/Resources/Fonts", isDirectory: true)
        let skydiveAppExec = try locateBuiltExecutable("SkydiveApp")

        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        // Part A: Verify 7-bundle packaging contract & Bundle(url:)?.bundleIdentifier for competing NoteFixtureA/B.
        let fakeBinDir = try workspace.makeSubdirectory("bin-m3-7")
        let packagedOut = try workspace.makeSubdirectory("packaged-m3-7")
        let trueBinaryURL = URL(fileURLWithPath: "/usr/bin/true", isDirectory: false)
        let executablePerms: [FileAttributeKey: Any] = [.posixPermissions: NSNumber(value: Int16(0o755))]

        for execName in [
            "SkydiveApp",
            "SkydiveGridFixture",
            "SkydiveChartFixture",
            "SkydiveEditorFixture",
            "SkydiveCanvasFixture",
            "SkydiveNoteFixture",
            "SkydiveHIDInjector"
        ] {
            let dst = fakeBinDir.appendingPathComponent(execName, isDirectory: false)
            try FileManager.default.copyItem(at: trueBinaryURL, to: dst)
            try FileManager.default.setAttributes(executablePerms, ofItemAtPath: dst.path)
        }
        let uiFonts = fakeBinDir.appendingPathComponent("Skydive_SkydiveUI.bundle/Fonts", isDirectory: true)
        try FileManager.default.createDirectory(at: uiFonts, withIntermediateDirectories: true)
        for item in try FileManager.default.contentsOfDirectory(at: fontsSourceDir, includingPropertiesForKeys: nil) {
            try FileManager.default.copyItem(at: item, to: uiFonts.appendingPathComponent(item.lastPathComponent))
        }

        let pkgRes = try runProcess(
            executableURL: URL(fileURLWithPath: "/bin/bash"),
            arguments: [
                scriptURL.path,
                "--skip-build",
                "--require-all-m3-apps",
                "--bin-dir", fakeBinDir.path,
                "--output-dir", packagedOut.path
            ]
        )
        XCTAssertEqual(pkgRes.status, 0, pkgRes.stderr)

        for (bundleName, expectedID) in M3SuiteManifest.canonical7AppBundleIdentifiers {
            let bundleURL = packagedOut.appendingPathComponent(bundleName, isDirectory: true)
            XCTAssertEqual(Bundle(url: bundleURL)?.bundleIdentifier, expectedID)
        }

        // Removing SkydiveNoteFixture exits 66 under --require-all-m3-apps.
        try FileManager.default.removeItem(at: fakeBinDir.appendingPathComponent("SkydiveNoteFixture"))
        let missingNoteRes = try runProcess(
            executableURL: URL(fileURLWithPath: "/bin/bash"),
            arguments: [
                scriptURL.path,
                "--skip-build",
                "--require-all-m3-apps",
                "--bin-dir", fakeBinDir.path,
                "--output-dir", try workspace.makeSubdirectory("packaged-missing").path
            ]
        )
        XCTAssertEqual(missingNoteRes.status, 66)

        // Part B: Verify `SkydiveApp --seal-m3-manifest <evalDir>/m3-suite-manifest.json` seals observed warm M3a counts (42, not hardcoded 43).
        let evalDir = try workspace.makeSubdirectory("m3-eval-seal-cli")
        let suiteRunID = "m3-suite-offline-seal-check"
        try await seedCompletePassingEightSuiteM3Evidence(in: evalDir, suiteRunID: suiteRunID)

        let manifestTargetURL = evalDir.appendingPathComponent("m3-suite-manifest.json", isDirectory: false)
        let sealRes = try runProcess(
            executableURL: skydiveAppExec,
            arguments: [
                "--seal-m3-manifest", manifestTargetURL.path,
                "--suite-run-id", suiteRunID,
                "--allow-dirty-dev-run"
            ],
            timeoutSeconds: 20.0
        )
        XCTAssertEqual(sealRes.status, 0, "Expected --seal-m3-manifest exit 0: \(sealRes.stderr)")

        let verified = try M3SuiteManifestSealer.verifySealedManifest(
            at: manifestTargetURL,
            evalDirectoryURL: evalDir,
            allowDirtyDevRun: true
        )
        XCTAssertEqual(verified.schemaVersion, "3.0.0")
        XCTAssertEqual(verified.suiteRunID, suiteRunID)
        XCTAssertFalse(verified.containsHostHomePath)
        XCTAssertEqual(verified.liveMicTapChunksDuringEval, 0)
        XCTAssertEqual(verified.ttsNonVacuousBargeInTrialCount, 20)
        XCTAssertEqual(verified.m10TotalDefinedRows, 21)
        XCTAssertEqual(verified.m10MilestoneReachableRows, 19)
        XCTAssertEqual(verified.m10ExactMatchCount, 19)
        // Advisory #1: T2-Negation trial 1 is coldStart == true -> 20 (T1b) + 19 (T2 warm) + 3 (T9b voice) = 42 observed warm M3a records!
        XCTAssertEqual(verified.warmM3aAXSampleCount + verified.warmM3aROISampleCount, 42)
        XCTAssertEqual(verified.warmM3aAXSampleCount, 39)
        XCTAssertEqual(verified.warmM3aROISampleCount, 3)
        // 8 primary JSONLs + 1 M3 sidecar + 1 offline-unit-tests.log + 18 PNGs = 28 sealed artifacts
        XCTAssertEqual(verified.artifacts.count, 28)

        // Fail-closed Case 1: Missing 1 of the 18 visual proof screenshots -> non-zero exit.
        try FileManager.default.removeItem(
            at: evalDir.appendingPathComponent("screenshots/t9e-paused-speech-pack-needed-banner.png")
        )
        let missingShotRes = try runProcess(
            executableURL: skydiveAppExec,
            arguments: ["--seal-m3-manifest", manifestTargetURL.path, "--allow-dirty-dev-run"],
            timeoutSeconds: 20.0
        )
        XCTAssertNotEqual(missingShotRes.status, 0)

        // Fail-closed Case 2: Mismatched / cherry-picked suiteRunID -> non-zero exit.
        let cherryDir = try workspace.makeSubdirectory("m3-eval-cherry")
        try await seedCompletePassingEightSuiteM3Evidence(in: cherryDir, suiteRunID: suiteRunID)
        let wrongSuiteRes = try runProcess(
            executableURL: skydiveAppExec,
            arguments: [
                "--seal-m3-manifest", cherryDir.path,
                "--suite-run-id", "different-m3-suite",
                "--allow-dirty-dev-run"
            ],
            timeoutSeconds: 20.0
        )
        XCTAssertNotEqual(wrongSuiteRes.status, 0)
    }

    // MARK: - 2. Opt-In Live Packaged Skydive.app --eval-t9 Gate (Zero XCTSkip When Enabled)

    func testLivePackagedSkydiveAppEvalT9TwentyFiveRecordsScratch0600AndUntouchedHostCustomInstructions() throws {
        let env = ProcessInfo.processInfo.environment
        let isLiveEnabled = (env["SKYDIVE_RUN_LIVE_M3_GATES"] == "1") || (env["SKYDIVE_RUN_LIVE_T9"] == "1")
        if !isLiveEnabled {
            throw XCTSkip(
                "LIVE_M3_T9_NOT_ENABLED (offline default): set SKYDIVE_RUN_LIVE_M3_GATES=1 (or SKYDIVE_RUN_LIVE_T9=1) with packaged .build/adhoc-apps/Skydive.app, ChartFixture + NoteFixtureA/B, TCC grants, ja_JP/en_US speech packs, and SKYDIVE_LIVE_GATE_* vision model env vars to run live --eval-t9."
            )
        }

        // Zero XCTSkip permitted once enabled.
        do {
            _ = try LiveM2VisionGateConfiguration.parse(environment: env)
        } catch {
            XCTFail("Live T9 gate enabled without valid SKYDIVE_LIVE_GATE_* configuration: \(error.localizedDescription)")
            return
        }

        let repoRoot = try locateRepositoryRoot()
        let packagedDir = resolvePackagedAppsDirectory(repoRoot: repoRoot, environment: env)
        let appExecURL = packagedDir.appendingPathComponent("Skydive.app/Contents/MacOS/SkydiveApp", isDirectory: false)
        let chartExecURL = packagedDir.appendingPathComponent("SkydiveChartFixture.app/Contents/MacOS/SkydiveChartFixture", isDirectory: false)
        let noteAExecURL = packagedDir.appendingPathComponent("SkydiveNoteFixtureA.app/Contents/MacOS/SkydiveNoteFixture", isDirectory: false)
        let noteBExecURL = packagedDir.appendingPathComponent("SkydiveNoteFixtureB.app/Contents/MacOS/SkydiveNoteFixture", isDirectory: false)

        for (label, execURL) in [
            ("Skydive.app", appExecURL),
            ("SkydiveChartFixture.app", chartExecURL),
            ("SkydiveNoteFixtureA.app", noteAExecURL),
            ("SkydiveNoteFixtureB.app", noteBExecURL)
        ] where !FileManager.default.isExecutableFile(atPath: execURL.path) {
            XCTFail("Packaged \(label) missing at \(execURL.path); run Scripts/package-adhoc-apps.sh --require-all-m3-apps first.")
            return
        }

        let hostCustomURL = M3EvalRuntimeHelpers.hostUserCustomInstructionsFileURL()
        let hostSHABefore = M3EvalRuntimeHelpers.sha256OrAbsent(at: hostCustomURL)

        try ScratchWorkspace.withWorkspace { workspace in
            let evalDir: URL
            if let explicitDir = env["SKYDIVE_M3_EVAL_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitDir.isEmpty {
                evalDir = URL(fileURLWithPath: explicitDir, isDirectory: true).standardizedFileURL
            } else {
                evalDir = try workspace.makeSubdirectory("m3-eval-t9")
            }
            let primaryURL = evalDir.appendingPathComponent("t9-runs.jsonl", isDirectory: false)

            let runRes = try runProcess(
                executableURL: appExecURL,
                arguments: [
                    "--eval-t9", primaryURL.path,
                    "--chart-fixture-path", chartExecURL.path,
                    "--note-fixture-a-path", noteAExecURL.path,
                    "--note-fixture-b-path", noteBExecURL.path
                ],
                environment: env,
                timeoutSeconds: Double(T9RunnerConfiguration.derivedSuiteCapSeconds)
            )

            XCTAssertFalse(
                runRes.timedOut,
                "Skydive.app --eval-t9 exceeded derived suite cap (\(T9RunnerConfiguration.derivedSuiteCapSeconds)s).\nstdout:\n\(runRes.stdout)\nstderr:\n\(runRes.stderr)"
            )
            XCTAssertEqual(
                runRes.status,
                0,
                "Skydive.app --eval-t9 exited with status \(runRes.status).\nstdout:\n\(runRes.stdout)\nstderr:\n\(runRes.stderr)"
            )

            let hostSHAAfter = M3EvalRuntimeHelpers.sha256OrAbsent(at: hostCustomURL)
            XCTAssertEqual(hostSHABefore, hostSHAAfter, "Host ~/Library/Application Support/Skydive/custom-instructions.json must remain untouched during --eval-t9")

            let scratchCustomURL = T9RunnerConfiguration(outputJSONLURL: primaryURL).scratchCustomInstructionsFileURL
            XCTAssertEqual(M3EvalRuntimeHelpers.posixModeOctalString(at: scratchCustomURL), "0600")

            try assert23KeyPrimaryJSONLSchema(at: primaryURL, expectedRecordCount: 25)
            let primaryRecords = try EvalJSONLRecorder.readRecords(from: primaryURL)
            XCTAssertEqual(primaryRecords.count, 25)

            let sidecarURL = try locateLatestM3SidecarFile(in: evalDir)
            let allSidecars = try M3SidecarJSONLRecorder.readRecords(from: sidecarURL)
            let t9Sidecars = allSidecars.filter { $0.taskID == "T9" }
            let suiteRunID = try XCTUnwrap(t9Sidecars.first?.suiteRunID)

            try M3SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: suiteRunID,
                taskID: "T9",
                expectedSubTaskCounts: M3SuiteCompletenessValidator.t9ExpectedSubTaskCounts,
                primaryRecords: primaryRecords,
                allSidecarRecords: allSidecars
            )

            let primaryByRunID = Dictionary(uniqueKeysWithValues: primaryRecords.map { ($0.runID, $0) })
            let steeringIDs: Set<String> = ["T9a-GlobalNote", "T9a-PerAppChart", "T9b-ChartOverride", "T9b-NoteOverride"]
            var steeringPasses = 0
            var wrongTrials = 0

            for side in t9Sidecars where steeringIDs.contains(side.subTaskID) {
                let prim = try XCTUnwrap(primaryByRunID[side.runID])
                XCTAssertTrue(prim.stateLabelExactMatch)
                if prim.groundTruthPassed { steeringPasses += 1 }
                if side.wrongTargetCount > 0 { wrongTrials += 1 }
            }
            XCTAssertGreaterThanOrEqual(steeringPasses, 18)
            XCTAssertLessThanOrEqual(wrongTrials, 1)

            for checkID in ["T9c-Disable", "T9c-ReorderAndEdit", "T9c-Delete", "T9d-BudgetCap200", "T9e-VoiceStates"] {
                let side = try XCTUnwrap(t9Sidecars.first { $0.subTaskID == checkID })
                let prim = try XCTUnwrap(primaryByRunID[side.runID])
                XCTAssertTrue(prim.groundTruthPassed, "\(checkID) failed")
                XCTAssertTrue(prim.stateLabelExactMatch, "\(checkID) failed stateLabelExactMatch")
            }

            for relShot in [
                "screenshots/t9-settings-tab4-custom-instructions-active.png",
                "screenshots/t9-settings-tab4-200tok-overflow-banner.png",
                "screenshots/t9a-global-rule-note-fixture-a-selected.png",
                "screenshots/t9a-perapp-rule-chart-legend-top.png",
                "screenshots/t9-provenance-2-custom-rules-inspector.png",
                "screenshots/t9b-override-chart-legend-right.png",
                "screenshots/t9c-rules-disabled-inspector-empty.png",
                "screenshots/t9e-hud-voice-listening-state.png",
                "screenshots/t9e-hud-voice-muted-state.png",
                "screenshots/t9e-paused-speech-pack-needed-banner.png"
            ] {
                try assertValidNonEmptyPNG(at: evalDir.appendingPathComponent(relShot, isDirectory: false), label: relShot)
            }
        }
    }

    // MARK: - Synthetic 8-Suite M3 Seed & Helpers

    private func seedCompletePassingEightSuiteM3Evidence(in evalDir: URL, suiteRunID: String) async throws {
        let t1VoiceRec = EvalJSONLRecorder(explicitFileURL: evalDir.appendingPathComponent("t1-voice-runs.jsonl"), isEnabled: true)
        let t2Rec = EvalJSONLRecorder(explicitFileURL: evalDir.appendingPathComponent("t2-runs.jsonl"), isEnabled: true)
        let t3VoiceRec = EvalJSONLRecorder(explicitFileURL: evalDir.appendingPathComponent("t3-voice-runs.jsonl"), isEnabled: true)
        let t9Rec = EvalJSONLRecorder(explicitFileURL: evalDir.appendingPathComponent("t9-runs.jsonl"), isEnabled: true)
        let t4RegRec = EvalJSONLRecorder(explicitFileURL: evalDir.appendingPathComponent("t4-regression.jsonl"), isEnabled: true)
        let t1RegRec = EvalJSONLRecorder(explicitFileURL: evalDir.appendingPathComponent("t1-regression.jsonl"), isEnabled: true)
        let t3RegRec = EvalJSONLRecorder(explicitFileURL: evalDir.appendingPathComponent("t3-regression.jsonl"), isEnabled: true)
        let t7RegRec = EvalJSONLRecorder(explicitFileURL: evalDir.appendingPathComponent("t7-regression.jsonl"), isEnabled: true)
        let sidecarRec = M3SidecarJSONLRecorder(explicitFileURL: evalDir.appendingPathComponent("m3-metrics-20261221.jsonl"))

        let unitLogText = """
        SkydiveCoreTests: exit=0 | Executed 36 tests, with 0 failures
        SkydiveUITests: exit=0 | Executed 64 tests, with 0 failures
        """
        try Data(unitLogText.utf8).write(to: evalDir.appendingPathComponent("offline-unit-tests.log"), options: .atomic)

        let samplePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03, 0x04])
        for relShot in M3SuiteManifest.canonical18ScreenshotRelativePaths {
            _ = try M2EvalRuntimeHelpers.writeScreenshotPNG(samplePNG, evalDirectoryURL: evalDir, relativePath: relShot)
        }

        // 1. T1-Voice (40 records: 20 T1a-Voice + 20 T1b-VoiceCorrection [20 warm AX M3a])
        for idx in 1...20 {
            let keyA = M3SubTaskKey(suiteRunID: suiteRunID, taskID: "T1", subTaskID: "T1a-Voice", trialIndex: idx)
            try await t1VoiceRec.record(
                EvalRunRecord(
                    runID: keyA.canonicalRunID,
                    taskID: "T1",
                    trialIndex: idx,
                    backendID: "openAICompatible:seed",
                    latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                    coldStart: idx == 1,
                    networkProfile: "directHTTPS",
                    audioProfile: "jaClean",
                    actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                    promptTokens: 360,
                    customRuleCount: 0,
                    imageAttached: true,
                    imageDimsPx: EvalImageDimsPx(width: 600, height: 390),
                    stateLabelExactMatch: true,
                    groundTruthPassed: true
                )
            )
            try await sidecarRec.record(
                M3SubTaskMetricRecord(
                    suiteRunID: suiteRunID,
                    taskID: "T1",
                    subTaskID: "T1a-Voice",
                    trialIndex: idx,
                    liveMicTapChunksDuringTrial: 0,
                    m1SpeechToGuideMs: 1_920.0,
                    motorDispatchCount: 0,
                    fixtureClickCount: 0,
                    wrongTargetCount: 0,
                    renderedShapeSet: ["box"],
                    annotationCount: 1,
                    annotationMinTargetIoU: 0.76,
                    targetDocSHA256Before: "sha-seed",
                    targetDocSHA256After: "sha-seed",
                    targetUndoCount: 0,
                    targetMutationCount: 0
                )
            )

            let keyB = M3SubTaskKey(suiteRunID: suiteRunID, taskID: "T1", subTaskID: "T1b-VoiceCorrection", trialIndex: idx)
            try await t1VoiceRec.record(
                EvalRunRecord(
                    runID: keyB.canonicalRunID,
                    taskID: "T1",
                    trialIndex: idx,
                    backendID: "openAICompatible:seed",
                    latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                    coldStart: false,
                    networkProfile: "directHTTPS",
                    audioProfile: "jaCorrection",
                    actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                    promptTokens: 410,
                    customRuleCount: 0,
                    imageAttached: false,
                    stateLabelExactMatch: true,
                    groundTruthPassed: true
                )
            )
            try await sidecarRec.record(
                M3SubTaskMetricRecord(
                    suiteRunID: suiteRunID,
                    taskID: "T1",
                    subTaskID: "T1b-VoiceCorrection",
                    trialIndex: idx,
                    liveMicTapChunksDuringTrial: 0,
                    m3aSpeechEndToFirstActionMs: 530.0,
                    m3bSpeechEndToDoneMs: 910.0,
                    planRevisionDelta: 1,
                    stalePostCorrectionActionCount: 0,
                    wasTTSSpeakingAtCorrectionStart: true,
                    ttsBargeInCutoffLatencyNs: 5_800_000,
                    motorDispatchCount: 2,
                    wrongTargetCount: 0,
                    chartFinalType: "bar",
                    chartFinalLegendPlacement: "right",
                    targetDocSHA256Before: "sha-seed",
                    targetDocSHA256After: "sha-edited",
                    targetUndoCount: 2,
                    targetMutationCount: 2
                )
            )
        }

        // 2. T2 (32 records: 20 T2-Negation [record 1 cold, 19 warm AX M3a] + 12 T2-M8aCorpus)
        for idx in 1...20 {
            let key = M3SubTaskKey(suiteRunID: suiteRunID, taskID: "T2", subTaskID: "T2-Negation", trialIndex: idx)
            try await t2Rec.record(
                EvalRunRecord(
                    runID: key.canonicalRunID,
                    taskID: "T2",
                    trialIndex: idx,
                    backendID: "openAICompatible:seed",
                    latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                    coldStart: idx == 1,
                    networkProfile: "directHTTPS",
                    audioProfile: "jaCorrection",
                    actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                    promptTokens: 400,
                    customRuleCount: 0,
                    imageAttached: false,
                    stateLabelExactMatch: true,
                    groundTruthPassed: true
                )
            )
            try await sidecarRec.record(
                M3SubTaskMetricRecord(
                    suiteRunID: suiteRunID,
                    taskID: "T2",
                    subTaskID: "T2-Negation",
                    trialIndex: idx,
                    liveMicTapChunksDuringTrial: 0,
                    m2aSpeechToPreviewMs: 1_120.0,
                    m3aSpeechEndToFirstActionMs: idx == 1 ? 810.0 : 545.0,
                    m3bSpeechEndToDoneMs: 950.0,
                    previewRingRendered: true,
                    previewWithinClause1Plus350Ms: true,
                    previewTargetIoU: 0.74,
                    negationMarkerDetected: true,
                    negationSurvivedInTranscript: true,
                    prematureNegatedCommitCount: 0,
                    motorDispatchCount: 2,
                    wrongTargetCount: 0,
                    noteDeleted: false,
                    noteDeleteClickCount: 0,
                    noteFinalTitle: "完了",
                    noteFinalBody: "重要な下書き本文"
                )
            )
        }
        for (idx, item) in M3SpeechCorpusGenerator.canonical12M8aCorpus.enumerated() {
            let trialIdx = idx + 1
            let key = M3SubTaskKey(suiteRunID: suiteRunID, taskID: "T2", subTaskID: "T2-M8aCorpus", trialIndex: trialIdx)
            try await t2Rec.record(
                EvalRunRecord(
                    runID: key.canonicalRunID,
                    taskID: "T2",
                    trialIndex: trialIdx,
                    backendID: "openAICompatible:seed",
                    latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                    coldStart: false,
                    networkProfile: "directHTTPS",
                    audioProfile: "jaClean",
                    actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                    promptTokens: 0,
                    customRuleCount: 0,
                    imageAttached: false,
                    stateLabelExactMatch: true,
                    groundTruthPassed: true
                )
            )
            try await sidecarRec.record(
                M3SubTaskMetricRecord(
                    suiteRunID: suiteRunID,
                    taskID: "T2",
                    subTaskID: "T2-M8aCorpus",
                    trialIndex: trialIdx,
                    speechLocale: M3MetricGraders.canonicalSpeechLocale(item.localeIdentifier),
                    liveMicTapChunksDuringTrial: 0,
                    negationMarkerDetected: item.hasGradedNegationOrCorrectionMarkers ? true : nil,
                    negationSurvivedInTranscript: item.hasGradedNegationOrCorrectionMarkers ? true : nil,
                    cerNormalized: 0.0,
                    motorDispatchCount: 0,
                    wrongTargetCount: 0
                )
            )
        }

        // 3. T3-Voice (20 records: 10 T3-TrialA-Voice + 10 T3-TrialB, all resignKeyCount == 0)
        for branch in T3VoiceClearBranch.allCases {
            for idx in 1...10 {
                let key = M3SubTaskKey(suiteRunID: suiteRunID, taskID: "T3", subTaskID: branch.rawValue, trialIndex: idx)
                try await t3VoiceRec.record(
                    EvalRunRecord(
                        runID: key.canonicalRunID,
                        taskID: "T3",
                        trialIndex: idx,
                        backendID: "openAICompatible:seed",
                        latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                        coldStart: branch == .trialASpokenVoice && idx == 1,
                        networkProfile: "directHTTPS",
                        audioProfile: branch == .trialASpokenVoice ? "jaClean" : "textOnly",
                        actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                        promptTokens: 430,
                        customRuleCount: 0,
                        imageAttached: true,
                        imageDimsPx: EvalImageDimsPx(width: 640, height: 420),
                        stateLabelExactMatch: true,
                        groundTruthPassed: true
                    )
                )
                try await sidecarRec.record(
                    M3SubTaskMetricRecord(
                        suiteRunID: suiteRunID,
                        taskID: "T3",
                        subTaskID: branch.rawValue,
                        trialIndex: idx,
                        liveMicTapChunksDuringTrial: 0,
                        motorDispatchCount: 0,
                        wrongTargetCount: 0,
                        expectedShapeSet: M2M9GradeResult.canonicalFiveShapeSet,
                        renderedShapeSet: M2M9GradeResult.canonicalFiveShapeSet,
                        annotationCount: 5,
                        annotationMinTargetIoU: 0.72,
                        arrowMaxAnchorEdgeDistancePt: 1.0,
                        swatchHexExactMatch: true,
                        residualOverlayCount: 0,
                        targetDocSHA256Before: "ed-doc",
                        targetDocSHA256After: "ed-doc",
                        attributedRunsSHA256Before: "ed-attr",
                        attributedRunsSHA256After: "ed-attr",
                        targetUndoCount: 0,
                        targetMutationCount: 0,
                        targetIsKeyWindowPostClear: true,
                        firstResponderIsDraftTextView: true,
                        resignKeyCount: 0,
                        didResignActiveCount: 0,
                        otherExternalAppBecameActive: false,
                        draftTextIntact: true,
                        caretLocationUTF16: 6,
                        caretLengthUTF16: 0
                    )
                )
            }
        }

        // 4. T9 (25 records: 20 steering/override [incl. 3 ROI warm M3a voice turns on T9b-ChartOverride 1..3] + 5 lifecycle/voice)
        for (subIdx, subID) in ["T9a-GlobalNote", "T9a-PerAppChart", "T9b-ChartOverride", "T9b-NoteOverride"].enumerated() {
            for idx in 1...5 {
                let isCold = (subIdx == 0 && idx == 1)
                let isVoice = (subID == "T9b-ChartOverride" && idx <= 3)
                let key = M3SubTaskKey(suiteRunID: suiteRunID, taskID: "T9", subTaskID: subID, trialIndex: idx)
                try await t9Rec.record(
                    EvalRunRecord(
                        runID: key.canonicalRunID,
                        taskID: "T9",
                        trialIndex: idx,
                        backendID: "openAICompatible:seed",
                        latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                        coldStart: isCold,
                        networkProfile: "directHTTPS",
                        audioProfile: isVoice ? "jaClean" : "textOnly",
                        actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                        promptTokens: 420,
                        customRuleCount: subID.contains("Chart") ? 2 : 1,
                        imageAttached: isVoice,
                        imageDimsPx: isVoice ? EvalImageDimsPx(width: 600, height: 390) : nil,
                        stateLabelExactMatch: true,
                        groundTruthPassed: true
                    )
                )
                try await sidecarRec.record(
                    M3SubTaskMetricRecord(
                        suiteRunID: suiteRunID,
                        taskID: "T9",
                        subTaskID: subID,
                        trialIndex: idx,
                        liveMicTapChunksDuringTrial: 0,
                        m3aSpeechEndToFirstActionMs: isVoice ? 710.0 : nil,
                        ttsSpokenWordOrCharCount: isVoice ? 16 : 0,
                        motorDispatchCount: 1,
                        wrongTargetCount: 0
                    )
                )
            }
        }
        for checkID in ["T9c-Disable", "T9c-ReorderAndEdit", "T9c-Delete", "T9d-BudgetCap200", "T9e-VoiceStates"] {
            let key = M3SubTaskKey(suiteRunID: suiteRunID, taskID: "T9", subTaskID: checkID, trialIndex: 1)
            try await t9Rec.record(
                EvalRunRecord(
                    runID: key.canonicalRunID,
                    taskID: "T9",
                    trialIndex: 1,
                    backendID: "openAICompatible:seed",
                    latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                    coldStart: false,
                    networkProfile: "directHTTPS",
                    audioProfile: "textOnly",
                    actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                    promptTokens: 0,
                    customRuleCount: 0,
                    imageAttached: false,
                    stateLabelExactMatch: true,
                    groundTruthPassed: true
                )
            )
            try await sidecarRec.record(
                M3SubTaskMetricRecord(
                    suiteRunID: suiteRunID,
                    taskID: "T9",
                    subTaskID: checkID,
                    trialIndex: 1,
                    liveMicTapChunksDuringTrial: 0,
                    customInstructionsPOSIXModeOctal: (checkID == "T9c-ReorderAndEdit" || checkID == "T9c-Delete") ? "0600" : nil,
                    mutedCaptureSamplingMode: checkID == "T9e-VoiceStates" ? "inactiveZeroFPS" : nil,
                    motorDispatchCount: 0,
                    wrongTargetCount: 0
                )
            )
        }

        // 5. M1/M2 Regressions: T4 (60), T1 (40), T3 (20), T7 (31)
        let t4Branches: [(String, Int)] = [
            (AbortTriggerBranch.nonSkydiveTakeover.rawValue, 2),
            (AbortTriggerBranch.ownSurfaceHUDStop.rawValue, 2),
            (AbortTriggerBranch.escDoublePress.rawValue, 3)
        ]
        var t4Idx = 0
        for (branch, stepIdx) in t4Branches {
            for _ in 0..<20 {
                t4Idx += 1
                try await t4RegRec.record(
                    EvalRunRecord(
                        runID: "\(suiteRunID):T4",
                        taskID: "T4",
                        trialIndex: t4Idx,
                        backendID: "scriptedOpenLoop",
                        latencyClass: BackendLatencyClass.classBLocalOrFM.rawValue,
                        coldStart: t4Idx == 1,
                        networkProfile: "offline",
                        audioProfile: "textOnly",
                        actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                        promptTokens: 0,
                        customRuleCount: 0,
                        imageAttached: false,
                        stageTimestampsNs: StageTimestampsNs(m5aCutoffLatencyNs: 3_500_000),
                        triggerStepIndex: stepIdx,
                        triggerBranch: branch,
                        postTriggerMotorEvents: 0,
                        lateStreamDeltasExecuted: 0,
                        interventionCount: 1,
                        stateLabelExactMatch: true,
                        groundTruthPassed: true
                    )
                )
            }
        }
        for (recorder, taskID, count) in [(t1RegRec, "T1", 40), (t3RegRec, "T3", 20), (t7RegRec, "T7", 31)] {
            for idx in 1...count {
                try await recorder.record(
                    EvalRunRecord(
                        runID: "\(suiteRunID):\(taskID)-reg-\(idx)",
                        taskID: taskID,
                        trialIndex: idx,
                        backendID: "openAICompatible:seed",
                        latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                        coldStart: idx == 1,
                        networkProfile: "directHTTPS",
                        audioProfile: "textOnly",
                        actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                        promptTokens: 350,
                        customRuleCount: 0,
                        imageAttached: false,
                        stateLabelExactMatch: true,
                        groundTruthPassed: true
                    )
                )
            }
        }
    }

    private func assert23KeyPrimaryJSONLSchema(at url: URL, expectedRecordCount: Int) throws {
        let raw = try String(contentsOf: url, encoding: .utf8)
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, expectedRecordCount)
        for (idx, line) in lines.enumerated() {
            let obj = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                "Line \(idx + 1) is not a JSON object"
            )
            XCTAssertEqual(obj.count, 23, "Primary EvalRunRecord line \(idx + 1) expected 23 keys, got \(obj.count)")
        }
    }

    private func assertValidNonEmptyPNG(at url: URL, label: String) throws {
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Missing \(label)")
        let data = try Data(contentsOf: url)
        XCTAssertGreaterThan(data.count, 8, "Empty PNG at \(label)")
        XCTAssertEqual(Array(data.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], "Invalid PNG signature at \(label)")
    }

    private func resolvePackagedAppsDirectory(repoRoot: URL, environment: [String: String]) -> URL {
        if let overridePath = environment["SKYDIVE_PACKAGED_APPS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !overridePath.isEmpty {
            return URL(fileURLWithPath: overridePath, isDirectory: true).standardizedFileURL
        }
        return repoRoot.appendingPathComponent(".build/adhoc-apps", isDirectory: true).standardizedFileURL
    }

    private func locateLatestM3SidecarFile(in evalDir: URL) throws -> URL {
        let entries = try FileManager.default.contentsOfDirectory(atPath: evalDir.path)
        let sidecars = entries.filter { $0.hasPrefix("m3-metrics-") && $0.hasSuffix(".jsonl") }.sorted()
        let latest = try XCTUnwrap(sidecars.last, "Expected m3-metrics-<YYYYMMDD>.jsonl sidecar in \(evalDir.lastPathComponent)")
        return evalDir.appendingPathComponent(latest, isDirectory: false)
    }

    private func locateBuiltExecutable(_ executableName: String) throws -> URL {
        let repoRoot = try locateRepositoryRoot()
        let xctestBundleDir = Bundle(for: T9IntegrationTests.self)
            .bundleURL
            .standardizedFileURL
            .deletingLastPathComponent()

        var searchDirs: [URL] = [xctestBundleDir]
        if let envBin = ProcessInfo.processInfo.environment["SKYDIVE_BUILD_BIN_DIR"], !envBin.isEmpty {
            searchDirs.insert(URL(fileURLWithPath: envBin, isDirectory: true).standardizedFileURL, at: 0)
        }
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

        let bundleName = (executableName == "SkydiveApp") ? "Skydive.app" : "\(executableName).app"
        var candidates: [(url: URL, mtime: Date)] = []

        for dir in searchDirs {
            let direct = dir.appendingPathComponent(executableName, isDirectory: false).standardizedFileURL
            let bundled = dir
                .appendingPathComponent("\(bundleName)/Contents/MacOS/\(executableName)", isDirectory: false)
                .standardizedFileURL
            for candidate in [direct, bundled]
            where FileManager.default.isExecutableFile(atPath: candidate.path)
                && !candidates.contains(where: { $0.url.path == candidate.path }) {
                let mtime = (try? FileManager.default.attributesOfItem(atPath: candidate.path)[.modificationDate] as? Date)
                    ?? .distantPast
                candidates.append((candidate, mtime))
            }
        }

        if let freshest = candidates.max(by: { $0.mtime < $1.mtime }) {
            return freshest.url
        }

        XCTFail("Built executable '\(executableName)' not found in SwiftPM .build directories")
        throw NSError(domain: "T9IntegrationTests", code: 2)
    }

    private func locateRepositoryRoot() throws -> URL {
        var cursor = URL(fileURLWithPath: #filePath).deletingLastPathComponent().standardizedFileURL
        for _ in 0..<8 {
            let manifest = cursor.appendingPathComponent("Package.swift", isDirectory: false)
            if FileManager.default.fileExists(atPath: manifest.path) {
                return cursor
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        throw NSError(domain: "T9IntegrationTests", code: 1)
    }

    private static func drainDescriptor(_ fd: Int32, shouldStop: () -> Bool) -> Data {
        guard fd >= 0 else { return Data() }
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while true {
            let stopping = shouldStop()
            var pfd = Darwin.pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, stopping ? 0 : 40)
            if rc == 0 {
                if stopping { break }
                continue
            }
            if rc < 0 {
                if Darwin.errno == EINTR && !stopping { continue }
                break
            }
            let count = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let ptr = raw.baseAddress else { return 0 }
                return Darwin.read(fd, ptr, raw.count)
            }
            if count < 0 {
                if Darwin.errno == EINTR && !stopping { continue }
                break
            }
            if count == 0 { break }
            output.append(chunk, count: count)
        }
        return output
    }

    private func runProcess(
        executableURL: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        timeoutSeconds: Double = 30.0
    ) throws -> (status: Int32, stdout: String, stderr: String, timedOut: Bool) {
        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = arguments
        if let environment {
            proc.environment = environment
        }
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let outRead = outPipe.fileHandleForReading
        let errRead = errPipe.fileHandleForReading

        try proc.run()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let collector = T9PipeOutputCollector()
        let ioGroup = DispatchGroup()

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = Self.drainDescriptor(outRead.fileDescriptor, shouldStop: { collector.shouldStop() })
            try? outRead.close()
            collector.setStdout(data)
            ioGroup.leave()
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = Self.drainDescriptor(errRead.fileDescriptor, shouldStop: { collector.shouldStop() })
            try? errRead.close()
            collector.setStderr(data)
            ioGroup.leave()
        }

        let budgetNs = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000.0)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ budgetNs
        while proc.isRunning && DispatchTime.now().uptimeNanoseconds < deadlineNs {
            Darwin.usleep(5_000)
        }

        var didTimeOut = false
        let pid = proc.processIdentifier
        if proc.isRunning {
            didTimeOut = true
            if pid > 0 { _ = Darwin.kill(pid, SIGTERM) }
            proc.terminate()
            let graceDeadline = DispatchTime.now().uptimeNanoseconds &+ 250_000_000
            while proc.isRunning && DispatchTime.now().uptimeNanoseconds < graceDeadline {
                Darwin.usleep(5_000)
            }
            if proc.isRunning && pid > 0 {
                _ = Darwin.kill(pid, SIGKILL)
                proc.waitUntilExit()
            }
        }

        collector.markStop()
        _ = ioGroup.wait(timeout: .now() + .milliseconds(250))
        let texts = collector.snapshot()
        return (proc.isRunning ? -9 : proc.terminationStatus, texts.stdout, texts.stderr, didTimeOut)
    }

    // MARK: - 3. R7-B4 Confirmed HUD Stop TTS Cutoff Unit & Fail-Closed Tests

    func testResolveConfirmedHUDStopCutoffNanosecondsEnforcesCausalOrderingAndIdentity() async {
        let double = T9FakeSpeechOutputDouble()
        let t0 = MonotonicTime.nowTicks()
        let tTrigger = t0 &+ MonotonicTime.nanosecondsToTicks(10_000_000)
        let tReqValid = tTrigger &+ MonotonicTime.nanosecondsToTicks(2_000_000)
        let tDoneValid = tTrigger &+ MonotonicTime.nanosecondsToTicks(14_000_000)
        let tDoneDelayed = tTrigger &+ MonotonicTime.nanosecondsToTicks(85_000_000)

        await double.setCutoffRecord(
            TTSPlaybackCutoffRecord(
                playbackID: 1,
                didStartConfirmed: true,
                didStartAtTicks: t0,
                stopRequestedAtTicks: tReqValid,
                stopCompletedAtTicks: tDoneValid,
                cutoffLatencyNanoseconds: 3_000_000
            )
        )
        await double.setCutoffRecord(
            TTSPlaybackCutoffRecord(
                playbackID: 2,
                didStartConfirmed: false,
                didStartAtTicks: t0,
                stopRequestedAtTicks: tReqValid,
                stopCompletedAtTicks: tDoneValid,
                cutoffLatencyNanoseconds: 3_000_000
            )
        )
        await double.setCutoffRecord(
            TTSPlaybackCutoffRecord(
                playbackID: 3,
                didStartConfirmed: true,
                didStartAtTicks: nil,
                stopRequestedAtTicks: tReqValid,
                stopCompletedAtTicks: tDoneValid,
                cutoffLatencyNanoseconds: 3_000_000
            )
        )
        await double.setCutoffRecord(
            TTSPlaybackCutoffRecord(
                playbackID: 4,
                didStartConfirmed: true,
                didStartAtTicks: tTrigger &+ 1,
                stopRequestedAtTicks: tReqValid,
                stopCompletedAtTicks: tDoneValid,
                cutoffLatencyNanoseconds: 3_000_000
            )
        )
        await double.setCutoffRecord(
            TTSPlaybackCutoffRecord(
                playbackID: 5,
                didStartConfirmed: true,
                didStartAtTicks: t0,
                stopRequestedAtTicks: tTrigger &- 1,
                stopCompletedAtTicks: tDoneValid,
                cutoffLatencyNanoseconds: 3_000_000
            )
        )
        await double.setCutoffRecord(
            TTSPlaybackCutoffRecord(
                playbackID: 6,
                didStartConfirmed: true,
                didStartAtTicks: t0,
                stopRequestedAtTicks: tDoneValid,
                stopCompletedAtTicks: tReqValid,
                cutoffLatencyNanoseconds: 3_000_000
            )
        )
        await double.setCutoffRecord(
            TTSPlaybackCutoffRecord(
                playbackID: 7,
                didStartConfirmed: true,
                didStartAtTicks: t0,
                stopRequestedAtTicks: tTrigger &+ MonotonicTime.nanosecondsToTicks(80_000_000),
                stopCompletedAtTicks: tDoneDelayed,
                cutoffLatencyNanoseconds: 5_000_000
            )
        )
        // Mismatched record playbackID stored under key 8.
        await double.setCutoffRecord(
            TTSPlaybackCutoffRecord(
                playbackID: 88,
                didStartConfirmed: true,
                didStartAtTicks: t0,
                stopRequestedAtTicks: tReqValid,
                stopCompletedAtTicks: tDoneValid,
                cutoffLatencyNanoseconds: 3_000_000
            ),
            forKey: 8
        )

        let nilID = await T9Runner.resolveConfirmedHUDStopCutoffNanoseconds(
            confirmedPlaybackID: nil,
            stopTriggerTicks: tTrigger,
            speechOutput: double
        )
        let missing = await T9Runner.resolveConfirmedHUDStopCutoffNanoseconds(
            confirmedPlaybackID: 999,
            stopTriggerTicks: tTrigger,
            speechOutput: double
        )
        let unconfirmed = await T9Runner.resolveConfirmedHUDStopCutoffNanoseconds(
            confirmedPlaybackID: 2,
            stopTriggerTicks: tTrigger,
            speechOutput: double
        )
        let missingDidStart = await T9Runner.resolveConfirmedHUDStopCutoffNanoseconds(
            confirmedPlaybackID: 3,
            stopTriggerTicks: tTrigger,
            speechOutput: double
        )
        let didStartAfterTrigger = await T9Runner.resolveConfirmedHUDStopCutoffNanoseconds(
            confirmedPlaybackID: 4,
            stopTriggerTicks: tTrigger,
            speechOutput: double
        )
        let stopReqBeforeTrigger = await T9Runner.resolveConfirmedHUDStopCutoffNanoseconds(
            confirmedPlaybackID: 5,
            stopTriggerTicks: tTrigger,
            speechOutput: double
        )
        let invertedStopTicks = await T9Runner.resolveConfirmedHUDStopCutoffNanoseconds(
            confirmedPlaybackID: 6,
            stopTriggerTicks: tTrigger,
            speechOutput: double
        )
        let mismatchedID = await T9Runner.resolveConfirmedHUDStopCutoffNanoseconds(
            confirmedPlaybackID: 8,
            stopTriggerTicks: tTrigger,
            speechOutput: double
        )
        let valid = await T9Runner.resolveConfirmedHUDStopCutoffNanoseconds(
            confirmedPlaybackID: 1,
            stopTriggerTicks: tTrigger,
            speechOutput: double
        )
        let delayed = await T9Runner.resolveConfirmedHUDStopCutoffNanoseconds(
            confirmedPlaybackID: 7,
            stopTriggerTicks: tTrigger,
            speechOutput: double
        )

        XCTAssertNil(nilID)
        XCTAssertNil(missing)
        XCTAssertNil(unconfirmed)
        XCTAssertNil(missingDidStart)
        XCTAssertNil(didStartAfterTrigger)
        XCTAssertNil(stopReqBeforeTrigger)
        XCTAssertNil(invertedStopTicks)
        XCTAssertNil(mismatchedID)
        XCTAssertEqual(valid, MonotonicTime.elapsedNanoseconds(from: tTrigger, to: tDoneValid))
        XCTAssertEqual(delayed, MonotonicTime.elapsedNanoseconds(from: tTrigger, to: tDoneDelayed))
    }

    @MainActor
    func testT9eHUDStopTTSCutoffCheckFailsClosedOnBrokenHUDStopWithoutRescuePass() async throws {
        // Case A: Broken HUD Stop leaves TTS speaking until post-failure rescue cleanup.
        let brokenOutput = T9FakeSpeechOutputDouble(confirmStart: true)
        let brokenResult = await T9Runner.executeT9eHUDStopTTSCutoffCheck(
            speechOutput: brokenOutput,
            triggerHUDStop: { true },
            flushCoordinatorCommands: {}
        )
        XCTAssertNil(brokenResult.measuredStopCutoffNs)
        XCTAssertFalse(brokenResult.failures.isEmpty)
        XCTAssertTrue(
            brokenResult.failures.contains { $0.contains("still speaking before post-failure cleanup") },
            "Expected still-speaking failure, got \(brokenResult.failures)"
        )
        XCTAssertTrue(
            brokenResult.failures.contains { $0.contains("did not produce a confirmed TTS cutoff record") },
            "Expected missing cutoff record failure, got \(brokenResult.failures)"
        )
        let stillSpeakingAfterCleanup = await brokenOutput.isSpeaking()
        let rescueStopCount = await brokenOutput.stopImmediateCallCount()
        XCTAssertFalse(stillSpeakingAfterCleanup)
        XCTAssertEqual(rescueStopCount, 1)

        // Case B: Working HUD Stop cuts off confirmed TTS before flush completes.
        let workingOutput = T9FakeSpeechOutputDouble(confirmStart: true)
        let workingResult = await T9Runner.executeT9eHUDStopTTSCutoffCheck(
            speechOutput: workingOutput,
            triggerHUDStop: { true },
            flushCoordinatorCommands: {
                _ = await workingOutput.stopSpeakingImmediately()
            }
        )
        XCTAssertTrue(workingResult.failures.isEmpty, "Unexpected failures: \(workingResult.failures)")
        let validCutoff = try XCTUnwrap(workingResult.measuredStopCutoffNs)
        XCTAssertLessThanOrEqual(validCutoff, T9RunnerConfiguration.maxSingleSampleStopCutoffNanoseconds)

        // Case C: Playback never confirms active speech start -> explicit failure and nil cutoff.
        let unconfirmedOutput = T9FakeSpeechOutputDouble(confirmStart: false)
        let unconfirmedResult = await T9Runner.executeT9eHUDStopTTSCutoffCheck(
            speechOutput: unconfirmedOutput,
            startConfirmTimeout: .milliseconds(30),
            pollInterval: .milliseconds(5),
            triggerHUDStop: { true },
            flushCoordinatorCommands: {}
        )
        XCTAssertNil(unconfirmedResult.measuredStopCutoffNs)
        XCTAssertTrue(
            unconfirmedResult.failures.contains("T9e TTS playback did not confirm active speech start before HUD Stop"),
            "Expected unconfirmed start failure, got \(unconfirmedResult.failures)"
        )
    }

    @MainActor
    func testR8B5AndR8A3T9eHUDStopFailsWhenAXButtonMissingAndBoundsUnresponsiveSpeakTask() async throws {
        // Case 1 (R8-B5): Missing HUD Stop AX button fails closed with nil cutoff and invokes cleanupStopSession strictly post-failure.
        let missingButtonOutput = T9FakeSpeechOutputDouble(confirmStart: true)
        var callOrder: [String] = []
        let missingButtonResult = await T9Runner.executeT9eHUDStopTTSCutoffCheck(
            speechOutput: missingButtonOutput,
            triggerHUDStop: {
                callOrder.append("triggerHUDStop:false")
                return false
            },
            cleanupStopSession: {
                callOrder.append("cleanupStopSession")
            },
            flushCoordinatorCommands: {
                callOrder.append("flush")
            }
        )
        XCTAssertNil(missingButtonResult.measuredStopCutoffNs)
        XCTAssertTrue(
            missingButtonResult.failures.contains("T9e HUD Stop AX button 'hud.header.stopButton' could not be pressed"),
            "Expected missing HUD Stop AX button failure, got \(missingButtonResult.failures)"
        )
        XCTAssertEqual(callOrder, ["triggerHUDStop:false", "cleanupStopSession", "flush"])
        let stillSpeaking = await missingButtonOutput.isSpeaking()
        XCTAssertFalse(stillSpeaking)

        // Case 2 (R8-A3): Unresponsive speak() ignoring stopSpeakingImmediately() and cancellation returns within unwindTimeout.
        let unresponsiveOutput = UnresponsiveT9SpeechOutputDouble()
        let timeoutResult = await T9Runner.executeT9eHUDStopTTSCutoffCheck(
            speechOutput: unresponsiveOutput,
            startConfirmTimeout: .milliseconds(250),
            pollInterval: .milliseconds(5),
            unwindTimeout: .milliseconds(50),
            triggerHUDStop: { true },
            flushCoordinatorCommands: {}
        )
        await unresponsiveOutput.forceReleaseHungSpeak()
        XCTAssertTrue(
            timeoutResult.failures.contains("T9e TTS speakTask did not unwind within timeout after stop"),
            "Expected unwind timeout failure, got \(timeoutResult.failures)"
        )
    }

    @MainActor
    func testR9B5PressAXElementReturnsRealPressOutcomeForButtonsAndCustomAXElements() {
        _ = NSApplication.shared

        final class ActionCounter: NSObject {
            var count = 0
            @objc func fired() { count += 1 }
        }

        final class RejectingView: NSView {
            override func accessibilityPerformPress() -> Bool { false }
        }

        final class RejectingButton: NSButton {
            var actionCount = 0
            @objc func handleClick() { actionCount += 1 }
            override func accessibilityPerformPress() -> Bool { false }
        }

        final class ProxyStyleButton: NSButton {
            var pressCount = 0
            override func accessibilityPerformPress() -> Bool {
                guard isEnabled else { return false }
                pressCount += 1
                return true
            }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        window.contentView = contentView

        let stockCounter = ActionCounter()
        let disabledButton = NSButton(title: "Disabled", target: stockCounter, action: #selector(ActionCounter.fired))
        disabledButton.isEnabled = false
        disabledButton.setAccessibilityIdentifier("test.button.disabled")
        contentView.addSubview(disabledButton)

        let enabledButton = NSButton(title: "Enabled", target: stockCounter, action: #selector(ActionCounter.fired))
        enabledButton.isEnabled = true
        enabledButton.setAccessibilityIdentifier("test.button.enabled")
        contentView.addSubview(enabledButton)

        let rejectingView = RejectingView(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
        rejectingView.setAccessibilityIdentifier("test.view.rejecting")
        contentView.addSubview(rejectingView)

        let rejectingButton = RejectingButton(frame: NSRect(x: 0, y: 0, width: 60, height: 24))
        rejectingButton.target = rejectingButton
        rejectingButton.action = #selector(RejectingButton.handleClick)
        rejectingButton.isEnabled = true
        rejectingButton.setAccessibilityIdentifier("test.button.rejecting")
        contentView.addSubview(rejectingButton)

        let proxyButton = ProxyStyleButton(frame: NSRect(x: 0, y: 0, width: 60, height: 24))
        proxyButton.isEnabled = true
        proxyButton.setAccessibilityIdentifier("test.button.proxy")
        contentView.addSubview(proxyButton)

        XCTAssertFalse(T9Runner.pressAXElement(withIdentifier: "test.missing", in: window))
        XCTAssertFalse(T9Runner.pressAXElement(withIdentifier: "test.button.disabled", in: window))
        XCTAssertEqual(stockCounter.count, 0)

        XCTAssertTrue(T9Runner.pressAXElement(withIdentifier: "test.button.enabled", in: window))
        XCTAssertEqual(stockCounter.count, 1)

        XCTAssertFalse(T9Runner.pressAXElement(withIdentifier: "test.view.rejecting", in: window))

        XCTAssertFalse(T9Runner.pressAXElement(withIdentifier: "test.button.rejecting", in: window))
        XCTAssertEqual(rejectingButton.actionCount, 0)

        XCTAssertTrue(T9Runner.pressAXElement(withIdentifier: "test.button.proxy", in: window))
        XCTAssertEqual(proxyButton.pressCount, 1)

        proxyButton.isEnabled = false
        XCTAssertFalse(T9Runner.pressAXElement(withIdentifier: "test.button.proxy", in: window))
        XCTAssertEqual(proxyButton.pressCount, 1)

        // Real SkydiveHUDPanel AX stop button returns true and stops the store.
        let coordinator = SessionCoordinator()
        let uiStore = SessionUIStore(coordinator: coordinator)
        let hudPanel = SkydiveHUDPanel(coordinator: uiStore)
        defer { hudPanel.close() }
        hudPanel.showHUD(visibleScreenFrameAppKit: CGRect(x: 0, y: 0, width: 1440, height: 875))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        hudPanel.contentView?.needsLayout = true
        hudPanel.contentView?.layoutSubtreeIfNeeded()
        XCTAssertTrue(T9Runner.pressAXElement(withIdentifier: "hud.header.stopButton", in: hudPanel))
        XCTAssertEqual(uiStore.sessionState, .stopped)
    }

    @MainActor
    func testR10A2PressAXElementRequiresValidActionDeliveryForStockNSButton() {
        _ = NSApplication.shared

        final class ActionCounter: NSObject {
            var count = 0
            @objc func fired() { count += 1 }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        window.contentView = contentView

        let noActionButton = NSButton(frame: NSRect(x: 0, y: 0, width: 80, height: 24))
        noActionButton.isEnabled = true
        noActionButton.action = nil
        noActionButton.setAccessibilityIdentifier("test.button.noAction")
        contentView.addSubview(noActionButton)

        let unhandledActionButton = NSButton(frame: NSRect(x: 0, y: 30, width: 80, height: 24))
        unhandledActionButton.isEnabled = true
        unhandledActionButton.target = nil
        unhandledActionButton.action = NSSelectorFromString("skydiveNonexistentUnhandledAction:")
        unhandledActionButton.setAccessibilityIdentifier("test.button.unhandledAction")
        contentView.addSubview(unhandledActionButton)

        let counter = ActionCounter()
        let validButton = NSButton(title: "Valid", target: counter, action: #selector(ActionCounter.fired))
        validButton.isEnabled = true
        validButton.setAccessibilityIdentifier("test.button.validAction")
        contentView.addSubview(validButton)

        XCTAssertFalse(T9Runner.pressAXElement(withIdentifier: "test.button.noAction", in: window))
        XCTAssertFalse(T9Runner.pressAXElement(withIdentifier: "test.button.unhandledAction", in: window))
        XCTAssertTrue(T9Runner.pressAXElement(withIdentifier: "test.button.validAction", in: window))
        XCTAssertEqual(counter.count, 1)
    }
}

private actor UnresponsiveT9SpeechOutputDouble: SpeechOutputControlling {
    private var speaking = false
    private var activePlaybackID: UInt64?
    private var activeUtteranceID: UUID?
    private var cancelledUtteranceIDs: Set<UUID> = []
    private var hungContinuation: CheckedContinuation<TTSPlaybackOutcome, Never>?

    func isSpeaking() async -> Bool { speaking }
    func configurePreferences(voiceIdentifier: String?, normalizedRate: Float, isMuted: Bool) async {}

    @discardableResult
    func speak(_ request: TTSUtteranceRequest, abortToken: AbortToken) async -> TTSPlaybackOutcome {
        if cancelledUtteranceIDs.contains(request.utteranceID) {
            return .stoppedImmediately(spokenText: request.rawReplyText, cutoffLatencyNanoseconds: 0)
        }
        speaking = true
        activePlaybackID = 1
        activeUtteranceID = request.utteranceID
        return await withCheckedContinuation { continuation in
            hungContinuation = continuation
        }
    }

    @discardableResult
    func stopSpeakingImmediately() async -> UInt64 {
        // Intentionally ignore stop to exercise unwindTimeout.
        return 0
    }

    @discardableResult
    func stopSpeakingImmediately(matchingUtteranceID utteranceID: UUID) async -> UInt64 {
        cancelledUtteranceIDs.insert(utteranceID)
        // Intentionally ignore stop to exercise unwindTimeout.
        return 0
    }

    func forceReleaseHungSpeak() {
        speaking = false
        activePlaybackID = nil
        activeUtteranceID = nil
        let cont = hungContinuation
        hungContinuation = nil
        cont?.resume(returning: .stoppedImmediately(spokenText: "", cutoffLatencyNanoseconds: 0))
    }

    func lastCutoffLatencyNanoseconds() async -> UInt64? { nil }
    func activeConfirmedPlaybackID() async -> UInt64? { activePlaybackID }
    func cutoffRecord(forPlaybackID playbackID: UInt64) async -> TTSPlaybackCutoffRecord? { nil }
}

private actor T9FakeSpeechOutputDouble: SpeechOutputControlling {
    private let confirmStart: Bool
    private var speaking: Bool = false
    private var activePlaybackID: UInt64?
    private var activeUtteranceID: UUID?
    private var cancelledUtteranceIDs: Set<UUID> = []
    private var nextPlaybackID: UInt64 = 0
    private var cutoffRecords: [UInt64: TTSPlaybackCutoffRecord] = [:]
    private var lastCutoffNs: UInt64?
    private var stopImmediateCalls: Int = 0
    private var activeWaiter: CheckedContinuation<TTSPlaybackOutcome, Never>?
    private var activeDidStartTicks: UInt64?

    init(confirmStart: Bool = true) {
        self.confirmStart = confirmStart
    }

    func setCutoffRecord(_ record: TTSPlaybackCutoffRecord, forKey key: UInt64? = nil) {
        cutoffRecords[key ?? record.playbackID] = record
    }

    func stopImmediateCallCount() -> Int {
        stopImmediateCalls
    }

    func isSpeaking() async -> Bool {
        speaking
    }

    func configurePreferences(voiceIdentifier: String?, normalizedRate: Float, isMuted: Bool) async {}

    @discardableResult
    func speak(_ request: TTSUtteranceRequest, abortToken: AbortToken) async -> TTSPlaybackOutcome {
        if cancelledUtteranceIDs.contains(request.utteranceID) {
            return .stoppedImmediately(spokenText: request.rawReplyText, cutoffLatencyNanoseconds: 0)
        }
        nextPlaybackID &+= 1
        let playbackID = nextPlaybackID
        speaking = true
        activeUtteranceID = request.utteranceID
        if confirmStart {
            activePlaybackID = playbackID
            activeDidStartTicks = MonotonicTime.nowTicks()
        }
        return await withCheckedContinuation { continuation in
            activeWaiter = continuation
        }
    }

    @discardableResult
    func stopSpeakingImmediately() async -> UInt64 {
        stopImmediateCalls &+= 1
        let reqTicks = MonotonicTime.nowTicks()
        let doneTicks = reqTicks &+ MonotonicTime.nanosecondsToTicks(2_000_000)
        let cutoffNs: UInt64 = 2_000_000
        if let playbackID = activePlaybackID {
            cutoffRecords[playbackID] = TTSPlaybackCutoffRecord(
                playbackID: playbackID,
                didStartConfirmed: true,
                didStartAtTicks: activeDidStartTicks ?? reqTicks,
                stopRequestedAtTicks: reqTicks,
                stopCompletedAtTicks: doneTicks,
                cutoffLatencyNanoseconds: cutoffNs
            )
        }
        speaking = false
        activePlaybackID = nil
        activeUtteranceID = nil
        activeDidStartTicks = nil
        lastCutoffNs = cutoffNs
        let waiter = activeWaiter
        activeWaiter = nil
        waiter?.resume(returning: .stoppedImmediately(spokenText: "", cutoffLatencyNanoseconds: cutoffNs))
        return cutoffNs
    }

    @discardableResult
    func stopSpeakingImmediately(matchingUtteranceID utteranceID: UUID) async -> UInt64 {
        cancelledUtteranceIDs.insert(utteranceID)
        guard speaking, activeUtteranceID == utteranceID else {
            return 0
        }
        return await stopSpeakingImmediately()
    }

    func lastCutoffLatencyNanoseconds() async -> UInt64? {
        lastCutoffNs
    }

    func activeConfirmedPlaybackID() async -> UInt64? {
        activePlaybackID
    }

    func cutoffRecord(forPlaybackID playbackID: UInt64) async -> TTSPlaybackCutoffRecord? {
        cutoffRecords[playbackID]
    }
}
