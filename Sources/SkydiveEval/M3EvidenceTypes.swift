import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import os
import SkydiveCore
import SkydiveProviders
import SkydiveUI
import Speech

@_silgen_name("flock")
private func skydiveM3Flock(_ fd: Int32, _ operation: Int32) -> Int32

// MARK: - Collision-Free 4-Key M3 Sidecar Key & Metric Record (§5.4 #2)

public struct M3SubTaskKey: Sendable, Equatable, Hashable, Codable, Comparable {
    public var suiteRunID: String
    public var taskID: String
    public var subTaskID: String
    public var trialIndex: Int

    public init(
        suiteRunID: String,
        taskID: String,
        subTaskID: String,
        trialIndex: Int
    ) {
        self.suiteRunID = suiteRunID
        self.taskID = taskID
        self.subTaskID = subTaskID
        self.trialIndex = trialIndex
    }

    public var canonicalRunID: String {
        String(format: "%@:%@:trial-%03d", suiteRunID, subTaskID, trialIndex)
    }

    public static func < (lhs: M3SubTaskKey, rhs: M3SubTaskKey) -> Bool {
        if lhs.suiteRunID != rhs.suiteRunID {
            return lhs.suiteRunID < rhs.suiteRunID
        }
        if lhs.taskID != rhs.taskID {
            return lhs.taskID < rhs.taskID
        }
        if lhs.subTaskID != rhs.subTaskID {
            return lhs.subTaskID < rhs.subTaskID
        }
        return lhs.trialIndex < rhs.trialIndex
    }
}

public struct M3SubTaskMetricRecord: Sendable, Equatable, Codable {
    public var suiteRunID: String
    public var taskID: String
    public var subTaskID: String
    public var trialIndex: Int
    public var runID: String
    public var decisionMode: String?
    public var speechLocale: String?
    public var liveMicTapChunksDuringTrial: UInt64?
    public var utteranceDurationMs: Double?
    public var clause1EndOffsetMs: Int?
    public var s1FirstVolatileMs: Double?
    public var postAudioFlushMs: Double?
    public var m1SpeechToGuideMs: Double?
    public var m2aSpeechToPreviewMs: Double?
    public var m2bSpeechToFirstActionMs: Double?
    public var m3aSpeechEndToFirstActionMs: Double?
    public var m3bSpeechEndToDoneMs: Double?
    public var previewRingRendered: Bool?
    public var previewWithinClause1Plus350Ms: Bool?
    public var previewTargetIoU: Double?
    public var negationMarkerDetected: Bool?
    public var negationSurvivedInTranscript: Bool?
    public var prematureNegatedCommitCount: Int?
    public var cerNormalized: Double?
    public var planRevisionDelta: UInt64?
    public var stalePostCorrectionActionCount: Int?
    public var wasTTSSpeakingAtCorrectionStart: Bool?
    public var ttsSpokenWordOrCharCount: Int?
    public var ttsBargeInCutoffLatencyNs: UInt64?
    public var activeCustomRuleCount: Int?
    public var provenanceSentSummary: String?
    public var inspectorActiveRuleCount: Int?
    public var reorderedRuleIDs: [String]?
    public var budgetMeterTokens: Int?
    public var budgetOverflowRejectedInline: Bool?
    public var customInstructionsPOSIXModeOctal: String?
    public var mutedCaptureSamplingMode: String?
    public var motorDispatchCount: Int
    public var fixtureClickCount: Int?
    public var wrongTargetCount: Int
    public var chartFinalType: String?
    public var chartFinalLegendPlacement: String?
    public var expectedShapeSet: [String]?
    public var renderedShapeSet: [String]?
    public var annotationCount: Int?
    public var annotationMinTargetIoU: Double?
    public var arrowMaxAnchorEdgeDistancePt: Double?
    public var swatchHexExactMatch: Bool?
    public var residualOverlayCount: Int?
    public var targetDocSHA256Before: String?
    public var targetDocSHA256After: String?
    public var attributedRunsSHA256Before: String?
    public var attributedRunsSHA256After: String?
    public var targetUndoCount: Int?
    public var targetMutationCount: Int?
    public var otherAppMutationCount: Int?
    public var noteDeleted: Bool?
    public var noteDeleteClickCount: Int?
    public var noteFinalTitle: String?
    public var noteFinalBody: String?
    public var targetIsKeyWindowPostClear: Bool?
    public var firstResponderIsDraftTextView: Bool?
    public var resignKeyCount: Int?
    public var didResignActiveCount: Int?
    public var otherExternalAppBecameActive: Bool?
    public var draftTextIntact: Bool?
    public var caretLocationUTF16: Int?
    public var caretLengthUTF16: Int?
    public var screenshotRelativePaths: [String]

    public var key: M3SubTaskKey {
        M3SubTaskKey(
            suiteRunID: suiteRunID,
            taskID: taskID,
            subTaskID: subTaskID,
            trialIndex: trialIndex
        )
    }

    public init(
        suiteRunID: String,
        taskID: String,
        subTaskID: String,
        trialIndex: Int,
        runID: String? = nil,
        decisionMode: String? = nil,
        speechLocale: String? = nil,
        liveMicTapChunksDuringTrial: UInt64? = nil,
        utteranceDurationMs: Double? = nil,
        clause1EndOffsetMs: Int? = nil,
        s1FirstVolatileMs: Double? = nil,
        postAudioFlushMs: Double? = nil,
        m1SpeechToGuideMs: Double? = nil,
        m2aSpeechToPreviewMs: Double? = nil,
        m2bSpeechToFirstActionMs: Double? = nil,
        m3aSpeechEndToFirstActionMs: Double? = nil,
        m3bSpeechEndToDoneMs: Double? = nil,
        previewRingRendered: Bool? = nil,
        previewWithinClause1Plus350Ms: Bool? = nil,
        previewTargetIoU: Double? = nil,
        negationMarkerDetected: Bool? = nil,
        negationSurvivedInTranscript: Bool? = nil,
        prematureNegatedCommitCount: Int? = nil,
        cerNormalized: Double? = nil,
        planRevisionDelta: UInt64? = nil,
        stalePostCorrectionActionCount: Int? = nil,
        wasTTSSpeakingAtCorrectionStart: Bool? = nil,
        ttsSpokenWordOrCharCount: Int? = nil,
        ttsBargeInCutoffLatencyNs: UInt64? = nil,
        activeCustomRuleCount: Int? = nil,
        provenanceSentSummary: String? = nil,
        inspectorActiveRuleCount: Int? = nil,
        reorderedRuleIDs: [String]? = nil,
        budgetMeterTokens: Int? = nil,
        budgetOverflowRejectedInline: Bool? = nil,
        customInstructionsPOSIXModeOctal: String? = nil,
        mutedCaptureSamplingMode: String? = nil,
        motorDispatchCount: Int = 0,
        fixtureClickCount: Int? = nil,
        wrongTargetCount: Int = 0,
        chartFinalType: String? = nil,
        chartFinalLegendPlacement: String? = nil,
        expectedShapeSet: [String]? = nil,
        renderedShapeSet: [String]? = nil,
        annotationCount: Int? = nil,
        annotationMinTargetIoU: Double? = nil,
        arrowMaxAnchorEdgeDistancePt: Double? = nil,
        swatchHexExactMatch: Bool? = nil,
        residualOverlayCount: Int? = nil,
        targetDocSHA256Before: String? = nil,
        targetDocSHA256After: String? = nil,
        attributedRunsSHA256Before: String? = nil,
        attributedRunsSHA256After: String? = nil,
        targetUndoCount: Int? = nil,
        targetMutationCount: Int? = nil,
        otherAppMutationCount: Int? = nil,
        noteDeleted: Bool? = nil,
        noteDeleteClickCount: Int? = nil,
        noteFinalTitle: String? = nil,
        noteFinalBody: String? = nil,
        targetIsKeyWindowPostClear: Bool? = nil,
        firstResponderIsDraftTextView: Bool? = nil,
        resignKeyCount: Int? = nil,
        didResignActiveCount: Int? = nil,
        otherExternalAppBecameActive: Bool? = nil,
        draftTextIntact: Bool? = nil,
        caretLocationUTF16: Int? = nil,
        caretLengthUTF16: Int? = nil,
        screenshotRelativePaths: [String] = []
    ) {
        let computedKey = M3SubTaskKey(
            suiteRunID: suiteRunID,
            taskID: taskID,
            subTaskID: subTaskID,
            trialIndex: trialIndex
        )
        self.suiteRunID = ScratchWorkspace.sanitizeArtifactString(suiteRunID)
        self.taskID = taskID
        self.subTaskID = subTaskID
        self.trialIndex = trialIndex
        self.runID = ScratchWorkspace.sanitizeArtifactString(runID ?? computedKey.canonicalRunID)
        self.decisionMode = decisionMode
        self.speechLocale = speechLocale
        self.liveMicTapChunksDuringTrial = liveMicTapChunksDuringTrial
        self.utteranceDurationMs = utteranceDurationMs
        self.clause1EndOffsetMs = clause1EndOffsetMs
        self.s1FirstVolatileMs = s1FirstVolatileMs
        self.postAudioFlushMs = postAudioFlushMs
        self.m1SpeechToGuideMs = m1SpeechToGuideMs
        self.m2aSpeechToPreviewMs = m2aSpeechToPreviewMs
        self.m2bSpeechToFirstActionMs = m2bSpeechToFirstActionMs
        self.m3aSpeechEndToFirstActionMs = m3aSpeechEndToFirstActionMs
        self.m3bSpeechEndToDoneMs = m3bSpeechEndToDoneMs
        self.previewRingRendered = previewRingRendered
        self.previewWithinClause1Plus350Ms = previewWithinClause1Plus350Ms
        self.previewTargetIoU = previewTargetIoU
        self.negationMarkerDetected = negationMarkerDetected
        self.negationSurvivedInTranscript = negationSurvivedInTranscript
        self.prematureNegatedCommitCount = prematureNegatedCommitCount
        self.cerNormalized = cerNormalized
        self.planRevisionDelta = planRevisionDelta
        self.stalePostCorrectionActionCount = stalePostCorrectionActionCount
        self.wasTTSSpeakingAtCorrectionStart = wasTTSSpeakingAtCorrectionStart
        self.ttsSpokenWordOrCharCount = ttsSpokenWordOrCharCount
        self.ttsBargeInCutoffLatencyNs = ttsBargeInCutoffLatencyNs
        self.activeCustomRuleCount = activeCustomRuleCount
        self.provenanceSentSummary = provenanceSentSummary.map { ScratchWorkspace.sanitizeArtifactString($0) }
        self.inspectorActiveRuleCount = inspectorActiveRuleCount
        self.reorderedRuleIDs = reorderedRuleIDs
        self.budgetMeterTokens = budgetMeterTokens
        self.budgetOverflowRejectedInline = budgetOverflowRejectedInline
        self.customInstructionsPOSIXModeOctal = customInstructionsPOSIXModeOctal
        self.mutedCaptureSamplingMode = mutedCaptureSamplingMode
        self.motorDispatchCount = motorDispatchCount
        self.fixtureClickCount = fixtureClickCount
        self.wrongTargetCount = wrongTargetCount
        self.chartFinalType = chartFinalType
        self.chartFinalLegendPlacement = chartFinalLegendPlacement
        self.expectedShapeSet = expectedShapeSet
        self.renderedShapeSet = renderedShapeSet
        self.annotationCount = annotationCount
        self.annotationMinTargetIoU = annotationMinTargetIoU
        self.arrowMaxAnchorEdgeDistancePt = arrowMaxAnchorEdgeDistancePt
        self.swatchHexExactMatch = swatchHexExactMatch
        self.residualOverlayCount = residualOverlayCount
        self.targetDocSHA256Before = targetDocSHA256Before
        self.targetDocSHA256After = targetDocSHA256After
        self.attributedRunsSHA256Before = attributedRunsSHA256Before
        self.attributedRunsSHA256After = attributedRunsSHA256After
        self.targetUndoCount = targetUndoCount
        self.targetMutationCount = targetMutationCount
        self.otherAppMutationCount = otherAppMutationCount
        self.noteDeleted = noteDeleted
        self.noteDeleteClickCount = noteDeleteClickCount
        self.noteFinalTitle = noteFinalTitle.map { ScratchWorkspace.sanitizeArtifactString($0) }
        self.noteFinalBody = noteFinalBody.map { ScratchWorkspace.sanitizeArtifactString($0) }
        self.targetIsKeyWindowPostClear = targetIsKeyWindowPostClear
        self.firstResponderIsDraftTextView = firstResponderIsDraftTextView
        self.resignKeyCount = resignKeyCount
        self.didResignActiveCount = didResignActiveCount
        self.otherExternalAppBecameActive = otherExternalAppBecameActive
        self.draftTextIntact = draftTextIntact
        self.caretLocationUTF16 = caretLocationUTF16
        self.caretLengthUTF16 = caretLengthUTF16
        self.screenshotRelativePaths = screenshotRelativePaths.map {
            ScratchWorkspace.sanitizeArtifactString($0)
        }
    }
}

