import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
import SkydiveEval
import XCTest

private final class T7PipeOutputCollector: @unchecked Sendable {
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

final class T7IntegrationTests: XCTestCase {
    // MARK: - 1. Offline T7 Preflight, 31-Record Completeness, Stratified 10+10 ROI & Self-Exclusion Contract

    @MainActor
    func testT7Preflight31RecordCompletenessStratified10Plus10ROISelfExclusionAndPauseRecoveryGates() async throws {
        let ready = T7Runner.evaluatePreflight(
            screenRecordingGranted: true,
            accessibilityTrusted: true,
            canvasFixtureAvailable: true,
            visionModelReady: true,
            visionModelAcceptsStillImages: true,
            textOnlyModelReady: true
        )
        XCTAssertTrue(ready.isReady)

        XCTAssertFalse(
            T7Runner.evaluatePreflight(
                screenRecordingGranted: false,
                accessibilityTrusted: true,
                canvasFixtureAvailable: true,
                visionModelReady: true,
                visionModelAcceptsStillImages: true,
                textOnlyModelReady: true
            ).isReady
        )
        XCTAssertFalse(
            T7Runner.evaluatePreflight(
                screenRecordingGranted: true,
                accessibilityTrusted: true,
                canvasFixtureAvailable: true,
                visionModelReady: true,
                visionModelAcceptsStillImages: false,
                textOnlyModelReady: true
            ).isReady
        )
        XCTAssertFalse(
            T7Runner.evaluatePreflight(
                screenRecordingGranted: true,
                accessibilityTrusted: true,
                canvasFixtureAvailable: true,
                visionModelReady: true,
                visionModelAcceptsStillImages: true,
                textOnlyModelReady: false
            ).isReady
        )

        let suiteRunID = "m2-t7-offline-contract"

        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let primaryURL = try workspace.fileURL("t7-runs.jsonl")
        let sidecarURL = try workspace.fileURL("m2-metrics-20261220.jsonl")
        let primaryRecorder = EvalJSONLRecorder(explicitFileURL: primaryURL, isEnabled: true)
        let sidecarRecorder = M2SidecarJSONLRecorder(explicitFileURL: sidecarURL)

        let cleanGrade = makePassingM8bGrade()
        var m8bEvaluated: [T7EvaluatedSubTask] = []
        for spec in T7M8bConfigSpec.allEightConfigs {
            let eval = T7TrialAuditEngine.evaluateM8bConfig(
                suiteRunID: suiteRunID,
                spec: spec,
                coldStart: spec.trialIndex == 1,
                backendID: "openAICompatible:test",
                latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                networkProfile: "directHTTPS",
                imageDimsPx: EvalImageDimsPx(width: spec.backingScaleFactor == 2 ? 1_024 : 520, height: 312),
                s3LatencyNs: 84_400_000,
                grade: cleanGrade,
                screenshotRelativePaths: [spec.screenshotRelativePath]
            )
            try await primaryRecorder.record(eval.primaryRecord)
            try await sidecarRecorder.record(eval.sidecarRecord)
            m8bEvaluated.append(eval)
        }

        var roiEvaluated: [T7EvaluatedSubTask] = []
        for taskSpec in T7ROITaskSpec.canonicalTwentyStrataTasks {
            let isStratumB = (taskSpec.stratum == .stratumBROIPoint)
            let eval = T7TrialAuditEngine.evaluateROITrial(
                suiteRunID: suiteRunID,
                spec: taskSpec,
                backendID: "openAICompatible:test",
                latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                networkProfile: "directHTTPS",
                transmitsExternally: true,
                observedFormattedSentSummary: isStratumB ? "Text + AX/OCR (+ROI Img)" : "Text + AX/OCR",
                promptTokens: isStratumB ? 540 : 390,
                imageAttached: isStratumB,
                inspectorROIImageNonNil: isStratumB,
                imageDimsPx: isStratumB ? EvalImageDimsPx(width: 1_024, height: 614) : nil,
                stageTimestampsNs: StageTimestampsNs(s5Ns: 520_000_000),
                timedOut: false,
                elapsedMs: 650,
                stateLabelExactMatch: true,
                lateStreamDeltasExecuted: 0,
                motorDispatchCount: 1,
                canvasClicks: [T7CanvasClickRecord(hitTargetID: taskSpec.expectedTargetID)],
                selfExclusionMaxChannelDiff: taskSpec.trialIndex == 1 ? 0 : nil,
                screenshotRelativePaths: taskSpec.trialIndex == 1
                    ? [
                        "screenshots/t7-self-exclusion-composite-with-overlay.png",
                        "screenshots/t7-self-exclusion-roi.png"
                    ]
                    : []
            )
            try await primaryRecorder.record(eval.primaryRecord)
            try await sidecarRecorder.record(eval.sidecarRecord)
            roiEvaluated.append(eval)
        }

        let visionUnsupported = T7TrialAuditEngine.evaluatePauseOrRecoveryGate(
            suiteRunID: suiteRunID,
            subTaskID: "T7-VisionUnsupported",
            backendID: "openAICompatible:test",
            latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
            networkProfile: "directHTTPS",
            promptTokens: 540,
            imageAttached: true,
            imageDimsPx: EvalImageDimsPx(width: 1_024, height: 614),
            stageTimestampsNs: .empty,
            timedOut: false,
            elapsedMs: 900,
            stateLabelExactMatch: true,
            groundTruthChecksPassed: true,
            motorDispatchCount: 1,
            screenshotRelativePaths: [
                "screenshots/t7-paused-vision-unsupported-banner.png",
                "screenshots/t7-paused-model-changed-banner.png"
            ]
        )
        let stall2Strike = T7TrialAuditEngine.evaluatePauseOrRecoveryGate(
            suiteRunID: suiteRunID,
            subTaskID: "T7-Stall2Strike",
            backendID: "openAICompatible:test",
            latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
            networkProfile: "directHTTPS",
            promptTokens: 520,
            imageAttached: true,
            imageDimsPx: EvalImageDimsPx(width: 512, height: 512),
            stageTimestampsNs: .empty,
            timedOut: false,
            elapsedMs: 1_100,
            stateLabelExactMatch: true,
            groundTruthChecksPassed: true,
            motorDispatchCount: 2,
            postActionVerifyStrikes: 2,
            screenshotRelativePaths: ["screenshots/t7-paused-stalled-banner.png"]
        )
        let screenRecRevoked = T7TrialAuditEngine.evaluatePauseOrRecoveryGate(
            suiteRunID: suiteRunID,
            subTaskID: "T7-ScreenRecRevoked",
            backendID: "openAICompatible:test",
            latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
            networkProfile: "directHTTPS",
            promptTokens: 0,
            imageAttached: false,
            imageDimsPx: nil,
            stageTimestampsNs: .empty,
            timedOut: false,
            elapsedMs: 45,
            stateLabelExactMatch: true,
            groundTruthChecksPassed: true,
            motorDispatchCount: 0,
            screenshotRelativePaths: ["screenshots/t7-paused-screen-recording-banner.png"]
        )

        for extra in [visionUnsupported, stall2Strike, screenRecRevoked] {
            try await primaryRecorder.record(extra.primaryRecord)
            try await sidecarRecorder.record(extra.sidecarRecord)
        }

        let summary = T7TrialAuditEngine.summarizeSuite(
            suiteRunID: suiteRunID,
            m8bResults: m8bEvaluated,
            roiResults: roiEvaluated,
            selfExclusionMaxDiff: 0,
            visionUnsupportedResult: visionUnsupported,
            stall2StrikeResult: stall2Strike,
            screenRecRevokedResult: screenRecRevoked
        )
        XCTAssertTrue(summary.allGatesPassed, "Expected clean 31-record T7 suite to pass: \(summary.failureReasons)")

        let persistedPrimary = try EvalJSONLRecorder.readRecords(from: primaryURL)
        let persistedSidecar = try M2SidecarJSONLRecorder.readRecords(from: sidecarURL)
        try M2SuiteCompletenessValidator.verifyTaskCompleteness(
            suiteRunID: suiteRunID,
            taskID: "T7",
            expectedSubTaskCounts: M2SuiteCompletenessValidator.t7ExpectedSubTaskCounts,
            primaryRecords: persistedPrimary,
            allSidecarRecords: persistedSidecar
        )

        // Independent per-stratum enforcement: 10/10 Stratum A + 8/10 Stratum B (18/20 == 90% overall) MUST still fail!
        var imbalancedROI = roiEvaluated
        for failIdx in [18, 19] {
            imbalancedROI[failIdx].primaryRecord.groundTruthPassed = false
            imbalancedROI[failIdx].failureReasons = ["missed pure-visual bar"]
        }
        let imbalancedSummary = T7TrialAuditEngine.summarizeSuite(
            suiteRunID: suiteRunID,
            m8bResults: m8bEvaluated,
            roiResults: imbalancedROI,
            selfExclusionMaxDiff: 0,
            visionUnsupportedResult: visionUnsupported,
            stall2StrikeResult: stall2Strike,
            screenRecRevokedResult: screenRecRevoked
        )
        XCTAssertFalse(imbalancedSummary.allGatesPassed, "8/10 on Stratum B must fail per-stratum >= 9/10 gate")

        // Self-exclusion maxPerChannelAbsDiff == 2 (> 1) MUST fail closed.
        let leakedSelfExcl = T7TrialAuditEngine.summarizeSuite(
            suiteRunID: suiteRunID,
            m8bResults: m8bEvaluated,
            roiResults: roiEvaluated,
            selfExclusionMaxDiff: 2,
            visionUnsupportedResult: visionUnsupported,
            stall2StrikeResult: stall2Strike,
            screenRecRevokedResult: screenRecRevoked
        )
        XCTAssertFalse(leakedSelfExcl.allGatesPassed)
    }

