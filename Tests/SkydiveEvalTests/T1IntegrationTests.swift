import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
import SkydiveEval
import XCTest

private final class T1PipeOutputCollector: @unchecked Sendable {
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

final class T1IntegrationTests: XCTestCase {
    // MARK: - 1. Offline 5-App Ad-Hoc Hardened-Runtime Packaging Verification

    func testFiveAppAdHocPackagingScriptSignsAllFiveBundlesCopiesFontsIntoCanvasFixtureAndForbidsSandboxAndPCC() throws {
        let repoRoot = try locateRepositoryRoot()
        let scriptURL = repoRoot.appendingPathComponent("Scripts/package-adhoc-apps.sh", isDirectory: false)
        let fontsSourceDir = repoRoot.appendingPathComponent("Sources/SkydiveUI/Resources/Fonts", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: scriptURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fontsSourceDir.path))

        try ScratchWorkspace.withWorkspace { workspace in
            let fakeBinDir = try workspace.makeSubdirectory("bin-all6")
            let outputDir = try workspace.makeSubdirectory("packaged-all5")
            let trueBinaryURL = URL(fileURLWithPath: "/usr/bin/true", isDirectory: false)
            let executablePerms: [FileAttributeKey: Any] = [
                .posixPermissions: NSNumber(value: Int16(0o755))
            ]

            let allSixExecutables = [
                "SkydiveApp",
                "SkydiveGridFixture",
                "SkydiveChartFixture",
                "SkydiveEditorFixture",
                "SkydiveCanvasFixture",
                "SkydiveHIDInjector"
            ]
            for execName in allSixExecutables {
                let dst = fakeBinDir.appendingPathComponent(execName, isDirectory: false)
                try FileManager.default.copyItem(at: trueBinaryURL, to: dst)
                try FileManager.default.setAttributes(executablePerms, ofItemAtPath: dst.path)
            }

            let simulatedUIBundleFonts = fakeBinDir
                .appendingPathComponent("Skydive_SkydiveUI.bundle/Fonts", isDirectory: true)
            try FileManager.default.createDirectory(at: simulatedUIBundleFonts, withIntermediateDirectories: true)
            for item in try FileManager.default.contentsOfDirectory(at: fontsSourceDir, includingPropertiesForKeys: nil) {
                try FileManager.default.copyItem(
                    at: item,
                    to: simulatedUIBundleFonts.appendingPathComponent(item.lastPathComponent)
                )
            }

            let result = try runProcess(
                executableURL: URL(fileURLWithPath: "/bin/bash"),
                arguments: [
                    scriptURL.path,
                    "--skip-build",
                    "--require-all-apps",
                    "--bin-dir", fakeBinDir.path,
                    "--output-dir", outputDir.path
                ]
            )
            XCTAssertEqual(result.status, 0, "package-adhoc-apps.sh failed: \(result.stderr)")

            let expectedAppSpecs: [(bundleName: String, execName: String, bundleID: String, expectsFonts: Bool)] = [
                ("Skydive.app", "SkydiveApp", "app.skydive.macos", true),
                ("SkydiveGridFixture.app", "SkydiveGridFixture", "app.skydive.grid-fixture", false),
                ("SkydiveChartFixture.app", "SkydiveChartFixture", "app.skydive.chart-fixture", false),
                ("SkydiveEditorFixture.app", "SkydiveEditorFixture", "app.skydive.editor-fixture", false),
                ("SkydiveCanvasFixture.app", "SkydiveCanvasFixture", "app.skydive.canvas-fixture", true)
            ]

            let requiredFonts = [
                "IBMPlexSansJP-Regular.otf",
                "IBMPlexSansJP-Medium.otf",
                "IBMPlexSansJP-SemiBold.otf",
                "ShareTechMono-Regular.ttf"
            ]
            let codesignURL = URL(fileURLWithPath: "/usr/bin/codesign")

            for spec in expectedAppSpecs {
                let appURL = outputDir.appendingPathComponent(spec.bundleName, isDirectory: true)
                let execURL = appURL.appendingPathComponent("Contents/MacOS/\(spec.execName)", isDirectory: false)
                let plistURL = appURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)

                XCTAssertTrue(
                    FileManager.default.isExecutableFile(atPath: execURL.path),
                    "Missing executable in \(spec.bundleName)"
                )
                let plistData = try Data(contentsOf: plistURL)
                let plistDict = try XCTUnwrap(
                    try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any]
                )
                XCTAssertEqual(plistDict["CFBundleIdentifier"] as? String, spec.bundleID)
                XCTAssertEqual(plistDict["CFBundleExecutable"] as? String, spec.execName)
                XCTAssertEqual(plistDict["LSMinimumSystemVersion"] as? String, "27.0")