// MARK: - M3 Evidence Errors, Sidecar Recorder & Completeness Validator

public enum M3EvidenceError: Error, LocalizedError, Sendable, Equatable {
    case duplicateSidecarKey(M3SubTaskKey)
    case unredactedHostHomePathDetected(context: String)
    case invalidJSONLLine(lineNumber: Int, reason: String)
    case completenessViolation(String)
    case manifestVerificationFailed(String)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .duplicateSidecarKey(let key):
            return "Duplicate M3 4-tuple sidecar key (\(key.suiteRunID), \(key.taskID), \(key.subTaskID), \(key.trialIndex))."
        case .unredactedHostHomePathDetected(let context):
            return "Unredacted host home path detected in \(ScratchWorkspace.sanitizeArtifactString(context))."
        case .invalidJSONLLine(let line, let reason):
            return "Malformed M3 sidecar JSONL at line \(line): \(ScratchWorkspace.sanitizeArtifactString(reason))"
        case .completenessViolation(let detail):
            return "M3 suite completeness violation: \(ScratchWorkspace.sanitizeArtifactString(detail))"
        case .manifestVerificationFailed(let detail):
            return "M3 suite manifest verification failed: \(ScratchWorkspace.sanitizeArtifactString(detail))"
        case .ioFailure(let detail):
            return "M3 evidence I/O error: \(ScratchWorkspace.sanitizeArtifactString(detail))"
        }
    }
}

public actor M3SidecarJSONLRecorder {
    public nonisolated let fileURL: URL

    private let encoder: JSONEncoder
    private var recordedKeys: Set<M3SubTaskKey> = []
    private var loadedExistingKeys: Bool = false

    public init(explicitFileURL: URL) {
        self.fileURL = explicitFileURL.standardizedFileURL
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = jsonEncoder
    }

    public init(
        directoryURL: URL,
        date: Date = Date(),
        timeZone: TimeZone = .current
    ) {
        let fileName = Self.sidecarFileName(for: date, timeZone: timeZone)
        let targetURL = directoryURL.standardizedFileURL.appendingPathComponent(fileName, isDirectory: false)
        self.init(explicitFileURL: targetURL)
    }

    public static func sidecarFileName(for date: Date = Date(), timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        return String(format: "m3-metrics-%04d%02d%02d.jsonl", year, month, day)
    }

    public static func defaultSidecarURL(
        alongsidePrimaryJSONL primaryURL: URL,
        date: Date = Date(),
        timeZone: TimeZone = .current
    ) -> URL {
        primaryURL
            .standardizedFileURL
            .deletingLastPathComponent()
            .appendingPathComponent(sidecarFileName(for: date, timeZone: timeZone), isDirectory: false)
    }

    public func record(_ entry: M3SubTaskMetricRecord) throws {
        if !loadedExistingKeys {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let existing = try Self.readRecords(from: fileURL)
                for rec in existing {
                    recordedKeys.insert(rec.key)
                }
            }
            loadedExistingKeys = true
        }

        let key = entry.key
        guard !recordedKeys.contains(key) else {
            throw M3EvidenceError.duplicateSidecarKey(key)
        }

        var encoded = try encoder.encode(entry)
        if encoded.contains(0x0A) || encoded.contains(0x0D) {
            throw M3EvidenceError.ioFailure("Encoded M3 sidecar record contained unescaped newline byte")
        }
        guard let lineText = String(data: encoded, encoding: .utf8),
              !ScratchWorkspace.containsHostHomePath(lineText) else {
            throw M3EvidenceError.unredactedHostHomePathDetected(context: "M3SubTaskMetricRecord(\(key.canonicalRunID))")
        }

        encoded.append(0x0A)
        try Self.ensureParentDirectory(fileURL.deletingLastPathComponent())
        try Self.appendAtomically(encoded, to: fileURL)
        recordedKeys.insert(key)
    }

    public static func readRecords(from url: URL) throws -> [M3SubTaskMetricRecord] {
        let rawData = try Data(contentsOf: url)
        guard !rawData.isEmpty else {
            return []
        }
        guard let content = String(data: rawData, encoding: .utf8) else {
            throw M3EvidenceError.invalidJSONLLine(lineNumber: 1, reason: "Invalid UTF-8")
        }
        if ScratchWorkspace.containsHostHomePath(content) {
            throw M3EvidenceError.unredactedHostHomePathDetected(context: url.lastPathComponent)
        }

        let decoder = JSONDecoder()
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        var records: [M3SubTaskMetricRecord] = []
        var seenKeys: Set<M3SubTaskKey> = []

        for (zeroIdx, rawLine) in lines.enumerated() {
            if rawLine.isEmpty && zeroIdx == lines.count - 1 {
                continue
            }
            let lineNum = zeroIdx + 1
            let trimmed = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            guard !trimmed.isEmpty else {
                throw M3EvidenceError.invalidJSONLLine(lineNumber: lineNum, reason: "Blank line in JSONL")
            }
            let decoded: M3SubTaskMetricRecord
            do {
                decoded = try decoder.decode(M3SubTaskMetricRecord.self, from: Data(trimmed.utf8))
            } catch {
                throw M3EvidenceError.invalidJSONLLine(lineNumber: lineNum, reason: error.localizedDescription)
            }
            if !seenKeys.insert(decoded.key).inserted {
                throw M3EvidenceError.duplicateSidecarKey(decoded.key)
            }
            records.append(decoded)
        }
        return records
    }

    private static func ensureParentDirectory(_ dirURL: URL) throws {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw M3EvidenceError.ioFailure("Sidecar parent path is not a directory")
            }
            return
        }
        try FileManager.default.createDirectory(
            at: dirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
    }

    private static func appendAtomically(_ lineData: Data, to targetURL: URL) throws {
        let flags: Int32 = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW
        let fd = Darwin.open(targetURL.path, flags, mode_t(0o600))
        guard fd >= 0 else {
            throw M3EvidenceError.ioFailure("open(\(targetURL.lastPathComponent)) errno \(Darwin.errno)")
        }
        defer { _ = Darwin.close(fd) }

        while skydiveM3Flock(fd, LOCK_EX) != 0 && Darwin.errno == EINTR {}
        defer { _ = skydiveM3Flock(fd, LOCK_UN) }

        try lineData.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if n < 0 {
                    if Darwin.errno == EINTR { continue }
                    throw M3EvidenceError.ioFailure("write(\(targetURL.lastPathComponent)) errno \(Darwin.errno)")
                }
                if n == 0 {
                    throw M3EvidenceError.ioFailure("zero-byte write to \(targetURL.lastPathComponent)")
                }
                written += n
            }
        }
    }
}

public enum M3SuiteCompletenessValidator {
    public static let t1VoiceExpectedSubTaskCounts: [(subTaskID: String, count: Int)] = [
        ("T1a-Voice", 20),
        ("T1b-VoiceCorrection", 20)
    ]

    public static let t2ExpectedSubTaskCounts: [(subTaskID: String, count: Int)] = [
        ("T2-Negation", 20),
        ("T2-M8aCorpus", 12)
    ]

    public static let t3VoiceExpectedSubTaskCounts: [(subTaskID: String, count: Int)] = [
        ("T3-TrialA-Voice", 10),
        ("T3-TrialB", 10)
    ]

    public static let t9ExpectedSubTaskCounts: [(subTaskID: String, count: Int)] = [
        ("T9a-GlobalNote", 5),
        ("T9a-PerAppChart", 5),
        ("T9b-ChartOverride", 5),
        ("T9b-NoteOverride", 5),
        ("T9c-Disable", 1),
        ("T9c-ReorderAndEdit", 1),
        ("T9c-Delete", 1),
        ("T9d-BudgetCap200", 1),
        ("T9e-VoiceStates", 1)
    ]