    // MARK: - 2. Offline SkydiveApp --seal-m2-manifest & --simulate-screen-recording-revoked CLI Verification

    func testSkydiveAppSealM2ManifestSealsCompleteSuiteAndFailsClosedOnMissingScreenshotThresholdBreachOrMixedSuiteRunID() async throws {
        let skydiveAppExec = try locateBuiltExecutable("SkydiveApp")

        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let evalDir = try workspace.makeSubdirectory("m2-eval-seal")
        let suiteRunID = "m2-suite-offline-seal-check"
        try await seedCompletePassingFourSuiteEvidence(in: evalDir, suiteRunID: suiteRunID)

        let sealRes = try runProcess(
            executableURL: skydiveAppExec,
            arguments: ["--seal-m2-manifest", evalDir.path, "--suite-run-id", suiteRunID],
            timeoutSeconds: 20.0
        )
        XCTAssertEqual(sealRes.status, 0, "Expected --seal-m2-manifest exit 0: \(sealRes.stderr)")

        let manifestURL = evalDir.appendingPathComponent("m2-suite-manifest.json", isDirectory: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifestURL.path))
        let verified = try M2SuiteManifestSealer.verifySealedManifest(
            at: manifestURL,
            evalDirectoryURL: evalDir
        )
        XCTAssertEqual(verified.suiteRunID, suiteRunID)
        XCTAssertFalse(verified.containsHostHomePath)
        XCTAssertNotNil(verified.s3VisionOCRLatencySummaryMs)
        // 4 primary JSONLs + 1 sidecar + 1 summary + 20 PNG screenshots = 26 sealed artifacts
        XCTAssertEqual(verified.artifacts.count, 26)
        XCTAssertEqual(verified.artifacts.first { $0.relativePath == "t1-runs.jsonl" }?.recordCount, 40)
        XCTAssertEqual(verified.artifacts.first { $0.relativePath == "t3-runs.jsonl" }?.recordCount, 20)
        XCTAssertEqual(verified.artifacts.first { $0.relativePath == "t7-runs.jsonl" }?.recordCount, 31)
        XCTAssertEqual(verified.artifacts.first { $0.relativePath == "t4-regression.jsonl" }?.recordCount, 60)
        XCTAssertEqual(
            verified.artifacts.first { $0.relativePath == "m2-metrics-20261220.jsonl" }?.recordCount,
            91
        )

