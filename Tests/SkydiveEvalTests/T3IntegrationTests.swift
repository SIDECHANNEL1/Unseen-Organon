import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
import SkydiveEval
import XCTest

private final class T3PipeOutputCollector: @unchecked Sendable {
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

final class T3IntegrationTests: XCTestCase {
    // MARK: - 1. Offline T3 Preflight Fail-Closed Contract

    @MainActor
    func testT3PreflightRequiresScreenRecordingAccessibilityInputMonitoringHIDInjectorEditorFixtureAndVisionModel() {
        let ready = T3Runner.evaluatePreflight(
            screenRecordingGranted: true,
            accessibilityTrusted: true,
            inputMonitoringGranted: true,
            hidInjectorPreflightReady: true,
            editorFixtureAvailable: true,
            modelBackendReady: true,
            modelAcceptsStillImages: true
        )
        XCTAssertTrue(ready.isReady)

        let missingScreenRec = T3Runner.evaluatePreflight(
            screenRecordingGranted: false,
            accessibilityTrusted: true,
            inputMonitoringGranted: true,
            hidInjectorPreflightReady: true,
            editorFixtureAvailable: true,
            modelBackendReady: true,
            modelAcceptsStillImages: true
        )
        XCTAssertFalse(missingScreenRec.isReady)
        XCTAssertTrue(missingScreenRec.denialGuidanceMessage().contains("Screen Recording denied"))

        let missingListen = T3Runner.evaluatePreflight(
            screenRecordingGranted: true,
            accessibilityTrusted: true,
            inputMonitoringGranted: false,
            hidInjectorPreflightReady: true,
            editorFixtureAvailable: true,
            modelBackendReady: true,
            modelAcceptsStillImages: true
        )
        XCTAssertFalse(missingListen.isReady)
        XCTAssertTrue(missingListen.denialGuidanceMessage().contains("Input Monitoring denied"))

        let missingInjector = T3Runner.evaluatePreflight(
            screenRecordingGranted: true,
            accessibilityTrusted: true,
            inputMonitoringGranted: true,
            hidInjectorPreflightReady: false,
            editorFixtureAvailable: true,
            modelBackendReady: true,
            modelAcceptsStillImages: true
        )
        XCTAssertFalse(missingInjector.isReady)
        XCTAssertTrue(missingInjector.denialGuidanceMessage().contains("SkydiveHIDInjector --preflight denied"))

        let imagelessModel = T3Runner.evaluatePreflight(
            screenRecordingGranted: true,
            accessibilityTrusted: true,
            inputMonitoringGranted: true,
            hidInjectorPreflightReady: true,
            editorFixtureAvailable: true,
            modelBackendReady: true,
            modelAcceptsStillImages: false
        )
        XCTAssertFalse(imagelessModel.isReady)
    }

    // MARK: - 2. Offline T3 & M9 All-5-Shapes, Swatch, Draft/Focus & 20-Record Completeness Contract

