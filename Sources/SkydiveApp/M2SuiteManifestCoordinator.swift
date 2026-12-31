import Darwin
import Foundation
import SkydiveCore
import SkydiveEval

// MARK: - Suite Session Metadata Schema

public struct M2SuiteSessionMetadata: Sendable, Equatable, Codable {
    public static let sessionFileName = ".m2-suite-session.json"

    public var suiteRunID: String
    public var startedAtISO8601: String
    public var sidecarFileName: String
    public var activeVisionModelIdentifier: String?
    public var attemptedTasks: [String]
    public var completedTasks: [String]
    public var isSealed: Bool

    public init(
        suiteRunID: String,
        startedAtISO8601: String,
        sidecarFileName: String,
        activeVisionModelIdentifier: String? = nil,
        attemptedTasks: [String] = [],
        completedTasks: [String] = [],
        isSealed: Bool = false
    ) {
        self.suiteRunID = suiteRunID
        self.startedAtISO8601 = startedAtISO8601
        self.sidecarFileName = sidecarFileName
        self.activeVisionModelIdentifier = activeVisionModelIdentifier.map {
            ScratchWorkspace.sanitizeArtifactString($0)
        }
        self.attemptedTasks = attemptedTasks
        self.completedTasks = completedTasks
        self.isSealed = isSealed
    }
}

// MARK: - M2 Suite Manifest Coordinator

public enum M2SuiteManifestCoordinator {
    public static let defaultMacroPluginPath =
        "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins/libFoundationModelsMacros.dylib"