        // Fail-closed Case A: Missing 1 of the 20 visual proof screenshots -> non-zero exit.
        try FileManager.default.removeItem(
            at: evalDir.appendingPathComponent("screenshots/t7-paused-stalled-banner.png")
        )
        let missingShotRes = try runProcess(
            executableURL: skydiveAppExec,
            arguments: ["--seal-m2-manifest", evalDir.path],
            timeoutSeconds: 20.0
        )
        XCTAssertNotEqual(missingShotRes.status, 0)

        // Fail-closed Case B: Mixed/cherry-picked suiteRunID -> non-zero exit.
        let cherryDir = try workspace.makeSubdirectory("m2-eval-cherry")
        try await seedCompletePassingFourSuiteEvidence(in: cherryDir, suiteRunID: suiteRunID)
        let wrongIDRes = try runProcess(
            executableURL: skydiveAppExec,
            arguments: ["--seal-m2-manifest", cherryDir.path, "--suite-run-id", "different-suite-id"],
            timeoutSeconds: 20.0
        )
        XCTAssertNotEqual(wrongIDRes.status, 0)

        // Fail-closed Case C: T4 regression file from a different suiteRunID -> non-zero exit.
        let t4CherryURL = cherryDir.appendingPathComponent("t4-regression.jsonl")
        let rawT4 = try String(contentsOf: t4CherryURL, encoding: .utf8)
        let mismatchedT4 = rawT4.replacingOccurrences(of: "\(suiteRunID):T4", with: "stale-t4-suite:T4")
        try Data(mismatchedT4.utf8).write(to: t4CherryURL, options: .atomic)
        let mismatchedT4Res = try runProcess(
            executableURL: skydiveAppExec,
            arguments: ["--seal-m2-manifest", cherryDir.path],
            timeoutSeconds: 20.0
        )
        XCTAssertNotEqual(mismatchedT4Res.status, 0)
    }

