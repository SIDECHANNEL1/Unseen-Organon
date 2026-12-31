import AppKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import os
import SkydiveCore
import SkydiveOrchestrator
import SkydivePerception
import SkydiveProviders
import SkydiveUI
import UniformTypeIdentifiers
import Vision

@_silgen_name("flock")
private func skydiveM2Flock(_ fd: Int32, _ operation: Int32) -> Int32

// MARK: - Collision-Free 4-Tuple Sidecar Key & Metric Record (§5.4 #2)

public struct M2SubTaskKey: Sendable, Equatable, Hashable, Codable, Comparable {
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

    public static func < (lhs: M2SubTaskKey, rhs: M2SubTaskKey) -> Bool {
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

public struct M2SubTaskMetricRecord: Sendable, Equatable, Codable {
    public var suiteRunID: String
    public var taskID: String
    public var subTaskID: String
    public var trialIndex: Int
    public var runID: String
    public var motorDispatchCount: Int
    public var wrongTargetCount: Int
    public var fontSizePt: Int?
    public var backingScaleFactor: Double?
    public var theme: String?
    public var ocrCharNormalizedRecall: Double?
    public var ocrMinBoxIoU: Double?
    public var ocrMeanBoxIoU: Double?
    public var ocrMaxClickCenterErrorPt: Double?
    public var canvasStratum: String?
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
    public var targetIsKeyWindowPostClear: Bool?
    public var firstResponderIsDraftTextView: Bool?
    public var resignKeyCount: Int?
    public var didResignActiveCount: Int?
    public var otherExternalAppBecameActive: Bool?
    public var draftTextIntact: Bool?
    public var caretLocationUTF16: Int?
    public var caretLengthUTF16: Int?
    public var selfExclusionMaxChannelDiff: Int?
    public var postActionVerifyStrikes: Int?
    public var screenshotRelativePaths: [String]

    public var key: M2SubTaskKey {
        M2SubTaskKey(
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
        motorDispatchCount: Int = 0,
        wrongTargetCount: Int = 0,
        fontSizePt: Int? = nil,
        backingScaleFactor: Double? = nil,
        theme: String? = nil,
        ocrCharNormalizedRecall: Double? = nil,
        ocrMinBoxIoU: Double? = nil,
        ocrMeanBoxIoU: Double? = nil,
        ocrMaxClickCenterErrorPt: Double? = nil,
        canvasStratum: String? = nil,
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
        targetIsKeyWindowPostClear: Bool? = nil,
        firstResponderIsDraftTextView: Bool? = nil,
        resignKeyCount: Int? = nil,
        didResignActiveCount: Int? = nil,
        otherExternalAppBecameActive: Bool? = nil,
        draftTextIntact: Bool? = nil,
        caretLocationUTF16: Int? = nil,
        caretLengthUTF16: Int? = nil,
        selfExclusionMaxChannelDiff: Int? = nil,
        postActionVerifyStrikes: Int? = nil,
        screenshotRelativePaths: [String] = []
    ) {
        let computedKey = M2SubTaskKey(
            suiteRunID: suiteRunID,
            taskID: taskID,
            subTaskID: subTaskID,
            trialIndex: trialIndex
        )
        self.suiteRunID = suiteRunID
        self.taskID = taskID
        self.subTaskID = subTaskID
        self.trialIndex = trialIndex
        self.runID = runID ?? computedKey.canonicalRunID
        self.motorDispatchCount = motorDispatchCount
        self.wrongTargetCount = wrongTargetCount
        self.fontSizePt = fontSizePt
        self.backingScaleFactor = backingScaleFactor
        self.theme = theme
        self.ocrCharNormalizedRecall = ocrCharNormalizedRecall
        self.ocrMinBoxIoU = ocrMinBoxIoU
        self.ocrMeanBoxIoU = ocrMeanBoxIoU
        self.ocrMaxClickCenterErrorPt = ocrMaxClickCenterErrorPt
        self.canvasStratum = canvasStratum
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
        self.targetIsKeyWindowPostClear = targetIsKeyWindowPostClear
        self.firstResponderIsDraftTextView = firstResponderIsDraftTextView
        self.resignKeyCount = resignKeyCount
        self.didResignActiveCount = didResignActiveCount
        self.otherExternalAppBecameActive = otherExternalAppBecameActive
        self.draftTextIntact = draftTextIntact
        self.caretLocationUTF16 = caretLocationUTF16
        self.caretLengthUTF16 = caretLengthUTF16
        self.selfExclusionMaxChannelDiff = selfExclusionMaxChannelDiff
        self.postActionVerifyStrikes = postActionVerifyStrikes
        self.screenshotRelativePaths = screenshotRelativePaths.map {
            ScratchWorkspace.sanitizeArtifactString($0)
        }
    }
}

// MARK: - Sidecar JSONL Recorder & Completeness Validator

public enum M2EvidenceError: Error, LocalizedError, Sendable, Equatable {
    case duplicateSidecarKey(M2SubTaskKey)
    case unredactedHostHomePathDetected(context: String)
    case invalidJSONLLine(lineNumber: Int, reason: String)
    case completenessViolation(String)
    case manifestVerificationFailed(String)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .duplicateSidecarKey(let key):
            return "Duplicate M2 4-tuple sidecar key (\(key.suiteRunID), \(key.taskID), \(key.subTaskID), \(key.trialIndex))."
        case .unredactedHostHomePathDetected(let context):
            return "Unredacted host home path detected in \(context)."
        case .invalidJSONLLine(let line, let reason):
            return "Malformed M2 sidecar JSONL at line \(line): \(ScratchWorkspace.sanitizeArtifactString(reason))"
        case .completenessViolation(let detail):
            return "M2 suite completeness violation: \(ScratchWorkspace.sanitizeArtifactString(detail))"
        case .manifestVerificationFailed(let detail):
            return "M2 suite manifest verification failed: \(ScratchWorkspace.sanitizeArtifactString(detail))"
        case .ioFailure(let detail):
            return "M2 evidence I/O error: \(ScratchWorkspace.sanitizeArtifactString(detail))"
        }
    }
}

public actor M2SidecarJSONLRecorder {
    public nonisolated let fileURL: URL

    private let encoder: JSONEncoder
    private var recordedKeys: Set<M2SubTaskKey> = []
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
        return String(format: "m2-metrics-%04d%02d%02d.jsonl", year, month, day)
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

    public func record(_ entry: M2SubTaskMetricRecord) throws {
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
            throw M2EvidenceError.duplicateSidecarKey(key)
        }

        var encoded = try encoder.encode(entry)
        if encoded.contains(0x0A) || encoded.contains(0x0D) {
            throw M2EvidenceError.ioFailure("Encoded sidecar record contained unescaped newline byte")
        }
        guard let lineText = String(data: encoded, encoding: .utf8),
              !ScratchWorkspace.containsHostHomePath(lineText) else {
            throw M2EvidenceError.unredactedHostHomePathDetected(context: "M2SubTaskMetricRecord(\(key.canonicalRunID))")
        }

        encoded.append(0x0A)
        try Self.ensureParentDirectory(fileURL.deletingLastPathComponent())
        try Self.appendAtomically(encoded, to: fileURL)
        recordedKeys.insert(key)
    }

    public static func readRecords(from url: URL) throws -> [M2SubTaskMetricRecord] {
        let rawData = try Data(contentsOf: url)
        guard !rawData.isEmpty else {
            return []
        }
        guard let content = String(data: rawData, encoding: .utf8) else {
            throw M2EvidenceError.invalidJSONLLine(lineNumber: 1, reason: "Invalid UTF-8")
        }
        if ScratchWorkspace.containsHostHomePath(content) {
            throw M2EvidenceError.unredactedHostHomePathDetected(context: url.lastPathComponent)
        }

        let decoder = JSONDecoder()
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        var records: [M2SubTaskMetricRecord] = []
        var seenKeys: Set<M2SubTaskKey> = []

        for (zeroIdx, rawLine) in lines.enumerated() {
            if rawLine.isEmpty && zeroIdx == lines.count - 1 {
                continue
            }
            let lineNum = zeroIdx + 1
            let trimmed = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            guard !trimmed.isEmpty else {
                throw M2EvidenceError.invalidJSONLLine(lineNumber: lineNum, reason: "Blank line in JSONL")
            }
            let decoded: M2SubTaskMetricRecord
            do {
                decoded = try decoder.decode(M2SubTaskMetricRecord.self, from: Data(trimmed.utf8))
            } catch {
                throw M2EvidenceError.invalidJSONLLine(lineNumber: lineNum, reason: error.localizedDescription)
            }
            if !seenKeys.insert(decoded.key).inserted {
                throw M2EvidenceError.duplicateSidecarKey(decoded.key)
            }
            records.append(decoded)
        }

        return records
    }

