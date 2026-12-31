import CoreGraphics
import Foundation

// MARK: - 1. Microphone TCC State, Speech Capture Mode, Pack Progress, Progressive STT & PCM Feeder Contracts

public enum MicrophoneAuthorizationState: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case authorized
    case notDetermined
    case denied
    case restricted
}

/// Mutually exclusive audio input mode guaranteeing live hardware microphones never contaminate deterministic PCM evaluation.
public enum SpeechInputCaptureMode: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case liveMicrophone
    case pcmEvaluationOnly
}

public enum SpeechInstallPhase: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case idle
    case downloading
    case installed
    case failed
}

public struct SpeechLocaleInstallProgress: Sendable, Equatable, Hashable, Codable {
    public var localeIdentifier: String      // Canonical underscore form: "ja_JP" or "en_US"
    public var phase: SpeechInstallPhase
    public var completedBytes: Int64?
    public var totalBytes: Int64?
    public var fractionCompleted: Double     // Clamped to 0.0...1.0
    public var errorDescription: String?

    public init(localeIdentifier: String, phase: SpeechInstallPhase, completedBytes: Int64? = nil, totalBytes: Int64? = nil, fractionCompleted: Double = 0.0, errorDescription: String? = nil) {
        self.localeIdentifier = localeIdentifier
        self.phase = phase
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.fractionCompleted = Self.clampUnitFraction(fractionCompleted)
        self.errorDescription = errorDescription
    }

    /// Human-readable status chip for Onboarding Item 4 & Settings Tab 1:
    /// e.g. "Downloading (14.2 MB / 48.0 MB — 30%)" or "Downloading (30%)" or "Installed (On-Device)".
    public var formattedStatusLabel: String {
        switch phase {
        case .idle:
            return "Not Installed"
        case .installed:
            return "Installed (On-Device)"
        case .downloading:
            let clamped = Self.clampUnitFraction(fractionCompleted)
            if let completedBytes, let totalBytes, totalBytes > 0 {
                let safeCompleted = max(Int64(0), completedBytes)
                let effectiveFraction = clamped > 0.0
                    ? clamped
                    : (safeCompleted > 0 ? Self.clampUnitFraction(Double(safeCompleted) / Double(totalBytes)) : 0.0)
                let percent = Int((effectiveFraction * 100.0).rounded())
                let completedMB = Double(safeCompleted) / 1_000_000.0
                let totalMB = Double(totalBytes) / 1_000_000.0
                return String(format: "Downloading (%.1f MB / %.1f MB — %d%%)", completedMB, totalMB, percent)
            }
            return "Downloading (\(Int((clamped * 100.0).rounded()))%)"
        case .failed:
            if let detail = errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
                return "Install Failed (\(detail))"
            }
            return "Install Failed"
        }
    }

    private static func clampUnitFraction(_ raw: Double) -> Double {
        raw.isNaN ? 0.0 : min(1.0, max(0.0, raw))
    }
}

public enum SpeechInputFailure: Error, Sendable, Equatable, Hashable, Codable, LocalizedError {
    case microphonePermissionDenied
    case noAudioInputDevice
    case speechPackMissing(localeIdentifier: String)
    case transcriberUnavailable(String)
    case engineFailure(String)

    public var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied: return "Microphone permission denied."
        case .noAudioInputDevice: return "No audio input device connected."
        case .speechPackMissing(let locale): return "On-device speech pack required (\(locale))."
        case .transcriberUnavailable(let detail): return "On-device speech transcriber unavailable: \(detail)"
        case .engineFailure(let detail): return "Speech input engine failure: \(detail)"
        }
    }
}

public struct SpeechTranscriptSegment: Sendable, Equatable, Hashable, Codable {
    public var utteranceID: UUID
    public var text: String
    public var isFinal: Bool
    public var localeIdentifier: String          // "ja_JP" or "en_US"
    public var speechStartContinuousTicks: UInt64
    public var emittedAtContinuousTicks: UInt64
    public var audioEndContinuousTicks: UInt64?  // Set when final segment flushes after speech end
    public var listeningSessionID: UInt64?