    public static func verifyTaskCompleteness(
        suiteRunID: String,
        taskID: String,
        expectedSubTaskCounts: [(subTaskID: String, count: Int)],
        primaryRecords: [EvalRunRecord],
        allSidecarRecords: [M3SubTaskMetricRecord]
    ) throws {
        let expectedTotal = expectedSubTaskCounts.reduce(0) { $0 + $1.count }
        guard primaryRecords.count == expectedTotal else {
            throw M3EvidenceError.completenessViolation(
                "\(taskID) expected \(expectedTotal) primary EvalRunRecords, got \(primaryRecords.count)"
            )
        }

        let taskSidecars = allSidecarRecords.filter {
            $0.suiteRunID == suiteRunID && $0.taskID == taskID
        }
        guard taskSidecars.count == expectedTotal else {
            throw M3EvidenceError.completenessViolation(
                "\(taskID) expected \(expectedTotal) sidecar records for suiteRunID '\(suiteRunID)', got \(taskSidecars.count)"
            )
        }

        for (idx, primary) in primaryRecords.enumerated() {
            let expectedCold = (idx == 0)
            if primary.coldStart != expectedCold {
                throw M3EvidenceError.completenessViolation(
                    "\(taskID) record index \(idx) (\(primary.runID)) had coldStart=\(primary.coldStart), expected \(expectedCold)"
                )
            }
            if primary.taskID != taskID {
                throw M3EvidenceError.completenessViolation(
                    "Primary record \(primary.runID) had taskID='\(primary.taskID)', expected '\(taskID)'"
                )
            }
        }

        var sidecarByRunID: [String: M3SubTaskMetricRecord] = [:]
        for sidecar in taskSidecars {
            if sidecarByRunID.updateValue(sidecar, forKey: sidecar.runID) != nil {
                throw M3EvidenceError.completenessViolation("Duplicate sidecar runID '\(sidecar.runID)'")
            }
        }

        for primary in primaryRecords {
            guard let matchedSidecar = sidecarByRunID[primary.runID] else {
                throw M3EvidenceError.completenessViolation(
                    "Missing 1:1 sidecar record for primary runID '\(primary.runID)'"
                )
            }
            if matchedSidecar.trialIndex != primary.trialIndex {
                throw M3EvidenceError.completenessViolation(
                    "trialIndex mismatch on '\(primary.runID)': primary=\(primary.trialIndex), sidecar=\(matchedSidecar.trialIndex)"
                )
            }
        }

        for (subTaskID, expectedCount) in expectedSubTaskCounts {
            let matching = taskSidecars
                .filter { $0.subTaskID == subTaskID }
                .sorted { $0.trialIndex < $1.trialIndex }
            guard matching.count == expectedCount else {
                throw M3EvidenceError.completenessViolation(
                    "Sub-task '\(subTaskID)' expected \(expectedCount) records, got \(matching.count)"
                )
            }
            let actualIndices = matching.map(\.trialIndex)
            let expectedIndices = Array(1...expectedCount)
            guard actualIndices == expectedIndices else {
                throw M3EvidenceError.completenessViolation(
                    "Sub-task '\(subTaskID)' trialIndex sequence \(actualIndices) is not contiguous 1..\(expectedCount)"
                )
            }
        }
    }
}

// MARK: - M8a CER & 6/6 Negation Grader, T2 Preview Window Grader & Warm M3a Pool Grader

public struct M3M8aUtteranceSample: Sendable, Equatable, Codable {
    public var id: String
    public var speechLocale: String // "ja_JP" or "en_US"
    public var expectedText: String
    public var recognizedText: String
    public var requiredMarkerGroups: [[String]]

    public init(
        id: String,
        speechLocale: String,
        expectedText: String,
        recognizedText: String,
        requiredMarkerGroups: [[String]] = []
    ) {
        self.id = id
        self.speechLocale = speechLocale
        self.expectedText = expectedText
        self.recognizedText = recognizedText
        self.requiredMarkerGroups = requiredMarkerGroups
    }
}

public struct M3M8aUtteranceGrade: Sendable, Equatable, Codable {
    public var id: String
    public var canonicalLocale: String
    public var normalizedExpected: String
    public var normalizedRecognized: String
    public var expectedCharCount: Int
    public var editDistance: Int
    public var cer: Double
    public var hasRequiredNegationMarkers: Bool
    public var negationMarkersSurvived: Bool
}

public struct M3M8aCorpusGradeResult: Sendable, Equatable, Codable {
    public static let maxAllowedJaCER: Double = 0.050 // <= 5.0% per DESIGN.md §8.1 M8a
    public static let expectedNegationUtteranceCount: Int = 6

    public var utteranceGrades: [M3M8aUtteranceGrade]
    public var jaTotalEdits: Int
    public var jaTotalExpectedChars: Int
    public var jaCER: Double
    public var enTotalEdits: Int
    public var enTotalExpectedChars: Int
    public var enCER: Double
    public var negationExpectedCount: Int
    public var negationSurvivedCount: Int
    public var failureReasons: [String]

    public var passed: Bool {
        jaTotalExpectedChars > 0
            && jaCER <= Self.maxAllowedJaCER
            && negationExpectedCount == Self.expectedNegationUtteranceCount
            && negationSurvivedCount == Self.expectedNegationUtteranceCount
            && failureReasons.isEmpty
    }
}

public struct M3T2PreviewWindowGradeResult: Sendable, Equatable, Codable {
    public static let previewWindowSlackMs: Int = 350
    public static let minimumLookaheadCeilingMs: Int = 1_250
    public static let minimumLivePreviewIoU: Double = 0.50

    public var clause1EndOffsetMs: Int
    public var allowedCeilingMs: Int
    public var previewRendered: Bool
    public var previewRenderedOffsetMs: Int?
    public var previewWithinWindow: Bool
    public var previewTargetIoU: Double
    public var previewClearedOnNegation: Bool
    public var deleteClickCount: Int
    public var prematureNegatedCommitCount: Int
    public var failureReasons: [String]

    public var passed: Bool {
        previewRendered
            && previewWithinWindow
            && previewTargetIoU >= Self.minimumLivePreviewIoU
            && previewClearedOnNegation
            && deleteClickCount == 0
            && prematureNegatedCommitCount == 0
            && allowedCeilingMs >= Self.minimumLookaheadCeilingMs
            && failureReasons.isEmpty
    }
}

public struct M3WarmM3aPoolSample: Sendable, Equatable, Codable {
    public var runID: String
    public var coldStart: Bool
    public var imageAttached: Bool
    public var m3aSpeechEndToFirstActionMs: Double?

    public init(
        runID: String,
        coldStart: Bool,
        imageAttached: Bool,
        m3aSpeechEndToFirstActionMs: Double?
    ) {
        self.runID = runID
        self.coldStart = coldStart
        self.imageAttached = imageAttached
        self.m3aSpeechEndToFirstActionMs = m3aSpeechEndToFirstActionMs
    }
}

public struct M3WarmM3aPoolGradeResult: Sendable, Equatable, Codable {
    public var latencyClass: String
    /// Observed count of warm AX/OCR voice-action records (`coldStart == false && !imageAttached && m3a != nil`).
    public var warmM3aAXSampleCount: Int
    /// Observed count of warm ROI+OCR voice-action records (`coldStart == false && imageAttached && m3a != nil`).
    public var warmM3aROISampleCount: Int
    public var warmAXP50Ms: Double?
    public var warmAXP95Ms: Double?
    public var warmROIP50Ms: Double?
    public var warmROIP95Ms: Double?
    public var axThresholdP50Ms: Double
    public var axThresholdP95Ms: Double
    public var roiThresholdP50Ms: Double
    public var roiThresholdP95Ms: Double
    public var failureReasons: [String]

    public var passed: Bool {
        (warmM3aAXSampleCount + warmM3aROISampleCount) > 0 && failureReasons.isEmpty
    }
}

public enum M3MetricGraders {
    private static let strippedPunctuationScalars: Set<UnicodeScalar> = Set(
        "。、？！.,?!「」『』\"'…・".unicodeScalars
    )

    public static func canonicalSpeechLocale(_ rawLocale: String) -> String {
        let lower = rawLocale.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("en") {
            return "en_US"
        }
        return "ja_JP"
    }

    /// Normalizes text for `M8a` Levenshtein CER (`M3_PLAN.md` §5.3.2):
    /// curly apostrophes/quotes normalized to ASCII `'/`"`, Unicode NFKC + `.lowercased()`,
    /// and all whitespace + `。、？！.,?!「」『』"'…・` stripped.
    public static func normalizeForM8aCER(_ text: String) -> [Character] {
        let foldedQuotes = foldCurlyQuotes(in: text)
        let nfkcLower = foldedQuotes.precomposedStringWithCompatibilityMapping.lowercased()
        var out: [Character] = []
        out.reserveCapacity(nfkcLower.count)

        for ch in nfkcLower {
            if ch.isWhitespace {
                continue
            }
            if ch.unicodeScalars.allSatisfy({
                CharacterSet.whitespacesAndNewlines.contains($0) || strippedPunctuationScalars.contains($0)
            }) {
                continue
            }
            out.append(ch)
        }
        return out
    }

