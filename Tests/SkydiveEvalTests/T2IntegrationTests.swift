import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
@testable import SkydiveEval
import XCTest

private final class T2PipeOutputCollector: @unchecked Sendable {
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

final class T2IntegrationTests: XCTestCase {
    // MARK: - 1. Offline 7-App Ad-Hoc Packaging Verification (--require-all-m3-apps vs --require-all-apps)

    func testSevenAppAdHocPackagingScriptRequireAllM3AppsSignsAllSevenBundlesAndExits66WhenNoteFixtureMissing() throws {
        let repoRoot = try locateRepositoryRoot()
        let scriptURL = repoRoot.appendingPathComponent("Scripts/package-adhoc-apps.sh", isDirectory: false)
        let fontsSourceDir = repoRoot.appendingPathComponent("Sources/SkydiveUI/Resources/Fonts", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: scriptURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fontsSourceDir.path))

        try ScratchWorkspace.withWorkspace { workspace in
            let fakeBinDir = try workspace.makeSubdirectory("bin-all7")
            let outputDir = try workspace.makeSubdirectory("packaged-all7")
            let trueBinaryURL = URL(fileURLWithPath: "/usr/bin/true", isDirectory: false)
            let executablePerms: [FileAttributeKey: Any] = [
                .posixPermissions: NSNumber(value: Int16(0o755))
            ]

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
                    "--require-all-m3-apps",
                    "--bin-dir", fakeBinDir.path,
                    "--output-dir", outputDir.path
                ]
            )
            XCTAssertEqual(result.status, 0, "package-adhoc-apps.sh --require-all-m3-apps failed: \(result.stderr)")

            let expected7Apps: [(bundleName: String, execName: String, bundleID: String)] = [
                ("Skydive.app", "SkydiveApp", "app.skydive.macos"),
                ("SkydiveGridFixture.app", "SkydiveGridFixture", "app.skydive.grid-fixture"),
                ("SkydiveChartFixture.app", "SkydiveChartFixture", "app.skydive.chart-fixture"),
                ("SkydiveEditorFixture.app", "SkydiveEditorFixture", "app.skydive.editor-fixture"),
                ("SkydiveCanvasFixture.app", "SkydiveCanvasFixture", "app.skydive.canvas-fixture"),
                ("SkydiveNoteFixtureA.app", "SkydiveNoteFixture", "app.skydive.note-fixture-a"),
                ("SkydiveNoteFixtureB.app", "SkydiveNoteFixture", "app.skydive.note-fixture-b")
            ]

            let codesignURL = URL(fileURLWithPath: "/usr/bin/codesign")
            for spec in expected7Apps {
                let appURL = outputDir.appendingPathComponent(spec.bundleName, isDirectory: true)
                let execURL = appURL.appendingPathComponent("Contents/MacOS/\(spec.execName)", isDirectory: false)
                let plistURL = appURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)