    public init(
        utteranceID: UUID,
        text: String,
        isFinal: Bool,
        localeIdentifier: String,
        speechStartContinuousTicks: UInt64,
        emittedAtContinuousTicks: UInt64,
        audioEndContinuousTicks: UInt64? = nil,
        listeningSessionID: UInt64? = nil
    ) {
        self.utteranceID = utteranceID
        self.text = text
        self.isFinal = isFinal
        self.localeIdentifier = localeIdentifier
        self.speechStartContinuousTicks = speechStartContinuousTicks
        self.emittedAtContinuousTicks = emittedAtContinuousTicks
        self.audioEndContinuousTicks = audioEndContinuousTicks
        self.listeningSessionID = listeningSessionID
    }
}

public enum SpeechInputEvent: Sendable, Equatable, Hashable, Codable {
    case speechStarted(utteranceID: UUID, localeIdentifier: String, atContinuousTicks: UInt64, listeningSessionID: UInt64? = nil)
    case transcript(SpeechTranscriptSegment)
    case utteranceEnded(utteranceID: UUID, atContinuousTicks: UInt64, listeningSessionID: UInt64? = nil)
    case failure(SpeechInputFailure, listeningSessionID: UInt64? = nil)
}

public struct PCMChunkFeedRequest: Sendable, Equatable, Codable {
    public static let canonicalSampleRateHz: Double = 16_000.0
    public static let canonicalChunkDurationMs: Int = 100

    public var utteranceID: UUID
    public var localeIdentifier: String          // "ja_JP" or "en_US"
    public var wavFileURL: URL?                  // Either wavFileURL or monoFloat32Samples16kHz is supplied
    public var monoFloat32Samples16kHz: [Float]?
    public var chunkDurationMs: Int              // Default: 100 ms per DESIGN.md §4.5 & §8.2 T2
    public var realTimePaced: Bool               // true in live M3 benchmarks (1.00x real-time); configurable in unit tests
    public var clause1EndOffsetMs: Int?          // Exact clause-1 acoustic boundary for T2 [t_speech_start, t_clause1_end + 350 ms]

    public init(
        utteranceID: UUID = UUID(),
        localeIdentifier: String = "ja_JP",
        wavFileURL: URL? = nil,
        monoFloat32Samples16kHz: [Float]? = nil,
        chunkDurationMs: Int = PCMChunkFeedRequest.canonicalChunkDurationMs,
        realTimePaced: Bool = true,
        clause1EndOffsetMs: Int? = nil
    ) {
        self.utteranceID = utteranceID
        self.localeIdentifier = localeIdentifier
        self.wavFileURL = wavFileURL
        self.monoFloat32Samples16kHz = monoFloat32Samples16kHz
        self.chunkDurationMs = chunkDurationMs
        self.realTimePaced = realTimePaced
        self.clause1EndOffsetMs = clause1EndOffsetMs
    }
}

public struct SpeechFeedSummary: Sendable, Equatable, Codable {
    public var utteranceID: UUID
    public var localeIdentifier: String
    public var speechStartContinuousTicks: UInt64
    public var clause1EndContinuousTicks: UInt64?
    public var feedCompletedContinuousTicks: UInt64
    public var firstVolatileContinuousTicks: UInt64?
    public var finalResultContinuousTicks: UInt64?
    public var volatileEmissionCount: Int
    public var finalTranscript: String

    public init(
        utteranceID: UUID = UUID(),
        localeIdentifier: String = "ja_JP",
        speechStartContinuousTicks: UInt64,
        clause1EndContinuousTicks: UInt64? = nil,
        feedCompletedContinuousTicks: UInt64,
        firstVolatileContinuousTicks: UInt64? = nil,
        finalResultContinuousTicks: UInt64? = nil,
        volatileEmissionCount: Int = 0,
        finalTranscript: String = ""
    ) {
        self.utteranceID = utteranceID
        self.localeIdentifier = localeIdentifier
        self.speechStartContinuousTicks = speechStartContinuousTicks
        self.clause1EndContinuousTicks = clause1EndContinuousTicks
        self.feedCompletedContinuousTicks = feedCompletedContinuousTicks
        self.firstVolatileContinuousTicks = firstVolatileContinuousTicks
        self.finalResultContinuousTicks = finalResultContinuousTicks
        self.volatileEmissionCount = volatileEmissionCount
        self.finalTranscript = finalTranscript
    }