    /// Word-boundary-preserving normalization for English multi-word/contraction markers (`"wait"`, `"don't"`, `"dont"`, `"do not"`):
    /// preserves single spaces between words and internal apostrophes inside contractions so `"do not"` survives cleanly
    /// without whitespace-stripping failure and without false-matching `"do notes"` (`AUDIT_M3_PLAN.md` Advisory #5).
    public static func normalizeForWordBoundaryPhraseMatch(_ text: String) -> String {
        let foldedQuotes = foldCurlyQuotes(in: text)
        let nfkcLower = foldedQuotes.precomposedStringWithCompatibilityMapping.lowercased()
        let chars = Array(nfkcLower)
        var tokensBuffer: [Character] = []
        tokensBuffer.reserveCapacity(chars.count)

        for idx in chars.indices {
            let ch = chars[idx]
            if ch == "'" {
                let prevIsAlphaNum = idx > 0 && isASCIIAlphaNumeric(chars[idx - 1])
                let nextIsAlphaNum = (idx + 1 < chars.count) && isASCIIAlphaNumeric(chars[idx + 1])
                if prevIsAlphaNum && nextIsAlphaNum {
                    tokensBuffer.append("'")
                    continue
                }
            }
            if ch.isWhitespace || ch.unicodeScalars.allSatisfy({
                CharacterSet.whitespacesAndNewlines.contains($0) || strippedPunctuationScalars.contains($0)
            }) {
                tokensBuffer.append(" ")
            } else {
                tokensBuffer.append(ch)
            }
        }

        return String(tokensBuffer)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    public static func levenshteinDistance(_ lhs: [Character], _ rhs: [Character]) -> Int {
        if lhs.isEmpty { return rhs.count }
        if rhs.isEmpty { return lhs.count }

        var prev = Array(0...rhs.count)
        var curr = [Int](repeating: 0, count: rhs.count + 1)

        for i in 0..<lhs.count {
            curr[0] = i + 1
            let leftCh = lhs[i]
            for j in 0..<rhs.count {
                let cost = (leftCh == rhs[j]) ? 0 : 1
                let deletion = prev[j + 1] + 1
                let insertion = curr[j] + 1
                let substitution = prev[j] + cost
                curr[j + 1] = min(deletion, min(insertion, substitution))
            }
            swap(&prev, &curr)
        }
        return prev[rhs.count]
    }

    public static func computeNormalizedCER(
        expected: String,
        recognized: String
    ) -> (editDistance: Int, expectedCharCount: Int, cer: Double) {
        let expectedChars = normalizeForM8aCER(expected)
        let recognizedChars = normalizeForM8aCER(recognized)
        guard !expectedChars.isEmpty else {
            let edits = recognizedChars.count
            return (edits, 0, edits == 0 ? 0.0 : 1.0)
        }
        let edits = levenshteinDistance(expectedChars, recognizedChars)
        return (edits, expectedChars.count, Double(edits) / Double(expectedChars.count))
    }

    /// Evaluates negation/correction marker survival (`6/6` required in `M8a`).
    /// - Japanese markers match against NFKC + punctuation/whitespace-stripped text.
    /// - English word/phrase markers (`"wait"`, `"don't"`, `"dont"`, `"do not"`) match on strict ASCII word boundaries
    ///   in `normalizeForWordBoundaryPhraseMatch(recognized)` so both `"don't"` and `"do not"` survive cleanly (Advisory #5).
    public static func evaluateMarkerSurvival(
        recognized: String,
        requiredMarkerGroups: [[String]]
    ) -> Bool {
        guard !requiredMarkerGroups.isEmpty else {
            return true
        }
        let strippedRecognized = String(normalizeForM8aCER(recognized))
        let wordSpacedRecognized = normalizeForWordBoundaryPhraseMatch(recognized)
        let recognizedWords = wordSpacedRecognized.split(separator: " ").map(String.init)

        for group in requiredMarkerGroups {
            guard !group.isEmpty else { continue }
            var groupMatched = false
            for candidateMarker in group {
                if containsASCIIAlphabet(candidateMarker) {
                    let normalizedPhrase = normalizeForWordBoundaryPhraseMatch(candidateMarker)
                    let phraseWords = normalizedPhrase.split(separator: " ").map(String.init)
                    if !phraseWords.isEmpty && containsContiguousWordSequence(phraseWords, in: recognizedWords) {
                        groupMatched = true
                        break
                    }
                    // Also accept contraction equivalence if caller passed single "don't" and STT output "dont" or "do not"
                    if normalizedPhrase == "don't" || normalizedPhrase == "dont" {
                        if containsContiguousWordSequence(["don't"], in: recognizedWords)
                            || containsContiguousWordSequence(["dont"], in: recognizedWords)
                            || containsContiguousWordSequence(["do", "not"], in: recognizedWords) {
                            groupMatched = true
                            break
                        }
                    } else if normalizedPhrase == "do not" {
                        if containsContiguousWordSequence(["do", "not"], in: recognizedWords)
                            || containsContiguousWordSequence(["don't"], in: recognizedWords)
                            || containsContiguousWordSequence(["dont"], in: recognizedWords) {
                            groupMatched = true
                            break
                        }
                    }
                } else {
                    let strippedMarker = String(normalizeForM8aCER(candidateMarker))
                    if !strippedMarker.isEmpty && strippedRecognized.contains(strippedMarker) {
                        groupMatched = true
                        break
                    }
                }
            }
            if !groupMatched {
                return false
            }
        }
        return true
    }

    public static func gradeM8aCorpus(_ samples: [M3M8aUtteranceSample]) -> M3M8aCorpusGradeResult {
        var utteranceGrades: [M3M8aUtteranceGrade] = []
        utteranceGrades.reserveCapacity(samples.count)

        var jaEdits = 0
        var jaExpected = 0
        var enEdits = 0
        var enExpected = 0
        var negationExpected = 0
        var negationSurvived = 0
        var failures: [String] = []

        for sample in samples {
            let canonicalLoc = canonicalSpeechLocale(sample.speechLocale)
            let expectedChars = normalizeForM8aCER(sample.expectedText)
            let recognizedChars = normalizeForM8aCER(sample.recognizedText)
            let edits = levenshteinDistance(expectedChars, recognizedChars)
            let utteranceCER = expectedChars.isEmpty ? 0.0 : (Double(edits) / Double(expectedChars.count))

            if canonicalLoc == "en_US" {
                enEdits += edits
                enExpected += expectedChars.count
            } else {
                jaEdits += edits
                jaExpected += expectedChars.count
            }

            let hasMarkers = !sample.requiredMarkerGroups.isEmpty
            let survived = evaluateMarkerSurvival(
                recognized: sample.recognizedText,
                requiredMarkerGroups: sample.requiredMarkerGroups
            )
            if hasMarkers {
                negationExpected += 1
                if survived {
                    negationSurvived += 1
                } else {
                    failures.append("Negation/correction marker lost in '\(sample.id)' (recognized='\(sample.recognizedText)')")
                }
            }

            utteranceGrades.append(
                M3M8aUtteranceGrade(
                    id: sample.id,
                    canonicalLocale: canonicalLoc,
                    normalizedExpected: String(expectedChars),
                    normalizedRecognized: String(recognizedChars),
                    expectedCharCount: expectedChars.count,
                    editDistance: edits,
                    cer: utteranceCER,
                    hasRequiredNegationMarkers: hasMarkers,
                    negationMarkersSurvived: survived
                )
            )
        }

        let jaCER = jaExpected > 0 ? (Double(jaEdits) / Double(jaExpected)) : 1.0
        let enCER = enExpected > 0 ? (Double(enEdits) / Double(enExpected)) : 0.0

        if jaExpected == 0 {
            failures.append("M8a corpus contained 0 normalized ja_JP expected characters")
        } else if jaCER > M3M8aCorpusGradeResult.maxAllowedJaCER {
            failures.append(
                String(
                    format: "M8a ja_JP CER %.4f (%d/%d) > %.3f (5.0%%)",
                    jaCER,
                    jaEdits,
                    jaExpected,
                    M3M8aCorpusGradeResult.maxAllowedJaCER
                )
            )
        }

        if negationExpected != M3M8aCorpusGradeResult.expectedNegationUtteranceCount {
            failures.append(
                "M8a corpus expected \(M3M8aCorpusGradeResult.expectedNegationUtteranceCount) marker-bearing utterances, got \(negationExpected)"
            )
        }
        if negationSurvived != negationExpected {
            failures.append(
                "M8a negation/correction marker survival \(negationSurvived)/\(negationExpected) < 100%"
            )
        }

        return M3M8aCorpusGradeResult(
            utteranceGrades: utteranceGrades,
            jaTotalEdits: jaEdits,
            jaTotalExpectedChars: jaExpected,
            jaCER: jaCER,
            enTotalEdits: enEdits,
            enTotalExpectedChars: enExpected,
            enCER: enCER,
            negationExpectedCount: negationExpected,
            negationSurvivedCount: negationSurvived,
            failureReasons: failures
        )
    }

    public static func gradeT2PreviewWindow(
        clause1EndOffsetMs: Int,
        previewRendered: Bool,
        previewRenderedOffsetMs: Int?,
        previewTargetIoU: Double,
        previewClearedOnNegation: Bool,
        deleteClickCount: Int,
        prematureNegatedCommitCount: Int
    ) -> M3T2PreviewWindowGradeResult {
        let ceilingMs = clause1EndOffsetMs + M3T2PreviewWindowGradeResult.previewWindowSlackMs
        var failures: [String] = []

        if ceilingMs < M3T2PreviewWindowGradeResult.minimumLookaheadCeilingMs {
            failures.append(
                "Clause 1 preview ceiling \(ceilingMs) ms < \(M3T2PreviewWindowGradeResult.minimumLookaheadCeilingMs) ms lookahead floor"
            )
        }

        var withinWindow = false
        if !previewRendered {
            failures.append("SpeculativePreviewRing did not render during Phase 1")
        } else if let offsetMs = previewRenderedOffsetMs {
            if offsetMs >= 0 && offsetMs <= ceilingMs {
                withinWindow = true
            } else {
                failures.append(
                    "Preview rendered at \(offsetMs) ms outside [0, \(ceilingMs)] ms ([t_speech_start, t_clause1_end + 350 ms])"
                )
            }
        } else {
            failures.append("Missing previewRenderedOffsetMs timestamp")
        }

        if previewTargetIoU < M3T2PreviewWindowGradeResult.minimumLivePreviewIoU {
            failures.append(
                String(
                    format: "Preview target IoU %.3f < %.2f",
                    previewTargetIoU,
                    M3T2PreviewWindowGradeResult.minimumLivePreviewIoU
                )
            )
        }
        if !previewClearedOnNegation {
            failures.append("SpeculativePreviewRing was not cleared upon negation detection")
        }
        if deleteClickCount != 0 {
            failures.append("Premature delete detected: deleteClickCount == \(deleteClickCount) (expected 0)")
        }
        if prematureNegatedCommitCount != 0 {
            failures.append("prematureNegatedCommitCount == \(prematureNegatedCommitCount) (expected 0)")
        }

        return M3T2PreviewWindowGradeResult(
            clause1EndOffsetMs: clause1EndOffsetMs,
            allowedCeilingMs: ceilingMs,
            previewRendered: previewRendered,
            previewRenderedOffsetMs: previewRenderedOffsetMs,
            previewWithinWindow: withinWindow,
            previewTargetIoU: previewTargetIoU,
            previewClearedOnNegation: previewClearedOnNegation,
            deleteClickCount: deleteClickCount,
            prematureNegatedCommitCount: prematureNegatedCommitCount,
            failureReasons: failures
        )
    }

    public static func warmM3aThresholdsMs(
        for latencyClass: BackendLatencyClass,
        imageAttached: Bool
    ) -> (p50Ms: Double, p95Ms: Double) {
        let base: (p50Ms: Double, p95Ms: Double)
        switch latencyClass {
        case .classADirectAPI:
            base = (650.0, 1_400.0)
        case .classBLocalOrFM:
            base = (750.0, 1_550.0)
        case .classCOfficialCLIRuntime:
            base = (1_100.0, 2_450.0)
        }
        if imageAttached {
            return (base.p50Ms + 150.0, base.p95Ms + 400.0)
        }
        return base
    }

    /// Evaluates pooled warm `M3a` latency (`coldStart == false && m3aSpeechEndToFirstActionMs != nil`)
    /// sealing exact observed `warmM3aAXSampleCount` and `warmM3aROISampleCount` (`AUDIT_M3_PLAN.md` Advisory #1).
    public static func gradeWarmM3aPool(
        samples: [M3WarmM3aPoolSample],
        latencyClass: BackendLatencyClass
    ) -> M3WarmM3aPoolGradeResult {
        let warmSamples = samples.filter { !$0.coldStart && $0.m3aSpeechEndToFirstActionMs != nil }
        let axValues = warmSamples.filter { !$0.imageAttached }.compactMap(\.m3aSpeechEndToFirstActionMs)
        let roiValues = warmSamples.filter { $0.imageAttached }.compactMap(\.m3aSpeechEndToFirstActionMs)

        let axLimits = warmM3aThresholdsMs(for: latencyClass, imageAttached: false)
        let roiLimits = warmM3aThresholdsMs(for: latencyClass, imageAttached: true)

        let axStats = computePercentilesMs(axValues)
        let roiStats = computePercentilesMs(roiValues)
        var failures: [String] = []

        if axValues.isEmpty && roiValues.isEmpty {
            failures.append("Warm M3a pool is empty (0 warm voice-action samples)")
        }

        if let p50 = axStats.p50Ms, p50 > axLimits.p50Ms {
            failures.append(String(format: "Warm AX M3a p50 %.1f ms > %.1f ms (%@)", p50, axLimits.p50Ms, latencyClass.rawValue))
        }
        if let p95 = axStats.p95Ms, p95 > axLimits.p95Ms {
            failures.append(String(format: "Warm AX M3a p95 %.1f ms > %.1f ms (%@)", p95, axLimits.p95Ms, latencyClass.rawValue))
        }
        if let p50 = roiStats.p50Ms, p50 > roiLimits.p50Ms {
            failures.append(String(format: "Warm ROI M3a p50 %.1f ms > %.1f ms (%@)", p50, roiLimits.p50Ms, latencyClass.rawValue))
        }
        if let p95 = roiStats.p95Ms, p95 > roiLimits.p95Ms {
            failures.append(String(format: "Warm ROI M3a p95 %.1f ms > %.1f ms (%@)", p95, roiLimits.p95Ms, latencyClass.rawValue))
        }

        return M3WarmM3aPoolGradeResult(
            latencyClass: latencyClass.rawValue,
            warmM3aAXSampleCount: axValues.count,
            warmM3aROISampleCount: roiValues.count,
            warmAXP50Ms: axStats.p50Ms,
            warmAXP95Ms: axStats.p95Ms,
            warmROIP50Ms: roiStats.p50Ms,
            warmROIP95Ms: roiStats.p95Ms,
            axThresholdP50Ms: axLimits.p50Ms,
            axThresholdP95Ms: axLimits.p95Ms,
            roiThresholdP50Ms: roiLimits.p50Ms,
            roiThresholdP95Ms: roiLimits.p95Ms,
            failureReasons: failures
        )
    }

    public static func computePercentilesMs(_ values: [Double]) -> (p50Ms: Double?, p95Ms: Double?, maxMs: Double?) {
        guard !values.isEmpty else {
            return (nil, nil, nil)
        }
        let sorted = values.sorted()
        let p50 = sorted[nearestRankIndex(percentile: 0.50, count: sorted.count)]
        let p95 = sorted[nearestRankIndex(percentile: 0.95, count: sorted.count)]
        return (p50, p95, sorted.last)
    }

    public static func computePercentilesNs(_ values: [UInt64]) -> (p50Ns: UInt64?, p95Ns: UInt64?, maxNs: UInt64?) {
        guard !values.isEmpty else {
            return (nil, nil, nil)
        }
        let sorted = values.sorted()
        let p50 = sorted[nearestRankIndex(percentile: 0.50, count: sorted.count)]
        let p95 = sorted[nearestRankIndex(percentile: 0.95, count: sorted.count)]
        return (p50, p95, sorted.last)
    }

    private static func nearestRankIndex(percentile: Double, count: Int) -> Int {
        guard count > 1 else { return 0 }
        let rank = Int(ceil(percentile * Double(count)))
        return min(max(rank - 1, 0), count - 1)
    }

    private static func foldCurlyQuotes(in text: String) -> String {
        text
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{02BC}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
    }

    private static func isASCIIAlphaNumeric(_ ch: Character) -> Bool {
        guard ch.unicodeScalars.count == 1, let s = ch.unicodeScalars.first else {
            return false
        }
        return (s.value >= 0x30 && s.value <= 0x39)
            || (s.value >= 0x41 && s.value <= 0x5A)
            || (s.value >= 0x61 && s.value <= 0x7A)
    }

    private static func containsASCIIAlphabet(_ text: String) -> Bool {
        text.unicodeScalars.contains { s in
            (s.value >= 0x41 && s.value <= 0x5A) || (s.value >= 0x61 && s.value <= 0x7A)
        }
    }

    private static func containsContiguousWordSequence(_ needle: [String], in haystack: [String]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else {
            return false
        }
        let maxStart = haystack.count - needle.count
        for start in 0...maxStart {
            if Array(haystack[start..<(start + needle.count)]) == needle {
                return true
            }
        }
        return false
    }
}

// MARK: - Sealed M3 Suite Manifest & Sealer (§5.4 #3–#4)

public struct M3ColdWarmMetricSummaryMs: Sendable, Equatable, Codable {
    public var coldMs: Double?
    public var warmP50Ms: Double?
    public var warmP95Ms: Double?

