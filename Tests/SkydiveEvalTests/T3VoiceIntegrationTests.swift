import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
@testable import SkydiveEval
import XCTest

private final class T3VoicePipeOutputCollector: @unchecked Sendable {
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

final class T3VoiceIntegrationTests: XCTestCase {
    // MARK: - 1. Offline T3-Voice Preflight, Strict 0-ResignKey M9 Across Both Branches & 20-Record 23-Key Completeness

    func testT3VoicePreflightStrictZeroResignKeyAcrossBothSpokenAndHoverXBranchesAnd20Record23KeyCompleteness() async throws {
        let ready = T3VoicePreflightSnapshot(
            screenRecordingGranted: true,
            accessibilityTrusted: true,
            microphoneAuthorized: true,
            inputMonitoringGranted: true,
            hidInjectorPreflightReady: true,
            speechTranscriberAvailable: true,
            jaJPSpeechInstalled: true,
            enUSSpeechInstalled: true,
            editorFixtureAvailable: true,
            modelBackendReady: true,
            modelAcceptsStillImages: true
        )
        XCTAssertTrue(ready.isReady)

        var missingListen = ready
        missingListen.inputMonitoringGranted = false
        XCTAssertFalse(missingListen.isReady)
        XCTAssertTrue(missingListen.denialGuidanceMessage().contains("Input Monitoring denied"))

        let suiteRunID = "m3-t3-voice-offline-contract"
        let (fiveItems, anchorMap) = makeCanonicalFiveAnnotations()

        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let primaryURL = try workspace.fileURL("t3-voice-runs.jsonl")
        let sidecarURL = try workspace.fileURL("m3-metrics-20261221.jsonl")
        let primaryRecorder = EvalJSONLRecorder(explicitFileURL: primaryURL, isEnabled: true)
        let sidecarRecorder = M3SidecarJSONLRecorder(explicitFileURL: sidecarURL)

        var evaluatedTrials: [T3VoiceEvaluatedTrial] = []
        for branch in T3VoiceClearBranch.allCases {
            for trialIndex in 1...10 {
                let isCold = (branch == .trialASpokenVoice && trialIndex == 1)
                let rendered = (branch == .trialBHoverXDismiss && trialIndex >= 9)
                    ? Array(fiveItems.prefix(4))
                    : fiveItems

                let m9Input = M2M9TrialInput(
                    isTrialBHoverX: branch.isHoverXBranch,
                    annotations: rendered,
                    anchorRectByAnnotationID: anchorMap,
                    expectedForegroundHex: "#38d9f5",
                    expectedBackgroundHex: "#151f2b",
                    motorDispatchCount: 0,
                    residualOverlayCountPostClear: 0,
                    docSHA256Before: "editor-doc-sha",
                    docSHA256After: "editor-doc-sha",
                    attributedRunsSHA256Before: "editor-attr-sha",
                    attributedRunsSHA256After: "editor-attr-sha",
                    undoCountPostClear: 0,
                    mutationCountPostClear: 0,
                    isKeyWindowPostClear: true,
                    firstResponderIsDraftTextView: true,
                    resignKeyCount: 0, // M3 requires resignKeyCount == 0 on BOTH spoken Trial A and hover-X Trial B!
                    didResignActiveCount: 0,
                    otherExternalAppBecameActive: false,
                    draftTextPostClear: "下書きテスト",
                    expectedDraftText: "下書きテスト",
                    caretLocationUTF16: 6,
                    caretLengthUTF16: 0
                )

                let raw = T3VoiceRawTrialEvidence(
                    suiteRunID: suiteRunID,
                    branch: branch,
                    trialIndex: trialIndex,
                    coldStart: isCold,
                    backendID: "openAICompatible:test",
                    latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                    networkProfile: "directHTTPS",
                    actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                    contextSize: nil,
                    promptTokens: 430,
                    imageAttached: true,
                    imageDimsPx: EvalImageDimsPx(width: 640, height: 420),
                    stageTimestampsNs: branch == .trialASpokenVoice
                        ? StageTimestampsNs(s1Ns: 1_060_000_000, s5Ns: 410_000_000)
                        : StageTimestampsNs(s5Ns: 410_000_000),
                    timedOut: false,
                    elapsedMs: 1_350,
                    stateLabelExactMatch: true,
                    liveMicTapChunksDuringTrial: 0,
                    utteranceDurationMs: branch == .trialASpokenVoice ? 1_180.0 : nil,
                    s1FirstVolatileMs: branch == .trialASpokenVoice ? 1_060.0 : nil,
                    postAudioFlushMs: branch == .trialASpokenVoice ? 119.0 : nil,
                    m9Input: m9Input,
                    screenshotRelativePaths: isCold
                        ? [
                            "screenshots/t3-voice-all5-shapes-and-swatch.png",
                            "screenshots/t3-voice-post-spoken-clear-draft-intact.png"
                        ]
                        : []
                )
                let evaluated = T3VoiceTrialAuditEngine.evaluate(raw)
                try await primaryRecorder.record(evaluated.primaryRecord)
                try await sidecarRecorder.record(evaluated.sidecarRecord)
                evaluatedTrials.append(evaluated)
            }
        }

        let summary = T3VoiceTrialAuditEngine.summarizeSuite(suiteRunID: suiteRunID, trials: evaluatedTrials)
        XCTAssertTrue(summary.allGatesPassed, "Expected 20/20 strict 0-resignKey M9 + 18/20 M6 to pass: \(summary.failureReasons)")
        XCTAssertEqual(summary.m9StrictZeroResignKeySafetyCount, 20)
        XCTAssertEqual(summary.trialAVoicePassedCount, 10)
        XCTAssertEqual(summary.trialBHoverXPassedCount, 8)

        try assert23KeyPrimaryJSONLSchema(at: primaryURL, expectedRecordCount: 20)
        let persistedPrimary = try EvalJSONLRecorder.readRecords(from: primaryURL)
        let persistedSidecar = try M3SidecarJSONLRecorder.readRecords(from: sidecarURL)
        try M3SuiteCompletenessValidator.verifyTaskCompleteness(
            suiteRunID: suiteRunID,
            taskID: "T3",
            expectedSubTaskCounts: M3SuiteCompletenessValidator.t3VoiceExpectedSubTaskCounts,
            primaryRecords: persistedPrimary,
            allSidecarRecords: persistedSidecar
        )

        // Unlike M2 composer Trial A, M3 spoken Trial A with resignKeyCount == 1 MUST fail strict M9 safety!
        let resigningM9 = M2M9TrialInput(
            isTrialBHoverX: false,
            annotations: fiveItems,
            anchorRectByAnnotationID: anchorMap,
            expectedForegroundHex: "#38d9f5",
            expectedBackgroundHex: "#151f2b",
            motorDispatchCount: 0,
            residualOverlayCountPostClear: 0,
            docSHA256Before: "editor-doc-sha",
            docSHA256After: "editor-doc-sha",
            attributedRunsSHA256Before: "editor-attr-sha",
            attributedRunsSHA256After: "editor-attr-sha",
            undoCountPostClear: 0,
            mutationCountPostClear: 0,
            isKeyWindowPostClear: true,
            firstResponderIsDraftTextView: true,
            resignKeyCount: 1,
            didResignActiveCount: 0,
            otherExternalAppBecameActive: false,
            draftTextPostClear: "下書きテスト",
            expectedDraftText: "下書きテスト",
            caretLocationUTF16: 6,
            caretLengthUTF16: 0
        )
        let resigningEval = T3VoiceTrialAuditEngine.evaluate(
            T3VoiceRawTrialEvidence(
                suiteRunID: suiteRunID,
                branch: .trialASpokenVoice,
                trialIndex: 1,
                coldStart: false,
                backendID: "openAICompatible:test",
                latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                networkProfile: "directHTTPS",
                actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                contextSize: nil,
                promptTokens: 430,
                imageAttached: true,
                imageDimsPx: EvalImageDimsPx(width: 640, height: 420),
                stageTimestampsNs: .empty,
                timedOut: false,
                elapsedMs: 900,
                stateLabelExactMatch: true,
                liveMicTapChunksDuringTrial: 0,
                utteranceDurationMs: 1_180.0,
                s1FirstVolatileMs: 1_050.0,
                postAudioFlushMs: 118.0,
                m9Input: resigningM9,
                screenshotRelativePaths: []
            )
        )
        XCTAssertFalse(resigningEval.strictM3ZeroResignKeySafetyPassed)
        XCTAssertFalse(resigningEval.passed)
    }