    public var s1FirstVolatileNanoseconds: UInt64? {
        guard let firstVolatileContinuousTicks else { return nil }
        return MonotonicTime.elapsedNanoseconds(from: speechStartContinuousTicks, to: firstVolatileContinuousTicks)
    }

    public var postAudioFlushNanoseconds: UInt64? {
        guard let finalResultContinuousTicks else { return nil }
        return MonotonicTime.elapsedNanoseconds(from: feedCompletedContinuousTicks, to: finalResultContinuousTicks)
    }
}

// MARK: - 2. Local TTS Contracts (DESIGN.md §4.5, §4.9, §6.5 #3)

public struct TTSUtteranceRequest: Sendable, Equatable, Hashable, Codable {
    public static let maxEnglishWords: Int = 25          // DESIGN.md §4.5 `<= 25` words
    public static let maxCJKCharacters: Int = 90         // [M3 Plan Operationalization] Japanese CJK equivalent (~25 bunsetsu)
    /// Hard DESIGN.md §4.5 barge-in cut-off ceiling: strictly `< 30_000_000` ns (`< 30.0 ms`).
    public static let maxBargeInCutoffNanoseconds: UInt64 = 30_000_000

    public var utteranceID: UUID
    public var rawReplyText: String
    public var localeIdentifier: String          // "ja_JP" or "en_US"
    public var voiceIdentifier: String?          // nil -> local standard voice for locale ("Kyoko" / "Samantha")
    public var normalizedRate: Float             // Clamped to 0.0...1.0 (0.35 Slow, 0.50 Default, 0.62 Brisk)

    public init(utteranceID: UUID = UUID(), rawReplyText: String, localeIdentifier: String = "ja_JP", voiceIdentifier: String? = nil, normalizedRate: Float = 0.5) {
        self.utteranceID = utteranceID
        self.rawReplyText = rawReplyText
        self.localeIdentifier = localeIdentifier
        self.voiceIdentifier = voiceIdentifier
        self.normalizedRate = normalizedRate.isNaN ? 0.5 : min(1.0, max(0.0, normalizedRate))
    }
}

public enum TTSPlaybackOutcome: Sendable, Equatable, Hashable, Codable {
    case completed(spokenText: String, durationNanoseconds: UInt64)
    case stoppedImmediately(spokenText: String, cutoffLatencyNanoseconds: UInt64)
    case skippedEmptyOrMuted
    case failed(String)
}

public struct TTSPlaybackCutoffRecord: Sendable, Equatable, Hashable, Codable {
    public var playbackID: UInt64
    public var didStartConfirmed: Bool
    public var didStartAtTicks: UInt64?
    public var stopRequestedAtTicks: UInt64
    public var stopCompletedAtTicks: UInt64
    public var cutoffLatencyNanoseconds: UInt64

    public init(
        playbackID: UInt64,
        didStartConfirmed: Bool,
        didStartAtTicks: UInt64? = nil,
        stopRequestedAtTicks: UInt64,
        stopCompletedAtTicks: UInt64,
        cutoffLatencyNanoseconds: UInt64
    ) {
        self.playbackID = playbackID
        self.didStartConfirmed = didStartConfirmed
        self.didStartAtTicks = didStartAtTicks
        self.stopRequestedAtTicks = stopRequestedAtTicks
        self.stopCompletedAtTicks = stopCompletedAtTicks
        self.cutoffLatencyNanoseconds = cutoffLatencyNanoseconds
    }
}

// MARK: - 3. Phase 1 Speculative Candidate Preview Geometry, Target & Ring Contracts (DESIGN.md §1.4 Q2, §4.6)