    public init(coldMs: Double? = nil, warmP50Ms: Double? = nil, warmP95Ms: Double? = nil) {
        self.coldMs = coldMs
        self.warmP50Ms = warmP50Ms
        self.warmP95Ms = warmP95Ms
    }
}

public struct M3CutoffDistributionSummaryNs: Sendable, Equatable, Codable {
    public var sampleCount: Int
    public var p50Ns: UInt64
    public var p95Ns: UInt64
    public var maxNs: UInt64

    public init(sampleCount: Int, p50Ns: UInt64, p95Ns: UInt64, maxNs: UInt64) {
        self.sampleCount = sampleCount
        self.p50Ns = p50Ns
        self.p95Ns = p95Ns
        self.maxNs = maxNs
    }
}

public struct M3LatencyAndAccuracySummary: Sendable, Equatable, Codable {
    public var s1FirstVolatileMs: M3ColdWarmMetricSummaryMs
    public var s1CalibrationDeferralNote: String
    public var postAudioFlushMs: M3ColdWarmMetricSummaryMs
    public var m1SpeechToGuideMs: M3ColdWarmMetricSummaryMs
    public var m2aSpeechToPreviewMs: M3ColdWarmMetricSummaryMs
    public var m2bSpeechToFirstActionMs: M3ColdWarmMetricSummaryMs
    public var m3aSpeechEndToFirstActionAXMs: M3ColdWarmMetricSummaryMs
    public var m3aSpeechEndToFirstActionROIMs: M3ColdWarmMetricSummaryMs
    public var m3bSpeechEndToDoneMs: M3ColdWarmMetricSummaryMs
    public var ttsBargeInCutoffLatencyNs: M3CutoffDistributionSummaryNs
    public var m8aJaCER: Double
    public var m8aJaNormalizedCharCount: Int
    public var m8aEnCER: Double
    public var m8aEnNormalizedCharCount: Int
    public var m8aNegationSurvivalCount: Int
    public var m8aNegationExpectedCount: Int

    public init(
        s1FirstVolatileMs: M3ColdWarmMetricSummaryMs = M3ColdWarmMetricSummaryMs(),
        s1CalibrationDeferralNote: String = "Q-M3-2 owner-calibration deferral ([Re-derive M0]; the M0 baseline 1104.268 ms)",
        postAudioFlushMs: M3ColdWarmMetricSummaryMs = M3ColdWarmMetricSummaryMs(),
        m1SpeechToGuideMs: M3ColdWarmMetricSummaryMs = M3ColdWarmMetricSummaryMs(),
        m2aSpeechToPreviewMs: M3ColdWarmMetricSummaryMs = M3ColdWarmMetricSummaryMs(),
        m2bSpeechToFirstActionMs: M3ColdWarmMetricSummaryMs = M3ColdWarmMetricSummaryMs(),
        m3aSpeechEndToFirstActionAXMs: M3ColdWarmMetricSummaryMs = M3ColdWarmMetricSummaryMs(),
        m3aSpeechEndToFirstActionROIMs: M3ColdWarmMetricSummaryMs = M3ColdWarmMetricSummaryMs(),
        m3bSpeechEndToDoneMs: M3ColdWarmMetricSummaryMs = M3ColdWarmMetricSummaryMs(),
        ttsBargeInCutoffLatencyNs: M3CutoffDistributionSummaryNs,
        m8aJaCER: Double,
        m8aJaNormalizedCharCount: Int = M3SpeechCorpusGenerator.canonicalJaNormalizedCharacterCount,
        m8aEnCER: Double,
        m8aEnNormalizedCharCount: Int = M3SpeechCorpusGenerator.canonicalEnNormalizedCharacterCount,
        m8aNegationSurvivalCount: Int,
        m8aNegationExpectedCount: Int = M3SpeechCorpusGenerator.canonicalNegationMarkerUtteranceCount
    ) {
        self.s1FirstVolatileMs = s1FirstVolatileMs
        self.s1CalibrationDeferralNote = s1CalibrationDeferralNote
        self.postAudioFlushMs = postAudioFlushMs
        self.m1SpeechToGuideMs = m1SpeechToGuideMs
        self.m2aSpeechToPreviewMs = m2aSpeechToPreviewMs
        self.m2bSpeechToFirstActionMs = m2bSpeechToFirstActionMs
        self.m3aSpeechEndToFirstActionAXMs = m3aSpeechEndToFirstActionAXMs
        self.m3aSpeechEndToFirstActionROIMs = m3aSpeechEndToFirstActionROIMs
        self.m3bSpeechEndToDoneMs = m3bSpeechEndToDoneMs
        self.ttsBargeInCutoffLatencyNs = ttsBargeInCutoffLatencyNs
        self.m8aJaCER = m8aJaCER
        self.m8aJaNormalizedCharCount = m8aJaNormalizedCharCount
        self.m8aEnCER = m8aEnCER
        self.m8aEnNormalizedCharCount = m8aEnNormalizedCharCount
        self.m8aNegationSurvivalCount = m8aNegationSurvivalCount
        self.m8aNegationExpectedCount = m8aNegationExpectedCount
    }
}

public struct M3SuiteManifest: Sendable, Equatable, Codable {
    public static let canonical18ScreenshotRelativePaths: [String] = [
        "screenshots/t1a-voice-explain-overlay.png",
        "screenshots/t1b-voice-volatile-correction-hud.png",
        "screenshots/t1b-voice-corrected-bar-right.png",
        "screenshots/t2-phase1-candidate-preview-ring.png",
        "screenshots/t2-negation-preview-cleared.png",
        "screenshots/t2-note-completed-not-deleted.png",
        "screenshots/t3-voice-all5-shapes-and-swatch.png",
        "screenshots/t3-voice-post-spoken-clear-draft-intact.png",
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
    ]

    public static let canonical7AppBundleIdentifiers: [String: String] = [
        "Skydive.app": "app.skydive.macos",
        "SkydiveGridFixture.app": "app.skydive.grid-fixture",
        "SkydiveChartFixture.app": "app.skydive.chart-fixture",
        "SkydiveEditorFixture.app": "app.skydive.editor-fixture",
        "SkydiveCanvasFixture.app": "app.skydive.canvas-fixture",
        "SkydiveNoteFixtureA.app": "app.skydive.note-fixture-a",
        "SkydiveNoteFixtureB.app": "app.skydive.note-fixture-b"
    ]