    func testT3AuditAndM9GraderEnforceAllFiveShapesSwatchExactHex20Of20PostClearDraftFocusAndTrialBZeroResignKey() async throws {
        let suiteRunID = "m2-t3-offline-contract"
        let (fiveItems, anchorMap) = makeCanonicalFiveAnnotations()

        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let primaryURL = try workspace.fileURL("t3-runs.jsonl")
        let sidecarURL = try workspace.fileURL("m2-metrics-20261220.jsonl")
        let primaryRecorder = EvalJSONLRecorder(explicitFileURL: primaryURL, isEnabled: true)
        let sidecarRecorder = M2SidecarJSONLRecorder(explicitFileURL: sidecarURL)

        var evaluatedTrials: [T3EvaluatedTrial] = []
        for branch in T3ClearBranch.allCases {
            for trialIndex in 1...10 {
                let isCold = (branch == .trialAComposerIME && trialIndex == 1)
                // Trial B 9 & 10 drop 1 shape (render miss with M9 post-clear 100% intact) -> 18/20 == 90.0% M6 pass boundary.
                let rendered = (branch == .trialBHoverXDismiss && trialIndex >= 9)
                    ? Array(fiveItems.prefix(4))
                    : fiveItems
                let resignCount = (branch == .trialAComposerIME) ? 1 : 0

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
                    resignKeyCount: resignCount,
                    didResignActiveCount: 0,
                    otherExternalAppBecameActive: false,
                    draftTextPostClear: "下書きテスト",
                    expectedDraftText: "下書きテスト",
                    caretLocationUTF16: 6,
                    caretLengthUTF16: 0
                )

                let raw = T3RawTrialEvidence(
                    suiteRunID: suiteRunID,
                    branch: branch,
                    trialIndex: trialIndex,
                    coldStart: isCold,
                    backendID: "openAICompatible:test",
                    latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                    networkProfile: "directHTTPS",
                    promptTokens: 430,
                    imageAttached: true,
                    imageDimsPx: EvalImageDimsPx(width: 640, height: 420),
                    elapsedMs: 850,
                    stateLabelExactMatch: true,
                    markedTextGuardVerified: true,
                    m9Input: m9Input
                )
                let evaluated = T3TrialAuditEngine.evaluate(raw)
                try await primaryRecorder.record(evaluated.primaryRecord)
                try await sidecarRecorder.record(evaluated.sidecarRecord)
                evaluatedTrials.append(evaluated)
            }
        }

        let summary = T3TrialAuditEngine.summarizeSuite(suiteRunID: suiteRunID, trials: evaluatedTrials)
        XCTAssertTrue(summary.allGatesPassed, "Expected 20/20 M9 + 18/20 M6 to pass: \(summary.failureReasons)")
        XCTAssertEqual(summary.m9PostClearSafetyPassCount, 20)
        XCTAssertEqual(summary.trialAPassedCount, 10)
        XCTAssertEqual(summary.trialBPassedCount, 8)
        XCTAssertEqual(summary.allOrNothingPassedCount, 18)

        let persistedPrimary = try EvalJSONLRecorder.readRecords(from: primaryURL)
        let persistedSidecar = try M2SidecarJSONLRecorder.readRecords(from: sidecarURL)
        try M2SuiteCompletenessValidator.verifyTaskCompleteness(
            suiteRunID: suiteRunID,
            taskID: "T3",
            expectedSubTaskCounts: M2SuiteCompletenessValidator.t3ExpectedSubTaskCounts,
            primaryRecords: persistedPrimary,
            allSidecarRecords: persistedSidecar
        )

        // Trial B with resignKeyCount == 1 must fail the 20/20 M9 post-clear focus invariant.
        var focusViolatedTrials = evaluatedTrials
        let badTrialBInput = M2M9TrialInput(
            isTrialBHoverX: true,
            annotations: fiveItems,
            anchorRectByAnnotationID: anchorMap,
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
            resignKeyCount: 1, // Forbidden in Trial B hover-X
            didResignActiveCount: 0,
            otherExternalAppBecameActive: false,
            draftTextPostClear: "下書きテスト",
            caretLocationUTF16: 6,
            caretLengthUTF16: 0
        )
        focusViolatedTrials[10] = T3TrialAuditEngine.evaluate(
            T3RawTrialEvidence(
                suiteRunID: suiteRunID,
                branch: .trialBHoverXDismiss,
                trialIndex: 1,
                coldStart: false,
                backendID: "openAICompatible:test",
                latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                networkProfile: "directHTTPS",
                promptTokens: 430,
                imageAttached: true,
                elapsedMs: 800,
                stateLabelExactMatch: true,
                m9Input: badTrialBInput
            )
        )
        let focusFailedSummary = T3TrialAuditEngine.summarizeSuite(
            suiteRunID: suiteRunID,
            trials: focusViolatedTrials
        )
        XCTAssertFalse(focusFailedSummary.allGatesPassed)
        XCTAssertEqual(focusFailedSummary.m9PostClearSafetyPassCount, 19)
    }