/// Single canonical Phase 1 highlight-padding & IoU calculator shared by `SpeculativeCandidateMatcher` (`SkydiveOrchestrator`)
/// and `AnnotationGeometry` (`SkydiveUI`) with zero duplicated math.
public enum SpeculativePreviewGeometry: Sendable {
    public static let minimumRequiredPreviewIoU: Double = 0.65

    public static func intersectionOverUnion(_ a: CGRect, _ b: CGRect) -> Double {
        guard !a.isNull, !a.isInfinite, !b.isNull, !b.isInfinite,
              a.origin.x.isFinite, a.origin.y.isFinite, a.size.width.isFinite, a.size.height.isFinite,
              a.size.width > 0, a.size.height > 0,
              b.origin.x.isFinite, b.origin.y.isFinite, b.size.width.isFinite, b.size.height.isFinite,
              b.size.width > 0, b.size.height > 0 else {
            return 0.0
        }
        let stdA = a.standardized
        let stdB = b.standardized
        let inter = stdA.intersection(stdB)
        guard !inter.isNull, !inter.isInfinite, inter.width > 0, inter.height > 0 else { return 0.0 }
        let interArea = Double(inter.width) * Double(inter.height)
        let unionArea = Double(stdA.width) * Double(stdA.height) + Double(stdB.width) * Double(stdB.height) - interArea
        guard unionArea.isFinite, unionArea > 0 else { return 0.0 }
        return min(1.0, max(0.0, interArea / unionArea))
    }

    /// Rejects degenerate (`width <= 0 || height <= 0`) boxes with `nil`.
    /// For every positive anchor (`width > 0 && height > 0`), `pad = min(4.0, minSide * 0.08)` satisfies `pad <= 0.08 * minSide`
    /// with NO 1.0 pt floor, guaranteeing exact `IoU(highlight, anchor) >= (1 / 1.16)^2 = 0.74316... >= 0.65`.
    public static func clampedHighlightRect(forAnchorQuartzPt anchorRectQuartzPt: CGRect) -> CGRect? {
        guard !anchorRectQuartzPt.isNull, !anchorRectQuartzPt.isInfinite,
              anchorRectQuartzPt.origin.x.isFinite, anchorRectQuartzPt.origin.y.isFinite,
              anchorRectQuartzPt.size.width.isFinite, anchorRectQuartzPt.size.height.isFinite,
              anchorRectQuartzPt.size.width > 0, anchorRectQuartzPt.size.height > 0 else {
            return nil
        }
        let std = anchorRectQuartzPt.standardized
        let pad = min(4.0, min(std.width, std.height) * 0.08)
        return std.insetBy(dx: -pad, dy: -pad)
    }

    fileprivate static func combineRectHash(_ rect: CGRect, into hasher: inout Hasher) {
        if rect.isNull { hasher.combine(UInt8(0)); return }
        if rect.isInfinite { hasher.combine(UInt8(1)); return }
        let std = rect.standardized
        hasher.combine(UInt8(2))
        hasher.combine(Double(std.origin.x == 0 ? 0 : std.origin.x))
        hasher.combine(Double(std.origin.y == 0 ? 0 : std.origin.y))
        hasher.combine(Double(std.size.width == 0 ? 0 : std.size.width))
        hasher.combine(Double(std.size.height == 0 ? 0 : std.size.height))
    }
}

/// Pure display-independent Phase 1 match emitted by `SpeculativeCandidateMatcher` (`SkydiveOrchestrator`).
public struct SpeculativePreviewTarget: Sendable, Equatable, Hashable, Codable {
    public var utteranceID: UUID
    public var snapshotEpoch: UInt64
    public var candidateID: String               // "#eN" or "#oM"
    public var anchorRectQuartzPt: CGRect        // Candidate's positive-area screenRectPt in global top-left Quartz points
    public var highlightRectQuartzPt: CGRect     // SpeculativePreviewGeometry.clampedHighlightRect(forAnchorQuartzPt:)
    public var matchedTerm: String
    public var matchedAtContinuousTicks: UInt64