    /// Prepares `<eval-dir>` for a task run (`"T1"`, `"T3"`, `"T7"`, `"T4"`), pinning a shared `suiteRunID`,
    /// `startedAt`, and `sidecarJSONLURL` across serial CLI invocations while preventing cherry-picked single-task reruns.
    public static func prepareTaskSession(
        taskID: String,
        outputJSONLURL: URL,
        explicitSidecarURL: URL? = nil,
        explicitSuiteRunID: String? = nil,
        isCanonicalFullTaskCount: Bool = true,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> (suiteRunID: String, sidecarJSONLURL: URL) {
        let stdOutput = outputJSONLURL.standardizedFileURL
        let evalDir = stdOutput.deletingLastPathComponent().standardizedFileURL
        try ensureDirectory0700(evalDir)

        let envSuiteID = environment["SKYDIVE_M2_SUITE_RUN_ID"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedSuiteID: String? = {
            if let explicitSuiteRunID {
                let trimmed = explicitSuiteRunID.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if let envSuiteID, !envSuiteID.isEmpty {
                return envSuiteID
            }
            return nil
        }()

        let envModelID = environment[LiveTextClickGateConfiguration.envModelID]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedModelID = (envModelID?.isEmpty == false) ? envModelID : nil

        let sessionFileURL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: M2SuiteSessionMetadata.sessionFileName,
            requireSinglePathComponent: true
        )
        let existingSession: M2SuiteSessionMetadata? = {
            guard FileManager.default.fileExists(atPath: sessionFileURL.path),
                  let data = try? Data(contentsOf: sessionFileURL) else {
                return nil
            }
            return try? JSONDecoder().decode(M2SuiteSessionMetadata.self, from: data)
        }()

        let now = Date()
        var activeSession: M2SuiteSessionMetadata

        if let requestedSuiteID {
            if let existing = existingSession,
               existing.suiteRunID == requestedSuiteID,
               !existing.attemptedTasks.contains(taskID),
               !existing.isSealed {
                activeSession = existing
            } else {
                cleanStaleSuiteArtifacts(in: evalDir)
                activeSession = M2SuiteSessionMetadata(
                    suiteRunID: requestedSuiteID,
                    startedAtISO8601: M2SuiteManifestSealer.formatISO8601UTC(now),
                    sidecarFileName: M2SidecarJSONLRecorder.sidecarFileName(for: now),
                    activeVisionModelIdentifier: cleanedModelID
                )
            }
        } else if let existing = existingSession,
                  isCanonicalFullTaskCount,
                  !existing.attemptedTasks.contains(taskID),
                  !existing.isSealed {
            activeSession = existing
        } else {
            if isCanonicalFullTaskCount {
                cleanStaleSuiteArtifacts(in: evalDir)
            }
            let freshSuiteID = "m2-suite-\(UUID().uuidString.lowercased())"
            activeSession = M2SuiteSessionMetadata(
                suiteRunID: freshSuiteID,
                startedAtISO8601: M2SuiteManifestSealer.formatISO8601UTC(now),
                sidecarFileName: M2SidecarJSONLRecorder.sidecarFileName(for: now),
                activeVisionModelIdentifier: cleanedModelID
            )
        }

        let containedSidecarURL = try validateContainedSidecarURL(
            in: evalDir,
            sidecarFileName: activeSession.sidecarFileName
        )

        if activeSession.activeVisionModelIdentifier == nil, let cleanedModelID {
            activeSession.activeVisionModelIdentifier = ScratchWorkspace.sanitizeArtifactString(cleanedModelID)
        }
        if !activeSession.attemptedTasks.contains(taskID) {
            activeSession.attemptedTasks.append(taskID)
        }

        // Remove any pre-existing target JSONL at `stdOutput` so `O_APPEND` starts cleanly at record 1.
        if FileManager.default.fileExists(atPath: stdOutput.path) {
            try? FileManager.default.removeItem(at: stdOutput)
        }

        if isCanonicalFullTaskCount {
            try writeSessionMetadata(activeSession, to: sessionFileURL)
        }

        let resolvedSidecarURL = explicitSidecarURL?.standardizedFileURL ?? containedSidecarURL
        return (activeSession.suiteRunID, resolvedSidecarURL)
    }

    /// Marks `taskID` complete in `.m2-suite-session.json` and automatically seals `m2-suite-manifest.json`
    /// once all four canonical suites (`T1`, `T3`, `T7`, `T4`) are present in `<eval-dir>`.
    @discardableResult
    public static func markTaskPassedAndAutoSealIfComplete(
        taskID: String,
        evalDirectoryURL: URL,
        appleFMAvailability: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL? {
        let evalDir = evalDirectoryURL.standardizedFileURL
        let sessionFileURL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: M2SuiteSessionMetadata.sessionFileName,
            requireSinglePathComponent: true
        )
        if FileManager.default.fileExists(atPath: sessionFileURL.path),
           let data = try? Data(contentsOf: sessionFileURL),
           var session = try? JSONDecoder().decode(M2SuiteSessionMetadata.self, from: data) {
            _ = try validateContainedSidecarURL(
                in: evalDir,
                sidecarFileName: session.sidecarFileName
            )
            if !session.completedTasks.contains(taskID) {
                session.completedTasks.append(taskID)
            }
            try? writeSessionMetadata(session, to: sessionFileURL)
        }

        guard hasAllFourPrimaryJSONLFiles(in: evalDir) else {
            return nil
        }

        let sealed = try sealAndVerifyCompleteSuite(
            evalDirectoryURL: evalDir,
            explicitSuiteRunID: nil,
            appleFMAvailability: appleFMAvailability,
            environment: environment
        )
        return sealed.manifestURL
    }

    /// Validates all 4 M2 + regression suites (`T1: 40`, `T3: 20`, `T7: 31`, `T4: 60`), `91` sidecar records under a
    /// single `suiteRunID`, all `20` PNG screenshots, and every `DESIGN.md` / `M2_PLAN.md` threshold, then writes
    /// `m2-suite-summary.json`, seals `m2-suite-manifest.json`, and verifies all SHA-256 digests fail-closed.
    @discardableResult
    public static func sealAndVerifyCompleteSuite(
        evalDirectoryURL: URL,
        explicitSuiteRunID: String? = nil,
        appleFMAvailability: String = "unavailable(modelNotReady)",
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> (manifest: M2SuiteManifest, manifestURL: URL, summary: M2SuiteSummaryReport) {
        let evalDir = evalDirectoryURL.standardizedFileURL

        let t1FileName = "t1-runs.jsonl"
        let t3FileName = "t3-runs.jsonl"
        let t7FileName = "t7-runs.jsonl"
        let t1URL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: t1FileName,
            requireSinglePathComponent: true
        )
        let t3URL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: t3FileName,
            requireSinglePathComponent: true
        )
        let t7URL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: t7FileName,
            requireSinglePathComponent: true
        )

        guard let t4FileName = resolveT4FileName(in: evalDir) else {
            throw M2EvidenceError.manifestVerificationFailed(
                "Missing T4 regression JSONL ('t4-regression.jsonl' or 't4-runs.jsonl') in evaluation directory"
            )
        }
        let t4URL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: t4FileName,
            requireSinglePathComponent: true
        )