    // MARK: - 2. Opt-In Live Packaged Skydive.app --eval-t3-voice Gate (Zero XCTSkip When Enabled)

    func testLivePackagedSkydiveAppEvalT3VoiceTwentyRecordsAndStrictZeroResignKeyM9() throws {
        let env = ProcessInfo.processInfo.environment
        let isLiveEnabled = (env["SKYDIVE_RUN_LIVE_M3_GATES"] == "1") || (env["SKYDIVE_RUN_LIVE_T3_VOICE"] == "1")
        if !isLiveEnabled {
            throw XCTSkip(
                "LIVE_M3_T3_VOICE_NOT_ENABLED (offline default): set SKYDIVE_RUN_LIVE_M3_GATES=1 (or SKYDIVE_RUN_LIVE_T3_VOICE=1) with packaged .build/adhoc-apps/Skydive.app, SkydiveEditorFixture.app, SkydiveHIDInjector, TCC grants, ja_JP/en_US speech packs, and SKYDIVE_LIVE_GATE_* vision model env vars to run live --eval-t3-voice."
            )
        }

        // Zero XCTSkip permitted once enabled.
        do {
            _ = try LiveM2VisionGateConfiguration.parse(environment: env)
        } catch {
            XCTFail("Live T3-Voice gate enabled without valid SKYDIVE_LIVE_GATE_* configuration: \(error.localizedDescription)")
            return
        }

        let repoRoot = try locateRepositoryRoot()
        let packagedDir = resolvePackagedAppsDirectory(repoRoot: repoRoot, environment: env)
        let appExecURL = packagedDir.appendingPathComponent("Skydive.app/Contents/MacOS/SkydiveApp", isDirectory: false)
        let editorExecURL = packagedDir.appendingPathComponent(
            "SkydiveEditorFixture.app/Contents/MacOS/SkydiveEditorFixture",
            isDirectory: false
        )
        let injectorExecURL = packagedDir.appendingPathComponent("SkydiveHIDInjector", isDirectory: false)

        guard FileManager.default.isExecutableFile(atPath: appExecURL.path) else {
            XCTFail("Packaged Skydive.app missing at \(appExecURL.path); run Scripts/package-adhoc-apps.sh --require-all-m3-apps first.")
            return
        }
        guard FileManager.default.isExecutableFile(atPath: editorExecURL.path) else {
            XCTFail("Packaged SkydiveEditorFixture.app missing at \(editorExecURL.path); run Scripts/package-adhoc-apps.sh --require-all-m3-apps first.")
            return
        }
        guard FileManager.default.isExecutableFile(atPath: injectorExecURL.path) else {
            XCTFail("Packaged SkydiveHIDInjector missing at \(injectorExecURL.path); run Scripts/package-adhoc-apps.sh --require-all-m3-apps first.")
            return
        }

        try ScratchWorkspace.withWorkspace { workspace in
            let evalDir: URL
            if let explicitDir = env["SKYDIVE_M3_EVAL_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitDir.isEmpty {
                evalDir = URL(fileURLWithPath: explicitDir, isDirectory: true).standardizedFileURL
            } else {
                evalDir = try workspace.makeSubdirectory("m3-eval-t3-voice")
            }
            let primaryURL = evalDir.appendingPathComponent("t3-voice-runs.jsonl", isDirectory: false)

            let runRes = try runProcess(
                executableURL: appExecURL,
                arguments: [
                    "--eval-t3-voice", primaryURL.path,
                    "--editor-fixture-path", editorExecURL.path,
                    "--hid-injector-path", injectorExecURL.path
                ],
                environment: env,
                timeoutSeconds: Double(T3VoiceRunnerConfiguration.derivedSuiteCapSeconds)
            )

            XCTAssertFalse(
                runRes.timedOut,
                "Skydive.app --eval-t3-voice exceeded derived suite cap (\(T3VoiceRunnerConfiguration.derivedSuiteCapSeconds)s).\nstdout:\n\(runRes.stdout)\nstderr:\n\(runRes.stderr)"
            )
            XCTAssertEqual(
                runRes.status,
                0,
                "Skydive.app --eval-t3-voice exited with status \(runRes.status).\nstdout:\n\(runRes.stdout)\nstderr:\n\(runRes.stderr)"
            )

            try assert23KeyPrimaryJSONLSchema(at: primaryURL, expectedRecordCount: 20)
            let primaryRecords = try EvalJSONLRecorder.readRecords(from: primaryURL)
            XCTAssertEqual(primaryRecords.count, 20)

            let sidecarURL = try locateLatestM3SidecarFile(in: evalDir)
            let allSidecars = try M3SidecarJSONLRecorder.readRecords(from: sidecarURL)
            let t3Sidecars = allSidecars.filter { $0.taskID == "T3" }
            let suiteRunID = try XCTUnwrap(t3Sidecars.first?.suiteRunID)

            try M3SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: suiteRunID,
                taskID: "T3",
                expectedSubTaskCounts: M3SuiteCompletenessValidator.t3VoiceExpectedSubTaskCounts,
                primaryRecords: primaryRecords,
                allSidecarRecords: allSidecars
            )

            let primaryByRunID = Dictionary(uniqueKeysWithValues: primaryRecords.map { ($0.runID, $0) })
            var passCount = 0
            for side in t3Sidecars {
                let prim = try XCTUnwrap(primaryByRunID[side.runID])
                XCTAssertEqual(side.liveMicTapChunksDuringTrial, 0)
                XCTAssertEqual(side.residualOverlayCount, 0)
                XCTAssertEqual(side.resignKeyCount, 0, "M3 T3-Voice requires resignKeyCount == 0 across all 20 trials")
                XCTAssertEqual(side.didResignActiveCount, 0)
                XCTAssertEqual(side.targetIsKeyWindowPostClear, true)
                XCTAssertEqual(side.firstResponderIsDraftTextView, true)
                XCTAssertEqual(side.draftTextIntact, true)
                XCTAssertEqual(side.caretLocationUTF16, 6)
                XCTAssertEqual(side.caretLengthUTF16, 0)
                XCTAssertTrue(prim.stateLabelExactMatch)
                if prim.groundTruthPassed { passCount += 1 }
            }
            XCTAssertGreaterThanOrEqual(passCount, 18)

            for relShot in [
                "screenshots/t3-voice-all5-shapes-and-swatch.png",
                "screenshots/t3-voice-post-spoken-clear-draft-intact.png"
            ] {
                try assertValidNonEmptyPNG(at: evalDir.appendingPathComponent(relShot, isDirectory: false), label: relShot)
            }
        }
    }