    public var schemaVersion: String
    public var suiteRunID: String
    public var startedAt: String
    public var completedAt: String
    public var gitCommitSHA: String
    public var gitTreeDirty: Bool
    public var skydiveAppBundleCDHash: String
    public var packagedAppBundleIDs: [String: String]
    public var fixtureBinarySHA256s: [String: String]
    public var macOSVersion: String
    public var macOSBuild: String
    public var swiftVersion: String
    public var foundationModelsMacroPluginSHA256: String?
    public var activeVisionModelIdentifier: String
    public var activeBackendLatencyClass: String
    public var appleFMAvailability: String
    public var installedSpeechLocales: [String]
    public var m0BaselineJSONSHA256: String
    public var m2BaselineManifestSHA256: String
    public var hostUserCustomInstructionsSHA256Before: String
    public var hostUserCustomInstructionsSHA256After: String
    public var m10TotalDefinedRows: Int
    public var m10MilestoneReachableRows: Int
    public var m10ExactMatchCount: Int
    public var liveMicTapChunksDuringEval: UInt64
    public var ttsNonVacuousBargeInTrialCount: Int
    /// Observed count of warm AX/OCR `M3a` voice-action records (never hardcoded to 43; Advisory #1).
    public var warmM3aAXSampleCount: Int
    /// Observed count of warm ROI+OCR `M3a` voice-action records (never hardcoded to 43; Advisory #1).
    public var warmM3aROISampleCount: Int
    public var latencyAndAccuracySummary: M3LatencyAndAccuracySummary
    public var containsHostHomePath: Bool
    public var artifacts: [M2ArtifactFileDigest]

    public init(
        schemaVersion: String = "3.0.0",
        suiteRunID: String,
        startedAt: String,
        completedAt: String,
        gitCommitSHA: String,
        gitTreeDirty: Bool,
        skydiveAppBundleCDHash: String,
        packagedAppBundleIDs: [String: String] = M3SuiteManifest.canonical7AppBundleIdentifiers,
        fixtureBinarySHA256s: [String: String],
        macOSVersion: String = "27.2.1",
        macOSBuild: String = "26B131",
        swiftVersion: String = "6.4.2",
        foundationModelsMacroPluginSHA256: String? = nil,
        activeVisionModelIdentifier: String,
        activeBackendLatencyClass: String,
        appleFMAvailability: String,
        installedSpeechLocales: [String],
        m0BaselineJSONSHA256: String,
        m2BaselineManifestSHA256: String,
        hostUserCustomInstructionsSHA256Before: String,
        hostUserCustomInstructionsSHA256After: String,
        m10TotalDefinedRows: Int = 21,
        m10MilestoneReachableRows: Int = 19,
        m10ExactMatchCount: Int = 19,
        liveMicTapChunksDuringEval: UInt64 = 0,
        ttsNonVacuousBargeInTrialCount: Int = 20,
        warmM3aAXSampleCount: Int,
        warmM3aROISampleCount: Int,
        latencyAndAccuracySummary: M3LatencyAndAccuracySummary,
        containsHostHomePath: Bool = false,
        artifacts: [M2ArtifactFileDigest]
    ) {
        self.schemaVersion = schemaVersion
        self.suiteRunID = ScratchWorkspace.sanitizeArtifactString(suiteRunID)
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.gitCommitSHA = gitCommitSHA
        self.gitTreeDirty = gitTreeDirty
        self.skydiveAppBundleCDHash = skydiveAppBundleCDHash
        self.packagedAppBundleIDs = packagedAppBundleIDs
        self.fixtureBinarySHA256s = fixtureBinarySHA256s
        self.macOSVersion = macOSVersion
        self.macOSBuild = macOSBuild
        self.swiftVersion = swiftVersion
        self.foundationModelsMacroPluginSHA256 = foundationModelsMacroPluginSHA256
        self.activeVisionModelIdentifier = ScratchWorkspace.sanitizeArtifactString(activeVisionModelIdentifier)
        self.activeBackendLatencyClass = activeBackendLatencyClass
        self.appleFMAvailability = appleFMAvailability
        self.installedSpeechLocales = installedSpeechLocales.sorted()
        self.m0BaselineJSONSHA256 = m0BaselineJSONSHA256
        self.m2BaselineManifestSHA256 = m2BaselineManifestSHA256
        self.hostUserCustomInstructionsSHA256Before = hostUserCustomInstructionsSHA256Before
        self.hostUserCustomInstructionsSHA256After = hostUserCustomInstructionsSHA256After
        self.m10TotalDefinedRows = m10TotalDefinedRows
        self.m10MilestoneReachableRows = m10MilestoneReachableRows
        self.m10ExactMatchCount = m10ExactMatchCount
        self.liveMicTapChunksDuringEval = liveMicTapChunksDuringEval
        self.ttsNonVacuousBargeInTrialCount = ttsNonVacuousBargeInTrialCount
        self.warmM3aAXSampleCount = warmM3aAXSampleCount
        self.warmM3aROISampleCount = warmM3aROISampleCount
        self.latencyAndAccuracySummary = latencyAndAccuracySummary
        self.containsHostHomePath = containsHostHomePath
        self.artifacts = artifacts
    }
}

public enum M3SuiteManifestSealer {
    public static func sha256Hex(of data: Data) -> String {
        M2SuiteManifestSealer.sha256Hex(of: data)
    }

    public static func sha256HexOfFile(at fileURL: URL) throws -> (byteCount: Int, sha256: String) {
        try M2SuiteManifestSealer.sha256HexOfFile(at: fileURL)
    }

    public static func formatISO8601UTC(_ date: Date) -> String {
        M2SuiteManifestSealer.formatISO8601UTC(date)
    }

    /// Reuses `M2EvalRuntimeHelpers.resolveContainedRelativeFileURL` directly so symlink escapes,
    /// `..` traversal, absolute paths, `~`, and host home paths fail closed identically across M2 and M3.
    public static func makeArtifactDigest(
        evalDirectoryURL: URL,
        relativePath: String
    ) throws -> M2ArtifactFileDigest {
        let targetURL: URL
        do {
            targetURL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
                in: evalDirectoryURL,
                relativePath: relativePath
            )
        } catch let m2Err as M2EvidenceError {
            switch m2Err {
            case .unredactedHostHomePathDetected(let ctx):
                throw M3EvidenceError.unredactedHostHomePathDetected(context: ctx)
            default:
                throw M3EvidenceError.manifestVerificationFailed(m2Err.localizedDescription)
            }
        }

        var st = Darwin.stat()
        guard Darwin.lstat(targetURL.path, &st) == 0 else {
            throw M3EvidenceError.manifestVerificationFailed("Missing artifact file '\(relativePath)'")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw M3EvidenceError.manifestVerificationFailed("Artifact '\(relativePath)' is not a regular file")
        }

        let data = try Data(contentsOf: targetURL)
        guard !data.isEmpty else {
            throw M3EvidenceError.manifestVerificationFailed("Artifact '\(relativePath)' is empty (0 bytes)")
        }
        let hash = sha256Hex(of: data)
        let ext = targetURL.pathExtension.lowercased()
        let recordCount: Int?
        if ext == "jsonl" {
            guard let text = String(data: data, encoding: .utf8) else {
                throw M3EvidenceError.manifestVerificationFailed("Artifact '\(relativePath)' is not valid UTF-8")
            }
            if ScratchWorkspace.containsHostHomePath(text) {
                throw M3EvidenceError.unredactedHostHomePathDetected(context: relativePath)
            }
            recordCount = text.split(separator: "\n", omittingEmptySubsequences: true).count
        } else if ext == "log" {
            guard let text = String(data: data, encoding: .utf8) else {
                throw M3EvidenceError.manifestVerificationFailed("Log artifact '\(relativePath)' is not valid UTF-8")
            }
            if ScratchWorkspace.containsHostHomePath(text) {
                throw M3EvidenceError.unredactedHostHomePathDetected(context: relativePath)
            }
            recordCount = nil
        } else {
            recordCount = nil
        }

        return M2ArtifactFileDigest(
            relativePath: relativePath,
            byteCount: data.count,
            sha256: hash,
            recordCount: recordCount
        )
    }