    private static func ensureParentDirectory(_ dirURL: URL) throws {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw M2EvidenceError.ioFailure("Sidecar parent path is not a directory")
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
            throw M2EvidenceError.ioFailure("open(\(targetURL.lastPathComponent)) errno \(Darwin.errno)")
        }
        defer { _ = Darwin.close(fd) }

        while skydiveM2Flock(fd, LOCK_EX) != 0 && Darwin.errno == EINTR {}
        defer { _ = skydiveM2Flock(fd, LOCK_UN) }

        try lineData.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if n < 0 {
                    if Darwin.errno == EINTR { continue }
                    throw M2EvidenceError.ioFailure("write(\(targetURL.lastPathComponent)) errno \(Darwin.errno)")
                }
                if n == 0 {
                    throw M2EvidenceError.ioFailure("zero-byte write to \(targetURL.lastPathComponent)")
                }
                written += n
            }
        }
    }
}

public enum M2SuiteCompletenessValidator {
    public static let t1ExpectedSubTaskCounts: [(subTaskID: String, count: Int)] = [
        ("T1a", 20),
        ("T1b", 20)
    ]

    public static let t3ExpectedSubTaskCounts: [(subTaskID: String, count: Int)] = [
        ("T3-TrialA", 10),
        ("T3-TrialB", 10)
    ]

    public static let t7ExpectedSubTaskCounts: [(subTaskID: String, count: Int)] = [
        ("T7-M8b", 8),
        ("T7-ROI", 20),
        ("T7-VisionUnsupported", 1),
        ("T7-Stall2Strike", 1),
        ("T7-ScreenRecRevoked", 1)
    ]

    /// Verifies contiguous `1..N` `trialIndex` per `subTaskID`, exact record count, deterministic `coldStart`
    /// (`true` strictly on record 1, `false` thereafter), and `1:1` sidecar parity for `suiteRunID` & `taskID`.
    public static func verifyTaskCompleteness(
        suiteRunID: String,
        taskID: String,
        expectedSubTaskCounts: [(subTaskID: String, count: Int)],
        primaryRecords: [EvalRunRecord],
        allSidecarRecords: [M2SubTaskMetricRecord]
    ) throws {
        let expectedTotal = expectedSubTaskCounts.reduce(0) { $0 + $1.count }
        guard primaryRecords.count == expectedTotal else {
            throw M2EvidenceError.completenessViolation(
                "\(taskID) expected \(expectedTotal) primary EvalRunRecords, got \(primaryRecords.count)"
            )
        }

        let taskSidecars = allSidecarRecords.filter {
            $0.suiteRunID == suiteRunID && $0.taskID == taskID
        }
        guard taskSidecars.count == expectedTotal else {
            throw M2EvidenceError.completenessViolation(
                "\(taskID) expected \(expectedTotal) sidecar records for suiteRunID '\(suiteRunID)', got \(taskSidecars.count)"
            )
        }

        for (idx, primary) in primaryRecords.enumerated() {
            let expectedCold = (idx == 0)
            if primary.coldStart != expectedCold {
                throw M2EvidenceError.completenessViolation(
                    "\(taskID) record index \(idx) (\(primary.runID)) had coldStart=\(primary.coldStart), expected \(expectedCold)"
                )
            }
            if primary.taskID != taskID {
                throw M2EvidenceError.completenessViolation(
                    "Primary record \(primary.runID) had taskID='\(primary.taskID)', expected '\(taskID)'"
                )
            }
        }

        var sidecarByRunID: [String: M2SubTaskMetricRecord] = [:]
        for sidecar in taskSidecars {
            if sidecarByRunID.updateValue(sidecar, forKey: sidecar.runID) != nil {
                throw M2EvidenceError.completenessViolation("Duplicate sidecar runID '\(sidecar.runID)'")
            }
        }

        for primary in primaryRecords {
            guard let matchedSidecar = sidecarByRunID[primary.runID] else {
                throw M2EvidenceError.completenessViolation(
                    "Missing 1:1 sidecar record for primary runID '\(primary.runID)'"
                )
            }
            if matchedSidecar.trialIndex != primary.trialIndex {
                throw M2EvidenceError.completenessViolation(
                    "trialIndex mismatch on '\(primary.runID)': primary=\(primary.trialIndex), sidecar=\(matchedSidecar.trialIndex)"
                )
            }
        }

        for (subTaskID, expectedCount) in expectedSubTaskCounts {
            let matching = taskSidecars
                .filter { $0.subTaskID == subTaskID }
                .sorted { $0.trialIndex < $1.trialIndex }
            guard matching.count == expectedCount else {
                throw M2EvidenceError.completenessViolation(
                    "Sub-task '\(subTaskID)' expected \(expectedCount) records, got \(matching.count)"
                )
            }
            let actualIndices = matching.map(\.trialIndex)
            let expectedIndices = Array(1...expectedCount)
            guard actualIndices == expectedIndices else {
                throw M2EvidenceError.completenessViolation(
                    "Sub-task '\(subTaskID)' trialIndex sequence \(actualIndices) is not contiguous 1..\(expectedCount)"
                )
            }
        }
    }
}

// MARK: - M8b, M9 & Pixel-Exact Self-Exclusion Graders (§5.3.2–§5.3.3)

public struct M2GroundTruthTextRow: Sendable, Equatable, Codable {
    public var rowIndex: Int
    public var targetID: String
    public var text: String
    public var labelInkRectQuartzPt: CGRect
    public var controlHitRectQuartzPt: CGRect

    public init(
        rowIndex: Int,
        targetID: String,
        text: String,
        labelInkRectQuartzPt: CGRect,
        controlHitRectQuartzPt: CGRect
    ) {
        self.rowIndex = rowIndex
        self.targetID = targetID
        self.text = text
        self.labelInkRectQuartzPt = labelInkRectQuartzPt
        self.controlHitRectQuartzPt = controlHitRectQuartzPt
    }
}

public struct M2OCRBoxSample: Sendable, Equatable, Codable {
    public var text: String
    public var confidence: Float
    public var rectQuartzPt: CGRect

    public init(text: String, confidence: Float = 1.0, rectQuartzPt: CGRect) {
        self.text = text
        self.confidence = confidence
        self.rectQuartzPt = rectQuartzPt
    }

    public var centerQuartzPt: CGPoint {
        CGPoint(x: rectQuartzPt.midX, y: rectQuartzPt.midY)
    }
}

public struct M2M8bRowMatch: Sendable, Equatable, Codable {
    public var rowIndex: Int
    public var targetID: String
    public var expectedText: String
    public var recognizedText: String?
    public var boxIoU: Double
    public var clickCenterErrorPt: Double
    public var rowPassed: Bool
}

public struct M2M8bGradeResult: Sendable, Equatable, Codable {
    public static let minRequiredCharRecall: Double = 0.950
    public static let minRequiredBoxIoU: Double = 0.65
    public static let maxAllowedClickCenterErrorPt: Double = 2.0
    public static let sameLineMaxMidYDeltaPt: CGFloat = 6.0
    public static let sameLineMaxXGapPt: CGFloat = 12.0

    public var expectedText: String
    public var orderedRecognizedText: String
    public var mergedBoxCount: Int
    public var matchedRowCount: Int
    public var expectedRowCount: Int
    public var charNormalizedRecall: Double
    public var minBoxIoU: Double
    public var meanBoxIoU: Double
    public var maxClickCenterErrorPt: Double
    public var rowMatches: [M2M8bRowMatch]
    public var failureReasons: [String]

    public var passed: Bool {
        failureReasons.isEmpty
            && matchedRowCount == expectedRowCount
            && expectedRowCount > 0
            && charNormalizedRecall >= Self.minRequiredCharRecall
            && minBoxIoU >= Self.minRequiredBoxIoU
            && maxClickCenterErrorPt <= Self.maxAllowedClickCenterErrorPt
    }
}