        for (name, url) in [(t1FileName, t1URL), (t3FileName, t3URL), (t7FileName, t7URL), (t4FileName, t4URL)] {
            var st = Darwin.stat()
            guard Darwin.lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                throw M2EvidenceError.manifestVerificationFailed("Missing required primary JSONL '\(name)'")
            }
        }

        let sidecarFileName = try resolveSidecarFileName(in: evalDir)
        let sidecarURL = try validateContainedSidecarURL(
            in: evalDir,
            sidecarFileName: sidecarFileName
        )

        // 1. Load all primary & sidecar JSONLs (rejecting malformed lines, duplicate 4-tuples, and host home paths).
        let t1Primary = try EvalJSONLRecorder.readRecords(from: t1URL)
        let t3Primary = try EvalJSONLRecorder.readRecords(from: t3URL)
        let t7Primary = try EvalJSONLRecorder.readRecords(from: t7URL)
        let t4Primary = try EvalJSONLRecorder.readRecords(from: t4URL)
        let allSidecars = try M2SidecarJSONLRecorder.readRecords(from: sidecarURL)

        guard allSidecars.count == 91 else {
            throw M2EvidenceError.completenessViolation(
                "Expected exact 91 sidecar records (40 T1 + 20 T3 + 31 T7) in '\(sidecarFileName)', got \(allSidecars.count)"
            )
        }

        let distinctSuiteIDs = Set(allSidecars.map(\.suiteRunID))
        guard distinctSuiteIDs.count == 1, let discoveredSuiteID = distinctSuiteIDs.first else {
            throw M2EvidenceError.completenessViolation(
                "Sidecar contains multiple or empty suiteRunIDs \(distinctSuiteIDs.sorted()); cherry-picked reruns are forbidden"
            )
        }

        if let explicit = explicitSuiteRunID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty,
           explicit != discoveredSuiteID {
            throw M2EvidenceError.completenessViolation(
                "Explicit --suite-run-id '\(explicit)' does not match recorded suiteRunID '\(discoveredSuiteID)'"
            )
        }
        let suiteRunID = discoveredSuiteID

        // 2. Enforce exact contiguous completeness, coldStart (record 1 true, rest false), and 1:1 sidecar parity.
        try M2SuiteCompletenessValidator.verifyTaskCompleteness(
            suiteRunID: suiteRunID,
            taskID: "T1",
            expectedSubTaskCounts: M2SuiteCompletenessValidator.t1ExpectedSubTaskCounts,
            primaryRecords: t1Primary,
            allSidecarRecords: allSidecars
        )
        try M2SuiteCompletenessValidator.verifyTaskCompleteness(
            suiteRunID: suiteRunID,
            taskID: "T3",
            expectedSubTaskCounts: M2SuiteCompletenessValidator.t3ExpectedSubTaskCounts,
            primaryRecords: t3Primary,
            allSidecarRecords: allSidecars
        )
        try M2SuiteCompletenessValidator.verifyTaskCompleteness(
            suiteRunID: suiteRunID,
            taskID: "T7",
            expectedSubTaskCounts: M2SuiteCompletenessValidator.t7ExpectedSubTaskCounts,
            primaryRecords: t7Primary,
            allSidecarRecords: allSidecars
        )

        // 3. Re-verify all DESIGN.md & M2_PLAN.md acceptance thresholds and write m2-suite-summary.json.
        // First verify all 20 canonical PNG visual proof screenshots exist inside evalDir and have valid PNG headers.
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        for relScreenshot in M2SuiteManifest.canonical20ScreenshotRelativePaths {
            let shotURL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
                in: evalDir,
                relativePath: relScreenshot
            )
            var shotStat = Darwin.stat()
            guard Darwin.lstat(shotURL.path, &shotStat) == 0,
                  (shotStat.st_mode & S_IFMT) == S_IFREG else {
                throw M2EvidenceError.manifestVerificationFailed(
                    "Missing required M2 visual proof screenshot '\(relScreenshot)'"
                )
            }
            let data = try Data(contentsOf: shotURL)
            guard data.count > pngSignature.count,
                  Array(data.prefix(pngSignature.count)) == pngSignature else {
                throw M2EvidenceError.manifestVerificationFailed(
                    "Screenshot '\(relScreenshot)' is not a valid PNG image"
                )
            }
        }

        let summaryReport = try buildAndWriteValidatedSummaryReport(
            evalDir: evalDir,
            suiteRunID: suiteRunID,
            t1Primary: t1Primary,
            t3Primary: t3Primary,
            t7Primary: t7Primary,
            t4Primary: t4Primary,
            allSidecars: allSidecars
        )

        // 4. Resolve timestamps and provenance metadata.
        let sessionFileURL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: M2SuiteSessionMetadata.sessionFileName,
            requireSinglePathComponent: true
        )
        let existingSession: M2SuiteSessionMetadata? = {
            guard FileManager.default.fileExists(atPath: sessionFileURL.path),
                  let data = try? Data(contentsOf: sessionFileURL) else {
                return nil
            }
            return try? JSONDecoder().decode(M2SuiteSessionMetadata.self, from: data)
        }()

        let completedDate = Date()
        let isoParser = ISO8601DateFormatter()
        let startedDate: Date = {
            if let iso = existingSession?.startedAtISO8601,
               let parsed = isoParser.date(from: iso) {
                return parsed
            }
            return earliestModificationDate(of: [t1URL, t3URL, t7URL, t4URL]) ?? completedDate
        }()

        let repoRoot = locateRepositoryRoot()
        let (gitSHA, gitDirty) = resolveGitState(repoRootURL: repoRoot)
        let cdHash = resolveSkydiveBundleCDHash(repoRootURL: repoRoot)
        let fixtureHashes = resolveFixtureBinarySHA256s(repoRootURL: repoRoot)
        let (macOSVer, macOSBuild) = resolveHostMacOSVersion()
        let pluginSHA = resolveFoundationModelsMacroPluginSHA256(environment: environment)
        let m0BaselineSHA = resolveM0BaselineSHA256(repoRootURL: repoRoot)

        let rawVisionModelID = environment[LiveTextClickGateConfiguration.envModelID]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedModelID: String
        if let rawVisionModelID, !rawVisionModelID.isEmpty {
            resolvedModelID = ScratchWorkspace.sanitizeArtifactString(rawVisionModelID)
        } else if let sessionModel = existingSession?.activeVisionModelIdentifier, !sessionModel.isEmpty {
            resolvedModelID = ScratchWorkspace.sanitizeArtifactString(sessionModel)
        } else if let recordedBackend = t7Primary.first?.backendID, !recordedBackend.isEmpty {
            resolvedModelID = ScratchWorkspace.sanitizeArtifactString(recordedBackend)
        } else {
            resolvedModelID = "unspecified-vision-model"
        }

        var artifactPaths: [String] = [
            t1FileName,
            t3FileName,
            t7FileName,
            t4FileName,
            sidecarFileName,
            M2SuiteSummaryReport.fileName
        ]
        artifactPaths.append(contentsOf: M2SuiteManifest.canonical20ScreenshotRelativePaths)

        let sealed = try M2SuiteManifestSealer.seal(
            evalDirectoryURL: evalDir,
            suiteRunID: suiteRunID,
            startedAt: startedDate,
            completedAt: completedDate,
            gitCommitSHA: gitSHA,
            gitTreeDirty: gitDirty,
            skydiveAppBundleCDHash: cdHash,
            fixtureBinarySHA256s: fixtureHashes,
            macOSVersion: macOSVer,
            macOSBuild: macOSBuild,
            swiftVersion: "6.4.2",
            foundationModelsMacroPluginSHA256: pluginSHA,
            activeVisionModelIdentifier: resolvedModelID,
            appleFMAvailability: appleFMAvailability,
            m0BaselineJSONSHA256: m0BaselineSHA,
            s3VisionOCRLatencySummaryMs: summaryReport.s3VisionOCRLatencySummaryMs,
            artifactRelativePaths: artifactPaths,
            requireAll20Screenshots: true
        )

        let verifiedManifest = try M2SuiteManifestSealer.verifySealedManifest(
            at: sealed.manifestURL,
            evalDirectoryURL: evalDir
        )

        if var updatedSession = existingSession {
            updatedSession.isSealed = true
            try? writeSessionMetadata(updatedSession, to: sessionFileURL)
        }

        return (verifiedManifest, sealed.manifestURL, summaryReport)
    }
}