    @discardableResult
    public static func seal(
        evalDirectoryURL: URL,
        suiteRunID: String,
        startedAt: Date,
        completedAt: Date = Date(),
        gitCommitSHA: String,
        gitTreeDirty: Bool,
        allowDirtyDevRun: Bool = false,
        skydiveAppBundleCDHash: String,
        packagedAppBundleIDs: [String: String] = M3SuiteManifest.canonical7AppBundleIdentifiers,
        fixtureBinarySHA256s: [String: String],
        macOSVersion: String = "27.2.1",
        macOSBuild: String = "26B131",
        swiftVersion: String = "6.4.2",
        foundationModelsMacroPluginSHA256: String? = nil,
        activeVisionModelIdentifier: String,
        activeBackendLatencyClass: String,
        appleFMAvailability: String,
        installedSpeechLocales: [String],
        m0BaselineJSONSHA256: String,
        m2BaselineManifestSHA256: String,
        hostUserCustomInstructionsSHA256Before: String,
        hostUserCustomInstructionsSHA256After: String,
        m10TotalDefinedRows: Int = 21,
        m10MilestoneReachableRows: Int = 19,
        m10ExactMatchCount: Int = 19,
        liveMicTapChunksDuringEval: UInt64 = 0,
        ttsNonVacuousBargeInTrialCount: Int = 20,
        warmM3aAXSampleCount: Int,
        warmM3aROISampleCount: Int,
        latencyAndAccuracySummary: M3LatencyAndAccuracySummary,
        artifactRelativePaths: [String],
        requireAll18Screenshots: Bool = false
    ) throws -> (manifest: M3SuiteManifest, manifestURL: URL) {
        if gitTreeDirty && !allowDirtyDevRun {
            throw M3EvidenceError.manifestVerificationFailed(
                "Refusing to seal Gate G3 manifest with gitTreeDirty == true (pass --allow-dirty-dev-run only for non-gate diagnostics)"
            )
        }
        guard hostUserCustomInstructionsSHA256Before == hostUserCustomInstructionsSHA256After else {
            throw M3EvidenceError.manifestVerificationFailed(
                "Host user custom-instructions.json mutated during evaluation (before=\(hostUserCustomInstructionsSHA256Before), after=\(hostUserCustomInstructionsSHA256After))"
            )
        }
        guard liveMicTapChunksDuringEval == 0 else {
            throw M3EvidenceError.manifestVerificationFailed(
                "liveMicTapChunksDuringEval must be 0 in .pcmEvaluationOnly mode (got \(liveMicTapChunksDuringEval))"
            )
        }
        guard m10TotalDefinedRows == 21 && m10MilestoneReachableRows == 19 && m10ExactMatchCount == 19 else {
            throw M3EvidenceError.manifestVerificationFailed(
                "M10 reachable row invariant failed (expected 19/19 exact matches of 21 rows, got \(m10ExactMatchCount)/\(m10MilestoneReachableRows) of \(m10TotalDefinedRows))"
            )
        }
        if latencyAndAccuracySummary.ttsBargeInCutoffLatencyNs.sampleCount > 0,
           latencyAndAccuracySummary.ttsBargeInCutoffLatencyNs.maxNs >= TTSUtteranceRequest.maxBargeInCutoffNanoseconds {
            throw M3EvidenceError.manifestVerificationFailed(
                "TTS barge-in cutoff max \(latencyAndAccuracySummary.ttsBargeInCutoffLatencyNs.maxNs) ns >= 30_000_000 ns ceiling"
            )
        }
        guard warmM3aAXSampleCount >= 0, warmM3aROISampleCount >= 0 else {
            throw M3EvidenceError.manifestVerificationFailed("Warm M3a sample counts cannot be negative")
        }

        if requireAll18Screenshots {
            let pathSet = Set(artifactRelativePaths)
            for requiredScreenshot in M3SuiteManifest.canonical18ScreenshotRelativePaths {
                guard pathSet.contains(requiredScreenshot) else {
                    throw M3EvidenceError.manifestVerificationFailed(
                        "Missing required M3 visual proof screenshot '\(requiredScreenshot)'"
                    )
                }
            }
        }

        let orderedUniquePaths = Array(Set(artifactRelativePaths)).sorted()
        var digests: [M2ArtifactFileDigest] = []
        digests.reserveCapacity(orderedUniquePaths.count)
        for relPath in orderedUniquePaths {
            digests.append(
                try makeArtifactDigest(
                    evalDirectoryURL: evalDirectoryURL,
                    relativePath: relPath
                )
            )
        }

        let manifest = M3SuiteManifest(
            suiteRunID: suiteRunID,
            startedAt: formatISO8601UTC(startedAt),
            completedAt: formatISO8601UTC(completedAt),
            gitCommitSHA: gitCommitSHA,
            gitTreeDirty: gitTreeDirty,
            skydiveAppBundleCDHash: skydiveAppBundleCDHash,
            packagedAppBundleIDs: packagedAppBundleIDs,
            fixtureBinarySHA256s: fixtureBinarySHA256s,
            macOSVersion: macOSVersion,
            macOSBuild: macOSBuild,
            swiftVersion: swiftVersion,
            foundationModelsMacroPluginSHA256: foundationModelsMacroPluginSHA256,
            activeVisionModelIdentifier: activeVisionModelIdentifier,
            activeBackendLatencyClass: activeBackendLatencyClass,
            appleFMAvailability: appleFMAvailability,
            installedSpeechLocales: installedSpeechLocales,
            m0BaselineJSONSHA256: m0BaselineJSONSHA256,
            m2BaselineManifestSHA256: m2BaselineManifestSHA256,
            hostUserCustomInstructionsSHA256Before: hostUserCustomInstructionsSHA256Before,
            hostUserCustomInstructionsSHA256After: hostUserCustomInstructionsSHA256After,
            m10TotalDefinedRows: m10TotalDefinedRows,
            m10MilestoneReachableRows: m10MilestoneReachableRows,
            m10ExactMatchCount: m10ExactMatchCount,
            liveMicTapChunksDuringEval: liveMicTapChunksDuringEval,
            ttsNonVacuousBargeInTrialCount: ttsNonVacuousBargeInTrialCount,
            warmM3aAXSampleCount: warmM3aAXSampleCount,
            warmM3aROISampleCount: warmM3aROISampleCount,
            latencyAndAccuracySummary: latencyAndAccuracySummary,
            containsHostHomePath: false,
            artifacts: digests
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var encoded = try encoder.encode(manifest)
        encoded.append(0x0A)

        guard let encodedText = String(data: encoded, encoding: .utf8),
              !ScratchWorkspace.containsHostHomePath(encodedText) else {
            throw M3EvidenceError.unredactedHostHomePathDetected(context: "m3-suite-manifest.json")
        }

        let manifestURL = evalDirectoryURL
            .standardizedFileURL
            .appendingPathComponent("m3-suite-manifest.json", isDirectory: false)
        try FileManager.default.createDirectory(
            at: evalDirectoryURL.standardizedFileURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        try encoded.write(to: manifestURL, options: .atomic)
        _ = Darwin.chmod(manifestURL.path, mode_t(0o600))
        return (manifest, manifestURL)
    }

    public static func verifySealedManifest(
        at manifestURL: URL,
        evalDirectoryURL: URL,
        allowDirtyDevRun: Bool = false
    ) throws -> M3SuiteManifest {
        let rawManifestData = try Data(contentsOf: manifestURL)
        guard let rawManifestText = String(data: rawManifestData, encoding: .utf8) else {
            throw M3EvidenceError.manifestVerificationFailed("Manifest is not valid UTF-8")
        }
        if ScratchWorkspace.containsHostHomePath(rawManifestText) {
            throw M3EvidenceError.unredactedHostHomePathDetected(context: "m3-suite-manifest.json")
        }

        let manifest = try JSONDecoder().decode(M3SuiteManifest.self, from: rawManifestData)
        guard manifest.containsHostHomePath == false else {
            throw M3EvidenceError.manifestVerificationFailed("Manifest containsHostHomePath flag is true")
        }
        if manifest.gitTreeDirty && !allowDirtyDevRun {
            throw M3EvidenceError.manifestVerificationFailed("Manifest has gitTreeDirty == true")
        }
        guard manifest.hostUserCustomInstructionsSHA256Before == manifest.hostUserCustomInstructionsSHA256After else {
            throw M3EvidenceError.manifestVerificationFailed("Host user custom-instructions.json hash mismatch in manifest")
        }
        guard manifest.liveMicTapChunksDuringEval == 0 else {
            throw M3EvidenceError.manifestVerificationFailed("Manifest liveMicTapChunksDuringEval != 0")
        }

        for expected in manifest.artifacts {
            let recomputed = try makeArtifactDigest(
                evalDirectoryURL: evalDirectoryURL,
                relativePath: expected.relativePath
            )
            guard recomputed == expected else {
                throw M3EvidenceError.manifestVerificationFailed(
                    "Digest mismatch on '\(expected.relativePath)' (expected sha256=\(expected.sha256) bytes=\(expected.byteCount), got sha256=\(recomputed.sha256) bytes=\(recomputed.byteCount))"
                )
            }
        }
        return manifest
    }
}

// MARK: - Shared M3 Fixture Discovery, Non-Prompting Preflight & Existential Runtime Helpers

public enum M3FixtureExecutableLocator {
    public static func resolveNoteFixtureExecutable(
        persona: String = "A",
        overrideURL: URL? = nil
    ) throws -> URL {
        let upper = persona.uppercased() == "B" ? "B" : "A"
        let bundleName = "SkydiveNoteFixture\(upper)"
        if let overrideURL {
            if let resolved = normalizeBundleOrBinary(at: overrideURL, executableName: "SkydiveNoteFixture") {
                return resolved
            }
            throw NSError(
                domain: "M3FixtureExecutableLocator",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Explicit --note-fixture-path (\(upper)) is not executable"]
            )
        }

        for dir in searchDirectories() {
            let personaBundle = dir.appendingPathComponent("\(bundleName).app", isDirectory: true)
            if let resolved = normalizeBundleOrBinary(at: personaBundle, executableName: "SkydiveNoteFixture") {
                return resolved
            }
            let directBin = dir.appendingPathComponent("SkydiveNoteFixture", isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: directBin.path) {
                return directBin
            }
        }

        throw NSError(
            domain: "M3FixtureExecutableLocator",
            code: 2,
            userInfo: [
                NSLocalizedDescriptionKey: "Could not locate \(bundleName).app or SkydiveNoteFixture binary; run Scripts/package-adhoc-apps.sh --require-all-m3-apps first"
            ]
        )
    }

    public static func resolvePackagedAppBundleURL(
        bundleFileName: String,
        overrideExecutableOrBundleURL: URL? = nil
    ) -> URL? {
        if let override = overrideExecutableOrBundleURL?.standardizedFileURL {
            if override.pathExtension == "app" && FileManager.default.fileExists(atPath: override.path) {
                return override
            }
            var cursor = override.deletingLastPathComponent()
            for _ in 0..<4 {
                if cursor.pathExtension == "app" && FileManager.default.fileExists(atPath: cursor.path) {
                    return cursor
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }
                cursor = parent
            }
        }
        for dir in searchDirectories() {
            let candidate = dir.appendingPathComponent(bundleFileName, isDirectory: true).standardizedFileURL
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    private static func normalizeBundleOrBinary(at url: URL, executableName: String) -> URL? {
        let std = url.standardizedFileURL
        if std.pathExtension == "app" {
            if let execURL = Bundle(url: std)?.executableURL,
               FileManager.default.isExecutableFile(atPath: execURL.path) {
                return execURL
            }
            let fallback = std.appendingPathComponent("Contents/MacOS/\(executableName)", isDirectory: false)
            return FileManager.default.isExecutableFile(atPath: fallback.path) ? fallback : nil
        }
        return FileManager.default.isExecutableFile(atPath: std.path) ? std : nil
    }

    private static func searchDirectories() -> [URL] {
        var dirs: [URL] = []
        let mainBundleURL = Bundle.main.bundleURL.standardizedFileURL
        if mainBundleURL.pathExtension == "app" {
            dirs.append(mainBundleURL.deletingLastPathComponent())
            dirs.append(mainBundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true))
            dirs.append(mainBundleURL.appendingPathComponent("Contents/MacOS", isDirectory: true))
        } else {
            dirs.append(mainBundleURL)
        }
        if let arg0 = CommandLine.arguments.first {
            let execDir = URL(fileURLWithPath: arg0, isDirectory: false)
                .standardizedFileURL
                .deletingLastPathComponent()
            if !dirs.contains(execDir) {
                dirs.append(execDir)
            }
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        for rel in [
            ".build/adhoc-apps",
            ".build/out/Products/Debug",
            ".build/arm64-apple-macosx/release",
            ".build/release",
            ".build/arm64-apple-macosx/debug",
            ".build/debug"
        ] {
            let candidate = cwd.appendingPathComponent(rel, isDirectory: true).standardizedFileURL
            if !dirs.contains(candidate) {
                dirs.append(candidate)
            }
        }
        return dirs
    }
}

public struct M3SpeechAndTCCPreflightReport: Sendable, Equatable, Codable {
    public var screenRecordingGranted: Bool
    public var accessibilityTrusted: Bool
    public var microphoneAuthorized: Bool
    public var speechTranscriberAvailable: Bool
    public var jaJPInstalled: Bool
    public var enUSInstalled: Bool

    public init(
        screenRecordingGranted: Bool,
        accessibilityTrusted: Bool,
        microphoneAuthorized: Bool,
        speechTranscriberAvailable: Bool,
        jaJPInstalled: Bool,
        enUSInstalled: Bool
    ) {
        self.screenRecordingGranted = screenRecordingGranted
        self.accessibilityTrusted = accessibilityTrusted
        self.microphoneAuthorized = microphoneAuthorized
        self.speechTranscriberAvailable = speechTranscriberAvailable
        self.jaJPInstalled = jaJPInstalled
        self.enUSInstalled = enUSInstalled
    }

    public var isAllReady: Bool {
        screenRecordingGranted
            && accessibilityTrusted
            && microphoneAuthorized
            && speechTranscriberAvailable
            && jaJPInstalled
            && enUSInstalled
    }
}

public enum M3EvalRuntimeHelpers {
    public static let perSubTaskTimeoutMilliseconds: Int = M2EvalRuntimeHelpers.perSubTaskTimeoutMilliseconds // 45,000 ms
    public static let liveGateLatencyClassEnvKey = "SKYDIVE_LIVE_GATE_LATENCY_CLASS"

    public static func resolveLatencyClass(
        defaultBackendClass: BackendLatencyClass,
        environment: [String: String]
    ) throws -> BackendLatencyClass {
        guard let rawValue = environment[liveGateLatencyClassEnvKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawValue.isEmpty else {
            return defaultBackendClass
        }
        guard let resolved = BackendLatencyClass(rawValue: rawValue) else {
            let validValues = BackendLatencyClass.allCases.map(\.rawValue).joined(separator: ", ")
            throw M3EvidenceError.manifestVerificationFailed(
                "Invalid \(liveGateLatencyClassEnvKey)='\(ScratchWorkspace.sanitizeArtifactString(rawValue))' (expected one of: \(validValues))"
            )
        }
        return resolved
    }

    /// Non-prompting TCC + on-device `SpeechTranscriber` asset check (`0` OS prompts; `M3_PLAN.md` §5.3.5 #2).
    public static func collectNonPromptingSpeechAndTCCPreflight() async -> M3SpeechAndTCCPreflightReport {
        let screenRec = CGPreflightScreenCaptureAccess()
        let axTrusted = AXIsProcessTrusted()
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let micAuthorized = (micStatus == .authorized)
        let transcriberAvailable = SpeechTranscriber.isAvailable
        let installedLocales = await SpeechTranscriber.installedLocales
        let jaInstalled = containsInstalledLanguagePrefix("ja", in: installedLocales)
        let enInstalled = containsInstalledLanguagePrefix("en", in: installedLocales)

        return M3SpeechAndTCCPreflightReport(
            screenRecordingGranted: screenRec,
            accessibilityTrusted: axTrusted,
            microphoneAuthorized: micAuthorized,
            speechTranscriberAvailable: transcriberAvailable,
            jaJPInstalled: jaInstalled,
            enUSInstalled: enInstalled
        )
    }

    private static func containsInstalledLanguagePrefix(_ prefix: String, in locales: [Locale]) -> Bool {
        let lower = prefix.lowercased()
        return locales.contains { loc in
            let id = loc.identifier.lowercased()
            return id == lower || id.hasPrefix("\(lower)_") || id.hasPrefix("\(lower)-")
        }
    }

    @MainActor
    public static func verifyCanonicalHUDStateLabels(
        expectedState: SessionState,
        session: any SessionCoordinating
    ) async -> Bool {
        await session.flushPendingCoordinatorCommands()
        guard session.sessionState == expectedState else {
            return false
        }
        let presentation = session.statePresentation
        let expectedPresentation = SessionStatePresentation.resolve(
            for: expectedState,
            modality: session.inputModality
        )
        let expectedBanner = SessionStateBannerDescriptor.resolve(
            for: expectedState,
            modality: session.inputModality,
            quotaOrLimitNotice: session.lastQuotaOrLimitNotice
        )
        return presentation == expectedPresentation
            && presentation.hudPill == expectedPresentation.hudPill
            && presentation.inlineBannerTitle == expectedBanner?.title
    }

    /// verifies all `19 of 21` `DESIGN.md` §6.2 rows reachable through Milestone 3 against `SessionStatePresentation.resolve`.
    public static func verifyAll19M3ReachableM10PresentationRows() -> (matchedCount: Int, totalReachable: Int) {
        let reachableCases: [(SessionState, InputModality, String, String?)] = [
            (.idle, .text, "Idle", nil),
            (.listening, .voice, "Listening", nil),
            (.muted, .voice, "Muted", nil),
            (.thinking, .voice, "Thinking", nil),
            (.acting, .voice, "Acting", nil),
            (.stopped, .voice, "Stopped", nil),
            (.paused(.manualTakeover), .text, "Paused: Takeover", "Manual input detected \u{2014} task paused."),
            (.paused(.modelChanged), .text, "Paused: Model Changed", "Model changed \u{2014} review destination, then resume."),
            (.paused(.visionUnsupported), .text, "Paused: Vision Unsupported", "Selected Model Has No Image Input (Visual Step Blocked)"),
            (.paused(.modelUnavailable(.modelNotReady)), .text, "Paused: Model Unavailable", "Apple Foundation Model Not Ready (modelNotReady)"),
            (.paused(.modelUnavailable(.appleIntelligenceNotEnabled)), .text, "Paused: Model Unavailable", "Apple Intelligence Disabled (appleIntelligenceNotEnabled)"),
            (.paused(.modelUnavailable(.deviceNotEligible)), .text, "Paused: Model Unavailable", "Mac Not Eligible for On-Device Model (deviceNotEligible)"),
            (.paused(.modelUnavailable(.runtimeMissingOrInvalid)), .text, "Paused: Model Unavailable", "Selected Runtime Unavailable, Unsigned, or Uncontainable"),
            (.paused(.authRequired), .text, "Paused: Sign-In Required", "Authentication Required or Expired"),
            (.paused(.quotaOrRateLimited), .voice, "Paused: Limit Reached", "Rate or Plan Quota Limit Reached (Mic & Task Paused)"),
            (.paused(.permissionRevoked(.microphone)), .voice, "Paused: Permission Needed", "Microphone Access Required"),
            (.paused(.networkError), .text, "Paused: Network Error", "Connection Failed (No Fallback Performed)"),
            (.paused(.speechAssetMissing(localeIdentifier: "ja_JP")), .voice, "Paused: Speech Pack Needed", "On-Device Speech Pack Required (ja_JP)"),
            (.paused(.targetAmbiguousOrStalled), .text, "Paused: Needs Guidance", "Target Ambiguous or Unchanged After Retry")
        ]

        var matched = 0
        for (state, modality, expectedPill, expectedBanner) in reachableCases {
            let resolved = SessionStatePresentation.resolve(for: state, modality: modality)
            if resolved.hudPill == expectedPill && resolved.inlineBannerTitle == expectedBanner {
                matched += 1
            }
        }
        return (matched, reachableCases.count)
    }

    @MainActor
    public static func waitForFrontmostApplication(
        pid: Int32,
        timeoutMilliseconds: Int = 1_500
    ) async {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
            return
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(max(10, timeoutMilliseconds)))
        while !Task.isCancelled && clock.now < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                return
            }
            _ = NSRunningApplication(processIdentifier: pid)?.activate()
            try? await clock.sleep(for: .milliseconds(10), tolerance: .zero)
        }
    }

    @MainActor
    public static func runTurnBounded(
        timeoutMilliseconds: Int = perSubTaskTimeoutMilliseconds,
        session: any SessionCoordinating,
        operation: @MainActor () async throws -> Void
    ) async -> (timedOut: Bool, elapsedMilliseconds: Int, thrownErrorDescription: String?) {
        let startTicks = MonotonicTime.nowTicks()
        let timeoutState = OSAllocatedUnfairLock(initialState: false)
        var capturedError: String?

        let watchdog = Task { @MainActor in
            let clock = ContinuousClock()
            try? await clock.sleep(for: .milliseconds(max(1, timeoutMilliseconds)), tolerance: .zero)
            guard !Task.isCancelled else { return }
            timeoutState.withLock { $0 = true }
            session.stopSession()
        }

        do {
            try await operation()
        } catch {
            capturedError = ScratchWorkspace.sanitizeArtifactString(error.localizedDescription)
        }
        watchdog.cancel()

        let didTimeOut = timeoutState.withLock { $0 }
        let elapsedMs = Int(MonotonicTime.elapsedMilliseconds(from: startTicks, to: MonotonicTime.nowTicks()).rounded())
        return (didTimeOut, didTimeOut ? timeoutMilliseconds : max(1, elapsedMs), capturedError)
    }

    /// Waits for `session.sessionState` to settle out of `.thinking` / `.acting` after a voice or text turn begins.
    @MainActor
    public static func waitForTurnToSettle(
        session: any SessionCoordinating,
        previousInspectorTurnID: UUID?,
        timeoutMilliseconds: Int = 35_000
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(max(50, timeoutMilliseconds)))
        var observedTurnActivity = false

        while clock.now < deadline {
            await session.flushPendingCoordinatorCommands()
            let state = session.sessionState
            let latestInspectorID = session.turnInspectorEntries.last?.turnID

            if state == .thinking || state == .acting {
                observedTurnActivity = true
            } else if latestInspectorID != nil && latestInspectorID != previousInspectorTurnID {
                observedTurnActivity = true
            }

            if observedTurnActivity && state != .thinking && state != .acting {
                return true
            }
            try? await clock.sleep(for: .milliseconds(15), tolerance: .zero)
        }
        return false
    }

    public static func hostUserCustomInstructionsFileURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Skydive/custom-instructions.json", isDirectory: false)
            .standardizedFileURL
    }

    public static func sha256OrAbsent(at fileURL: URL) -> String {
        var st = Darwin.stat()
        guard Darwin.lstat(fileURL.path, &st) == 0 else {
            return "ABSENT"
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              let data = try? Data(contentsOf: fileURL) else {
            return "NON_REGULAR"
        }
        return M3SuiteManifestSealer.sha256Hex(of: data)
    }

    public static func posixModeOctalString(at fileURL: URL) -> String? {
        var st = Darwin.stat()
        guard Darwin.lstat(fileURL.path, &st) == 0 else {
            return nil
        }
        return String(format: "%04o", Int(st.st_mode & 0o777))
    }

    public static func countSpokenUnits(in text: String, localeIdentifier: String) -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        if localeIdentifier.lowercased().hasPrefix("en") {
            return trimmed.split(whereSeparator: \.isWhitespace).count
        }
        return trimmed.filter { !$0.isWhitespace }.count
    }
}