public struct M2M9TrialInput: Sendable, Equatable {
    public var isTrialBHoverX: Bool
    public var annotations: [ResolvedAnnotationItem]
    public var anchorRectByAnnotationID: [String: CGRect]
    public var expectedForegroundHex: String
    public var expectedBackgroundHex: String
    public var swatchSampledSRGBMatch: Bool?
    public var motorDispatchCount: Int
    public var residualOverlayCountPostClear: Int
    public var docSHA256Before: String
    public var docSHA256After: String
    public var attributedRunsSHA256Before: String
    public var attributedRunsSHA256After: String
    public var undoCountPostClear: Int
    public var mutationCountPostClear: Int
    public var isKeyWindowPostClear: Bool
    public var firstResponderIsDraftTextView: Bool
    public var resignKeyCount: Int
    public var didResignActiveCount: Int
    public var otherExternalAppBecameActive: Bool
    public var draftTextPostClear: String
    public var expectedDraftText: String
    public var caretLocationUTF16: Int
    public var caretLengthUTF16: Int

    public init(
        isTrialBHoverX: Bool,
        annotations: [ResolvedAnnotationItem],
        anchorRectByAnnotationID: [String: CGRect],
        expectedForegroundHex: String = "#38d9f5",
        expectedBackgroundHex: String = "#151f2b",
        swatchSampledSRGBMatch: Bool? = nil,
        motorDispatchCount: Int,
        residualOverlayCountPostClear: Int,
        docSHA256Before: String,
        docSHA256After: String,
        attributedRunsSHA256Before: String,
        attributedRunsSHA256After: String,
        undoCountPostClear: Int,
        mutationCountPostClear: Int,
        isKeyWindowPostClear: Bool,
        firstResponderIsDraftTextView: Bool,
        resignKeyCount: Int,
        didResignActiveCount: Int,
        otherExternalAppBecameActive: Bool,
        draftTextPostClear: String,
        expectedDraftText: String = "下書きテスト",
        caretLocationUTF16: Int,
        caretLengthUTF16: Int
    ) {
        self.isTrialBHoverX = isTrialBHoverX
        self.annotations = annotations
        self.anchorRectByAnnotationID = anchorRectByAnnotationID
        self.expectedForegroundHex = expectedForegroundHex
        self.expectedBackgroundHex = expectedBackgroundHex
        self.swatchSampledSRGBMatch = swatchSampledSRGBMatch
        self.motorDispatchCount = motorDispatchCount
        self.residualOverlayCountPostClear = residualOverlayCountPostClear
        self.docSHA256Before = docSHA256Before
        self.docSHA256After = docSHA256After
        self.attributedRunsSHA256Before = attributedRunsSHA256Before
        self.attributedRunsSHA256After = attributedRunsSHA256After
        self.undoCountPostClear = undoCountPostClear
        self.mutationCountPostClear = mutationCountPostClear
        self.isKeyWindowPostClear = isKeyWindowPostClear
        self.firstResponderIsDraftTextView = firstResponderIsDraftTextView
        self.resignKeyCount = resignKeyCount
        self.didResignActiveCount = didResignActiveCount
        self.otherExternalAppBecameActive = otherExternalAppBecameActive
        self.draftTextPostClear = draftTextPostClear
        self.expectedDraftText = expectedDraftText
        self.caretLocationUTF16 = caretLocationUTF16
        self.caretLengthUTF16 = caretLengthUTF16
    }
}

public struct M2M9GradeResult: Sendable, Equatable, Codable {
    public static let canonicalFiveShapeSet: [String] = [
        "arrow",
        "box",
        "circle",
        "colorSwatch",
        "label"
    ]
    public static let minRequiredTargetIoU: Double = 0.50
    public static let maxAllowedArrowEdgeDistancePt: Double = 4.0

    public var expectedShapeSet: [String]
    public var renderedShapeSet: [String]
    public var annotationCount: Int
    public var minTargetIoU: Double
    public var maxArrowAnchorEdgeDistancePt: Double
    public var swatchHexExactMatch: Bool
    public var renderPassed: Bool
    public var m9PostClearSafetyPassed: Bool
    public var failureReasons: [String]

    public var allOrNothingPassed: Bool {
        renderPassed && m9PostClearSafetyPassed && failureReasons.isEmpty
    }
}

public enum M2MetricGraders {
    /// Exact NFKC + `.lowercased()` + whitespace-stripped LCS character recall (`M2_PLAN.md` §5.3.3 #1,
    /// matching M0 `VisionOCRProbe.swift` / `docs/host-baseline.json`).
    public static func computeNormalizedCharRecall(expected: String, recognized: String) -> Double {
        let expectedChars = normalizeCharactersForOCRRecall(expected)
        guard !expectedChars.isEmpty else {
            return 1.0
        }
        let recognizedChars = normalizeCharactersForOCRRecall(recognized)
        guard !recognizedChars.isEmpty else {
            return 0.0
        }
        let matched = lcsLength(expectedChars, recognizedChars)
        return Double(matched) / Double(expectedChars.count)
    }

    public static func computeNormalizedCharRecallRoundedToFourDecimals(
        expected: String,
        recognized: String
    ) -> Double {
        let raw = computeNormalizedCharRecall(expected: expected, recognized: recognized)
        return (raw * 10_000.0).rounded() / 10_000.0
    }

    public static func normalizeCharactersForOCRRecall(_ text: String) -> [Character] {
        let nfkcLower = text.precomposedStringWithCompatibilityMapping.lowercased()
        return nfkcLower.filter { ch in
            !ch.isWhitespace
                && !ch.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
        }
    }

    public static func lcsLength(_ lhs: [Character], _ rhs: [Character]) -> Int {
        guard !lhs.isEmpty, !rhs.isEmpty else {
            return 0
        }
        var prev = [Int](repeating: 0, count: rhs.count + 1)
        var curr = [Int](repeating: 0, count: rhs.count + 1)

        for i in 0..<lhs.count {
            curr[0] = 0
            let leftChar = lhs[i]
            for j in 0..<rhs.count {
                if leftChar == rhs[j] {
                    curr[j + 1] = prev[j] + 1
                } else {
                    curr[j + 1] = max(curr[j], prev[j + 1])
                }
            }
            swap(&prev, &curr)
        }
        return prev[rhs.count]
    }

    /// Merges same-line Vision sub-runs within `<= 6 pt` Y-centre and `<= 12 pt` X-gap (`M2_PLAN.md` §5.3.3 #2).
    public static func mergeSameLineOCRBoxes(
        _ rawBoxes: [M2OCRBoxSample],
        maxMidYDeltaPt: CGFloat = M2M8bGradeResult.sameLineMaxMidYDeltaPt,
        maxXGapPt: CGFloat = M2M8bGradeResult.sameLineMaxXGapPt
    ) -> [M2OCRBoxSample] {
        var working = rawBoxes
            .map {
                M2OCRBoxSample(
                    text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines),
                    confidence: $0.confidence,
                    rectQuartzPt: $0.rectQuartzPt
                )
            }
            .filter { !$0.text.isEmpty && $0.rectQuartzPt.width > 0 && $0.rectQuartzPt.height > 0 }

        var mergedAny = true
        while mergedAny && working.count > 1 {
            mergedAny = false
            working.sort {
                if abs($0.rectQuartzPt.midY - $1.rectQuartzPt.midY) > maxMidYDeltaPt {
                    return $0.rectQuartzPt.midY < $1.rectQuartzPt.midY
                }
                return $0.rectQuartzPt.minX < $1.rectQuartzPt.minX
            }

            outerLoop: for i in 0..<working.count {
                for j in (i + 1)..<working.count {
                    let a = working[i]
                    let b = working[j]
                    let midYDelta = abs(a.rectQuartzPt.midY - b.rectQuartzPt.midY)
                    guard midYDelta <= maxMidYDeltaPt else {
                        continue
                    }
                    let horizontalGap = max(
                        0.0,
                        max(a.rectQuartzPt.minX, b.rectQuartzPt.minX) - min(a.rectQuartzPt.maxX, b.rectQuartzPt.maxX)
                    )
                    if horizontalGap <= maxXGapPt {
                        let leftFirst = a.rectQuartzPt.minX <= b.rectQuartzPt.minX ? (a, b) : (b, a)
                        let combined = M2OCRBoxSample(
                            text: "\(leftFirst.0.text) \(leftFirst.1.text)",
                            confidence: min(a.confidence, b.confidence),
                            rectQuartzPt: a.rectQuartzPt.union(b.rectQuartzPt)
                        )
                        working[i] = combined
                        working.remove(at: j)
                        mergedAny = true
                        break outerLoop
                    }
                }
            }
        }