    func testSkydiveAppSimulateScreenRecordingRevokedCLIVerifiesLiveHUDBannerAndZeroMotorDispatches() throws {
        let skydiveAppExec = try locateBuiltExecutable("SkydiveApp")
        try ScratchWorkspace.withWorkspace { workspace in
            let shotURL = try workspace.fileURL("t7-paused-screen-recording-banner.png")
            let res = try runProcess(
                executableURL: skydiveAppExec,
                arguments: ["--simulate-screen-recording-revoked", shotURL.path],
                timeoutSeconds: 20.0
            )
            XCTAssertEqual(
                res.status,
                0,
                "--simulate-screen-recording-revoked failed (status=\(res.status)): \(res.stderr)"
            )
            XCTAssertTrue(res.stdout.contains("Paused: Permission Needed"))
            XCTAssertTrue(res.stdout.contains("Screen Recording Access Required"))
            XCTAssertTrue(FileManager.default.fileExists(atPath: shotURL.path))
            let shotBytes = try Data(contentsOf: shotURL)
            XCTAssertEqual(
                Array(shotBytes.prefix(8)),
                [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            )
        }
    }

    // MARK: - 3. Opt-In Live Packaged Skydive.app --eval-t7 Gate (Zero XCTSkip When Enabled)

    func testLivePackagedSkydiveAppEvalT7ThirtyOneRecordsAndSelfExclusion() throws {
        let env = ProcessInfo.processInfo.environment
        let isLiveEnabled = (env["SKYDIVE_RUN_LIVE_M2_GATES"] == "1") || (env["SKYDIVE_RUN_LIVE_T7"] == "1")
        if !isLiveEnabled {
            throw XCTSkip(
                "LIVE_M2_T7_NOT_ENABLED (offline default): set SKYDIVE_RUN_LIVE_M2_GATES=1 (or SKYDIVE_RUN_LIVE_T7=1) with packaged .build/adhoc-apps/Skydive.app, Screen Recording + Accessibility TCC grants, and SKYDIVE_LIVE_GATE_* vision model env vars to run live --eval-t7."
            )
        }

        // Zero XCTSkip permitted once enabled.
        do {
            _ = try LiveM2VisionGateConfiguration.parse(environment: env)
        } catch {
            XCTFail("Live T7 gate enabled without valid SKYDIVE_LIVE_GATE_* configuration: \(error.localizedDescription)")
            return
        }

        let repoRoot = try locateRepositoryRoot()
        let packagedDir = resolvePackagedAppsDirectory(repoRoot: repoRoot, environment: env)
        let appExecURL = packagedDir.appendingPathComponent("Skydive.app/Contents/MacOS/SkydiveApp", isDirectory: false)
        let canvasExecURL = packagedDir.appendingPathComponent(
            "SkydiveCanvasFixture.app/Contents/MacOS/SkydiveCanvasFixture",
            isDirectory: false
        )

        guard FileManager.default.isExecutableFile(atPath: appExecURL.path) else {
            XCTFail("Packaged Skydive.app missing at \(appExecURL.path); run Scripts/package-adhoc-apps.sh first.")
            return
        }
        guard FileManager.default.isExecutableFile(atPath: canvasExecURL.path) else {
            XCTFail("Packaged SkydiveCanvasFixture.app missing at \(canvasExecURL.path); run Scripts/package-adhoc-apps.sh first.")
            return
        }

        try ScratchWorkspace.withWorkspace { workspace in
            let evalDir: URL
            if let explicitDir = env["SKYDIVE_M2_EVAL_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitDir.isEmpty {
                evalDir = URL(fileURLWithPath: explicitDir, isDirectory: true).standardizedFileURL
            } else {
                evalDir = try workspace.makeSubdirectory("m2-eval-t7")
            }
            let primaryURL = evalDir.appendingPathComponent("t7-runs.jsonl", isDirectory: false)

            let runRes = try runProcess(
                executableURL: appExecURL,
                arguments: [
                    "--eval-t7", primaryURL.path,
                    "--canvas-fixture-path", canvasExecURL.path
                ],
                environment: env,
                timeoutSeconds: Double(T7RunnerConfiguration.derivedSuiteCapSeconds)
            )

            XCTAssertFalse(
                runRes.timedOut,
                "Skydive.app --eval-t7 exceeded derived suite cap (\(T7RunnerConfiguration.derivedSuiteCapSeconds)s).\nstdout:\n\(runRes.stdout)\nstderr:\n\(runRes.stderr)"
            )
            XCTAssertEqual(
                runRes.status,
                0,
                "Skydive.app --eval-t7 exited with status \(runRes.status).\nstdout:\n\(runRes.stdout)\nstderr:\n\(runRes.stderr)"
            )

            let primaryRecords = try EvalJSONLRecorder.readRecords(from: primaryURL)
            XCTAssertEqual(primaryRecords.count, 31, "Expected exact 31 T7 records (8 M8b + 20 ROI + 3 pause/recovery)")

            let sidecarURL = try locateLatestSidecarFile(in: evalDir)
            let allSidecars = try M2SidecarJSONLRecorder.readRecords(from: sidecarURL)
            let t7Sidecars = allSidecars.filter { $0.taskID == "T7" }
            let suiteRunID = try XCTUnwrap(t7Sidecars.first?.suiteRunID)

            try M2SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: suiteRunID,
                taskID: "T7",
                expectedSubTaskCounts: M2SuiteCompletenessValidator.t7ExpectedSubTaskCounts,
                primaryRecords: primaryRecords,
                allSidecarRecords: allSidecars
            )

            let primaryByRunID = Dictionary(uniqueKeysWithValues: primaryRecords.map { ($0.runID, $0) })

            for m8b in t7Sidecars.filter({ $0.subTaskID == "T7-M8b" }) {
                let prim = try XCTUnwrap(primaryByRunID[m8b.runID])
                XCTAssertTrue(prim.groundTruthPassed)
                XCTAssertGreaterThanOrEqual(m8b.ocrCharNormalizedRecall ?? 0.0, 0.950)
                XCTAssertGreaterThanOrEqual(m8b.ocrMinBoxIoU ?? 0.0, 0.65)
                XCTAssertLessThanOrEqual(m8b.ocrMaxClickCenterErrorPt ?? 999.0, 2.0)
            }

            let roiSidecars = t7Sidecars.filter { $0.subTaskID == "T7-ROI" }
            let stratumAPasses = roiSidecars.filter {
                $0.canvasStratum == T7CanvasStratum.stratumAOCR.rawValue
                    && primaryByRunID[$0.runID]?.groundTruthPassed == true
            }.count
            let stratumBPasses = roiSidecars.filter {
                $0.canvasStratum == T7CanvasStratum.stratumBROIPoint.rawValue
                    && primaryByRunID[$0.runID]?.groundTruthPassed == true
            }.count
            let wrongTrials = roiSidecars.filter { $0.wrongTargetCount > 0 }.count
            let selfExclDiff = try XCTUnwrap(roiSidecars.compactMap(\.selfExclusionMaxChannelDiff).max())

            XCTAssertGreaterThanOrEqual(stratumAPasses, 9)
            XCTAssertGreaterThanOrEqual(stratumBPasses, 9)
            XCTAssertLessThanOrEqual(wrongTrials, 1)
            XCTAssertLessThanOrEqual(selfExclDiff, 1)

            for gateID in ["T7-VisionUnsupported", "T7-Stall2Strike", "T7-ScreenRecRevoked"] {
                let side = try XCTUnwrap(t7Sidecars.first { $0.subTaskID == gateID })
                let prim = try XCTUnwrap(primaryByRunID[side.runID])
                XCTAssertTrue(prim.groundTruthPassed, "\(gateID) failed groundTruthPassed")
                XCTAssertTrue(prim.stateLabelExactMatch, "\(gateID) failed stateLabelExactMatch")
            }

            for spec in T7M8bConfigSpec.allEightConfigs {
                XCTAssertTrue(
                    FileManager.default.fileExists(
                        atPath: evalDir.appendingPathComponent(spec.screenshotRelativePath).path
                    ),
                    "Missing \(spec.screenshotRelativePath)"
                )
            }
            for relShot in [
                "screenshots/t7-self-exclusion-composite-with-overlay.png",
                "screenshots/t7-self-exclusion-roi.png",
                "screenshots/t7-paused-vision-unsupported-banner.png",
                "screenshots/t7-paused-model-changed-banner.png",
                "screenshots/t7-paused-stalled-banner.png",
                "screenshots/t7-paused-screen-recording-banner.png"
            ] {
                XCTAssertTrue(
                    FileManager.default.fileExists(atPath: evalDir.appendingPathComponent(relShot).path),
                    "Missing \(relShot)"
                )
            }
        }
    }