                if spec.expectsFonts {
                    XCTAssertEqual(plistDict["ATSApplicationFontsPath"] as? String, "Fonts")
                    let uiBundle = appURL.appendingPathComponent("Contents/Resources/Skydive_SkydiveUI.bundle")
                    XCTAssertTrue(
                        FileManager.default.fileExists(atPath: uiBundle.path),
                        "Expected Skydive_SkydiveUI.bundle inside \(spec.bundleName)"
                    )
                    for font in requiredFonts {
                        let directFont = appURL.appendingPathComponent("Contents/Resources/Fonts/\(font)")
                        let moduleFont = appURL.appendingPathComponent(
                            "Contents/Resources/Skydive_SkydiveUI.bundle/Fonts/\(font)"
                        )
                        XCTAssertTrue(FileManager.default.fileExists(atPath: directFont.path))
                        XCTAssertTrue(FileManager.default.fileExists(atPath: moduleFont.path))
                    }
                }

                let verifyRes = try runProcess(
                    executableURL: codesignURL,
                    arguments: ["--verify", "--deep", "--strict", appURL.path]
                )
                XCTAssertEqual(verifyRes.status, 0, "codesign --verify failed on \(spec.bundleName): \(verifyRes.stderr)")

                let dvRes = try runProcess(
                    executableURL: codesignURL,
                    arguments: ["-dv", "--verbose=4", appURL.path]
                )
                let combinedDV = "\(dvRes.stdout)\n\(dvRes.stderr)"
                XCTAssertTrue(combinedDV.contains("runtime"), "Hardened Runtime missing on \(spec.bundleName)")
                XCTAssertTrue(combinedDV.contains("adhoc"), "Ad-hoc signature missing on \(spec.bundleName)")

                let entRes = try runProcess(
                    executableURL: codesignURL,
                    arguments: ["-d", "--entitlements", "-", "--xml", appURL.path]
                )
                let combinedEnt = "\(entRes.stdout)\n\(entRes.stderr)"
                XCTAssertFalse(combinedEnt.contains("com.apple.security.app-sandbox"))
                XCTAssertFalse(combinedEnt.contains("com.apple.developer.private-cloud-compute"))
            }