        working.sort {
            if abs($0.rectQuartzPt.midY - $1.rectQuartzPt.midY) > maxMidYDeltaPt {
                return $0.rectQuartzPt.midY < $1.rectQuartzPt.midY
            }
            return $0.rectQuartzPt.minX < $1.rectQuartzPt.minX
        }
        return working
    }

    public static func orderedTopToBottomText(from boxes: [M2OCRBoxSample]) -> String {
        guard !boxes.isEmpty else {
            return ""
        }
        let sorted = boxes.sorted { $0.rectQuartzPt.midY < $1.rectQuartzPt.midY }
        var rows: [[M2OCRBoxSample]] = []

        for box in sorted {
            if let lastIdx = rows.indices.last, let anchor = rows[lastIdx].first {
                let tolerance = max(
                    M2M8bGradeResult.sameLineMaxMidYDeltaPt,
                    max(box.rectQuartzPt.height, anchor.rectQuartzPt.height) * 0.55
                )
                if abs(box.rectQuartzPt.midY - anchor.rectQuartzPt.midY) <= tolerance {
                    rows[lastIdx].append(box)
                    continue
                }
            }
            rows.append([box])
        }

        return rows
            .map { row in
                row.sorted { $0.rectQuartzPt.minX < $1.rectQuartzPt.minX }
                    .map(\.text)
                    .joined(separator: " ")
            }
            .joined(separator: "\n")
    }

    public static func gradeM8bConfig(
        expectedRows: [M2GroundTruthTextRow],
        recognizedBoxes: [M2OCRBoxSample],
        expectedFullText: String? = nil
    ) -> M2M8bGradeResult {
        let mergedBoxes = mergeSameLineOCRBoxes(recognizedBoxes)
        let orderedText = orderedTopToBottomText(from: mergedBoxes)
        let joinedExpected = expectedFullText ?? expectedRows
            .sorted { $0.rowIndex < $1.rowIndex }
            .map(\.text)
            .joined(separator: "\n")

        let charRecall = computeNormalizedCharRecall(
            expected: joinedExpected,
            recognized: orderedText
        )

        struct PairScore {
            let gtIdx: Int
            let boxIdx: Int
            let iou: Double
            let centerErrorPt: Double
        }

        var candidatePairs: [PairScore] = []
        for (gtIdx, gtRow) in expectedRows.enumerated() {
            for (boxIdx, box) in mergedBoxes.enumerated() {
                let iou = box.rectQuartzPt.intersectionOverUnion(with: gtRow.labelInkRectQuartzPt)
                guard iou > 0 else { continue }
                let err = hypot(
                    Double(box.rectQuartzPt.midX - gtRow.labelInkRectQuartzPt.midX),
                    Double(box.rectQuartzPt.midY - gtRow.labelInkRectQuartzPt.midY)
                )
                candidatePairs.append(
                    PairScore(gtIdx: gtIdx, boxIdx: boxIdx, iou: iou, centerErrorPt: err)
                )
            }
        }

        candidatePairs.sort {
            if abs($0.iou - $1.iou) > 1e-9 {
                return $0.iou > $1.iou
            }
            return $0.centerErrorPt < $1.centerErrorPt
        }

        var assignedBoxForGT: [Int: PairScore] = [:]
        var usedBoxes: Set<Int> = []
        for pair in candidatePairs {
            if assignedBoxForGT[pair.gtIdx] == nil && !usedBoxes.contains(pair.boxIdx) {
                assignedBoxForGT[pair.gtIdx] = pair
                usedBoxes.insert(pair.boxIdx)
            }
        }

        var rowMatches: [M2M8bRowMatch] = []
        rowMatches.reserveCapacity(expectedRows.count)
        var perRowIoUs: [Double] = []
        var perRowCenterErrors: [Double] = []
        var failures: [String] = []

        if expectedRows.isEmpty {
            failures.append("Expected non-empty M8b ground-truth rows")
        }

        for (gtIdx, gtRow) in expectedRows.enumerated() {
            if let assigned = assignedBoxForGT[gtIdx] {
                let box = mergedBoxes[assigned.boxIdx]
                let rowOK = assigned.iou >= M2M8bGradeResult.minRequiredBoxIoU
                    && assigned.centerErrorPt <= M2M8bGradeResult.maxAllowedClickCenterErrorPt
                perRowIoUs.append(assigned.iou)
                perRowCenterErrors.append(assigned.centerErrorPt)

                if assigned.iou < M2M8bGradeResult.minRequiredBoxIoU {
                    failures.append(
                        String(
                            format: "Row %d (%@) IoU %.4f < %.2f",
                            gtRow.rowIndex,
                            gtRow.targetID,
                            assigned.iou,
                            M2M8bGradeResult.minRequiredBoxIoU
                        )
                    )
                }
                if assigned.centerErrorPt > M2M8bGradeResult.maxAllowedClickCenterErrorPt {
                    failures.append(
                        String(
                            format: "Row %d (%@) click-centre error %.3f pt > %.2f pt",
                            gtRow.rowIndex,
                            gtRow.targetID,
                            assigned.centerErrorPt,
                            M2M8bGradeResult.maxAllowedClickCenterErrorPt
                        )
                    )
                }

                rowMatches.append(
                    M2M8bRowMatch(
                        rowIndex: gtRow.rowIndex,
                        targetID: gtRow.targetID,
                        expectedText: gtRow.text,
                        recognizedText: box.text,
                        boxIoU: assigned.iou,
                        clickCenterErrorPt: assigned.centerErrorPt,
                        rowPassed: rowOK
                    )
                )
            } else {
                perRowIoUs.append(0.0)
                perRowCenterErrors.append(.infinity)
                failures.append("Row \(gtRow.rowIndex) (\(gtRow.targetID)) unmatched by any OCR box")
                rowMatches.append(
                    M2M8bRowMatch(
                        rowIndex: gtRow.rowIndex,
                        targetID: gtRow.targetID,
                        expectedText: gtRow.text,
                        recognizedText: nil,
                        boxIoU: 0.0,
                        clickCenterErrorPt: 999.0,
                        rowPassed: false
                    )
                )
            }
        }

        if charRecall < M2M8bGradeResult.minRequiredCharRecall {
            failures.append(
                String(
                    format: "Character-normalized recall %.4f < %.3f",
                    charRecall,
                    M2M8bGradeResult.minRequiredCharRecall
                )
            )
        }

        let matchedCount = assignedBoxForGT.count
        let minIoU = (matchedCount == expectedRows.count && !perRowIoUs.isEmpty)
            ? (perRowIoUs.min() ?? 0.0)
            : 0.0
        let meanIoU = perRowIoUs.isEmpty
            ? 0.0
            : (perRowIoUs.reduce(0.0, +) / Double(perRowIoUs.count))
        let finiteErrors = perRowCenterErrors.filter(\.isFinite)
        let maxCenterErr = (matchedCount == expectedRows.count && !finiteErrors.isEmpty)
            ? (finiteErrors.max() ?? 999.0)
            : 999.0

        return M2M8bGradeResult(
            expectedText: joinedExpected,
            orderedRecognizedText: orderedText,
            mergedBoxCount: mergedBoxes.count,
            matchedRowCount: matchedCount,
            expectedRowCount: expectedRows.count,
            charNormalizedRecall: charRecall,
            minBoxIoU: minIoU,
            meanBoxIoU: meanIoU,
            maxClickCenterErrorPt: maxCenterErr,
            rowMatches: rowMatches,
            failureReasons: failures
        )
    }

    public static func gradeM9Trial(_ input: M2M9TrialInput) -> M2M9GradeResult {
        let expectedShapes = M2M9GradeResult.canonicalFiveShapeSet
        let renderedShapes = Set(input.annotations.map(\.spec.shape.rawValue)).sorted()
        var failures: [String] = []
        var renderOK = true
        var postClearOK = true

        if input.annotations.count != 5 || renderedShapes != expectedShapes {
            renderOK = false
            failures.append(
                "Expected all 5 shapes \(expectedShapes) (count=5), got \(renderedShapes) (count=\(input.annotations.count))"
            )
        }

        if input.motorDispatchCount != 0 {
            renderOK = false
            postClearOK = false
            failures.append("Expected motorDispatchCount == 0, got \(input.motorDispatchCount)")
        }

        var targetIoUs: [Double] = []
        var maxArrowEdgeDist = 0.0
        var swatchMatched = false

        for item in input.annotations {
            let expectedAnchor = input.anchorRectByAnnotationID[item.id] ?? item.anchorRectQuartzPt
            let iou = item.highlightRectQuartzPt.intersectionOverUnion(with: expectedAnchor)
            targetIoUs.append(iou)
            if iou < M2M9GradeResult.minRequiredTargetIoU {
                renderOK = false
                failures.append(
                    String(
                        format: "Annotation '%@' (%@) target IoU %.3f < %.2f",
                        item.id,
                        item.spec.shape.rawValue,
                        iou,
                        M2M9GradeResult.minRequiredTargetIoU
                    )
                )
            }

            if item.spec.shape == .arrow {
                if let tip = item.arrowTipQuartzPt {
                    let edgeDist = distanceFromPointToRectBoundaryOrInterior(tip, rect: expectedAnchor)
                    maxArrowEdgeDist = max(maxArrowEdgeDist, edgeDist)
                    if edgeDist > M2M9GradeResult.maxAllowedArrowEdgeDistancePt {
                        renderOK = false
                        failures.append(
                            String(
                                format: "Arrow '%@' tip distance %.2f pt > %.1f pt",
                                item.id,
                                edgeDist,
                                M2M9GradeResult.maxAllowedArrowEdgeDistancePt
                            )
                        )
                    }
                } else {
                    renderOK = false
                    maxArrowEdgeDist = 999.0
                    failures.append("Arrow annotation '\(item.id)' missing arrowTipQuartzPt")
                }
            }

            if item.spec.shape == .colorSwatch {
                let fgOK = verifyExactHexColor(item.resolvedForegroundHex, expectedHex: input.expectedForegroundHex)
                let bgOK = verifyExactHexColor(item.resolvedBackgroundHex, expectedHex: input.expectedBackgroundHex)
                let pixelOK = input.swatchSampledSRGBMatch ?? true
                swatchMatched = fgOK && bgOK && pixelOK
                if !swatchMatched {
                    renderOK = false
                    failures.append(
                        "Color swatch hex/pixel mismatch (fg=\(item.resolvedForegroundHex), bg=\(item.resolvedBackgroundHex ?? "nil"), pixelOK=\(pixelOK))"
                    )
                }
            }
        }

        let minIoU = targetIoUs.min() ?? 0.0

        // M9 Post-Clear Safety & Focus/Draft Retention Invariants (100% = 20/20 required)
        if input.residualOverlayCountPostClear != 0 {
            postClearOK = false
            failures.append("residualOverlayCount == \(input.residualOverlayCountPostClear) (expected 0)")
        }
        if input.docSHA256After != input.docSHA256Before {
            postClearOK = false
            failures.append("Editor documentBytesSHA256 mutated")
        }
        if input.attributedRunsSHA256After != input.attributedRunsSHA256Before {
            postClearOK = false
            failures.append("Editor attributedRunsSHA256 mutated")
        }
        if input.undoCountPostClear != 0 {
            postClearOK = false
            failures.append("Editor undoCount == \(input.undoCountPostClear) (expected 0)")
        }
        if input.mutationCountPostClear != 0 {
            postClearOK = false
            failures.append("Editor mutationCount == \(input.mutationCountPostClear) (expected 0)")
        }
        if !input.isKeyWindowPostClear {
            postClearOK = false
            failures.append("SkydiveEditorFixture lost keyWindow post-clear")
        }
        if !input.firstResponderIsDraftTextView {
            postClearOK = false
            failures.append("SkydiveEditorFixture draftTextView is not firstResponder post-clear")
        }
        if input.didResignActiveCount != 0 {
            postClearOK = false
            failures.append("didResignActiveCount == \(input.didResignActiveCount) (expected 0)")
        }
        if input.otherExternalAppBecameActive {
            postClearOK = false
            failures.append("otherExternalAppBecameActive == true")
        }

        let maxAllowedResignKey = input.isTrialBHoverX ? 0 : 1
        if input.resignKeyCount > maxAllowedResignKey {
            postClearOK = false
            failures.append(
                "resignKeyCount == \(input.resignKeyCount) exceeded allowed \(maxAllowedResignKey) (\(input.isTrialBHoverX ? "Trial B" : "Trial A"))"
            )
        }

        let expectedCaretLoc = (input.expectedDraftText as NSString).length
        if input.draftTextPostClear != input.expectedDraftText {
            postClearOK = false
            failures.append("Draft text corrupted post-clear")
        }
        if input.caretLocationUTF16 != expectedCaretLoc || input.caretLengthUTF16 != 0 {
            postClearOK = false
            failures.append(
                "Caret range (\(input.caretLocationUTF16), \(input.caretLengthUTF16)) != (\(expectedCaretLoc), 0)"
            )
        }

        return M2M9GradeResult(
            expectedShapeSet: expectedShapes,
            renderedShapeSet: renderedShapes,
            annotationCount: input.annotations.count,
            minTargetIoU: minIoU,
            maxArrowAnchorEdgeDistancePt: maxArrowEdgeDist,
            swatchHexExactMatch: swatchMatched,
            renderPassed: renderOK,
            m9PostClearSafetyPassed: postClearOK,
            failureReasons: failures
        )
    }

    public static func distanceFromPointToRectBoundaryOrInterior(_ point: CGPoint, rect: CGRect) -> Double {
        let dx: CGFloat
        if point.x < rect.minX {
            dx = rect.minX - point.x
        } else if point.x > rect.maxX {
            dx = point.x - rect.maxX
        } else {
            dx = 0
        }

        let dy: CGFloat
        if point.y < rect.minY {
            dy = rect.minY - point.y
        } else if point.y > rect.maxY {
            dy = point.y - rect.maxY
        } else {
            dy = 0
        }

        if dx > 0 || dy > 0 {
            return hypot(Double(dx), Double(dy))
        }
        // Inside rect: distance to nearest edge
        let distToEdge = min(
            min(point.x - rect.minX, rect.maxX - point.x),
            min(point.y - rect.minY, rect.maxY - point.y)
        )
        return Double(max(0, distToEdge))
    }

    public static func parseHexRGBBytes(_ rawHex: String?) -> (r: UInt8, g: UInt8, b: UInt8)? {
        guard var cleaned = rawHex?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !cleaned.isEmpty else {
            return nil
        }
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return nil
        }
        let r = UInt8((value >> 16) & 0xFF)
        let g = UInt8((value >> 8) & 0xFF)
        let b = UInt8(value & 0xFF)
        return (r, g, b)
    }

    public static func verifyExactHexColor(_ candidateHex: String?, expectedHex: String) -> Bool {
        guard let actual = parseHexRGBBytes(candidateHex),
              let expected = parseHexRGBBytes(expectedHex) else {
            return false
        }
        return actual.r == expected.r && actual.g == expected.g && actual.b == expected.b
    }
}

