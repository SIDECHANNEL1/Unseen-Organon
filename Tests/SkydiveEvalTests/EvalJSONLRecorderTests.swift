import Darwin
import Foundation
import SkydiveCore
import SkydiveEval
import XCTest

final class EvalJSONLRecorderTests: XCTestCase {
    private static let expected23Keys: Set<String> = [
        "runID",
        "taskID",
        "trialIndex",
        "backendID",
        "latencyClass",
        "coldStart",
        "networkProfile",
        "audioProfile",
        "actionSpeedProfile",
        "contextSize",
        "promptTokens",
        "customRuleCount",
        "imageAttached",
        "imageDimsPx",
        "stageTimestampsNs",
        "triggerStepIndex",
        "triggerBranch",
        "postTriggerMotorEvents",
        "lateStreamDeltasExecuted",
        "interventionCount",
        "timeToFailureMs",
        "stateLabelExactMatch",
        "groundTruthPassed"
    ]

    // MARK: - EvalJSONLRecorder Tests

    func testDisabledRecorderIsNoOpUntilEnabled() async throws {
        try await ScratchWorkspace.withWorkspace { workspace in
            let fixedDate = Date(timeIntervalSince1970: 1_797_735_600) // 2026-12-20 UTC
            let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
            let recorder = EvalJSONLRecorder(
                directoryURL: workspace.rootURL,
                isEnabled: false,
                timeZone: utc,
                dateProvider: { fixedDate }
            )

            let initiallyEnabled = await recorder.isEnabled()
            XCTAssertFalse(initiallyEnabled)

            try await recorder.record(makeSampleRecord(trialIndex: 0, populateOptionals: false))
            let logURL = await recorder.activeFileURL()
            XCTAssertEqual(logURL.lastPathComponent, "runs-20261220.jsonl")
            XCTAssertFalse(FileManager.default.fileExists(atPath: logURL.path))

            await recorder.setEnabled(true)
            let nowEnabled = await recorder.isEnabled()
            XCTAssertTrue(nowEnabled)

            try await recorder.record(makeSampleRecord(trialIndex: 1, populateOptionals: true))
            XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path))