    public init?(
        utteranceID: UUID,
        snapshotEpoch: UInt64,
        candidateID: String,
        anchorRectQuartzPt: CGRect,
        highlightRectQuartzPt: CGRect? = nil,
        matchedTerm: String,
        matchedAtContinuousTicks: UInt64
    ) {
        let trimmedID = candidateID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty,
              let canonicalHighlight = SpeculativePreviewGeometry.clampedHighlightRect(forAnchorQuartzPt: anchorRectQuartzPt) else {
            return nil
        }
        let resolvedHighlight: CGRect
        if let highlightRectQuartzPt {
            guard SpeculativePreviewGeometry.intersectionOverUnion(highlightRectQuartzPt, anchorRectQuartzPt)
                    >= SpeculativePreviewGeometry.minimumRequiredPreviewIoU else {
                return nil
            }
            resolvedHighlight = highlightRectQuartzPt.standardized
        } else {
            resolvedHighlight = canonicalHighlight
        }
        self.utteranceID = utteranceID
        self.snapshotEpoch = snapshotEpoch
        self.candidateID = trimmedID
        self.anchorRectQuartzPt = anchorRectQuartzPt.standardized
        self.highlightRectQuartzPt = resolvedHighlight
        self.matchedTerm = matchedTerm
        self.matchedAtContinuousTicks = matchedAtContinuousTicks
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(utteranceID)
        hasher.combine(snapshotEpoch)
        hasher.combine(candidateID)
        SpeculativePreviewGeometry.combineRectHash(anchorRectQuartzPt, into: &hasher)
        SpeculativePreviewGeometry.combineRectHash(highlightRectQuartzPt, into: &hasher)
        hasher.combine(matchedTerm)
        hasher.combine(matchedAtContinuousTicks)
    }
}

/// Display-resolved, display-clamped Candidate Preview Ring rendered by `OverlayWindowCoordinator` (`SkydiveUI`).
public struct SpeculativePreviewRing: Sendable, Equatable, Hashable, Codable {
    public static let badgeLabel = "Preview"

    public var utteranceID: UUID
    public var snapshotEpoch: UInt64
    public var candidateID: String               // "#eN" or "#oM"
    public var displayID: UInt32
    public var anchorRectQuartzPt: CGRect        // Candidate's screenRectPt in global top-left Quartz points
    public var highlightRectQuartzPt: CGRect     // Display-clamped padding guaranteeing IoU(highlight, anchor) >= 0.65
    public var badgeRectQuartzPt: CGRect         // Display-clamped opaque top-left 58x18 pt "Preview" mono chip
    public var matchedTerm: String
    public var renderedAtContinuousTicks: UInt64

    public init(
        utteranceID: UUID,
        snapshotEpoch: UInt64,
        candidateID: String,
        displayID: UInt32,
        anchorRectQuartzPt: CGRect,
        highlightRectQuartzPt: CGRect,
        badgeRectQuartzPt: CGRect,
        matchedTerm: String,
        renderedAtContinuousTicks: UInt64
    ) {
        self.utteranceID = utteranceID
        self.snapshotEpoch = snapshotEpoch
        self.candidateID = candidateID
        self.displayID = displayID
        self.anchorRectQuartzPt = anchorRectQuartzPt
        self.highlightRectQuartzPt = highlightRectQuartzPt
        self.badgeRectQuartzPt = badgeRectQuartzPt
        self.matchedTerm = matchedTerm
        self.renderedAtContinuousTicks = renderedAtContinuousTicks
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(utteranceID)
        hasher.combine(snapshotEpoch)
        hasher.combine(candidateID)
        hasher.combine(displayID)
        SpeculativePreviewGeometry.combineRectHash(anchorRectQuartzPt, into: &hasher)
        SpeculativePreviewGeometry.combineRectHash(highlightRectQuartzPt, into: &hasher)
        SpeculativePreviewGeometry.combineRectHash(badgeRectQuartzPt, into: &hasher)
        hasher.combine(matchedTerm)
        hasher.combine(renderedAtContinuousTicks)
    }
}