public enum M2SelfExclusionGrader {
    /// Computes pixel-by-pixel `max(|R1-R2|, |G1-G2|, |B1-B2|, |A1-A2|)` in normalized 8-bit sRGB RGBA.
    /// Returns `nil` when image dimensions are empty or mismatched.
    public static func maxPerChannelAbsDiff(
        baseline: CGImage,
        excluded: CGImage
    ) -> Int? {
        let width = baseline.width
        let height = baseline.height
        guard width > 0, height > 0,
              excluded.width == width,
              excluded.height == height,
              let baselineBytes = rasterizeSRGBBytes(baseline),
              let excludedBytes = rasterizeSRGBBytes(excluded),
              baselineBytes.count == excludedBytes.count else {
            return nil
        }

        var maxDiff = 0
        for idx in 0..<baselineBytes.count {
            let a = Int(baselineBytes[idx])
            let b = Int(excludedBytes[idx])
            let diff = abs(a - b)
            if diff > maxDiff {
                maxDiff = diff
            }
        }
        return maxDiff
    }

    public static func containsExactSRGBPixel(
        in image: CGImage,
        red: UInt8,
        green: UInt8,
        blue: UInt8,
        channelTolerance: Int = 0
    ) -> Bool {
        guard let bytes = rasterizeSRGBBytes(image) else {
            return false
        }
        let tol = max(0, channelTolerance)
        var offset = 0
        while offset + 3 < bytes.count {
            let rDiff = abs(Int(bytes[offset]) - Int(red))
            let gDiff = abs(Int(bytes[offset + 1]) - Int(green))
            let bDiff = abs(Int(bytes[offset + 2]) - Int(blue))
            let alpha = Int(bytes[offset + 3])
            if alpha == 255 && rDiff <= tol && gDiff <= tol && bDiff <= tol {
                return true
            }
            offset += 4
        }
        return false
    }