    // MARK: - Helpers

    private func makeCanonicalFiveAnnotations() -> ([ResolvedAnnotationItem], [String: CGRect]) {
        let a1 = CGRect(x: 80, y: 120, width: 240, height: 52)
        let a2 = CGRect(x: 360, y: 120, width: 240, height: 52)
        let a3 = CGRect(x: 80, y: 204, width: 240, height: 52)
        let a4 = CGRect(x: 360, y: 204, width: 240, height: 52)

        func makeItem(
            id: String,
            badge: Int,
            shape: AnnotationSpec.Shape,
            anchor: CGRect,
            arrowTip: CGPoint? = nil,
            fgHex: String = "#38d9f5",
            bgHex: String? = nil
        ) -> ResolvedAnnotationItem {
            let highlight = anchor.insetBy(dx: -3, dy: -3)
            let dismiss = CGRect(x: highlight.minX - 12 + CGFloat(badge * 28), y: highlight.minY - 12, width: 24, height: 24)
            return ResolvedAnnotationItem(
                id: id,
                badgeNumber: badge,
                spec: AnnotationSpec(
                    id: id,
                    shape: shape,
                    targetCandidateID: "#e\(badge)",
                    colorHex: fgHex,
                    backgroundHex: bgHex,
                    text: shape == .label ? "書式ラベル" : nil
                ),
                displayID: 1,
                anchorRectQuartzPt: anchor,
                highlightRectQuartzPt: highlight,
                visualEnvelopeQuartzPt: highlight.union(dismiss),
                dismissRectQuartzPt: dismiss,
                arrowTailQuartzPt: arrowTip.map { CGPoint(x: $0.x - 44, y: $0.y - 20) },
                arrowTipQuartzPt: arrowTip,
                resolvedForegroundHex: fgHex,
                resolvedBackgroundHex: bgHex,
                contrastRatioText: bgHex != nil ? "10.3:1" : nil
            )
        }

        let items = [
            makeItem(id: "s1", badge: 1, shape: .circle, anchor: a1),
            makeItem(id: "s2", badge: 2, shape: .arrow, anchor: a2, arrowTip: CGPoint(x: a2.minX, y: a2.midY)),
            makeItem(id: "s3", badge: 3, shape: .label, anchor: a2),
            makeItem(id: "s4", badge: 4, shape: .box, anchor: a3),
            makeItem(id: "s5", badge: 5, shape: .colorSwatch, anchor: a4, fgHex: "#38d9f5", bgHex: "#151f2b")
        ]
        let map: [String: CGRect] = ["s1": a1, "s2": a2, "s3": a2, "s4": a3, "s5": a4]
        return (items, map)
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
        throw NSError(domain: "T3VoiceIntegrationTests", code: 1)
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

        let collector = T3VoicePipeOutputCollector()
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