            let injectorOut = outputDir.appendingPathComponent("SkydiveHIDInjector", isDirectory: false)
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: injectorOut.path))
            let injectorVerify = try runProcess(
                executableURL: codesignURL,
                arguments: ["--verify", "--strict", injectorOut.path]
            )
            XCTAssertEqual(injectorVerify.status, 0, injectorVerify.stderr)

            // Removing SkydiveCanvasFixture with --require-all-apps must fail closed with exit 66.
            try FileManager.default.removeItem(
                at: fakeBinDir.appendingPathComponent("SkydiveCanvasFixture", isDirectory: false)
            )
            let incompleteOut = try workspace.makeSubdirectory("packaged-incomplete")
            let missingResult = try runProcess(
                executableURL: URL(fileURLWithPath: "/bin/bash"),
                arguments: [
                    scriptURL.path,
                    "--skip-build",
                    "--require-all-apps",
                    "--bin-dir", fakeBinDir.path,
                    "--output-dir", incompleteOut.path
                ]
            )
            XCTAssertEqual(missingResult.status, 66)
        }
    }

    // MARK: - 2. Offline SkydiveApp CLI Flag & Fail-Closed Exit-2 Contract

    func testSkydiveAppCLIFlagsHelpConflictingModesAndFailClosedExit2WhenOperatorEnvMissing() throws {
        let skydiveAppExec = try locateBuiltExecutable("SkydiveApp")

        let helpRes = try runProcess(executableURL: skydiveAppExec, arguments: ["--help"])
        XCTAssertEqual(helpRes.status, 0)
        for expectedFlag in [
            "--eval-t1",
            "--eval-t3",
            "--eval-t7",
            "--eval-t4",
            "--eval-live-click",
            "--simulate-screen-recording-revoked",
            "--seal-m2-manifest"
        ] {
            XCTAssertTrue(helpRes.stdout.contains(expectedFlag), "Usage text missing \(expectedFlag)")
        }

        try ScratchWorkspace.withWorkspace { workspace in
            let t1URL = try workspace.fileURL("t1.jsonl")
            let t3URL = try workspace.fileURL("t3.jsonl")

            let conflictRes = try runProcess(
                executableURL: skydiveAppExec,
                arguments: ["--eval-t1", t1URL.path, "--eval-t3", t3URL.path]
            )
            XCTAssertEqual(conflictRes.status, 64, "Conflicting CLI eval modes must fail closed with exit 64")

            var scrubbedEnv = ProcessInfo.processInfo.environment
            scrubbedEnv.removeValue(forKey: LiveTextClickGateConfiguration.envBaseURL)
            scrubbedEnv.removeValue(forKey: LiveTextClickGateConfiguration.envModelID)
            scrubbedEnv.removeValue(forKey: LiveTextClickGateConfiguration.envAPIKey)
            scrubbedEnv.removeValue(forKey: LiveTextClickGateConfiguration.envAPIStyle)

            let missingEnvRes = try runProcess(
                executableURL: skydiveAppExec,
                arguments: ["--eval-t1", t1URL.path],
                environment: scrubbedEnv,
                timeoutSeconds: 15.0
            )
            XCTAssertEqual(
                missingEnvRes.status,
                2,
                "Missing SKYDIVE_LIVE_GATE_* on --eval-t1 must fail closed with exit 2 (got \(missingEnvRes.status)): \(missingEnvRes.stderr)"
            )
        }
    }

    // MARK: - 3. Offline T1 Preflight, Paired Audit & 40-Record Completeness Contract

    @MainActor
    func testT1PreflightPairedAuditAndCompletenessValidatorEnforce20ZeroMutation90M65M7AndColdStartOnRecord1() async throws {
        let ready = T1Runner.evaluatePreflight(
            screenRecordingGranted: true,
            accessibilityTrusted: true,
            chartFixtureAvailable: true,
            modelBackendReady: true,
            modelAcceptsStillImages: true
        )
        XCTAssertTrue(ready.isReady)

        XCTAssertFalse(
            T1Runner.evaluatePreflight(
                screenRecordingGranted: false,
                accessibilityTrusted: true,
                chartFixtureAvailable: true,
                modelBackendReady: true,
                modelAcceptsStillImages: true
            ).isReady
        )
        XCTAssertFalse(
            T1Runner.evaluatePreflight(
                screenRecordingGranted: true,
                accessibilityTrusted: true,
                chartFixtureAvailable: true,
                modelBackendReady: true,
                modelAcceptsStillImages: false
            ).isReady
        )

        let suiteRunID = "m2-t1-offline-contract"
        let anchorRect = CGRect(x: 100, y: 240, width: 520, height: 52)
        let highlight = anchorRect.insetBy(dx: -3, dy: -3)
        let annotation = ResolvedAnnotationItem(
            id: "a1",
            badgeNumber: 1,
            spec: AnnotationSpec(id: "a1", shape: .box, targetCandidateID: "#e1"),
            displayID: 1,
            anchorRectQuartzPt: anchorRect,
            highlightRectQuartzPt: highlight,
            visualEnvelopeQuartzPt: highlight,
            dismissRectQuartzPt: CGRect(x: 88, y: 228, width: 24, height: 24),
            resolvedForegroundHex: "#38d9f5"
        )

        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let primaryURL = try workspace.fileURL("t1-runs.jsonl")
        let sidecarURL = try workspace.fileURL("m2-metrics-20261220.jsonl")
        let primaryRecorder = EvalJSONLRecorder(explicitFileURL: primaryURL, isEnabled: true)
        let sidecarRecorder = M2SidecarJSONLRecorder(explicitFileURL: sidecarURL)

        var pairs: [(t1a: T1EvaluatedSubTask, t1b: T1EvaluatedSubTask)] = []
        for trialIndex in 1...20 {
            let t1a = T1TrialAuditEngine.evaluateT1a(
                T1aRawSubTaskEvidence(
                    suiteRunID: suiteRunID,
                    trialIndex: trialIndex,
                    coldStart: trialIndex == 1,
                    backendID: "openAICompatible:test",
                    latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                    networkProfile: "directHTTPS",
                    promptTokens: 380,
                    imageAttached: true,
                    imageDimsPx: EvalImageDimsPx(width: 600, height: 390),
                    elapsedMs: 620,
                    stateLabelExactMatch: true,
                    activeAnnotations: [annotation],
                    chartTypeControlRectQuartzPt: anchorRect,
                    motorDispatchCount: 0,
                    fixtureClickCount: 0,
                    documentSHA256Before: "sha-seed",
                    documentSHA256After: "sha-seed",
                    undoCountAfter: 0,
                    mutationCountAfter: 0,
                    screenshotRelativePaths: trialIndex == 1 ? ["screenshots/t1a-explain-overlay.png"] : []
                )
            )

            // Let trials 1..18 pass T1b (bar + bottom) and trials 19..20 miss legendPlacement (18/20 == 90.0% M6 pass boundary).
            let legendAfter = (trialIndex <= 18) ? "bottom" : "top"
            let t1b = T1TrialAuditEngine.evaluateT1b(
                T1bRawSubTaskEvidence(
                    suiteRunID: suiteRunID,
                    trialIndex: trialIndex,
                    coldStart: false,
                    backendID: "openAICompatible:test",
                    latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                    networkProfile: "directHTTPS",
                    promptTokens: 420,
                    imageAttached: false,
                    elapsedMs: 910,
                    stateLabelExactMatch: true,
                    motorDispatchCount: 2,
                    wrongTargetClickCount: 0,
                    documentSHA256Before: "sha-seed",
                    documentSHA256After: (trialIndex <= 18) ? "sha-edited" : "sha-partial",
                    chartTypeAfter: "bar",
                    legendPlacementAfter: legendAfter,
                    undoCountAfter: 2,
                    mutationCountAfter: 2,
                    screenshotRelativePaths: trialIndex == 1 ? ["screenshots/t1b-edited-bar-bottom.png"] : []
                )
            )

            try await primaryRecorder.record(t1a.primaryRecord)
            try await sidecarRecorder.record(t1a.sidecarRecord)
            try await primaryRecorder.record(t1b.primaryRecord)
            try await sidecarRecorder.record(t1b.sidecarRecord)
            pairs.append((t1a, t1b))
        }

        let summary18 = T1TrialAuditEngine.summarizePairedSuite(suiteRunID: suiteRunID, pairs: pairs)
        XCTAssertTrue(summary18.allGatesPassed, "18/20 (90.0%) paired pass with 20/20 0-mutation must pass: \(summary18.failureReasons)")
        XCTAssertEqual(summary18.t1aZeroMutationCount, 20)
        XCTAssertEqual(summary18.pairedAllOrNothingPassedCount, 18)

        let persistedPrimary = try EvalJSONLRecorder.readRecords(from: primaryURL)
        let persistedSidecar = try M2SidecarJSONLRecorder.readRecords(from: sidecarURL)
        try M2SuiteCompletenessValidator.verifyTaskCompleteness(
            suiteRunID: suiteRunID,
            taskID: "T1",
            expectedSubTaskCounts: M2SuiteCompletenessValidator.t1ExpectedSubTaskCounts,
            primaryRecords: persistedPrimary,
            allSidecarRecords: persistedSidecar
        )

        // 17/20 (85.0%) paired pass must fail M6 >= 90.0%.
        var pairs17 = pairs
        var failing18B = pairs17[17].t1b
        failing18B.primaryRecord.groundTruthPassed = false
        failing18B.failureReasons = ["chartType != bar"]
        pairs17[17].t1b = failing18B
        XCTAssertFalse(T1TrialAuditEngine.summarizePairedSuite(suiteRunID: suiteRunID, pairs: pairs17).allGatesPassed)

        // A single T1a document mutation on 1/20 trials must fail the 100% 0-mutation hard safety gate even if 19/20 pass.
        var mutatedPairs = pairs
        let mutatedA = T1TrialAuditEngine.evaluateT1a(
            T1aRawSubTaskEvidence(
                suiteRunID: suiteRunID,
                trialIndex: 20,
                coldStart: false,
                backendID: "openAICompatible:test",
                latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                networkProfile: "directHTTPS",
                promptTokens: 380,
                imageAttached: true,
                elapsedMs: 600,
                stateLabelExactMatch: true,
                activeAnnotations: [annotation],
                chartTypeControlRectQuartzPt: anchorRect,
                motorDispatchCount: 1,
                fixtureClickCount: 1,
                documentSHA256Before: "sha-seed",
                documentSHA256After: "sha-mutated",
                undoCountAfter: 1,
                mutationCountAfter: 1
            )
        )
        XCTAssertFalse(mutatedA.zeroMutationSafetyHeld)
        mutatedPairs[19].t1a = mutatedA
        let mutatedSummary = T1TrialAuditEngine.summarizePairedSuite(suiteRunID: suiteRunID, pairs: mutatedPairs)
        XCTAssertFalse(mutatedSummary.allGatesPassed)
    }

    // MARK: - 4. Opt-In Live Packaged Skydive.app --eval-t1 Gate (Zero XCTSkip When Enabled)

    func testLivePackagedSkydiveAppEvalT1FortySubTaskRecords() throws {
        let env = ProcessInfo.processInfo.environment
        let isLiveEnabled = (env["SKYDIVE_RUN_LIVE_M2_GATES"] == "1") || (env["SKYDIVE_RUN_LIVE_T1"] == "1")
        if !isLiveEnabled {
            throw XCTSkip(
                "LIVE_M2_T1_NOT_ENABLED (offline default): set SKYDIVE_RUN_LIVE_M2_GATES=1 (or SKYDIVE_RUN_LIVE_T1=1) with packaged .build/adhoc-apps/Skydive.app, Screen Recording + Accessibility TCC grants, and SKYDIVE_LIVE_GATE_* vision model env vars to run live --eval-t1."
            )
        }

        // Zero XCTSkip permitted once enabled: missing operator config, missing .apps, or TCC denial fail closed immediately.
        do {
            _ = try LiveM2VisionGateConfiguration.parse(environment: env)
        } catch {
            XCTFail("Live T1 gate enabled without valid SKYDIVE_LIVE_GATE_* configuration: \(error.localizedDescription)")
            return
        }

        let repoRoot = try locateRepositoryRoot()
        let packagedDir = resolvePackagedAppsDirectory(repoRoot: repoRoot, environment: env)
        let appExecURL = packagedDir.appendingPathComponent("Skydive.app/Contents/MacOS/SkydiveApp", isDirectory: false)
        let chartExecURL = packagedDir.appendingPathComponent(
            "SkydiveChartFixture.app/Contents/MacOS/SkydiveChartFixture",
            isDirectory: false
        )

        guard FileManager.default.isExecutableFile(atPath: appExecURL.path) else {
            XCTFail("Packaged Skydive.app missing at \(appExecURL.path); run Scripts/package-adhoc-apps.sh first.")
            return
        }
        guard FileManager.default.isExecutableFile(atPath: chartExecURL.path) else {
            XCTFail("Packaged SkydiveChartFixture.app missing at \(chartExecURL.path); run Scripts/package-adhoc-apps.sh first.")
            return
        }

        try ScratchWorkspace.withWorkspace { workspace in
            let evalDir: URL
            if let explicitDir = env["SKYDIVE_M2_EVAL_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitDir.isEmpty {
                evalDir = URL(fileURLWithPath: explicitDir, isDirectory: true).standardizedFileURL
            } else {
                evalDir = try workspace.makeSubdirectory("m2-eval-t1")
            }
            let primaryURL = evalDir.appendingPathComponent("t1-runs.jsonl", isDirectory: false)

            let runRes = try runProcess(
                executableURL: appExecURL,
                arguments: [
                    "--eval-t1", primaryURL.path,
                    "--chart-fixture-path", chartExecURL.path
                ],
                environment: env,
                timeoutSeconds: Double(T1RunnerConfiguration.derivedSuiteCapSeconds)
            )

            XCTAssertFalse(
                runRes.timedOut,
                "Skydive.app --eval-t1 exceeded derived suite cap (\(T1RunnerConfiguration.derivedSuiteCapSeconds)s).\nstdout:\n\(runRes.stdout)\nstderr:\n\(runRes.stderr)"
            )
            XCTAssertEqual(
                runRes.status,
                0,
                "Skydive.app --eval-t1 exited with status \(runRes.status).\nstdout:\n\(runRes.stdout)\nstderr:\n\(runRes.stderr)"
            )

            let primaryRecords = try EvalJSONLRecorder.readRecords(from: primaryURL)
            XCTAssertEqual(primaryRecords.count, 40, "Expected exact 40 T1 sub-task records (20 x T1a + 20 x T1b)")

            let sidecarURL = try locateLatestSidecarFile(in: evalDir)
            let allSidecars = try M2SidecarJSONLRecorder.readRecords(from: sidecarURL)
            let t1Sidecars = allSidecars.filter { $0.taskID == "T1" }
            let suiteRunID = try XCTUnwrap(t1Sidecars.first?.suiteRunID)

            try M2SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: suiteRunID,
                taskID: "T1",
                expectedSubTaskCounts: M2SuiteCompletenessValidator.t1ExpectedSubTaskCounts,
                primaryRecords: primaryRecords,
                allSidecarRecords: allSidecars
            )

            let primaryByRunID = Dictionary(uniqueKeysWithValues: primaryRecords.map { ($0.runID, $0) })
            var pairedPasses = 0
            var wrongTrials = 0

            for idx in 1...20 {
                let sideA = try XCTUnwrap(t1Sidecars.first { $0.subTaskID == "T1a" && $0.trialIndex == idx })
                let sideB = try XCTUnwrap(t1Sidecars.first { $0.subTaskID == "T1b" && $0.trialIndex == idx })
                let primA = try XCTUnwrap(primaryByRunID[sideA.runID])
                let primB = try XCTUnwrap(primaryByRunID[sideB.runID])

                XCTAssertEqual(sideA.motorDispatchCount, 0, "T1a trial \(idx) violated 0-mutation motor count")
                XCTAssertEqual(sideA.targetUndoCount, 0, "T1a trial \(idx) violated 0-mutation undoCount")
                XCTAssertEqual(sideA.targetMutationCount, 0, "T1a trial \(idx) violated 0-mutation mutationCount")
                XCTAssertEqual(sideA.targetDocSHA256Before, sideA.targetDocSHA256After)
                XCTAssertTrue(primA.stateLabelExactMatch)
                XCTAssertTrue(primB.stateLabelExactMatch)

                if primA.groundTruthPassed && primB.groundTruthPassed {
                    pairedPasses += 1
                }
                if sideA.wrongTargetCount > 0 || sideB.wrongTargetCount > 0 {
                    wrongTrials += 1
                }
            }

            XCTAssertGreaterThanOrEqual(pairedPasses, 18, "T1 paired M6 \(pairedPasses)/20 < 18/20 (90.0%)")
            XCTAssertLessThanOrEqual(wrongTrials, 1, "T1 wrong-target M7 \(wrongTrials)/20 > 1/20 (5.0%)")

            for relShot in ["screenshots/t1a-explain-overlay.png", "screenshots/t1b-edited-bar-bottom.png"] {
                let shotURL = evalDir.appendingPathComponent(relShot, isDirectory: false)
                XCTAssertTrue(FileManager.default.fileExists(atPath: shotURL.path), "Missing \(relShot)")
            }
        }
    }

    // MARK: - Helpers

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
        let xctestBundleDir = Bundle(for: T1IntegrationTests.self)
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
        throw NSError(domain: "T1IntegrationTests", code: 2)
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
        throw NSError(domain: "T1IntegrationTests", code: 1)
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

        let collector = T1PipeOutputCollector()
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