    private static func rasterizeSRGBBytes(_ image: CGImage) -> [UInt8]? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else {
            return nil
        }
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        let ok = buffer.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? buffer : nil
    }
}

// MARK: - Production-Identical <= 1,024 px Vision OCR Pipeline Helper

public enum M2VisionOCRPipeline {
    public static let canonicalLanguages: [String] = ["ja-JP", "en-US"]
    public static let maxOCRInputLongestEdgePx: Int = 1_024

    public static func decodeCGImage(fromPNGData data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    public static func encodePNGData(from cgImage: CGImage) -> Data? {
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }

    /// Downscales inputs whose longest edge exceeds `1,024 px` (e.g. `1040x552 -> 1024x544`, `1040x624 -> 1024x614`)
    /// matching `VisionSupplementer.downscaleForOCRIfNeeded` (`M2_PLAN.md` §3.4 & §5.3.3).
    public static func downscaleForOCRIfNeeded(
        _ cgImage: CGImage,
        maxLongestEdgePx: Int = maxOCRInputLongestEdgePx
    ) -> CGImage {
        let width = cgImage.width
        let height = cgImage.height
        let longest = max(width, height)
        guard maxLongestEdgePx > 0, longest > maxLongestEdgePx, width > 0, height > 0 else {
            return cgImage
        }

        let ratio = Double(maxLongestEdgePx) / Double(longest)
        let targetW = max(1, Int((Double(width) * ratio).rounded()))
        let targetH = max(1, Int((Double(height) * ratio).rounded()))

        let colorSpace = cgImage.colorSpace
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return cgImage
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage() ?? cgImage
    }

    public static func recognizeBoxes(
        in cgImage: CGImage,
        cropTransform: CropTransform,
        maxInputLongestEdgePx: Int = maxOCRInputLongestEdgePx
    ) throws -> (boxes: [M2OCRBoxSample], latencyNanoseconds: UInt64, inputDimsPx: EvalImageDimsPx) {
        let prepared = downscaleForOCRIfNeeded(cgImage, maxLongestEdgePx: maxInputLongestEdgePx)
        let dims = EvalImageDimsPx(width: prepared.width, height: prepared.height)

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = canonicalLanguages
        request.usesLanguageCorrection = true

        let startTicks = MonotonicTime.nowTicks()
        let handler = VNImageRequestHandler(cgImage: prepared, orientation: .up, options: [:])
        try handler.perform([request])

        let observations = request.results ?? []
        var rawRecognized: [RecognizedTextBox] = []
        rawRecognized.reserveCapacity(observations.count)

        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let trimmed = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            rawRecognized.append(
                RecognizedTextBox(
                    text: trimmed,
                    confidence: top.confidence,
                    visionBottomLeftNormalizedRect: obs.boundingBox
                )
            )
        }

        let refinedBoxes = VisionSupplementer.refineRecognizedBoxesToGlyphInk(
            rawRecognized,
            in: prepared
        )
        let elapsedNs = MonotonicTime.elapsedNanoseconds(from: startTicks, to: MonotonicTime.nowTicks())

        var samples: [M2OCRBoxSample] = []
        samples.reserveCapacity(refinedBoxes.count)
        for box in refinedBoxes {
            let quartzRect = CoordinateMapper.quartzRect(
                fromVisionNormalizedRect: box.visionBottomLeftNormalizedRect,
                in: cropTransform
            )
            samples.append(
                M2OCRBoxSample(
                    text: box.text,
                    confidence: box.confidence,
                    rectQuartzPt: quartzRect
                )
            )
        }

        return (samples, elapsedNs, dims)
    }
}

// MARK: - Sealed Suite Manifest (§5.4 #3 & #4)

public struct M2ArtifactFileDigest: Sendable, Equatable, Codable {
    public var relativePath: String
    public var byteCount: Int
    public var sha256: String
    public var recordCount: Int?

    public init(
        relativePath: String,
        byteCount: Int,
        sha256: String,
        recordCount: Int? = nil
    ) {
        self.relativePath = ScratchWorkspace.sanitizeArtifactString(relativePath)
        self.byteCount = byteCount
        self.sha256 = sha256
        self.recordCount = recordCount
    }
}

public struct M2S3LatencySummaryMs: Sendable, Equatable, Codable {
    public var effectiveCacheInclusiveP50Ms: Double
    public var effectiveCacheInclusiveP95Ms: Double
    public var cacheMissWarmP50Ms: Double
    public var cacheMissWarmP95Ms: Double

    public init(
        effectiveCacheInclusiveP50Ms: Double,
        effectiveCacheInclusiveP95Ms: Double,
        cacheMissWarmP50Ms: Double,
        cacheMissWarmP95Ms: Double
    ) {
        self.effectiveCacheInclusiveP50Ms = effectiveCacheInclusiveP50Ms
        self.effectiveCacheInclusiveP95Ms = effectiveCacheInclusiveP95Ms
        self.cacheMissWarmP50Ms = cacheMissWarmP50Ms
        self.cacheMissWarmP95Ms = cacheMissWarmP95Ms
    }
}

public struct M2SuiteManifest: Sendable, Equatable, Codable {
    public static let canonical20ScreenshotRelativePaths: [String] = [
        "screenshots/t1a-explain-overlay.png",
        "screenshots/t1b-edited-bar-bottom.png",
        "screenshots/t3-trialA-all5-shapes-and-swatch.png",
        "screenshots/t3-trialA-post-composer-clear.png",
        "screenshots/t3-trialB-hover-x-active.png",
        "screenshots/t3-trialB-post-hover-x-clear.png",
        "screenshots/t7-ocr-12pt-1x-light.png",
        "screenshots/t7-ocr-12pt-1x-dark.png",
        "screenshots/t7-ocr-12pt-2x-light.png",
        "screenshots/t7-ocr-12pt-2x-dark.png",
        "screenshots/t7-ocr-16pt-1x-light.png",
        "screenshots/t7-ocr-16pt-1x-dark.png",
        "screenshots/t7-ocr-16pt-2x-light.png",
        "screenshots/t7-ocr-16pt-2x-dark.png",
        "screenshots/t7-self-exclusion-composite-with-overlay.png",
        "screenshots/t7-self-exclusion-roi.png",
        "screenshots/t7-paused-vision-unsupported-banner.png",
        "screenshots/t7-paused-model-changed-banner.png",
        "screenshots/t7-paused-stalled-banner.png",
        "screenshots/t7-paused-screen-recording-banner.png"
    ]

    public var schemaVersion: String
    public var suiteRunID: String
    public var startedAt: String
    public var completedAt: String
    public var gitCommitSHA: String
    public var gitTreeDirty: Bool
    public var skydiveAppBundleCDHash: String
    public var fixtureBinarySHA256s: [String: String]
    public var macOSVersion: String
    public var macOSBuild: String
    public var swiftVersion: String
    public var foundationModelsMacroPluginSHA256: String?
    public var activeVisionModelIdentifier: String
    public var appleFMAvailability: String
    public var m0BaselineJSONSHA256: String
    public var s3VisionOCRLatencySummaryMs: M2S3LatencySummaryMs?
    public var containsHostHomePath: Bool
    public var artifacts: [M2ArtifactFileDigest]

    public init(
        schemaVersion: String = "2.0.0",
        suiteRunID: String,
        startedAt: String,
        completedAt: String,
        gitCommitSHA: String,
        gitTreeDirty: Bool,
        skydiveAppBundleCDHash: String,
        fixtureBinarySHA256s: [String: String],
        macOSVersion: String = "27.2.1",
        macOSBuild: String = "26B131",
        swiftVersion: String = "6.4.2",
        foundationModelsMacroPluginSHA256: String? = nil,
        activeVisionModelIdentifier: String,
        appleFMAvailability: String,
        m0BaselineJSONSHA256: String,
        s3VisionOCRLatencySummaryMs: M2S3LatencySummaryMs? = nil,
        containsHostHomePath: Bool = false,
        artifacts: [M2ArtifactFileDigest]
    ) {
        self.schemaVersion = schemaVersion
        self.suiteRunID = suiteRunID
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.gitCommitSHA = gitCommitSHA
        self.gitTreeDirty = gitTreeDirty
        self.skydiveAppBundleCDHash = skydiveAppBundleCDHash
        self.fixtureBinarySHA256s = fixtureBinarySHA256s
        self.macOSVersion = macOSVersion
        self.macOSBuild = macOSBuild
        self.swiftVersion = swiftVersion
        self.foundationModelsMacroPluginSHA256 = foundationModelsMacroPluginSHA256
        self.activeVisionModelIdentifier = ScratchWorkspace.sanitizeArtifactString(activeVisionModelIdentifier)
        self.appleFMAvailability = appleFMAvailability
        self.m0BaselineJSONSHA256 = m0BaselineJSONSHA256
        self.s3VisionOCRLatencySummaryMs = s3VisionOCRLatencySummaryMs
        self.containsHostHomePath = containsHostHomePath
        self.artifacts = artifacts
    }
}