            let loaded = try await recorder.readCurrentRecords()
            XCTAssertEqual(loaded.count, 1)
            XCTAssertEqual(loaded.first?.trialIndex, 1)
        }
    }

    func test23KeyExplicitNullAndPopulatedJSONLRoundTrip() async throws {
        try await ScratchWorkspace.withWorkspace { workspace in
            let fixedDate = Date(timeIntervalSince1970: 1_797_735_600) // 2026-12-20 UTC
            let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
            let recorder = EvalJSONLRecorder(
                directoryURL: workspace.rootURL,
                isEnabled: true,
                timeZone: utc,
                dateProvider: { fixedDate }
            )

            let nilRecord = makeSampleRecord(trialIndex: 0, populateOptionals: false)
            let fullRecord = makeSampleRecord(trialIndex: 1, populateOptionals: true)

            try await recorder.record(nilRecord)
            try await recorder.record(fullRecord)

            let fileURL = await recorder.activeFileURL()
            XCTAssertEqual(fileURL.lastPathComponent, "runs-20261220.jsonl")

            var st = Darwin.stat()
            XCTAssertEqual(Darwin.lstat(fileURL.path, &st), 0)
            XCTAssertEqual(st.st_mode & 0o777, 0o600, "Eval JSONL file must be created with 0600 permissions")

            let rawText = try String(contentsOf: fileURL, encoding: .utf8)
            XCTAssertTrue(rawText.hasSuffix("\n"))
            XCTAssertFalse(ScratchWorkspace.containsHostHomePath(rawText))

            let lines = rawText.split(separator: "\n", omittingEmptySubsequences: false)
            XCTAssertEqual(lines.count, 3, "Expected 2 JSONL lines plus trailing empty slice after final newline")
            XCTAssertTrue(lines[2].isEmpty)

            // Line 1: all 4 nullable fields must be present with explicit JSON null.
            let line1String = String(lines[0])
            XCTAssertTrue(line1String.contains("\"contextSize\":null"))
            XCTAssertTrue(line1String.contains("\"imageDimsPx\":null"))
            XCTAssertTrue(line1String.contains("\"triggerBranch\":null"))
            XCTAssertTrue(line1String.contains("\"timeToFailureMs\":null"))

            let line1Object = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(line1String.utf8)) as? [String: Any]
            )
            XCTAssertEqual(line1Object.count, 23)
            XCTAssertEqual(Set(line1Object.keys), Self.expected23Keys)
            XCTAssertTrue(line1Object["contextSize"] is NSNull)
            XCTAssertTrue(line1Object["imageDimsPx"] is NSNull)
            XCTAssertTrue(line1Object["triggerBranch"] is NSNull)
            XCTAssertTrue(line1Object["timeToFailureMs"] is NSNull)

            // Line 2: all 23 fields populated.
            let line2Object = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any]
            )
            XCTAssertEqual(line2Object.count, 23)
            XCTAssertEqual(Set(line2Object.keys), Self.expected23Keys)
            XCTAssertEqual(line2Object["contextSize"] as? Int, 4096)
            XCTAssertEqual(line2Object["triggerBranch"] as? String, "own_surface_hud_stop")
            XCTAssertEqual(line2Object["timeToFailureMs"] as? Int, 315)

            let roundTripped = try EvalJSONLRecorder.readRecords(from: fileURL)
            XCTAssertEqual(roundTripped, [nilRecord, fullRecord])
        }
    }

    func testConcurrentAppendsProduceNonInterleaved23KeyRecords() async throws {
        try await ScratchWorkspace.withWorkspace { workspace in
            let fixedDate = Date(timeIntervalSince1970: 1_797_735_600)
            let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))

            // Use two distinct recorder actors targeting the same dated JSONL file to exercise
            // both actor serialization and POSIX O_APPEND + flock(LOCK_EX).
            let recorderA = EvalJSONLRecorder(
                directoryURL: workspace.rootURL,
                isEnabled: true,
                timeZone: utc,
                dateProvider: { fixedDate }
            )
            let recorderB = EvalJSONLRecorder(
                directoryURL: workspace.rootURL,
                isEnabled: true,
                timeZone: utc,
                dateProvider: { fixedDate }
            )

            let totalTrials = 60
            try await withThrowingTaskGroup(of: Void.self) { group in
                for index in 0..<totalTrials {
                    let record = makeSampleRecord(
                        trialIndex: index,
                        populateOptionals: index.isMultiple(of: 2)
                    )
                    let targetRecorder = index.isMultiple(of: 2) ? recorderA : recorderB
                    group.addTask {
                        try await targetRecorder.record(record)
                    }
                }
                try await group.waitForAll()
            }

            let fileURL = await recorderA.activeFileURL()
            let rawContent = try String(contentsOf: fileURL, encoding: .utf8)
            let nonEmptyLines = rawContent.split(separator: "\n", omittingEmptySubsequences: true)
            XCTAssertEqual(nonEmptyLines.count, totalTrials)

            for rawLine in nonEmptyLines {
                let obj = try XCTUnwrap(
                    try JSONSerialization.jsonObject(with: Data(rawLine.utf8)) as? [String: Any]
                )
                XCTAssertEqual(obj.count, 23)
                XCTAssertEqual(Set(obj.keys), Self.expected23Keys)
            }

            let decoded = try EvalJSONLRecorder.readRecords(from: fileURL)
            XCTAssertEqual(decoded.count, totalTrials)
            XCTAssertEqual(Set(decoded.map(\.trialIndex)), Set(0..<totalTrials))
        }
    }

    func testRecorderSurfacesErrorsCleanlyOnInvalidParentOrSymlinkTarget() async throws {
        try await ScratchWorkspace.withWorkspace { workspace in
            // Case 1: directoryURL points to an existing regular file instead of a directory.
            let regularFileURL = try workspace.fileURL("not-a-directory.txt")
            try Data("blocking file".utf8).write(to: regularFileURL)

            let invalidDirRecorder = EvalJSONLRecorder(
                directoryURL: regularFileURL,
                isEnabled: true
            )
            do {
                try await invalidDirRecorder.record(makeSampleRecord(trialIndex: 0, populateOptionals: false))
                XCTFail("Expected invalidTargetDirectory error when parent path is a regular file")
            } catch let error as EvalJSONLRecorderError {
                if case .invalidTargetDirectory = error {
                    XCTAssertFalse(ScratchWorkspace.containsHostHomePath(error.localizedDescription))
                } else {
                    XCTFail("Unexpected EvalJSONLRecorderError variant: \(error)")
                }
            }

            // Case 2: explicitFileURL points to a symlink -> O_NOFOLLOW must reject opening it.
            let realTargetURL = try workspace.fileURL("real.jsonl")
            try Data().write(to: realTargetURL)
            let symlinkURL = try workspace.fileURL("symlink.jsonl")
            XCTAssertEqual(Darwin.symlink(realTargetURL.path, symlinkURL.path), 0)

            let symlinkRecorder = EvalJSONLRecorder(explicitFileURL: symlinkURL, isEnabled: true)
            do {
                try await symlinkRecorder.record(makeSampleRecord(trialIndex: 1, populateOptionals: false))
                XCTFail("Expected openFailed error when JSONL target is a symbolic link")
            } catch let error as EvalJSONLRecorderError {
                if case .openFailed(_, let errnoCode, _) = error {
                    XCTAssertEqual(errnoCode, ELOOP)
                    XCTAssertFalse(ScratchWorkspace.containsHostHomePath(error.localizedDescription))
                } else {
                    XCTFail("Unexpected EvalJSONLRecorderError variant: \(error)")
                }
            }

            // Case 3: malformed JSONL line reports 1-based line number.
            let malformedURL = try workspace.fileURL("malformed.jsonl")
            try Data("{\"notValidEvalRunRecord\":true}\n".utf8).write(to: malformedURL)
            XCTAssertThrowsError(try EvalJSONLRecorder.readRecords(from: malformedURL)) { error in
                guard case EvalJSONLRecorderError.malformedJSONLLine(let lineNumber, _) = error else {
                    XCTFail("Expected malformedJSONLLine error, got \(error)")
                    return
                }
                XCTAssertEqual(lineNumber, 1)
            }
        }
    }

    // MARK: - ScratchWorkspace & SignpostInstrumentation Tests

    func testScratchWorkspace0700PermissionsSymlinkSafeCleanupAndHomeRedaction() throws {
        let externalContainer = try ScratchWorkspace()
        defer {
            try? externalContainer.cleanup()
        }

        let sentinelFile = try externalContainer.fileURL("sentinel.txt")
        try Data("must-survive".utf8).write(to: sentinelFile)

        var capturedRootPath = ""
        try ScratchWorkspace.withWorkspace { workspace in
            capturedRootPath = workspace.rootURL.path
            XCTAssertTrue(workspace.directoryName.hasPrefix("skydive-eval-"))

            var st = Darwin.stat()
            XCTAssertEqual(Darwin.lstat(capturedRootPath, &st), 0)
            XCTAssertEqual(st.st_mode & S_IFMT, S_IFDIR)
            XCTAssertEqual(st.st_mode & 0o777, 0o700)

            // Reject path traversal and absolute paths.
            XCTAssertThrowsError(try workspace.fileURL("../escape.txt"))
            XCTAssertThrowsError(try workspace.fileURL("/etc/hosts"))
            XCTAssertThrowsError(try workspace.makeSubdirectory("../../outside"))

            // Subdirectories inside scratch must also be 0700.
            let nestedDir = try workspace.makeSubdirectory("nested/trial")
            var nestedSt = Darwin.stat()
            XCTAssertEqual(Darwin.lstat(nestedDir.path, &nestedSt), 0)
            XCTAssertEqual(nestedSt.st_mode & 0o777, 0o700)

            // Plant a symlink pointing outside the workspace; cleanup must unlink the symlink without touching target.
            let plantedSymlink = try workspace.fileURL("external-link")
            XCTAssertEqual(Darwin.symlink(externalContainer.rootURL.path, plantedSymlink.path), 0)

            // Verify artifact path formatting never exposes host home or raw system paths.
            let eventsURL = try workspace.fileURL("grid-events.jsonl")
            XCTAssertEqual(workspace.artifactPath(for: eventsURL), "<scratch>/grid-events.jsonl")
            XCTAssertEqual(workspace.artifactPath(for: workspace.rootURL), "<scratch>")
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: capturedRootPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinelFile.path))
        XCTAssertEqual(try String(contentsOf: sentinelFile, encoding: .utf8), "must-survive")

        let leakSample = "Loaded from \(NSHomeDirectory())/Documents and /Users/exampleuser/secret.txt"
        XCTAssertTrue(ScratchWorkspace.containsHostHomePath(leakSample))
        let sanitized = ScratchWorkspace.sanitizeArtifactString(leakSample)
        XCTAssertFalse(ScratchWorkspace.containsHostHomePath(sanitized))
        XCTAssertTrue(sanitized.contains("<redacted-home>/Documents"))
        XCTAssertTrue(sanitized.contains("<redacted-home>/secret.txt"))
    }

    func testSignpostInstrumentationEnabledAndDisabledSemantics() {
        let active = SignpostInstrumentation(isEnabled: true, emitOSSignposts: true)
        let s2Value = active.measure(.s2) { () -> Int in
            var acc = 0
            for i in 0..<1_000 { acc &+= i }
            return acc
        }
        XCTAssertGreaterThan(s2Value, 0)

        let token = active.beginStage(.s5)
        XCTAssertTrue(token.isActive)
        let firstEndNs = active.endStage(token)
        let duplicateEndNs = active.endStage(token)
        XCTAssertEqual(duplicateEndNs, 0, "Ending an already-closed interval token must be a safe no-op")

        let t0 = MonotonicTime.nowTicks()
        let t1 = t0 &+ MonotonicTime.nanosecondsToTicks(4_500_000)
        active.recordInterruption(triggerAtTicks: t0, cutoffAtTicks: t1)

        let snap = active.snapshot()
        XCTAssertNotNil(snap.s2Ns)
        XCTAssertEqual(snap.s5Ns, firstEndNs)
        XCTAssertNil(snap.s1Ns)
        let cutoffNs = snap.m5aCutoffLatencyNs ?? 0
        XCTAssertGreaterThanOrEqual(cutoffNs, 4_400_000)
        XCTAssertLessThanOrEqual(cutoffNs, 4_600_000)

        active.reset()
        XCTAssertEqual(active.snapshot(), .empty)

        // Disabled instrumentation must be a pure no-op.
        let disabled = SignpostInstrumentation.disabled
        XCTAssertFalse(disabled.isEnabled)
        let inactiveToken = disabled.beginStage(.s6)
        XCTAssertFalse(inactiveToken.isActive)
        XCTAssertEqual(disabled.endStage(inactiveToken), 0)
        let passthrough = disabled.measure(.s4) { "ok" }
        XCTAssertEqual(passthrough, "ok")
        disabled.recordStageDurationNs(.s1, nanoseconds: 123_456)
        disabled.recordInterruptionNs(triggerAtNs: 100, cutoffAtNs: 200)
        XCTAssertEqual(disabled.snapshot(), .empty)
    }

    // MARK: - Fixture Helpers

    private func makeSampleRecord(trialIndex: Int, populateOptionals: Bool) -> EvalRunRecord {
        let stages = populateOptionals
            ? StageTimestampsNs(
                s1Ns: nil,
                s2Ns: 38_000_000,
                s3Ns: nil,
                s4Ns: 12_000_000,
                s5Ns: 510_000_000,
                s6Ns: 130_000_000,
                s7Ns: 70_000_000,
                triggerAtNs: 1_200_000_000,
                cutoffAtNs: 1_205_000_000,
                m5aCutoffLatencyNs: 5_000_000
            )
            : .empty

        return EvalRunRecord(
            runID: "run-20261220-ws6-\(trialIndex)",
            taskID: "T4",
            trialIndex: trialIndex,
            backendID: BackendID.appleFoundationModels.identifierString,
            latencyClass: BackendLatencyClass.classBLocalOrFM.rawValue,
            coldStart: trialIndex == 0,
            networkProfile: "offline",
            audioProfile: "textOnly",
            actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
            contextSize: populateOptionals ? 4096 : nil,
            promptTokens: 480,
            customRuleCount: 0,
            imageAttached: populateOptionals,
            imageDimsPx: populateOptionals ? EvalImageDimsPx(width: 640, height: 480) : nil,
            stageTimestampsNs: stages,
            triggerStepIndex: populateOptionals ? 2 : 0,
            triggerBranch: populateOptionals ? AbortTriggerBranch.ownSurfaceHUDStop.rawValue : nil,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: 0,
            interventionCount: populateOptionals ? 1 : 0,
            timeToFailureMs: populateOptionals ? 315 : nil,
            stateLabelExactMatch: true,
            groundTruthPassed: true
        )
    }
}