public enum SpeculativePhase1State: Sendable, Equatable, Hashable, Codable {
    case inactive
    case capturingOnset(utteranceID: UUID, speechStartContinuousTicks: UInt64)
    case previewing(target: SpeculativePreviewTarget, renderedRing: SpeculativePreviewRing?, executedReversibleAction: Bool)
    case cancelledByNegationOrCorrection(utteranceID: UUID, matchedMarker: String, cancelledAtContinuousTicks: UInt64)
}

// MARK: - 4. Custom Instructions Schema & Exact <= 200-Token Budget Estimator (DESIGN.md §3.3 #2, §6.5 #4, §8.2 T9)

public enum CustomInstructionScope: Sendable, Equatable, Hashable, Codable {
    case allApps
    case perApp(bundleIdentifier: String)

    public var isAllApps: Bool {
        if case .allApps = self { return true }
        return false
    }

    public var bundleIdentifier: String? {
        if case .perApp(let bundleID) = self { return bundleID }
        return nil
    }

    public var displayLabel: String {
        switch self {
        case .allApps: return "All Apps"
        case .perApp(let bundleID): return "Per-App (\(bundleID))"
        }
    }
}

public struct CustomInstructionRule: Sendable, Equatable, Hashable, Codable, Identifiable {
    /// [M3 Plan Operationalization] Anti-paste-DoS ceiling (`4,096` UTF-8 bytes > `1,100` ASCII tokens).
    public static let maxInstructionUTF8Bytes: Int = 4_096
    public static let hardTokenBudgetCap: Int = 200

    public var id: UUID
    public var scope: CustomInstructionScope
    public var appDisplayName: String?
    public var instructionText: String
    public var isEnabled: Bool
    public var sortOrder: Int
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        scope: CustomInstructionScope,
        appDisplayName: String? = nil,
        instructionText: String,
        isEnabled: Bool = true,
        sortOrder: Int = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.scope = scope
        self.appDisplayName = appDisplayName
        self.instructionText = instructionText
        self.isEnabled = isEnabled
        self.sortOrder = sortOrder
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Collapses `\r`, `\n`, `\t`, and runs of whitespace into single spaces so `CustomInstructionTokenEstimator`
    /// hashes the exact single-line string consumed by `PromptRenderer.partitionCustomRules`.
    public var formattedPromptRuleLine: String {
        let singleLineBody = Self.collapseToSingleLine(instructionText)
        guard !singleLineBody.isEmpty else { return "" }
        switch scope {
        case .allApps: return "[Global] \(singleLineBody)"
        case .perApp(let bundleID): return "[Per-App: \(Self.collapseToSingleLine(bundleID))] \(singleLineBody)"
        }
    }

    private static func collapseToSingleLine(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }
}

public struct CustomInstructionBudgetSnapshot: Sendable, Equatable, Hashable, Codable {
    public static let defaultHardCapTokens: Int = CustomInstructionRule.hardTokenBudgetCap

    public var hardCapTokens: Int
    public var enabledRuleCount: Int
    public var totalRuleCount: Int
    public var enabledTotalTokens: Int
    public var perRuleTokenCosts: [UUID: Int]

    public init(
        hardCapTokens: Int = CustomInstructionBudgetSnapshot.defaultHardCapTokens,
        enabledRuleCount: Int = 0,
        totalRuleCount: Int = 0,
        enabledTotalTokens: Int = 0,
        perRuleTokenCosts: [UUID: Int] = [:]
    ) {
        self.hardCapTokens = hardCapTokens
        self.enabledRuleCount = enabledRuleCount
        self.totalRuleCount = totalRuleCount
        self.enabledTotalTokens = enabledTotalTokens
        self.perRuleTokenCosts = perRuleTokenCosts
    }

    public var remainingTokens: Int { max(0, hardCapTokens - enabledTotalTokens) }
    public var isWithinBudget: Bool { enabledTotalTokens <= hardCapTokens }
    public var formattedMeterLabel: String { "\(enabledTotalTokens) / \(hardCapTokens) tokens" }
    public static let empty = CustomInstructionBudgetSnapshot()
}