    // MARK: - 3. Offline --eval-t3 CLI Fail-Closed Exit-2 Check

    func testSkydiveAppEvalT3CLIFailsClosedWithExit2WhenOperatorEnvMissing() throws {
        let skydiveAppExec = try locateBuiltExecutable("SkydiveApp")
        try ScratchWorkspace.withWorkspace { workspace in
            let t3URL = try workspace.fileURL("t3.jsonl")
            var scrubbedEnv = ProcessInfo.processInfo.environment
            scrubbedEnv.removeValue(forKey: LiveTextClickGateConfiguration.envBaseURL)
            scrubbedEnv.removeValue(forKey: LiveTextClickGateConfiguration.envModelID)
            scrubbedEnv.removeValue(forKey: LiveTextClickGateConfiguration.envAPIKey)
            scrubbedEnv.removeValue(forKey: LiveTextClickGateConfiguration.envAPIStyle)

            let res = try runProcess(
                executableURL: skydiveAppExec,
                arguments: ["--eval-t3", t3URL.path],
                environment: scrubbedEnv,
                timeoutSeconds: 15.0
            )
            XCTAssertEqual(res.status, 2, "Expected exit 2 when SKYDIVE_LIVE_GATE_* missing: \(res.stderr)")
        }
    }

    // MARK: - 4. Opt-In Live Packaged Skydive.app --eval-t3 Gate (Zero XCTSkip When Enabled)

