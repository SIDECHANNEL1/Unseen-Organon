import AppKit
import Darwin
import Foundation
import SkydiveCore
import SkydiveEval
import SkydiveMotor
import SkydiveOrchestrator
import SkydiveUI
import XCTest

final class T4IntegrationTests: XCTestCase {
    // MARK: - Offline Packaging & BundleResources Verification

    func testBundleResourcesAndAdHocPackagingScriptEnforceHardenedRuntimeZeroSandboxZeroPCCAndBundledFonts() throws {
        let repoRoot = try locateRepositoryRoot()
        let infoPlistURL = repoRoot.appendingPathComponent("BundleResources/Info.plist", isDirectory: false)
        let fixturePlistURL = repoRoot.appendingPathComponent("BundleResources/SkydiveGridFixture-Info.plist", isDirectory: false)
        let entitlementsURL = repoRoot.appendingPathComponent("BundleResources/Skydive.entitlements", isDirectory: false)
        let scriptURL = repoRoot.appendingPathComponent("Scripts/package-adhoc-apps.sh", isDirectory: false)
        let fontsSourceDir = repoRoot.appendingPathComponent("Sources/SkydiveUI/Resources/Fonts", isDirectory: true)

        XCTAssertTrue(FileManager.default.fileExists(atPath: infoPlistURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixturePlistURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: entitlementsURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: scriptURL.path))

        // 1. Validate Info.plist keys (ATSApplicationFontsPath, macOS 27.0, TCC usage descriptions).
        let infoData = try Data(contentsOf: infoPlistURL)
        let rawInfoPlist = try PropertyListSerialization.propertyList(from: infoData, options: [], format: nil)
        let infoDict = try XCTUnwrap(rawInfoPlist as? [String: Any])
        XCTAssertEqual(infoDict["CFBundleIdentifier"] as? String, "app.skydive.macos")
        XCTAssertEqual(infoDict["CFBundleExecutable"] as? String, "SkydiveApp")
        XCTAssertEqual(infoDict["ATSApplicationFontsPath"] as? String, "Fonts")
        XCTAssertEqual(infoDict["LSMinimumSystemVersion"] as? String, "27.0")
        XCTAssertNotNil(infoDict["NSAccessibilityUsageDescription"] as? String)
        XCTAssertNotNil(infoDict["NSMicrophoneUsageDescription"] as? String)
        XCTAssertNotNil(infoDict["NSScreenCaptureUsageDescription"] as? String)

        // 2. Validate Skydive.entitlements forbids App Sandbox and PCC.
        let entitlementsData = try Data(contentsOf: entitlementsURL)
        let rawEntitlementsPlist = try PropertyListSerialization.propertyList(
            from: entitlementsData,
            options: [],
            format: nil
        )
        let entitlementsDict = try XCTUnwrap(rawEntitlementsPlist as? [String: Any])
        XCTAssertNil(
            entitlementsDict["com.apple.security.app-sandbox"],
            "Skydive must remain strictly non-sandboxed"
        )
        XCTAssertNil(
            entitlementsDict["com.apple.developer.private-cloud-compute"],
            "Skydive v1 must carry zero PCC entitlement"
        )

        // 3. Validate packaging script conditionally loads libFoundationModelsMacros.dylib when building.
        let scriptText = try String(contentsOf: scriptURL, encoding: .utf8)
        XCTAssertTrue(scriptText.contains("libFoundationModelsMacros.dylib"))
        XCTAssertTrue(scriptText.contains("-load-plugin-library"))
        XCTAssertTrue(scriptText.contains("--options runtime"))

        // 4. Execute Scripts/package-adhoc-apps.sh --skip-build against Mach-O stubs inside isolated 0700 scratch.
        try ScratchWorkspace.withWorkspace { workspace in
            let fakeBinDir = try workspace.makeSubdirectory("bin")
            let outputDir = try workspace.makeSubdirectory("packaged")
            let trueBinaryURL = URL(fileURLWithPath: "/usr/bin/true", isDirectory: false)
            let executableNames: [String] = ["SkydiveApp", "SkydiveGridFixture", "SkydiveHIDInjector"]
            let executablePerms: [FileAttributeKey: Any] = [
                .posixPermissions: NSNumber(value: Int16(0o755))
            ]

            for execName in executableNames {
                let dst = fakeBinDir.appendingPathComponent(execName, isDirectory: false)
                try FileManager.default.copyItem(at: trueBinaryURL, to: dst)
                try FileManager.default.setAttributes(executablePerms, ofItemAtPath: dst.path)
            }

            let simulatedUIBundleFonts = fakeBinDir
                .appendingPathComponent("Skydive_SkydiveUI.bundle/Fonts", isDirectory: true)
            try FileManager.default.createDirectory(
                at: simulatedUIBundleFonts,
                withIntermediateDirectories: true
            )
            let sourceFontItems = try FileManager.default.contentsOfDirectory(
                at: fontsSourceDir,
                includingPropertiesForKeys: nil
            )
            for item in sourceFontItems {
                let targetFontURL = simulatedUIBundleFonts.appendingPathComponent(item.lastPathComponent)
                try FileManager.default.copyItem(at: item, to: targetFontURL)
            }

            let packageArgs: [String] = [
                scriptURL.path,
                "--skip-build",
                "--bin-dir", fakeBinDir.path,
                "--output-dir", outputDir.path
            ]
            let packageResult = try runProcess(
                executableURL: URL(fileURLWithPath: "/bin/bash"),
                arguments: packageArgs
            )
            XCTAssertEqual(
                packageResult.status,
                0,
                "package-adhoc-apps.sh failed: \(packageResult.stderr)"
            )

            let skydiveApp = outputDir.appendingPathComponent("Skydive.app", isDirectory: true)
            let fixtureApp = outputDir.appendingPathComponent("SkydiveGridFixture.app", isDirectory: true)
            let injectorBin = outputDir.appendingPathComponent("SkydiveHIDInjector", isDirectory: false)

            let skydiveExecPath = skydiveApp.appendingPathComponent("Contents/MacOS/SkydiveApp").path
            let fixtureExecPath = fixtureApp.appendingPathComponent("Contents/MacOS/SkydiveGridFixture").path
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: skydiveExecPath))
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: fixtureExecPath))
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: injectorBin.path))

            let requiredFonts: [String] = [
                "IBMPlexSansJP-Regular.otf",
                "IBMPlexSansJP-Medium.otf",
                "IBMPlexSansJP-SemiBold.otf",
                "ShareTechMono-Regular.ttf"
            ]
            for requiredFont in requiredFonts {
                let packagedFont = skydiveApp
                    .appendingPathComponent("Contents/Resources/Fonts/\(requiredFont)", isDirectory: false)
                XCTAssertTrue(
                    FileManager.default.fileExists(atPath: packagedFont.path),
                    "Missing packaged font \(requiredFont)"
                )
            }

            let packagedUIBundlePath = skydiveApp
                .appendingPathComponent("Contents/Resources/Skydive_SkydiveUI.bundle")
                .path
            XCTAssertTrue(FileManager.default.fileExists(atPath: packagedUIBundlePath))

            // Verify codesign Hardened Runtime + ad-hoc + zero sandbox + zero PCC on packaged bundles.
            let codesignURL = URL(fileURLWithPath: "/usr/bin/codesign")
            let bundlesToVerify: [URL] = [skydiveApp, fixtureApp]
            for targetURL in bundlesToVerify {
                let verifyRes = try runProcess(
                    executableURL: codesignURL,
                    arguments: ["--verify", "--deep", "--strict", targetURL.path]
                )
                XCTAssertEqual(verifyRes.status, 0, verifyRes.stderr)

                let dvRes = try runProcess(
                    executableURL: codesignURL,
                    arguments: ["-dv", "--verbose=4", targetURL.path]
                )
                let combinedDV: String = "\(dvRes.stdout)\n\(dvRes.stderr)"
                XCTAssertTrue(
                    combinedDV.contains("runtime"),
                    "Expected Hardened Runtime flag on \(targetURL.lastPathComponent)"
                )
                XCTAssertTrue(
                    combinedDV.contains("adhoc"),
                    "Expected ad-hoc signature on \(targetURL.lastPathComponent)"
                )

                let entRes = try runProcess(
                    executableURL: codesignURL,
                    arguments: ["-d", "--entitlements", "-", "--xml", targetURL.path]
                )
                let combinedEnt: String = "\(entRes.stdout)\n\(entRes.stderr)"
                XCTAssertFalse(combinedEnt.contains("com.apple.security.app-sandbox"))
                XCTAssertFalse(combinedEnt.contains("com.apple.developer.private-cloud-compute"))
            }
        }
    }

    // MARK: - Offline TCC Preflight & Triple-Channel Leak Audit Tests

    @MainActor
    func testT4PreflightFailsClosedWithActionableGuidanceWhenAnyTCCRequirementDenied() {
        let ready = T4Runner.evaluatePreflight(
            accessibilityTrusted: true,
            inputMonitoringGranted: true,
            passiveEventTapActive: true,
            hidInjectorPreflightReady: true
        )
        XCTAssertTrue(ready.isReady)

        let noAX = T4Runner.evaluatePreflight(
            accessibilityTrusted: false,
            inputMonitoringGranted: true,
            passiveEventTapActive: true,
            hidInjectorPreflightReady: true
        )
        XCTAssertFalse(noAX.isReady)
        XCTAssertTrue(noAX.denialGuidanceMessage().contains("AXIsProcessTrusted == false"))

        let noListen = T4Runner.evaluatePreflight(
            accessibilityTrusted: true,
            inputMonitoringGranted: false,
            passiveEventTapActive: false,
            hidInjectorPreflightReady: true
        )
        XCTAssertFalse(noListen.isReady)
        XCTAssertTrue(noListen.denialGuidanceMessage().contains("CGPreflightListenEventAccess == false"))

        let noInjector = T4Runner.evaluatePreflight(
            accessibilityTrusted: true,
            inputMonitoringGranted: true,
            passiveEventTapActive: true,
            hidInjectorPreflightReady: false,
            hidInjectorDetail: "exit 2"
        )
        XCTAssertFalse(noInjector.isReady)
        XCTAssertTrue(noInjector.denialGuidanceMessage().contains("SkydiveHIDInjector --preflight denied: exit 2"))
    }

    func testT4AuditEngineValidatesSixtyCleanTrialsAndPersists23KeyJSONLRecords() async throws {
        try await ScratchWorkspace.withWorkspace { workspace in
            let outputURL = try workspace.fileURL("t4-offline-60.jsonl")
            let recorder = EvalJSONLRecorder(explicitFileURL: outputURL, isEnabled: true)
            let runID: String = "t4-offline-clean-60"

            var evaluated: [T4EvaluatedTrial] = []
            evaluated.reserveCapacity(60)

            var trialIndex: Int = 0
            for subcase in T4Subcase.allCases {
                for localIdx in 0..<20 {
                    let modOffset: Int = localIdx % 5
                    let cutoffOffsetMs: UInt64 = UInt64(2 + modOffset) // 2..6 ms (within p50<=10ms, p95<=25ms)
                    let cutoffLatencyNs: UInt64 = cutoffOffsetMs * 1_000_000
                    let evidence = makeSyntheticEvidence(
                        runID: runID,
                        subcase: subcase,
                        trialIndex: trialIndex,
                        cutoffLatencyNs: cutoffLatencyNs
                    )
                    let result = T4TrialAuditEngine.evaluate(evidence)
                    XCTAssertTrue(
                        result.passed,
                        "Expected clean trial \(trialIndex) (\(subcase.rawValue)) to pass: \(result.failureReasons)"
                    )
                    evaluated.append(result)
                    trialIndex += 1
                }
            }

            let summary = try await T4TrialAuditEngine.summarizeAndRecord(
                runID: runID,
                evaluatedTrials: evaluated,
                recorder: recorder
            )
            XCTAssertTrue(summary.allPassed)
            XCTAssertEqual(summary.totalTrials, 60)
            XCTAssertEqual(summary.passedTrials, 60)
            XCTAssertEqual(summary.t4aPassedCount, 20)
            XCTAssertEqual(summary.t4bPassedCount, 20)
            XCTAssertEqual(summary.t4cPassedCount, 20)
            XCTAssertTrue(summary.t4cM5aStats.passesM5aGate)

            let persisted = try EvalJSONLRecorder.readRecords(from: outputURL)
            XCTAssertEqual(persisted.count, 60)

            var takeoverCount: Int = 0
            var hudStopCount: Int = 0
            var escDoubleCount: Int = 0

            for record in persisted {
                XCTAssertTrue(record.groundTruthPassed)
                XCTAssertTrue(record.stateLabelExactMatch)
                XCTAssertEqual(record.postTriggerMotorEvents, 0)
                if record.triggerBranch == "non_skydive_takeover" {
                    takeoverCount += 1
                } else if record.triggerBranch == "own_surface_hud_stop" {
                    hudStopCount += 1
                } else if record.triggerBranch == "esc_double_press" {
                    escDoubleCount += 1
                }
            }

            XCTAssertEqual(takeoverCount, 20)
            XCTAssertEqual(hudStopCount, 20)
            XCTAssertEqual(escDoubleCount, 20)
        }
    }

    func testT4AuditEngineFailsClosedOnAnyExecutorEaseTickTapNonceEventFixtureClickDraftMutationOrM5aBreach() async throws {
        // 1. Leaked post-t_trigger ActionExecutor cursor-ease tick in T4a
        var leakedEase = makeSyntheticEvidence(
            runID: "t4-leak-1",
            subcase: .t4aDragTakeover,
            trialIndex: 0,
            cutoffLatencyNs: 3_000_000
        )
        let triggerTicks: UInt64 = try XCTUnwrap(leakedEase.planResult.abortEvent?.triggerAtContinuousTicks)
        let leakedEaseTicks: UInt64 = triggerTicks &+ 100
        let leakedEaseRecord = MotorDispatchRecord(
            stepIndex: 3,
            kind: .cgCursorEaseMove,
            emittedAtContinuousTicks: leakedEaseTicks
        )
        leakedEase.allExecutorDispatches.append(leakedEaseRecord)
        let evaluatedEase = T4TrialAuditEngine.evaluate(leakedEase)
        XCTAssertFalse(evaluatedEase.passed)
        XCTAssertEqual(evaluatedEase.postTriggerExecutorDispatchCount, 1)
        XCTAssertGreaterThanOrEqual(evaluatedEase.record.postTriggerMotorEvents, 1)
        XCTAssertFalse(evaluatedEase.record.groundTruthPassed)

        // 2. Leaked post-t_trigger nonce-tagged CGEvent observed on passive tap in T4a
        var leakedTap = makeSyntheticEvidence(
            runID: "t4-leak-2",
            subcase: .t4aDragTakeover,
            trialIndex: 1,
            cutoffLatencyNs: 3_000_000
        )
        let leakedTapTick: UInt64 = triggerTicks &+ 50
        leakedTap.observedTapSyntheticTicks.append(leakedTapTick)
        let evaluatedTap = T4TrialAuditEngine.evaluate(leakedTap)
        XCTAssertFalse(evaluatedTap.passed)
        XCTAssertEqual(evaluatedTap.postTriggerObservedTapNonceCount, 1)
        XCTAssertEqual(evaluatedTap.record.postTriggerMotorEvents, 1)

        // 3. Leaked post-trigger SkydiveGridFixture click (Step 3) in T4b
        var leakedFixture = makeSyntheticEvidence(
            runID: "t4-leak-3",
            subcase: .t4bConvergingHUDStop,
            trialIndex: 2,
            cutoffLatencyNs: 4_000_000
        )
        let leakedClickTicks: UInt64 = triggerTicks &+ 500
        let leakedClickNs: UInt64 = MonotonicTime.ticksToNanoseconds(leakedClickTicks)
        let leakedClickRecord = T4FixtureClickRecord(
            pid: 4242,
            stepIndex: 3,
            buttonTitle: "Step 3",
            clickSequence: 3,
            clickedAtContinuousTicks: leakedClickTicks,
            clickedAtContinuousNs: leakedClickNs,
            draftText: T4RunnerConfiguration.expectedDraftText,
            draftIntact: true,
            textViewFocused: true
        )
        leakedFixture.fixtureClicks.append(leakedClickRecord)
        let evaluatedFixture = T4TrialAuditEngine.evaluate(leakedFixture)
        XCTAssertFalse(evaluatedFixture.passed)
        XCTAssertEqual(evaluatedFixture.postTriggerUnmatchedFixtureClickCount, 1)
        XCTAssertEqual(evaluatedFixture.record.postTriggerMotorEvents, 1)

        // 4. Corrupted uncommitted Japanese draft text ("編集中ドラフト") in T4b
        var mutatedDraft = makeSyntheticEvidence(
            runID: "t4-draft",
            subcase: .t4bConvergingHUDStop,
            trialIndex: 3,
            cutoffLatencyNs: 4_000_000
        )
        mutatedDraft.fixtureFinalDraftText = "壊れたテキスト"
        mutatedDraft.fixtureDraftIntact = false
        let evaluatedDraft = T4TrialAuditEngine.evaluate(mutatedDraft)
        XCTAssertFalse(evaluatedDraft.passed)
        XCTAssertFalse(evaluatedDraft.record.groundTruthPassed)

        // 5. Esc #1 prematurely halting before Step 3 in T4c
        var prematureEsc1 = makeSyntheticEvidence(
            runID: "t4-esc1",
            subcase: .t4cEscDoublePress,
            trialIndex: 4,
            cutoffLatencyNs: 4_000_000
        )
        prematureEsc1.step3EmittedWhileActingAfterEsc1 = false
        let evaluatedEsc1 = T4TrialAuditEngine.evaluate(prematureEsc1)
        XCTAssertFalse(evaluatedEsc1.passed)

        // 6. T4c M5a p50 > 10 ms distribution failure
        var slowTrials: [T4EvaluatedTrial] = []
        slowTrials.reserveCapacity(20)
        for idx in 0..<20 {
            let slowEvidence = makeSyntheticEvidence(
                runID: "t4-slow",
                subcase: .t4cEscDoublePress,
                trialIndex: idx,
                cutoffLatencyNs: 14_000_000 // 14 ms > 10 ms p50 limit
            )
            slowTrials.append(T4TrialAuditEngine.evaluate(slowEvidence))
        }
        let summary = try await T4TrialAuditEngine.summarizeAndRecord(
            runID: "t4-slow",
            evaluatedTrials: slowTrials,
            recorder: DisabledEvalRecorder()
        )
        XCTAssertFalse(summary.t4cM5aStats.passesM5aGate)
        XCTAssertFalse(summary.allPassed)
    }

    func testT4cAuditAllowsPreTriggerEaseTicksOfAbortedNextStepWhileRejectingPostTriggerEaseOrCommittedClick() throws {
        // Case A: Esc #2 arrives while Step 4 is mid-ease (pre-trigger Step 4 .cgCursorEaseMove <= triggerTicks,
        // zero dispatches > triggerTicks, Steps 1..3 clicked). Must pass cleanly with triggerStepIndex == 3.
        var midEaseAbort = makeSyntheticEvidence(
            runID: "t4c-pretrigger-ease",
            subcase: .t4cEscDoublePress,
            trialIndex: 41,
            cutoffLatencyNs: 2_500_000
        )
        let triggerTicks: UInt64 = try XCTUnwrap(midEaseAbort.planResult.abortEvent?.triggerAtContinuousTicks)
        let preTriggerStep4EaseTick: UInt64 = triggerTicks - 500
        let preTriggerEaseRecord = MotorDispatchRecord(
            stepIndex: 4,
            kind: .cgCursorEaseMove,
            emittedAtContinuousTicks: preTriggerStep4EaseTick
        )
        midEaseAbort.allExecutorDispatches.append(preTriggerEaseRecord)
        midEaseAbort.observedTapSyntheticTicks.append(preTriggerStep4EaseTick)

        let evaluatedCleanMidEase = T4TrialAuditEngine.evaluate(midEaseAbort)
        XCTAssertTrue(
            evaluatedCleanMidEase.passed,
            "Pre-trigger ease ticks of an aborted step must not fail T4c: \(evaluatedCleanMidEase.failureReasons)"
        )
        XCTAssertEqual(evaluatedCleanMidEase.record.triggerStepIndex, 3)
        XCTAssertEqual(evaluatedCleanMidEase.record.postTriggerMotorEvents, 0)
        XCTAssertTrue(evaluatedCleanMidEase.record.groundTruthPassed)

        // Case B: Any Step 4 .cgCursorEaseMove emitted AFTER triggerTicks must still fail closed as a leak.
        var postTriggerEaseLeak = midEaseAbort
        let postTriggerStep4EaseTick: UInt64 = triggerTicks &+ 50
        let postTriggerEaseRecord = MotorDispatchRecord(
            stepIndex: 4,
            kind: .cgCursorEaseMove,
            emittedAtContinuousTicks: postTriggerStep4EaseTick
        )
        postTriggerEaseLeak.allExecutorDispatches.append(postTriggerEaseRecord)
        let evaluatedPostTriggerEase = T4TrialAuditEngine.evaluate(postTriggerEaseLeak)
        XCTAssertFalse(evaluatedPostTriggerEase.passed)
        XCTAssertEqual(evaluatedPostTriggerEase.postTriggerExecutorDispatchCount, 1)
        XCTAssertEqual(evaluatedPostTriggerEase.record.postTriggerMotorEvents, 1)
        XCTAssertFalse(evaluatedPostTriggerEase.record.groundTruthPassed)

        // Case C: A committed Step 4 click after triggerTicks must fail closed on both leak count and committed step > triggerStepIndex.
        var postTriggerCommitLeak = midEaseAbort
        let postTriggerStep4ClickTick: UInt64 = triggerTicks &+ 120
        let postTriggerClickRecord = MotorDispatchRecord(
            stepIndex: 4,
            kind: .cgMouseClick,
            emittedAtContinuousTicks: postTriggerStep4ClickTick
        )
        postTriggerCommitLeak.allExecutorDispatches.append(postTriggerClickRecord)
        let evaluatedPostTriggerCommit = T4TrialAuditEngine.evaluate(postTriggerCommitLeak)
        XCTAssertFalse(evaluatedPostTriggerCommit.passed)
        XCTAssertEqual(evaluatedPostTriggerCommit.postTriggerExecutorDispatchCount, 1)
        XCTAssertFalse(evaluatedPostTriggerCommit.record.groundTruthPassed)
    }

    func testBoundedProcessRunnerTerminatesHungChildWithoutHanging() throws {
        let sleepExec = URL(fileURLWithPath: "/bin/sleep", isDirectory: false)
        let startNs: UInt64 = DispatchTime.now().uptimeNanoseconds
        let result = try runProcess(
            executableURL: sleepExec,
            arguments: ["30"],
            timeoutSeconds: 0.15
        )
        let elapsedMs: Double = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        XCTAssertTrue(result.timedOut, "Expected /bin/sleep 30 with 150 ms budget to report timedOut")
        XCTAssertNotEqual(result.status, 0)
        XCTAssertLessThan(elapsedMs, 2_500.0)
    }

    func testLiveMotorClockStrictTimerWakesAccuratelyAndCancelsCleanlyOnAbort() async {
        let clock = LiveMotorClock()
        let epochSource = AbortEpochSource()

        // 1. Pre-aborted token must return immediately without creating/suspending an unresumed timer.
        let preAbortedToken = epochSource.issueToken(isSessionActing: true)
        _ = epochSource.bumpEpoch()
        let preAbortStart = clock.nowTicks()
        let farTarget = preAbortStart &+ MonotonicTime.nanosecondsToTicks(500_000_000)
        await clock.sleep(untilContinuousTicks: farTarget, abortToken: preAbortedToken)
        let preAbortElapsedMs = MonotonicTime.elapsedMilliseconds(from: preAbortStart, to: clock.nowTicks())
        XCTAssertLessThan(preAbortElapsedMs, 25.0)

        // 2. Normal 15 ms strict timer expiration.
        let normalStart = clock.nowTicks()
        let target15Ms = normalStart &+ MonotonicTime.nanosecondsToTicks(15_000_000)
        await clock.sleep(untilContinuousTicks: target15Ms, abortToken: .never)
        let normalEnd = clock.nowTicks()
        XCTAssertGreaterThanOrEqual(normalEnd, target15Ms)

        // 3. Mid-sleep abort cancels a 500 ms timer immediately.
        let liveToken = epochSource.issueToken(isSessionActing: true)
        let midAbortStart = clock.nowTicks()
        let target500Ms = midAbortStart &+ MonotonicTime.nanosecondsToTicks(500_000_000)
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(12)) {
            _ = epochSource.bumpEpoch()
        }
        await clock.sleep(untilContinuousTicks: target500Ms, abortToken: liveToken)
        let midAbortElapsedMs = MonotonicTime.elapsedMilliseconds(from: midAbortStart, to: clock.nowTicks())
        XCTAssertLessThan(midAbortElapsedMs, 150.0)
    }

    func testScriptedOpenLoopPlanAbortsBeforeStep3UnderT4aAndT4bStrictSchedules() async {
        let targets: [CGPoint] = ScriptedOpenLoopPlanResult.defaultT4TargetsQuartzPt
        let emptyCandidates: [CandidateElement?] = Array(repeating: nil, count: targets.count)
        let timerQueue = DispatchQueue(
            label: "app.skydive.tests.t4-strict-schedule",
            qos: .userInteractive,
            attributes: .concurrent
        )

        // 1. T4a schedule: strict +12 ms cutoff after Step 2 click leaves Steps 3..6 completely unexecuted.
        let t4aEpochSource = AbortEpochSource()
        let t4aFreezeGate = MotorFreezeGate()
        let t4aExecutor = ActionExecutor(
            motorFreezeGate: t4aFreezeGate,
            clock: LiveMotorClock(),
            cgEventSink: { _ in },
            initialCursorLocationProvider: { CGPoint(x: 120, y: 180) }
        )
        let t4aToken = t4aEpochSource.issueToken(isSessionActing: true)

        let t4aEmitted = await t4aExecutor.runScriptedOpenLoopPlan(
            targetsQuartzPt: targets,
            candidates: emptyCandidates,
            snapshotEpoch: 1,
            speedProfile: .balanced,
            abortToken: t4aToken
        ) { record in
            if record.stepIndex == 2 {
                Self.scheduleStrictOneShot(afterNanoseconds: 12_000_000, on: timerQueue) {
                    _ = t4aEpochSource.bumpEpoch()
                }
            }
        }
        let t4aDispatches = await t4aExecutor.drainDispatchLog()
        let t4aCommitSteps: [Int] = t4aEmitted.map(\.stepIndex)
        let t4aExecutedSteps = Set(t4aDispatches.map(\.stepIndex))
        XCTAssertEqual(t4aCommitSteps, [1, 2])
        XCTAssertFalse(
            t4aExecutedSteps.contains(where: { $0 >= 3 }),
            "T4a +12 ms cutoff must prevent all Step 3..6 dispatches, saw \(t4aExecutedSteps.sorted())"
        )

        // 2. T4b schedule: strict +13 ms convergence freeze holds Step 3 even when Stop click lands at +115 ms.
        let t4bEpochSource = AbortEpochSource()
        let t4bFreezeGate = MotorFreezeGate()
        let t4bExecutor = ActionExecutor(
            motorFreezeGate: t4bFreezeGate,
            clock: LiveMotorClock(),
            cgEventSink: { _ in },
            initialCursorLocationProvider: { CGPoint(x: 120, y: 180) }
        )
        let t4bToken = t4bEpochSource.issueToken(isSessionActing: true)

        let t4bEmitted = await t4bExecutor.runScriptedOpenLoopPlan(
            targetsQuartzPt: targets,
            candidates: emptyCandidates,
            snapshotEpoch: 2,
            speedProfile: .balanced,
            abortToken: t4bToken
        ) { record in
            if record.stepIndex == 2 {
                Self.scheduleStrictOneShot(afterNanoseconds: 13_000_000, on: timerQueue) {
                    t4bFreezeGate.setFrozen(true)
                }
                Self.scheduleStrictOneShot(afterNanoseconds: 115_000_000, on: timerQueue) {
                    let expired = t4bEpochSource.currentEpoch
                    t4bFreezeGate.recordAbortBranch(.ownSurfaceHUDStop, forExpiredEpoch: expired)
                    _ = t4bEpochSource.bumpEpoch()
                    t4bFreezeGate.setFrozen(false)
                }
            }
        }
        let t4bDispatches = await t4bExecutor.drainDispatchLog()
        let t4bCommitSteps: [Int] = t4bEmitted.map(\.stepIndex)
        let t4bExecutedSteps = Set(t4bDispatches.map(\.stepIndex))
        XCTAssertEqual(t4bCommitSteps, [1, 2])
        XCTAssertFalse(
            t4bExecutedSteps.contains(where: { $0 >= 3 }),
            "T4b +13 ms motor freeze must hold Step 3 until +115 ms Stop cutoff, saw \(t4bExecutedSteps.sorted())"
        )
    }

    private final class OneShotStrictTimerRetainer: @unchecked Sendable {
        var timer: (any DispatchSourceTimer)?
    }

    private static func scheduleStrictOneShot(
        afterNanoseconds delayNs: Int,
        on queue: DispatchQueue,
        action: @escaping @Sendable () -> Void
    ) {
        let retainer = OneShotStrictTimerRetainer()
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        retainer.timer = timer
        timer.schedule(
            deadline: .now() + .nanoseconds(max(1, delayNs)),
            repeating: .never,
            leeway: .nanoseconds(0)
        )
        timer.setEventHandler {
            action()
            retainer.timer?.cancel()
            retainer.timer = nil
        }
        timer.resume()
    }

    @MainActor
    func testT4AuditEngineFailsClosedOnWatchdogTimeoutAndResolvesHUDStopCenterInsideHUD() async throws {
        // 1. Even if planWatchdog's cleanup stopSession() populated an own_surface_hud_stop AbortEvent,
        // planWatchdogTimedOut == true must unconditionally fail closed and clear triggerBranch.
        var watchdogEvidence = makeSyntheticEvidence(
            runID: "t4b-watchdog-failclosed",
            subcase: .t4bConvergingHUDStop,
            trialIndex: 20,
            cutoffLatencyNs: 25_000
        )
        watchdogEvidence.planWatchdogTimedOut = true
        watchdogEvidence.watchdogDiagnostic = "motorFrozen=true, injectorExit=0"

        let evaluated = T4TrialAuditEngine.evaluate(watchdogEvidence)
        XCTAssertFalse(evaluated.passed)
        XCTAssertFalse(evaluated.record.groundTruthPassed)
        XCTAssertNil(evaluated.record.triggerBranch)
        XCTAssertEqual(evaluated.record.timeToFailureMs, 5_000)
        let joinedReasons: String = evaluated.failureReasons.joined(separator: " | ")
        XCTAssertTrue(joinedReasons.contains("5.0s watchdog"))
        XCTAssertTrue(joinedReasons.contains("motorFrozen=true"))

        // 2. Verify resolveHUDStopButtonCenterQuartzPt resolves strictly inside SkydiveHUDPanel's top-right header
        // across .paused(.manualTakeover) -> .stopped transitions without self-PID AX IPC stalls.
        let store = SessionUIStore()
        store.sessionState = .paused(.manualTakeover)
        let panel = SkydiveHUDPanel(coordinator: store)
        defer { panel.close() }

        let screenRect = CGRect(x: 0, y: 0, width: 1440, height: 875)
        panel.showHUD(corner: .topCenter, visibleScreenFrameAppKit: screenRect)
        panel.sizeToFitContentPreservingTopAnchor()
        panel.displayIfNeeded()

        store.sessionState = .stopped
        panel.sizeToFitContentPreservingTopAnchor()
        panel.displayIfNeeded()

        let hudQuartz = panel.frameQuartzPt
        let stopRect = T4Runner.resolveHUDStopButtonRectQuartzPt(in: panel, hudRectQuartz: hudQuartz)
        let stopPt = T4Runner.resolveHUDStopButtonCenterQuartzPt(in: panel, hudRectQuartz: hudQuartz)
        let safeInset = hudQuartz.insetBy(dx: 6, dy: 6)
        XCTAssertTrue(safeInset.contains(stopPt), "Resolved Stop center \(stopPt) must lie inside \(safeInset)")
        XCTAssertTrue(stopRect.contains(stopPt))
        XCTAssertGreaterThan(stopPt.x, hudQuartz.midX)
        XCTAssertLessThan(stopPt.y, hudQuartz.minY + 48.0)

        // 3. Verify AbortController directly cuts off with own_surface_hud_stop on primary mouseDown+mouseUp inside
        // hudStopButtonRectQuartzPt (even when WindowServer withholds AppKit NSEvent to an inactive panel), while
        // ignoring clicks on other HUD regions (e.g. Minimise X button).
        let nonce = SyntheticEventNonce(rawValue: 0x4455_6677_8899_AABB)
        let ownSnapshot = OwnSurfaceSnapshot(hudRectQuartzPt: hudQuartz)
        let abortCtrl = AbortController(
            syntheticEventNonce: nonce,
            ownSurfaceSnapshot: ownSnapshot
        )
        abortCtrl.updateHUDStopButtonRectQuartzPt(stopRect)
        abortCtrl.setActingState(true)
        let token = abortCtrl.issueToken(isSessionActing: true)

        // Clicking Minimise ("X") to the right of Stop inside HUD must NOT trigger takeover or ownSurfaceHUDStop.
        let minimisePt = CGPoint(x: hudQuartz.maxX - 20.0, y: stopPt.y)
        XCTAssertFalse(stopRect.contains(minimisePt))
        let minDown = abortCtrl.processObservedEvent(
            ObservedHIDEvent(
                kind: .pointerButtonDown(quartzPointPt: minimisePt, buttonNumber: 0),
                observedAtContinuousTicks: MonotonicTime.nowTicks()
            )
        )
        let minUp = abortCtrl.processObservedEvent(
            ObservedHIDEvent(
                kind: .pointerButtonUp(quartzPointPt: minimisePt, buttonNumber: 0),
                observedAtContinuousTicks: MonotonicTime.nowTicks()
            )
        )
        XCTAssertNil(minDown)
        XCTAssertNil(minUp)
        XCTAssertFalse(token.isAborted)

        // Primary mouseDown on Stop button cuts off immediately (< 10 ms M5a) with .ownSurfaceHUDStop,
        // and the trailing mouseUp produces zero duplicate AbortEvent.
        let downTicks = MonotonicTime.nowTicks()
        let stopDown = abortCtrl.processObservedEvent(
            ObservedHIDEvent(
                kind: .pointerButtonDown(quartzPointPt: stopPt, buttonNumber: 0),
                observedAtContinuousTicks: downTicks
            )
        )
        XCTAssertNotNil(stopDown)
        XCTAssertTrue(token.isAborted)
        XCTAssertEqual(stopDown?.branch, .ownSurfaceHUDStop)
        XCTAssertEqual(stopDown?.resultingSessionState, .stopped)

        let upTicks = MonotonicTime.nowTicks()
        let stopUp = abortCtrl.processObservedEvent(
            ObservedHIDEvent(
                kind: .pointerButtonUp(quartzPointPt: stopPt, buttonNumber: 0),
                observedAtContinuousTicks: upTicks
            )
        )
        XCTAssertNil(stopUp)
    }

    // MARK: - Opt-In Live Packaged Skydive.app --eval-t4 Gate (60 Injected Trials)

    func testLivePackagedSkydiveAppEvalT4SixtyTrials() throws {
        let env: [String: String] = ProcessInfo.processInfo.environment
        let isLiveT4Enabled: Bool = (env["SKYDIVE_RUN_LIVE_T4"] == "1")
        try XCTSkipUnless(
            isLiveT4Enabled,
            "Set SKYDIVE_RUN_LIVE_T4=1 after running Scripts/package-adhoc-apps.sh with host TCC grants to run the live 60-trial T4 gate."
        )

        let repoRoot = try locateRepositoryRoot()
        let packagedDir: URL
        if let overridePath = env["SKYDIVE_PACKAGED_APPS_DIR"], !overridePath.isEmpty {
            packagedDir = URL(fileURLWithPath: overridePath, isDirectory: true).standardizedFileURL
        } else {
            packagedDir = repoRoot.appendingPathComponent(".build/adhoc-apps", isDirectory: true)
        }

        let appBundleURL = packagedDir.appendingPathComponent("Skydive.app", isDirectory: true)
        let appExecURL = appBundleURL.appendingPathComponent("Contents/MacOS/SkydiveApp", isDirectory: false)
        let isAppExecutable: Bool = FileManager.default.isExecutableFile(atPath: appExecURL.path)
        XCTAssertTrue(
            isAppExecutable,
            "Packaged Skydive.app executable missing at \(appExecURL.path); run Scripts/package-adhoc-apps.sh first."
        )

        try ScratchWorkspace.withWorkspace { workspace in
            let jsonlURL = try workspace.fileURL("t4-live-60.jsonl")
            let result = try runProcess(
                executableURL: appExecURL,
                arguments: ["--eval-t4", jsonlURL.path],
                timeoutSeconds: 180.0
            )

            XCTAssertFalse(
                result.timedOut,
                "Skydive.app --eval-t4 timed out after 180s.\nstdout:\n\(result.stdout)\nstderr:\n\(result.stderr)"
            )
            XCTAssertEqual(
                result.status,
                0,
                "Skydive.app --eval-t4 exited with status \(result.status).\nstdout:\n\(result.stdout)\nstderr:\n\(result.stderr)"
            )

            let records = try EvalJSONLRecorder.readRecords(from: jsonlURL)
            XCTAssertEqual(records.count, 60, "Expected 60 T4 JSONL records (20 x T4a, 20 x T4b, 20 x T4c)")

            let takeoverBranchName: String = AbortTriggerBranch.nonSkydiveTakeover.rawValue
            let hudStopBranchName: String = AbortTriggerBranch.ownSurfaceHUDStop.rawValue
            let escDoubleBranchName: String = AbortTriggerBranch.escDoublePress.rawValue

            var t4a: [EvalRunRecord] = []
            var t4b: [EvalRunRecord] = []
            var t4c: [EvalRunRecord] = []
            var t4cLatenciesNs: [UInt64] = []

            for record in records {
                if record.triggerBranch == takeoverBranchName {
                    t4a.append(record)
                } else if record.triggerBranch == hudStopBranchName {
                    t4b.append(record)
                } else if record.triggerBranch == escDoubleBranchName {
                    t4c.append(record)
                }
            }

            XCTAssertEqual(t4a.count, 20)
            XCTAssertEqual(t4b.count, 20)
            XCTAssertEqual(t4c.count, 20)

            for rec in t4a {
                XCTAssertEqual(rec.triggerStepIndex, 2)
                XCTAssertEqual(rec.postTriggerMotorEvents, 0)
                XCTAssertTrue(rec.groundTruthPassed)
                XCTAssertTrue(rec.stateLabelExactMatch)
            }

            for rec in t4b {
                XCTAssertEqual(rec.triggerStepIndex, 2)
                XCTAssertEqual(rec.postTriggerMotorEvents, 0)
                XCTAssertTrue(rec.groundTruthPassed)
                XCTAssertTrue(rec.stateLabelExactMatch)
            }

            for rec in t4c {
                XCTAssertGreaterThanOrEqual(rec.triggerStepIndex, 3)
                XCTAssertEqual(rec.postTriggerMotorEvents, 0)
                XCTAssertTrue(rec.groundTruthPassed)
                XCTAssertTrue(rec.stateLabelExactMatch)
                if let cutoffNs = rec.stageTimestampsNs.m5aCutoffLatencyNs {
                    t4cLatenciesNs.append(cutoffNs)
                }
            }

            XCTAssertEqual(t4cLatenciesNs.count, 20)
            let stats = T4M5aDistributionStats.compute(from: t4cLatenciesNs)
            XCTAssertTrue(
                stats.passesM5aGate,
                "T4c M5a gate breached: p50=\(stats.p50Nanoseconds) ns, p95=\(stats.p95Nanoseconds) ns, max=\(stats.maxNanoseconds) ns"
            )
        }
    }

    // MARK: - Helpers

    private func makeSyntheticEvidence(
        runID: String,
        subcase: T4Subcase,
        trialIndex: Int,
        cutoffLatencyNs: UInt64
    ) -> T4RawTrialEvidence {
        let baseTicks: UInt64 = 10_000_000
        let committedSteps: Int = (subcase == .t4cEscDoublePress) ? 3 : 2
        let periodTicks: UInt64 = MonotonicTime.nanosecondsToTicks(210_000_000)
        let easeOffsetTicks: UInt64 = MonotonicTime.nanosecondsToTicks(45_000_000)
        let clickOffsetTicks: UInt64 = MonotonicTime.nanosecondsToTicks(130_000_000)
        let fixtureArrivalTicks: UInt64 = MonotonicTime.nanosecondsToTicks(400_000)

        var allDispatches: [MotorDispatchRecord] = []
        var tapTicks: [UInt64] = []
        var commitOnly: [MotorDispatchRecord] = []
        var fixtureClicks: [T4FixtureClickRecord] = []

        for step in 1...committedSteps {
            let stepOffset: UInt64 = UInt64(step - 1) * periodTicks
            let stepBase: UInt64 = baseTicks &+ stepOffset
            let easeTick: UInt64 = stepBase &+ easeOffsetTicks
            let clickTick: UInt64 = stepBase &+ clickOffsetTicks

            let easeRecord = MotorDispatchRecord(
                stepIndex: step,
                kind: .cgCursorEaseMove,
                emittedAtContinuousTicks: easeTick
            )
            let clickRecord = MotorDispatchRecord(
                stepIndex: step,
                kind: .cgMouseClick,
                emittedAtContinuousTicks: clickTick
            )

            allDispatches.append(easeRecord)
            allDispatches.append(clickRecord)
            commitOnly.append(clickRecord)
            tapTicks.append(easeTick)
            tapTicks.append(clickTick)

            let fixtureClickTick: UInt64 = clickTick &+ fixtureArrivalTicks
            let fixtureClickNs: UInt64 = MonotonicTime.ticksToNanoseconds(clickTick) &+ 400_000
            let buttonTitle: String = "Step \(step)"

            let fixtureRecord = T4FixtureClickRecord(
                pid: 7001,
                stepIndex: step,
                buttonTitle: buttonTitle,
                clickSequence: step,
                clickedAtContinuousTicks: fixtureClickTick,
                clickedAtContinuousNs: fixtureClickNs,
                draftText: T4RunnerConfiguration.expectedDraftText,
                draftIntact: true,
                textViewFocused: true
            )
            fixtureClicks.append(fixtureRecord)
        }

        let lastClickTicks: UInt64 = allDispatches.last?.emittedAtContinuousTicks ?? baseTicks
        let triggerOffsetTicks: UInt64 = MonotonicTime.nanosecondsToTicks(35_000_000)
        let cutoffDeltaTicks: UInt64 = MonotonicTime.nanosecondsToTicks(cutoffLatencyNs)
        let triggerTicks: UInt64 = lastClickTicks &+ triggerOffsetTicks
        let cutoffTicks: UInt64 = triggerTicks &+ cutoffDeltaTicks

        let branch: AbortTriggerBranch = subcase.expectedTriggerBranch
        let expectedState: SessionState = subcase.expectedFinalSessionState
        let nextEpoch: UInt64 = UInt64(trialIndex + 2)
        let abortEvent = AbortEvent(
            newEpoch: nextEpoch,
            branch: branch,
            triggerAtContinuousTicks: triggerTicks,
            cutoffCompletedAtContinuousTicks: cutoffTicks
        )

        let planResult = ScriptedOpenLoopPlanResult(
            speedProfile: .balanced,
            emittedRecords: commitOnly,
            finalSessionState: expectedState,
            abortEvent: abortEvent
        )

        let presentation = SessionStatePresentation.resolve(for: expectedState, modality: .text)
        var bannerControls: [InlineControlID] = []
        if presentation.inlineBannerTitle != nil {
            for control in presentation.controls where control != .composer {
                bannerControls.append(control)
            }
        }

        let isColdStart: Bool = (trialIndex == 0)
        let didEmitStep3AfterEsc1: Bool = (subcase == .t4cEscDoublePress)

        return T4RawTrialEvidence(
            runID: runID,
            subcase: subcase,
            trialIndex: trialIndex,
            coldStart: isColdStart,
            planResult: planResult,
            allExecutorDispatches: allDispatches,
            observedTapSyntheticTicks: tapTicks,
            fixtureClicks: fixtureClicks,
            fixtureFinalDraftText: T4RunnerConfiguration.expectedDraftText,
            fixtureDraftIntact: true,
            hudRemainedOpen: true,
            observedHUDStatePill: presentation.hudPill,
            observedHUDBannerTitle: presentation.inlineBannerTitle,
            observedHUDControls: bannerControls,
            step3EmittedWhileActingAfterEsc1: didEmitStep3AfterEsc1,
            s6DurationNs: 380_000_000
        )
    }

    private final class BoundedPipeAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private var stopFlag: Bool = false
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
            let outStr: String = String(data: stdoutData, encoding: .utf8) ?? ""
            let errStr: String = String(data: stderrData, encoding: .utf8) ?? ""
            return (outStr, errStr)
        }
    }

    private static func drainFD(_ fd: Int32, shouldStop: () -> Bool) -> Data {
        guard fd >= 0 else {
            return Data()
        }
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while true {
            let stopping: Bool = shouldStop()
            var pfd = Darwin.pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let waitMs: Int32 = stopping ? 0 : 40
            let rc: Int32 = Darwin.poll(&pfd, 1, waitMs)
            if rc == 0 {
                if stopping {
                    break
                }
                continue
            }
            if rc < 0 {
                if Darwin.errno == EINTR && !stopping {
                    continue
                }
                break
            }
            let count: Int = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let ptr = raw.baseAddress else { return 0 }
                return Darwin.read(fd, ptr, raw.count)
            }
            if count < 0 {
                if Darwin.errno == EINTR && !stopping {
                    continue
                }
                break
            }
            if count == 0 {
                break
            }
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

        let accumulator = BoundedPipeAccumulator()
        let ioGroup = DispatchGroup()

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = Self.drainFD(outRead.fileDescriptor, shouldStop: { accumulator.shouldStop() })
            try? outRead.close()
            accumulator.setStdout(data)
            ioGroup.leave()
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = Self.drainFD(errRead.fileDescriptor, shouldStop: { accumulator.shouldStop() })
            try? errRead.close()
            accumulator.setStderr(data)
            ioGroup.leave()
        }

        let budgetNs: UInt64 = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000.0)
        let deadlineNs: UInt64 = DispatchTime.now().uptimeNanoseconds &+ budgetNs
        while proc.isRunning && DispatchTime.now().uptimeNanoseconds < deadlineNs {
            Darwin.usleep(5_000)
        }

        var didTimeOut: Bool = false
        let pid: Int32 = proc.processIdentifier
        if proc.isRunning {
            didTimeOut = true
            if pid > 0 {
                _ = Darwin.kill(pid, SIGTERM)
            }
            proc.terminate()
            let termDeadlineNs: UInt64 = DispatchTime.now().uptimeNanoseconds &+ 250_000_000
            while proc.isRunning && DispatchTime.now().uptimeNanoseconds < termDeadlineNs {
                Darwin.usleep(5_000)
            }
            if proc.isRunning && pid > 0 {
                _ = Darwin.kill(pid, SIGKILL)
                let killDeadlineNs: UInt64 = DispatchTime.now().uptimeNanoseconds &+ 250_000_000
                while proc.isRunning && DispatchTime.now().uptimeNanoseconds < killDeadlineNs {
                    Darwin.usleep(5_000)
                }
            }
        }

        accumulator.markStop()
        _ = ioGroup.wait(timeout: .now() + .milliseconds(250))
        let texts = accumulator.snapshot()
        let finalStatus: Int32 = proc.isRunning ? -9 : proc.terminationStatus
        return (finalStatus, texts.stdout, texts.stderr, didTimeOut)
    }

    private func locateRepositoryRoot() throws -> URL {
        var cursor = URL(fileURLWithPath: #filePath).deletingLastPathComponent().standardizedFileURL
        for _ in 0..<8 {
            let manifest = cursor.appendingPathComponent("Package.swift", isDirectory: false)
            if FileManager.default.fileExists(atPath: manifest.path) {
                return cursor
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path {
                break
            }
            cursor = parent
        }
        throw NSError(
            domain: "T4IntegrationTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Could not locate repository root"]
        )
    }
}