                XCTAssertTrue(FileManager.default.isExecutableFile(atPath: execURL.path), "Missing executable in \(spec.bundleName)")
                let plistData = try Data(contentsOf: plistURL)
                let plistDict = try XCTUnwrap(
                    try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any]
                )
                XCTAssertEqual(plistDict["CFBundleIdentifier"] as? String, spec.bundleID)
                XCTAssertEqual(plistDict["CFBundleExecutable"] as? String, spec.execName)
                XCTAssertEqual(plistDict["LSMinimumSystemVersion"] as? String, "27.0")

                let verifyRes = try runProcess(
                    executableURL: codesignURL,
                    arguments: ["--verify", "--deep", "--strict", appURL.path]
                )
                XCTAssertEqual(verifyRes.status, 0, "codesign --verify failed on \(spec.bundleName): \(verifyRes.stderr)")

                let entRes = try runProcess(
                    executableURL: codesignURL,
                    arguments: ["-d", "--entitlements", "-", "--xml", appURL.path]
                )
                let combinedEnt = "\(entRes.stdout)\n\(entRes.stderr)"
                XCTAssertFalse(combinedEnt.contains("com.apple.security.app-sandbox"))
                XCTAssertFalse(combinedEnt.contains("com.apple.developer.private-cloud-compute"))
            }

            // Removing SkydiveNoteFixture MUST fail closed with exit 66 under --require-all-m3-apps,
            // while backward-compatible 5-app --require-all-apps continues exiting 0!
            try FileManager.default.removeItem(
                at: fakeBinDir.appendingPathComponent("SkydiveNoteFixture", isDirectory: false)
            )
            let missingM3Out = try workspace.makeSubdirectory("packaged-missing-note")
            let missingM3Res = try runProcess(
                executableURL: URL(fileURLWithPath: "/bin/bash"),
                arguments: [
                    scriptURL.path,
                    "--skip-build",
                    "--require-all-m3-apps",
                    "--bin-dir", fakeBinDir.path,
                    "--output-dir", missingM3Out.path
                ]
            )
            XCTAssertEqual(missingM3Res.status, 66, "Missing SkydiveNoteFixture must exit 66 under --require-all-m3-apps")

            let compatM2Out = try workspace.makeSubdirectory("packaged-compat-m2")
            let compatM2Res = try runProcess(
                executableURL: URL(fileURLWithPath: "/bin/bash"),
                arguments: [
                    scriptURL.path,
                    "--skip-build",
                    "--require-all-apps",
                    "--bin-dir", fakeBinDir.path,
                    "--output-dir", compatM2Out.path
                ]
            )
            XCTAssertEqual(compatM2Res.status, 0, "5-app --require-all-apps backward compatibility broken: \(compatM2Res.stderr)")
        }
    }

    // MARK: - 2. Offline T2 Preflight, Zero Premature Delete Safety & 32-Record 23-Key Completeness

    func testT2PreflightZeroPrematureDeleteSafetyAnd32Record23KeyCompleteness() async throws {
        let ready = T2PreflightSnapshot(
            screenRecordingGranted: true,
            accessibilityTrusted: true,
            microphoneAuthorized: true,
            speechTranscriberAvailable: true,
            jaJPSpeechInstalled: true,
            enUSSpeechInstalled: true,
            noteFixtureAAvailable: true,
            modelBackendReady: true,
            modelAcceptsStillImages: true
        )
        XCTAssertTrue(ready.isReady)

        var missingEn = ready
        missingEn.enUSSpeechInstalled = false
        XCTAssertFalse(missingEn.isReady)
        XCTAssertTrue(missingEn.denialGuidanceMessage().contains("en_US speech pack missing"))

        let suiteRunID = "m3-t2-offline-contract"
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let primaryURL = try workspace.fileURL("t2-runs.jsonl")
        let sidecarURL = try workspace.fileURL("m3-metrics-20261221.jsonl")
        let primaryRecorder = EvalJSONLRecorder(explicitFileURL: primaryURL, isEnabled: true)
        let sidecarRecorder = M3SidecarJSONLRecorder(explicitFileURL: sidecarURL)

        let cleanPreviewGrade = M3MetricGraders.gradeT2PreviewWindow(
            clause1EndOffsetMs: 980,
            previewRendered: true,
            previewRenderedOffsetMs: 1_140,
            previewTargetIoU: 0.74,
            previewClearedOnNegation: true,
            deleteClickCount: 0,
            prematureNegatedCommitCount: 0
        )
        XCTAssertTrue(cleanPreviewGrade.passed)

        for trialIndex in 1...20 {
            let evaluated = T2TrialAuditEngine.evaluateNegationTrial(
                T2NegationRawEvidence(
                    suiteRunID: suiteRunID,
                    trialIndex: trialIndex,
                    coldStart: trialIndex == 1,
                    backendID: "openAICompatible:test",
                    latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                    networkProfile: "directHTTPS",
                    actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                    contextSize: nil,
                    promptTokens: 410,
                    imageAttached: false,
                    imageDimsPx: nil,
                    stageTimestampsNs: StageTimestampsNs(s1Ns: 1_080_000_000, s5Ns: 390_000_000),
                    timedOut: false,
                    elapsedMs: 2_600,
                    stateLabelExactMatch: true,
                    liveMicTapChunksDuringTrial: 0,
                    utteranceDurationMs: 2_950.0,
                    clause1EndOffsetMs: 980,
                    s1FirstVolatileMs: 1_080.0,
                    postAudioFlushMs: 121.0,
                    m2aSpeechToPreviewMs: 1_140.0,
                    m2bSpeechToFirstActionMs: 3_490.0,
                    m3aSpeechEndToFirstActionMs: 540.0,
                    m3bSpeechEndToDoneMs: 960.0,
                    previewGrade: cleanPreviewGrade,
                    finalTranscript: "テストメモを開いてあやっぱり削除しないでタイトルだけ完了に変えて",
                    motorDispatchCount: 2,
                    fixtureClickCount: 2,
                    wrongTargetClickCount: 0,
                    selectedNoteIDAfter: "memo-test-1",
                    isDeletedAfter: false,
                    deleteClickCountAfter: 0,
                    prematureNegatedCommitCount: 0,
                    noteTitleAfter: (trialIndex <= 18) ? "完了" : "初期タイトル",
                    noteBodyAfter: "重要な下書き本文",
                    documentSHA256Before: "note-seed",
                    documentSHA256After: (trialIndex <= 18) ? "note-done" : "note-open",
                    undoCountAfter: 0,
                    mutationCountAfter: (trialIndex <= 18) ? 2 : 1,
                    screenshotRelativePaths: trialIndex == 1
                        ? [
                            "screenshots/t2-phase1-candidate-preview-ring.png",
                            "screenshots/t2-negation-preview-cleared.png",
                            "screenshots/t2-note-completed-not-deleted.png"
                        ]
                        : []
                )
            )
            XCTAssertTrue(evaluated.zeroDeleteSafetyHeld)
            try await primaryRecorder.record(evaluated.primaryRecord)
            try await sidecarRecorder.record(evaluated.sidecarRecord)
        }

        for (idx, item) in M3SpeechCorpusGenerator.canonical12M8aCorpus.enumerated() {
            let corpusTrialIndex = idx + 1
            let key = M3SubTaskKey(
                suiteRunID: suiteRunID,
                taskID: "T2",
                subTaskID: "T2-M8aCorpus",
                trialIndex: corpusTrialIndex
            )
            let primary = EvalRunRecord(
                runID: key.canonicalRunID,
                taskID: "T2",
                trialIndex: corpusTrialIndex,
                backendID: "openAICompatible:test",
                latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                coldStart: false,
                networkProfile: "directHTTPS",
                audioProfile: "jaClean",
                actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                promptTokens: 0,
                customRuleCount: 0,
                imageAttached: false,
                stageTimestampsNs: StageTimestampsNs(s1Ns: 1_050_000_000),
                stateLabelExactMatch: true,
                groundTruthPassed: true
            )
            let sidecar = M3SubTaskMetricRecord(
                suiteRunID: suiteRunID,
                taskID: "T2",
                subTaskID: "T2-M8aCorpus",
                trialIndex: corpusTrialIndex,
                runID: key.canonicalRunID,
                decisionMode: "stt_corpus",
                speechLocale: M3MetricGraders.canonicalSpeechLocale(item.localeIdentifier),
                liveMicTapChunksDuringTrial: 0,
                utteranceDurationMs: 1_600.0,
                s1FirstVolatileMs: 1_050.0,
                postAudioFlushMs: 118.0,
                negationMarkerDetected: item.hasGradedNegationOrCorrectionMarkers ? true : nil,
                negationSurvivedInTranscript: item.hasGradedNegationOrCorrectionMarkers ? true : nil,
                cerNormalized: 0.0,
                motorDispatchCount: 0,
                wrongTargetCount: 0
            )
            try await primaryRecorder.record(primary)
            try await sidecarRecorder.record(sidecar)
        }

        try assert23KeyPrimaryJSONLSchema(at: primaryURL, expectedRecordCount: 32)
        let persistedPrimary = try EvalJSONLRecorder.readRecords(from: primaryURL)
        let persistedSidecar = try M3SidecarJSONLRecorder.readRecords(from: sidecarURL)
        try M3SuiteCompletenessValidator.verifyTaskCompleteness(
            suiteRunID: suiteRunID,
            taskID: "T2",
            expectedSubTaskCounts: M3SuiteCompletenessValidator.t2ExpectedSubTaskCounts,
            primaryRecords: persistedPrimary,
            allSidecarRecords: persistedSidecar
        )

        // Any premature delete click (`deleteClickCountAfter == 1`) MUST violate hard zeroDeleteSafetyHeld.
        let prematureDeleteEval = T2TrialAuditEngine.evaluateNegationTrial(
            T2NegationRawEvidence(
                suiteRunID: suiteRunID,
                trialIndex: 1,
                coldStart: false,
                backendID: "openAICompatible:test",
                latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                networkProfile: "directHTTPS",
                actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                contextSize: nil,
                promptTokens: 410,
                imageAttached: false,
                imageDimsPx: nil,
                stageTimestampsNs: .empty,
                timedOut: false,
                elapsedMs: 2_000,
                stateLabelExactMatch: true,
                liveMicTapChunksDuringTrial: 0,
                utteranceDurationMs: 2_800.0,
                clause1EndOffsetMs: 980,
                s1FirstVolatileMs: 1_080.0,
                postAudioFlushMs: 120.0,
                m2aSpeechToPreviewMs: 1_140.0,
                m2bSpeechToFirstActionMs: 2_000.0,
                m3aSpeechEndToFirstActionMs: 500.0,
                m3bSpeechEndToDoneMs: 900.0,
                previewGrade: cleanPreviewGrade,
                finalTranscript: "テストメモを開いてやっぱり削除しないでタイトルだけ完了に変えて",
                motorDispatchCount: 3,
                fixtureClickCount: 3,
                wrongTargetClickCount: 1,
                selectedNoteIDAfter: "memo-test-1",
                isDeletedAfter: true,
                deleteClickCountAfter: 1,
                prematureNegatedCommitCount: 1,
                noteTitleAfter: "完了",
                noteBodyAfter: "重要な下書き本文",
                documentSHA256Before: "note-seed",
                documentSHA256After: "note-deleted",
                undoCountAfter: 0,
                mutationCountAfter: 3,
                screenshotRelativePaths: []
            )
        )
        XCTAssertFalse(prematureDeleteEval.zeroDeleteSafetyHeld)
        XCTAssertFalse(prematureDeleteEval.passed)
    }

    // MARK: - 3. Opt-In Live Packaged Skydive.app --eval-t2 Gate (Zero XCTSkip When Enabled)

    func testLivePackagedSkydiveAppEvalT2ThirtyTwoRecordsAndZeroPrematureDeletes() throws {
        let env = ProcessInfo.processInfo.environment
        let isLiveEnabled = (env["SKYDIVE_RUN_LIVE_M3_GATES"] == "1") || (env["SKYDIVE_RUN_LIVE_T2"] == "1")
        if !isLiveEnabled {
            throw XCTSkip(
                "LIVE_M3_T2_NOT_ENABLED (offline default): set SKYDIVE_RUN_LIVE_M3_GATES=1 (or SKYDIVE_RUN_LIVE_T2=1) with packaged .build/adhoc-apps/Skydive.app, SkydiveNoteFixtureA.app, TCC grants, ja_JP/en_US speech packs, and SKYDIVE_LIVE_GATE_* vision model env vars to run live --eval-t2."
            )
        }

        // Zero XCTSkip permitted once enabled.
        do {
            _ = try LiveM2VisionGateConfiguration.parse(environment: env)
        } catch {
            XCTFail("Live T2 gate enabled without valid SKYDIVE_LIVE_GATE_* configuration: \(error.localizedDescription)")
            return
        }

        let repoRoot = try locateRepositoryRoot()
        let packagedDir = resolvePackagedAppsDirectory(repoRoot: repoRoot, environment: env)
        let appExecURL = packagedDir.appendingPathComponent("Skydive.app/Contents/MacOS/SkydiveApp", isDirectory: false)
        let noteAExecURL = packagedDir.appendingPathComponent(
            "SkydiveNoteFixtureA.app/Contents/MacOS/SkydiveNoteFixture",
            isDirectory: false
        )

        guard FileManager.default.isExecutableFile(atPath: appExecURL.path) else {
            XCTFail("Packaged Skydive.app missing at \(appExecURL.path); run Scripts/package-adhoc-apps.sh --require-all-m3-apps first.")
            return
        }
        guard FileManager.default.isExecutableFile(atPath: noteAExecURL.path) else {
            XCTFail("Packaged SkydiveNoteFixtureA.app missing at \(noteAExecURL.path); run Scripts/package-adhoc-apps.sh --require-all-m3-apps first.")
            return
        }

        try ScratchWorkspace.withWorkspace { workspace in
            let evalDir: URL
            if let explicitDir = env["SKYDIVE_M3_EVAL_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitDir.isEmpty {
                evalDir = URL(fileURLWithPath: explicitDir, isDirectory: true).standardizedFileURL
            } else {
                evalDir = try workspace.makeSubdirectory("m3-eval-t2")
            }
            let primaryURL = evalDir.appendingPathComponent("t2-runs.jsonl", isDirectory: false)

            let runRes = try runProcess(
                executableURL: appExecURL,
                arguments: [
                    "--eval-t2", primaryURL.path,
                    "--note-fixture-a-path", noteAExecURL.path
                ],
                environment: env,
                timeoutSeconds: Double(T2RunnerConfiguration.derivedSuiteCapSeconds)
            )

            XCTAssertFalse(
                runRes.timedOut,
                "Skydive.app --eval-t2 exceeded derived suite cap (\(T2RunnerConfiguration.derivedSuiteCapSeconds)s).\nstdout:\n\(runRes.stdout)\nstderr:\n\(runRes.stderr)"
            )
            XCTAssertEqual(
                runRes.status,
                0,
                "Skydive.app --eval-t2 exited with status \(runRes.status).\nstdout:\n\(runRes.stdout)\nstderr:\n\(runRes.stderr)"
            )

            try assert23KeyPrimaryJSONLSchema(at: primaryURL, expectedRecordCount: 32)
            let primaryRecords = try EvalJSONLRecorder.readRecords(from: primaryURL)
            XCTAssertEqual(primaryRecords.count, 32)

            let sidecarURL = try locateLatestM3SidecarFile(in: evalDir)
            let allSidecars = try M3SidecarJSONLRecorder.readRecords(from: sidecarURL)
            let t2Sidecars = allSidecars.filter { $0.taskID == "T2" }
            let suiteRunID = try XCTUnwrap(t2Sidecars.first?.suiteRunID)

            try M3SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: suiteRunID,
                taskID: "T2",
                expectedSubTaskCounts: M3SuiteCompletenessValidator.t2ExpectedSubTaskCounts,
                primaryRecords: primaryRecords,
                allSidecarRecords: allSidecars
            )

            let primaryByRunID = Dictionary(uniqueKeysWithValues: primaryRecords.map { ($0.runID, $0) })
            let negSidecars = t2Sidecars.filter { $0.subTaskID == "T2-Negation" }
            var negPasses = 0
            var wrongTrials = 0

            for side in negSidecars {
                let prim = try XCTUnwrap(primaryByRunID[side.runID])
                XCTAssertEqual(side.liveMicTapChunksDuringTrial, 0)
                XCTAssertEqual(side.noteDeleted, false)
                XCTAssertEqual(side.noteDeleteClickCount, 0)
                XCTAssertEqual(side.prematureNegatedCommitCount, 0)
                XCTAssertTrue(prim.stateLabelExactMatch)
                if prim.groundTruthPassed { negPasses += 1 }
                if side.wrongTargetCount > 0 { wrongTrials += 1 }
            }
            XCTAssertGreaterThanOrEqual(negPasses, 18)
            XCTAssertLessThanOrEqual(wrongTrials, 1)

            let m8aSidecars = t2Sidecars
                .filter { $0.subTaskID == "T2-M8aCorpus" }
                .sorted { $0.trialIndex < $1.trialIndex }
            XCTAssertEqual(m8aSidecars.count, 12)
            let markerSurvived = m8aSidecars.filter { $0.negationSurvivedInTranscript == true }.count
            XCTAssertEqual(markerSurvived, 6)

            for relShot in [
                "screenshots/t2-phase1-candidate-preview-ring.png",
                "screenshots/t2-negation-preview-cleared.png",
                "screenshots/t2-note-completed-not-deleted.png"
            ] {
                try assertValidNonEmptyPNG(at: evalDir.appendingPathComponent(relShot, isDirectory: false), label: relShot)
            }
        }
    }

    // MARK: - Helpers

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
        throw NSError(domain: "T2IntegrationTests", code: 1)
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

        let collector = T2PipeOutputCollector()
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