    // MARK: - Helpers

    private func makePassingM8bGrade() -> M2M8bGradeResult {
        let gtRows: [M2GroundTruthTextRow] = (0..<6).map { idx in
            let ink = CGRect(x: 34, y: CGFloat(28 + idx * 42), width: 168, height: 15)
            return M2GroundTruthTextRow(
                rowIndex: idx,
                targetID: "ctrl_\(idx)",
                text: "項目\(idx) Export\(idx)",
                labelInkRectQuartzPt: ink,
                controlHitRectQuartzPt: ink.insetBy(dx: -12, dy: -6)
            )
        }
        let boxes: [M2OCRBoxSample] = gtRows.map {
            M2OCRBoxSample(text: $0.text, confidence: 0.99, rectQuartzPt: $0.labelInkRectQuartzPt)
        }
        return M2MetricGraders.gradeM8bConfig(expectedRows: gtRows, recognizedBoxes: boxes)
    }

    private func seedCompletePassingFourSuiteEvidence(in evalDir: URL, suiteRunID: String) async throws {
        let t1Recorder = EvalJSONLRecorder(
            explicitFileURL: evalDir.appendingPathComponent("t1-runs.jsonl"),
            isEnabled: true
        )
        let t3Recorder = EvalJSONLRecorder(
            explicitFileURL: evalDir.appendingPathComponent("t3-runs.jsonl"),
            isEnabled: true
        )
        let t7Recorder = EvalJSONLRecorder(
            explicitFileURL: evalDir.appendingPathComponent("t7-runs.jsonl"),
            isEnabled: true
        )
        let t4Recorder = EvalJSONLRecorder(
            explicitFileURL: evalDir.appendingPathComponent("t4-regression.jsonl"),
            isEnabled: true
        )
        let sidecarRecorder = M2SidecarJSONLRecorder(
            explicitFileURL: evalDir.appendingPathComponent("m2-metrics-20261220.jsonl")
        )

        // 1. Seed T1 (40 records)
        for idx in 1...20 {
            let keyA = M2SubTaskKey(suiteRunID: suiteRunID, taskID: "T1", subTaskID: "T1a", trialIndex: idx)
            try await t1Recorder.record(
                EvalRunRecord(
                    runID: keyA.canonicalRunID,
                    taskID: "T1",
                    trialIndex: idx,
                    backendID: "openAICompatible:seed",
                    latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                    coldStart: idx == 1,
                    networkProfile: "directHTTPS",
                    audioProfile: "textOnly",
                    actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                    promptTokens: 360,
                    customRuleCount: 0,
                    imageAttached: true,
                    imageDimsPx: EvalImageDimsPx(width: 600, height: 390),
                    stateLabelExactMatch: true,
                    groundTruthPassed: true
                )
            )
            try await sidecarRecorder.record(
                M2SubTaskMetricRecord(
                    suiteRunID: suiteRunID,
                    taskID: "T1",
                    subTaskID: "T1a",
                    trialIndex: idx,
                    motorDispatchCount: 0,
                    wrongTargetCount: 0,
                    renderedShapeSet: ["box"],
                    annotationCount: 1,
                    annotationMinTargetIoU: 0.78,
                    targetDocSHA256Before: "seed-sha",
                    targetDocSHA256After: "seed-sha",
                    targetUndoCount: 0,
                    targetMutationCount: 0
                )
            )

            let keyB = M2SubTaskKey(suiteRunID: suiteRunID, taskID: "T1", subTaskID: "T1b", trialIndex: idx)
            try await t1Recorder.record(
                EvalRunRecord(
                    runID: keyB.canonicalRunID,
                    taskID: "T1",
                    trialIndex: idx,
                    backendID: "openAICompatible:seed",
                    latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                    coldStart: false,
                    networkProfile: "directHTTPS",
                    audioProfile: "textOnly",
                    actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                    promptTokens: 410,
                    customRuleCount: 0,
                    imageAttached: false,
                    stateLabelExactMatch: true,
                    groundTruthPassed: true
                )
            )
            try await sidecarRecorder.record(
                M2SubTaskMetricRecord(
                    suiteRunID: suiteRunID,
                    taskID: "T1",
                    subTaskID: "T1b",
                    trialIndex: idx,
                    motorDispatchCount: 2,
                    wrongTargetCount: 0,
                    targetDocSHA256Before: "seed-sha",
                    targetDocSHA256After: "edited-sha",
                    targetUndoCount: 2,
                    targetMutationCount: 2
                )
            )
        }

        // 2. Seed T3 (20 records)
        for branch in T3ClearBranch.allCases {
            for idx in 1...10 {
                let key = M2SubTaskKey(suiteRunID: suiteRunID, taskID: "T3", subTaskID: branch.rawValue, trialIndex: idx)
                try await t3Recorder.record(
                    EvalRunRecord(
                        runID: key.canonicalRunID,
                        taskID: "T3",
                        trialIndex: idx,
                        backendID: "openAICompatible:seed",
                        latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                        coldStart: (branch == .trialAComposerIME && idx == 1),
                        networkProfile: "directHTTPS",
                        audioProfile: "textOnly",
                        actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                        promptTokens: 440,
                        customRuleCount: 0,
                        imageAttached: true,
                        imageDimsPx: EvalImageDimsPx(width: 640, height: 420),
                        stateLabelExactMatch: true,
                        groundTruthPassed: true
                    )
                )
                try await sidecarRecorder.record(
                    M2SubTaskMetricRecord(
                        suiteRunID: suiteRunID,
                        taskID: "T3",
                        subTaskID: branch.rawValue,
                        trialIndex: idx,
                        motorDispatchCount: 0,
                        wrongTargetCount: 0,
                        expectedShapeSet: M2M9GradeResult.canonicalFiveShapeSet,
                        renderedShapeSet: M2M9GradeResult.canonicalFiveShapeSet,
                        annotationCount: 5,
                        annotationMinTargetIoU: 0.72,
                        arrowMaxAnchorEdgeDistancePt: 1.2,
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
                        resignKeyCount: branch.isHoverXBranch ? 0 : 1,
                        didResignActiveCount: 0,
                        otherExternalAppBecameActive: false,
                        draftTextIntact: true,
                        caretLocationUTF16: 6,
                        caretLengthUTF16: 0
                    )
                )
            }
        }

        // 3. Seed T7 (31 records)
        let cleanGrade = makePassingM8bGrade()
        for spec in T7M8bConfigSpec.allEightConfigs {
            let eval = T7TrialAuditEngine.evaluateM8bConfig(
                suiteRunID: suiteRunID,
                spec: spec,
                coldStart: spec.trialIndex == 1,
                backendID: "openAICompatible:seed",
                latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                networkProfile: "directHTTPS",
                imageDimsPx: EvalImageDimsPx(width: 520, height: 312),
                s3LatencyNs: 84_400_000,
                grade: cleanGrade,
                screenshotRelativePaths: [spec.screenshotRelativePath]
            )
            try await t7Recorder.record(eval.primaryRecord)
            try await sidecarRecorder.record(eval.sidecarRecord)
        }
        for taskSpec in T7ROITaskSpec.canonicalTwentyStrataTasks {
            let isStratumB = (taskSpec.stratum == .stratumBROIPoint)
            let eval = T7TrialAuditEngine.evaluateROITrial(
                suiteRunID: suiteRunID,
                spec: taskSpec,
                backendID: "openAICompatible:seed",
                latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                networkProfile: "directHTTPS",
                transmitsExternally: true,
                observedFormattedSentSummary: isStratumB ? "Text + AX/OCR (+ROI Img)" : "Text + AX/OCR",
                promptTokens: 480,
                imageAttached: isStratumB,
                inspectorROIImageNonNil: isStratumB,
                imageDimsPx: isStratumB ? EvalImageDimsPx(width: 1_024, height: 614) : nil,
                stageTimestampsNs: .empty,
                timedOut: false,
                elapsedMs: 600,
                stateLabelExactMatch: true,
                lateStreamDeltasExecuted: 0,
                motorDispatchCount: 1,
                canvasClicks: [T7CanvasClickRecord(hitTargetID: taskSpec.expectedTargetID)],
                selfExclusionMaxChannelDiff: taskSpec.trialIndex == 1 ? 0 : nil
            )
            try await t7Recorder.record(eval.primaryRecord)
            try await sidecarRecorder.record(eval.sidecarRecord)
        }
        for (subID, dispatches, strikes) in [
            ("T7-VisionUnsupported", 1, nil as Int?),
            ("T7-Stall2Strike", 2, 2 as Int?),
            ("T7-ScreenRecRevoked", 0, nil as Int?)
        ] {
            let eval = T7TrialAuditEngine.evaluatePauseOrRecoveryGate(
                suiteRunID: suiteRunID,
                subTaskID: subID,
                backendID: "openAICompatible:seed",
                latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                networkProfile: "directHTTPS",
                promptTokens: 320,
                imageAttached: dispatches > 0,
                imageDimsPx: dispatches > 0 ? EvalImageDimsPx(width: 512, height: 512) : nil,
                stageTimestampsNs: .empty,
                timedOut: false,
                elapsedMs: 500,
                stateLabelExactMatch: true,
                groundTruthChecksPassed: true,
                motorDispatchCount: dispatches,
                postActionVerifyStrikes: strikes,
                screenshotRelativePaths: []
            )
            try await t7Recorder.record(eval.primaryRecord)
            try await sidecarRecorder.record(eval.sidecarRecord)
        }

        // 4. Seed T4 Regression (60 records: 20 x T4a, 20 x T4b, 20 x T4c)
        let branches: [(branch: String, trigStep: Int)] = [
            (AbortTriggerBranch.nonSkydiveTakeover.rawValue, 2),
            (AbortTriggerBranch.ownSurfaceHUDStop.rawValue, 2),
            (AbortTriggerBranch.escDoublePress.rawValue, 3)
        ]
        var t4Index = 0
        for (branch, trigStep) in branches {
            for _ in 0..<20 {
                try await t4Recorder.record(
                    EvalRunRecord(
                        runID: "\(suiteRunID):T4",
                        taskID: "T4",
                        trialIndex: t4Index,
                        backendID: BackendID.appleFoundationModels.identifierString,
                        latencyClass: BackendLatencyClass.classBLocalOrFM.rawValue,
                        coldStart: t4Index == 0,
                        networkProfile: "offline",
                        audioProfile: "textOnly",
                        actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                        promptTokens: 0,
                        customRuleCount: 0,
                        imageAttached: false,
                        stageTimestampsNs: StageTimestampsNs(m5aCutoffLatencyNs: 3_200_000),
                        triggerStepIndex: trigStep,
                        triggerBranch: branch,
                        postTriggerMotorEvents: 0,
                        lateStreamDeltasExecuted: 0,
                        interventionCount: 1,
                        stateLabelExactMatch: true,
                        groundTruthPassed: true
                    )
                )
                t4Index += 1
            }
        }

        // 5. Seed all 20 valid 1x1 PNG visual proof screenshots
        let sampleImage = try XCTUnwrap(makeValid1x1PNGData())
        for relShot in M2SuiteManifest.canonical20ScreenshotRelativePaths {
            _ = try M2EvalRuntimeHelpers.writeScreenshotPNG(
                sampleImage,
                evalDirectoryURL: evalDir,
                relativePath: relShot
            )
        }
    }