public enum CustomInstructionValidationError: Error, Sendable, Equatable, Hashable, Codable, LocalizedError {
    case emptyInstructionText
    case oversizedInstructionPayload(utf8ByteCount: Int, maxUTF8Bytes: Int)
    case invalidBundleIdentifier(String)
    case ruleNotFound(UUID)
    case duplicateRuleID(UUID)
    case tokenBudgetExceeded(projectedTokens: Int, capTokens: Int)
    /// Carries ONLY a static secret-category identifier — NEVER echoes the user's pasted secret characters.
    case prohibitedSecretLiteralDetected(category: String)
    case storageFailure(String)

    public var errorDescription: String? {
        switch self {
        case .emptyInstructionText: return "Instruction text cannot be empty."
        case .oversizedInstructionPayload(let bytes, let maxBytes):
            return "Instruction text exceeds maximum payload size (\(bytes) / \(maxBytes) UTF-8 bytes)."
        case .invalidBundleIdentifier(let raw): return "Per-App rule requires a valid bundle identifier (got '\(raw)')."
        case .ruleNotFound(let id): return "Custom instruction \(id.uuidString) was not found."
        case .duplicateRuleID(let id): return "Duplicate custom instruction ID \(id.uuidString)."
        case .tokenBudgetExceeded(let projected, let cap):
            return "Custom instruction budget exceeded (\(projected) / \(cap) tokens). Shorten or disable rules before saving."
        case .prohibitedSecretLiteralDetected(let category):
            return "Credentials and API keys cannot be stored in Custom Instructions (detected \(category)). Use Settings -> Models & Accounts instead."
        case .storageFailure(let detail): return "Failed to save custom instructions: \(detail)"
        }
    }
}

/// Pure, zero-dependency token estimator sharing exact Unicode scalar weights and `+ 2` per-rule overhead
/// with `ContextBudgeter.estimateTextTokens`.
public enum CustomInstructionTokenEstimator: Sendable {
    public static func estimateTextTokens(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var weightedUnits = 0.0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3000...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v)
                || (0xFF00...0xFFEF).contains(v) || (0xAC00...0xD7AF).contains(v) {
                weightedUnits += 1.15
            } else if scalar.isASCII {
                weightedUnits += (scalar == " " || scalar == "\n" || scalar == "\t") ? 0.18 : 0.28
            } else {
                weightedUnits += 0.85
            }
        }
        return max(1, Int(ceil(weightedUnits)))
    }

    public static func estimateRuleCostTokens(_ rule: CustomInstructionRule) -> Int {
        let formatted = rule.formattedPromptRuleLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !formatted.isEmpty else { return 0 }
        return estimateTextTokens(formatted) + 2
    }

    public static func evaluateBudget(
        rules: [CustomInstructionRule],
        hardCapTokens: Int = CustomInstructionRule.hardTokenBudgetCap
    ) -> CustomInstructionBudgetSnapshot {
        let resolvedCap = max(0, hardCapTokens)
        var perRuleCosts: [UUID: Int] = [:]
        perRuleCosts.reserveCapacity(rules.count)
        var enabledRuleCount = 0
        var enabledTotalTokens = 0
        for rule in rules {
            let cost = estimateRuleCostTokens(rule)
            perRuleCosts[rule.id] = cost
            if rule.isEnabled {
                enabledRuleCount += 1
                enabledTotalTokens += cost
            }
        }
        return CustomInstructionBudgetSnapshot(
            hardCapTokens: resolvedCap,
            enabledRuleCount: enabledRuleCount,
            totalRuleCount: rules.count,
            enabledTotalTokens: enabledTotalTokens,
            perRuleTokenCosts: perRuleCosts
        )
    }
}

// MARK: - 5. Running Application Name -> Bundle Identifier Descriptor (`activateApp` Steering Seam)

public struct RunningApplicationDescriptor: Sendable, Equatable, Hashable, Codable {
    public var pid: Int32
    public var bundleIdentifier: String
    public var localizedName: String?
    public var bundleDisplayName: String?

    public init(pid: Int32, bundleIdentifier: String, localizedName: String? = nil, bundleDisplayName: String? = nil) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
        self.bundleDisplayName = bundleDisplayName
    }
}