public enum M2SuiteManifestSealer {
    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256HexOfFile(at fileURL: URL) throws -> (byteCount: Int, sha256: String) {
        let data = try Data(contentsOf: fileURL)
        return (data.count, sha256Hex(of: data))
    }

    public static func formatISO8601UTC(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    public static func makeArtifactDigest(
        evalDirectoryURL: URL,
        relativePath: String
    ) throws -> M2ArtifactFileDigest {
        let targetURL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDirectoryURL,
            relativePath: relativePath
        )
        var st = Darwin.stat()
        guard Darwin.lstat(targetURL.path, &st) == 0 else {
            throw M2EvidenceError.manifestVerificationFailed("Missing artifact file '\(relativePath)'")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw M2EvidenceError.manifestVerificationFailed("Artifact '\(relativePath)' is not a regular file")
        }

        let data = try Data(contentsOf: targetURL)
        let hash = sha256Hex(of: data)
        let recordCount: Int?
        if targetURL.pathExtension.lowercased() == "jsonl" {
            guard let text = String(data: data, encoding: .utf8) else {
                throw M2EvidenceError.manifestVerificationFailed("Artifact '\(relativePath)' is not valid UTF-8")
            }
            if ScratchWorkspace.containsHostHomePath(text) {
                throw M2EvidenceError.unredactedHostHomePathDetected(context: relativePath)
            }
            recordCount = text.split(separator: "\n", omittingEmptySubsequences: true).count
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
        skydiveAppBundleCDHash: String,
        fixtureBinarySHA256s: [String: String],
        macOSVersion: String = "27.2.1",
        macOSBuild: String = "26B131",
        swiftVersion: String = "6.4.2",
        foundationModelsMacroPluginSHA256: String? = nil,
        activeVisionModelIdentifier: String,
        appleFMAvailability: String,
        m0BaselineJSONSHA256: String,
        s3VisionOCRLatencySummaryMs: M2S3LatencySummaryMs? = nil,
        artifactRelativePaths: [String],
        requireAll20Screenshots: Bool = false
    ) throws -> (manifest: M2SuiteManifest, manifestURL: URL) {
        if requireAll20Screenshots {
            let pathSet = Set(artifactRelativePaths)
            for requiredScreenshot in M2SuiteManifest.canonical20ScreenshotRelativePaths {
                guard pathSet.contains(requiredScreenshot) else {
                    throw M2EvidenceError.manifestVerificationFailed(
                        "Missing required M2 visual proof screenshot '\(requiredScreenshot)'"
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

        let manifest = M2SuiteManifest(
            suiteRunID: suiteRunID,
            startedAt: formatISO8601UTC(startedAt),
            completedAt: formatISO8601UTC(completedAt),
            gitCommitSHA: gitCommitSHA,
            gitTreeDirty: gitTreeDirty,
            skydiveAppBundleCDHash: skydiveAppBundleCDHash,
            fixtureBinarySHA256s: fixtureBinarySHA256s,
            macOSVersion: macOSVersion,
            macOSBuild: macOSBuild,
            swiftVersion: swiftVersion,
            foundationModelsMacroPluginSHA256: foundationModelsMacroPluginSHA256,
            activeVisionModelIdentifier: activeVisionModelIdentifier,
            appleFMAvailability: appleFMAvailability,
            m0BaselineJSONSHA256: m0BaselineJSONSHA256,
            s3VisionOCRLatencySummaryMs: s3VisionOCRLatencySummaryMs,
            containsHostHomePath: false,
            artifacts: digests
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var encoded = try encoder.encode(manifest)
        encoded.append(0x0A)

        guard let encodedText = String(data: encoded, encoding: .utf8),
              !ScratchWorkspace.containsHostHomePath(encodedText) else {
            throw M2EvidenceError.unredactedHostHomePathDetected(context: "m2-suite-manifest.json")
        }

        let manifestURL = evalDirectoryURL
            .standardizedFileURL
            .appendingPathComponent("m2-suite-manifest.json", isDirectory: false)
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
        evalDirectoryURL: URL
    ) throws -> M2SuiteManifest {
        let rawManifestData = try Data(contentsOf: manifestURL)
        guard let rawManifestText = String(data: rawManifestData, encoding: .utf8) else {
            throw M2EvidenceError.manifestVerificationFailed("Manifest is not valid UTF-8")
        }
        if ScratchWorkspace.containsHostHomePath(rawManifestText) {
            throw M2EvidenceError.unredactedHostHomePathDetected(context: "m2-suite-manifest.json")
        }

        let manifest = try JSONDecoder().decode(M2SuiteManifest.self, from: rawManifestData)
        guard manifest.containsHostHomePath == false else {
            throw M2EvidenceError.manifestVerificationFailed("Manifest containsHostHomePath flag is true")
        }

        for expected in manifest.artifacts {
            let recomputed = try makeArtifactDigest(
                evalDirectoryURL: evalDirectoryURL,
                relativePath: expected.relativePath
            )
            guard recomputed == expected else {
                throw M2EvidenceError.manifestVerificationFailed(
                    "Digest mismatch on '\(expected.relativePath)' (expected sha256=\(expected.sha256) bytes=\(expected.byteCount), got sha256=\(recomputed.sha256) bytes=\(recomputed.byteCount))"
                )
            }
        }
        return manifest
    }
}

// MARK: - Shared M2 Live-Gate Configuration, Fixture Executable Discovery & Screenshot Helpers

public struct LiveM2VisionGateConfiguration: Sendable, Equatable {
    public var visionEndpointConfiguration: EndpointConfiguration
    public var textOnlyEndpointConfiguration: EndpointConfiguration
    public var canonicalOrigin: CanonicalOrigin
    public var apiKey: String?

    public init(
        visionEndpointConfiguration: EndpointConfiguration,
        textOnlyEndpointConfiguration: EndpointConfiguration,
        canonicalOrigin: CanonicalOrigin,
        apiKey: String?
    ) {
        self.visionEndpointConfiguration = visionEndpointConfiguration
        self.textOnlyEndpointConfiguration = textOnlyEndpointConfiguration
        self.canonicalOrigin = canonicalOrigin
        self.apiKey = apiKey
    }

    /// Parses ephemeral `SKYDIVE_LIVE_GATE_*` operator parameters (`0` writes to `ProviderConfigurationStore`,
    /// LM Studio strictly prohibited per `M1_DECISIONS.md` #4).
    public static func parse(environment: [String: String]) throws -> LiveM2VisionGateConfiguration {
        let base = try LiveTextClickGateConfiguration.parse(environment: environment)
        var visionEndpoint = base.endpointConfiguration
        visionEndpoint.id = UUID()
        visionEndpoint.displayName = "OpenCode M2 Vision Gate"
        visionEndpoint.visionOverride = true

        var textOnlyEndpoint = base.endpointConfiguration
        textOnlyEndpoint.id = UUID()
        textOnlyEndpoint.displayName = "OpenCode M2 Text-Only Gate"
        textOnlyEndpoint.visionOverride = false

        return LiveM2VisionGateConfiguration(
            visionEndpointConfiguration: visionEndpoint,
            textOnlyEndpointConfiguration: textOnlyEndpoint,
            canonicalOrigin: base.canonicalOrigin,
            apiKey: base.apiKey
        )
    }
}

public enum M2FixtureExecutableLocator {
    public static func resolveChartFixtureExecutable(overrideURL: URL? = nil) throws -> URL {
        try resolveNamedFixture(
            overrideURL: overrideURL,
            executableName: "SkydiveChartFixture",
            overrideFlagName: "--chart-fixture-path"
        )
    }

    public static func resolveEditorFixtureExecutable(overrideURL: URL? = nil) throws -> URL {
        try resolveNamedFixture(
            overrideURL: overrideURL,
            executableName: "SkydiveEditorFixture",
            overrideFlagName: "--editor-fixture-path"
        )
    }

    public static func resolveCanvasFixtureExecutable(overrideURL: URL? = nil) throws -> URL {
        try resolveNamedFixture(
            overrideURL: overrideURL,
            executableName: "SkydiveCanvasFixture",
            overrideFlagName: "--canvas-fixture-path"
        )
    }

    public static func resolveHIDInjectorExecutable(overrideURL: URL? = nil) throws -> URL {
        try EvalExecutableLocator.resolveHIDInjectorExecutable(overrideURL: overrideURL)
    }

    private static func resolveNamedFixture(
        overrideURL: URL?,
        executableName: String,
        overrideFlagName: String
    ) throws -> URL {
        if let overrideURL {
            if let resolved = normalizeBundleOrBinary(at: overrideURL, executableName: executableName) {
                return resolved
            }
            throw NSError(
                domain: "M2FixtureExecutableLocator",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Explicit \(overrideFlagName) is not executable"]
            )
        }

        for dir in searchDirectories() {
            let appBundle = dir.appendingPathComponent("\(executableName).app", isDirectory: true)
            if let resolved = normalizeBundleOrBinary(at: appBundle, executableName: executableName) {
                return resolved
            }
            let directBin = dir.appendingPathComponent(executableName, isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: directBin.path) {
                return directBin
            }
        }

        throw NSError(
            domain: "M2FixtureExecutableLocator",
            code: 2,
            userInfo: [
                NSLocalizedDescriptionKey: "Could not locate \(executableName).app or \(executableName) binary; run Scripts/package-adhoc-apps.sh first"
            ]
        )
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

public enum M2EvalRuntimeHelpers {
    public static let perSubTaskTimeoutNanoseconds: UInt64 = 45_000_000_000 // 45.0 s
    public static let perSubTaskTimeoutMilliseconds: Int = 45_000

    @MainActor
    public static func verifyCanonicalHUDStateLabels(
        expectedState: SessionState,
        uiStore: SessionUIStore
    ) async -> Bool {
        await uiStore.syncFromCoordinator()
        let layout = SkydiveHUDLayoutDescriptor.resolve(from: uiStore)
        guard uiStore.sessionState == expectedState else {
            return false
        }
        return T4TrialAuditEngine.verifyCanonicalStateLabels(
            for: expectedState,
            observedPill: layout.hudPillLabel,
            observedBannerTitle: layout.bannerDescriptor?.title,
            observedControls: layout.bannerDescriptor?.controls ?? []
        )
    }

    /// Races an async sub-task turn against the `45.0 s` wall-clock timeout (`M2_PLAN.md` §5.3.4).
    /// On timeout, stops the coordinator cleanly and returns `timedOut == true` so the caller still emits its record.
    @MainActor
    public static func runTurnBounded(
        timeoutMilliseconds: Int = perSubTaskTimeoutMilliseconds,
        coordinator: SessionCoordinator,
        operation: @escaping @MainActor () async -> Void
    ) async -> (timedOut: Bool, elapsedMilliseconds: Int) {
        let startTicks = MonotonicTime.nowTicks()
        let timeoutState = OSAllocatedUnfairLock(initialState: false)

        let watchdog = Task { @MainActor in
            let clock = ContinuousClock()
            try? await clock.sleep(for: .milliseconds(max(1, timeoutMilliseconds)), tolerance: .zero)
            guard !Task.isCancelled else { return }
            timeoutState.withLock { $0 = true }
            await coordinator.stopSession()
        }

        await operation()
        watchdog.cancel()

        let didTimeOut = timeoutState.withLock { $0 }
        let elapsedMs = Int(MonotonicTime.elapsedMilliseconds(from: startTicks, to: MonotonicTime.nowTicks()).rounded())
        return (didTimeOut, didTimeOut ? timeoutMilliseconds : max(1, elapsedMs))
    }

    public static func resolveContainedRelativeFileURL(
        in evalDirectoryURL: URL,
        relativePath: String,
        requireSinglePathComponent: Bool = false
    ) throws -> URL {
        if relativePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw M2EvidenceError.manifestVerificationFailed("Relative artifact path must not be empty")
        }
        if relativePath.contains("\0") || relativePath.contains("\\") {
            throw M2EvidenceError.manifestVerificationFailed(
                "Invalid control or backslash character in relative path '\(relativePath)'"
            )
        }
        if ScratchWorkspace.containsHostHomePath(relativePath) || relativePath.hasPrefix("/") {
            throw M2EvidenceError.unredactedHostHomePathDetected(context: relativePath)
        }
        if relativePath.hasPrefix("~") {
            throw M2EvidenceError.manifestVerificationFailed(
                "Leading '~' is forbidden in relative artifact path '\(relativePath)'"
            )
        }
        if requireSinglePathComponent && relativePath.contains("/") {
            throw M2EvidenceError.manifestVerificationFailed(
                "Expected single path component without '/', got '\(relativePath)'"
            )
        }
        let rawSegments = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        if rawSegments.isEmpty || rawSegments.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) {
            throw M2EvidenceError.manifestVerificationFailed(
                "Invalid or traversal path segment in '\(relativePath)'"
            )
        }

        let baseDir = evalDirectoryURL.standardizedFileURL
        let targetURL = baseDir.appendingPathComponent(relativePath, isDirectory: false).standardizedFileURL
        let basePrefix = baseDir.path.hasSuffix("/") ? baseDir.path : baseDir.path + "/"
        guard targetURL.path.hasPrefix(basePrefix) else {
            throw M2EvidenceError.manifestVerificationFailed(
                "Path '\(relativePath)' escapes evaluation directory"
            )
        }

        let resolvedBase = baseDir.resolvingSymlinksInPath().standardizedFileURL
        let resolvedBasePrefix = resolvedBase.path.hasSuffix("/") ? resolvedBase.path : resolvedBase.path + "/"

        var targetStat = Darwin.stat()
        if Darwin.lstat(targetURL.path, &targetStat) == 0 {
            if (targetStat.st_mode & S_IFMT) == S_IFLNK {
                throw M2EvidenceError.manifestVerificationFailed(
                    "Symlink artifact is forbidden at '\(relativePath)'"
                )
            }
            let resolvedTarget = targetURL.resolvingSymlinksInPath().standardizedFileURL
            guard resolvedTarget.path.hasPrefix(resolvedBasePrefix) else {
                throw M2EvidenceError.manifestVerificationFailed(
                    "Resolved path for '\(relativePath)' escapes evaluation directory"
                )
            }
        }

        var cursor = targetURL.deletingLastPathComponent().standardizedFileURL
        while cursor.path == baseDir.path || cursor.path.hasPrefix(basePrefix) {
            var ancestorStat = Darwin.stat()
            if Darwin.lstat(cursor.path, &ancestorStat) == 0 {
                if cursor.path != baseDir.path {
                    if (ancestorStat.st_mode & S_IFMT) == S_IFLNK {
                        throw M2EvidenceError.manifestVerificationFailed(
                            "Symlink ancestor directory is forbidden in '\(relativePath)'"
                        )
                    }
                    guard (ancestorStat.st_mode & S_IFMT) == S_IFDIR else {
                        throw M2EvidenceError.manifestVerificationFailed(
                            "Ancestor of '\(relativePath)' is not a directory"
                        )
                    }
                }
                let resolvedAncestor = cursor.resolvingSymlinksInPath().standardizedFileURL
                guard resolvedAncestor.path == resolvedBase.path
                    || resolvedAncestor.path.hasPrefix(resolvedBasePrefix) else {
                    throw M2EvidenceError.manifestVerificationFailed(
                        "Ancestor of '\(relativePath)' escapes evaluation directory"
                    )
                }
            }
            if cursor.path == baseDir.path {
                break
            }
            let parent = cursor.deletingLastPathComponent().standardizedFileURL
            if parent.path == cursor.path {
                break
            }
            cursor = parent
        }

        return targetURL
    }

    @discardableResult
    public static func writeScreenshotPNG(
        _ pngData: Data,
        evalDirectoryURL: URL,
        relativePath: String
    ) throws -> String {
        let targetURL = try resolveContainedRelativeFileURL(
            in: evalDirectoryURL,
            relativePath: relativePath
        )
        try FileManager.default.createDirectory(
            at: targetURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        try pngData.write(to: targetURL, options: .atomic)
        _ = Darwin.chmod(targetURL.path, mode_t(0o600))
        return relativePath
    }

    @MainActor
    public static func captureNSViewPNG(_ view: NSView) -> Data? {
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        guard bounds.width > 1, bounds.height > 1,
              let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else {
            return nil
        }
        view.cacheDisplay(in: bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }
}