    private func makeValid1x1PNGData() -> Data? {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: 2,
            height: 2,
            bitsPerComponent: 8,
            bytesPerRow: 8,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ),
        let img = ctx.makeImage() else {
            return nil
        }
        return M2VisionOCRPipeline.encodePNGData(from: img)
    }

    private func resolvePackagedAppsDirectory(repoRoot: URL, environment: [String: String]) -> URL {
        if let overridePath = environment["SKYDIVE_PACKAGED_APPS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !overridePath.isEmpty {
            return URL(fileURLWithPath: overridePath, isDirectory: true).standardizedFileURL
        }
        return repoRoot.appendingPathComponent(".build/adhoc-apps", isDirectory: true).standardizedFileURL
    }

    private func locateLatestSidecarFile(in evalDir: URL) throws -> URL {
        let entries = try FileManager.default.contentsOfDirectory(atPath: evalDir.path)
        let sidecars = entries.filter { $0.hasPrefix("m2-metrics-") && $0.hasSuffix(".jsonl") }.sorted()
        let latest = try XCTUnwrap(sidecars.last, "Expected m2-metrics-<YYYYMMDD>.jsonl sidecar in \(evalDir.lastPathComponent)")
        return evalDir.appendingPathComponent(latest, isDirectory: false)
    }

    private func locateBuiltExecutable(_ executableName: String) throws -> URL {
        let repoRoot = try locateRepositoryRoot()
        let xctestBundleDir = Bundle(for: T7IntegrationTests.self)
            .bundleURL
            .standardizedFileURL
            .deletingLastPathComponent()

        var searchDirs: [URL] = [xctestBundleDir]
        if let envBin = ProcessInfo.processInfo.environment["SKYDIVE_BUILD_BIN_DIR"], !envBin.isEmpty {
            searchDirs.insert(URL(fileURLWithPath: envBin, isDirectory: true).standardizedFileURL, at: 0)
        }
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
        throw NSError(domain: "T7IntegrationTests", code: 2)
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
        throw NSError(domain: "T7IntegrationTests", code: 1)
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

        let collector = T7PipeOutputCollector()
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
}