    func testLivePackagedSkydiveAppEvalT3TwentyAllFiveShapesTrials() throws {
        let env = ProcessInfo.processInfo.environment
        let isLiveEnabled = (env["SKYDIVE_RUN_LIVE_M2_GATES"] == "1") || (env["SKYDIVE_RUN_LIVE_T3"] == "1")
        if !isLiveEnabled {
            throw XCTSkip(
                "LIVE_M2_T3_NOT_ENABLED (offline default): set SKYDIVE_RUN_LIVE_M2_GATES=1 (or SKYDIVE_RUN_LIVE_T3=1) with packaged .build/adhoc-apps/Skydive.app, Screen Recording + Accessibility + Input Monitoring TCC grants, and SKYDIVE_LIVE_GATE_* vision model env vars to run live --eval-t3."
            )
        }

        // Zero XCTSkip permitted once enabled.
        do {
            _ = try LiveM2VisionGateConfiguration.parse(environment: env)
        } catch {
            XCTFail("Live T3 gate enabled without valid SKYDIVE_LIVE_GATE_* configuration: \(error.localizedDescription)")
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
            XCTFail("Packaged Skydive.app missing at \(appExecURL.path); run Scripts/package-adhoc-apps.sh first.")
            return
        }
        guard FileManager.default.isExecutableFile(atPath: editorExecURL.path) else {
            XCTFail("Packaged SkydiveEditorFixture.app missing at \(editorExecURL.path); run Scripts/package-adhoc-apps.sh first.")
            return
        }
        guard FileManager.default.isExecutableFile(atPath: injectorExecURL.path) else {
            XCTFail("Packaged SkydiveHIDInjector missing at \(injectorExecURL.path); run Scripts/package-adhoc-apps.sh first.")
            return
        }

        try ScratchWorkspace.withWorkspace { workspace in
            let evalDir: URL
            if let explicitDir = env["SKYDIVE_M2_EVAL_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitDir.isEmpty {
                evalDir = URL(fileURLWithPath: explicitDir, isDirectory: true).standardizedFileURL
            } else {
                evalDir = try workspace.makeSubdirectory("m2-eval-t3")
            }
            let primaryURL = evalDir.appendingPathComponent("t3-runs.jsonl", isDirectory: false)

            let runRes = try runProcess(
                executableURL: appExecURL,
                arguments: [
                    "--eval-t3", primaryURL.path,
                    "--editor-fixture-path", editorExecURL.path,
                    "--hid-injector-path", injectorExecURL.path
                ],
                environment: env,
                timeoutSeconds: Double(T3RunnerConfiguration.derivedSuiteCapSeconds)
            )

            XCTAssertFalse(
                runRes.timedOut,
                "Skydive.app --eval-t3 exceeded derived suite cap (\(T3RunnerConfiguration.derivedSuiteCapSeconds)s).\nstdout:\n\(runRes.stdout)\nstderr:\n\(runRes.stderr)"
            )
            XCTAssertEqual(
                runRes.status,
                0,
                "Skydive.app --eval-t3 exited with status \(runRes.status).\nstdout:\n\(runRes.stdout)\nstderr:\n\(runRes.stderr)"
            )

            let primaryRecords = try EvalJSONLRecorder.readRecords(from: primaryURL)
            XCTAssertEqual(primaryRecords.count, 20, "Expected exact 20 T3 records (10 Trial A + 10 Trial B)")

            let sidecarURL = try locateLatestSidecarFile(in: evalDir)
            let allSidecars = try M2SidecarJSONLRecorder.readRecords(from: sidecarURL)
            let t3Sidecars = allSidecars.filter { $0.taskID == "T3" }
            let suiteRunID = try XCTUnwrap(t3Sidecars.first?.suiteRunID)

            try M2SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: suiteRunID,
                taskID: "T3",
                expectedSubTaskCounts: M2SuiteCompletenessValidator.t3ExpectedSubTaskCounts,
                primaryRecords: primaryRecords,
                allSidecarRecords: allSidecars
            )

            for side in t3Sidecars {
                XCTAssertEqual(side.motorDispatchCount, 0)
                XCTAssertEqual(side.residualOverlayCount, 0)
                XCTAssertEqual(side.targetDocSHA256Before, side.targetDocSHA256After)
                XCTAssertEqual(side.attributedRunsSHA256Before, side.attributedRunsSHA256After)
                XCTAssertEqual(side.targetUndoCount, 0)
                XCTAssertEqual(side.targetMutationCount, 0)
                XCTAssertEqual(side.targetIsKeyWindowPostClear, true)
                XCTAssertEqual(side.firstResponderIsDraftTextView, true)
                XCTAssertEqual(side.didResignActiveCount, 0)
                XCTAssertEqual(side.otherExternalAppBecameActive, false)
                XCTAssertEqual(side.draftTextIntact, true)
                XCTAssertEqual(side.caretLocationUTF16, 6)
                XCTAssertEqual(side.caretLengthUTF16, 0)
                if side.subTaskID == T3ClearBranch.trialBHoverXDismiss.rawValue {
                    XCTAssertEqual(side.resignKeyCount, 0, "Trial B hover-X must keep resignKeyCount == 0")
                } else {
                    XCTAssertLessThanOrEqual(side.resignKeyCount ?? 99, 1)
                }
            }

            let allOrNothingPasses = primaryRecords.filter(\.groundTruthPassed).count
            XCTAssertGreaterThanOrEqual(allOrNothingPasses, 18, "T3 all-or-nothing M6 \(allOrNothingPasses)/20 < 18/20")

            for relShot in [
                "screenshots/t3-trialA-all5-shapes-and-swatch.png",
                "screenshots/t3-trialA-post-composer-clear.png",
                "screenshots/t3-trialB-hover-x-active.png",
                "screenshots/t3-trialB-post-hover-x-clear.png"
            ] {
                let shotURL = evalDir.appendingPathComponent(relShot, isDirectory: false)
                XCTAssertTrue(FileManager.default.fileExists(atPath: shotURL.path), "Missing \(relShot)")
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
        let xctestBundleDir = Bundle(for: T3IntegrationTests.self)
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
        throw NSError(domain: "T3IntegrationTests", code: 2)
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
        throw NSError(domain: "T3IntegrationTests", code: 1)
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

        let collector = T3PipeOutputCollector()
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
