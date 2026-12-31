import CoreGraphics
import Foundation
import SkydiveCore

public struct ContextBudgeter: ContextBudgeting, Sendable {
    public static let appleFMInputTokenCeiling = 1_400
    public static let appleFMReservedResponseTokens = 320
    public static let externalInputTokenCeiling = 3_500
    public static let externalReservedResponseTokens = 2_048
    public static let maxCandidateCount = 60
    public static let customRulesTokenCap = 200
    public static let stepHistoryTokenCap = 150
    public static let maxStepHistoryEntries = 3

    public let fmInputCeilingTokens: Int
    public let fmReservedResponseTokens: Int
    public let externalInputCeilingTokens: Int
    public let externalReservedResponseTokens: Int
    public let candidateLimit: Int
    public let customRulesLimitTokens: Int
    public let stepHistoryLimitTokens: Int
    public let stepHistoryMaxEntries: Int
    public let systemContract: String

    public init(
        fmInputCeilingTokens: Int = ContextBudgeter.appleFMInputTokenCeiling,
        fmReservedResponseTokens: Int = ContextBudgeter.appleFMReservedResponseTokens,
        externalInputCeilingTokens: Int = ContextBudgeter.externalInputTokenCeiling,
        externalReservedResponseTokens: Int = ContextBudgeter.externalReservedResponseTokens,
        candidateLimit: Int = ContextBudgeter.maxCandidateCount,
        customRulesLimitTokens: Int = ContextBudgeter.customRulesTokenCap,
        stepHistoryLimitTokens: Int = ContextBudgeter.stepHistoryTokenCap,
        stepHistoryMaxEntries: Int = ContextBudgeter.maxStepHistoryEntries,
        systemContract: String = PromptRenderer.defaultSystemContract
    ) {
        self.fmInputCeilingTokens = max(1, fmInputCeilingTokens)
        self.fmReservedResponseTokens = max(1, fmReservedResponseTokens)
        self.externalInputCeilingTokens = max(1, externalInputCeilingTokens)
        self.externalReservedResponseTokens = max(1, externalReservedResponseTokens)
        self.candidateLimit = max(0, candidateLimit)
        self.customRulesLimitTokens = max(0, customRulesLimitTokens)
        self.stepHistoryLimitTokens = max(0, stepHistoryLimitTokens)
        self.stepHistoryMaxEntries = max(0, stepHistoryMaxEntries)
        self.systemContract = systemContract
    }

    /// Normalises unavailable or non-positive runtime context sizes (`<= 0`) to `nil`.
    public static func normalizedContextWindowTokens(_ rawContextSize: Int?) -> Int? {
        guard let rawContextSize, rawContextSize > 0 else {
            return nil
        }
        return rawContextSize
    }

    /// Normalises unavailable or non-positive runtime context sizes (`<= 0`) to `nil`.
    public static func normalizedContextWindowTokens(_ rawContextSize: Int) -> Int? {
        rawContextSize > 0 ? rawContextSize : nil
    }

    public func effectiveInputTokenCeiling(
        capabilities: CapabilityDescriptor,
        isAppleFM: Bool
    ) -> (inputCeiling: Int, maxResponseTokens: Int) {
        let reserved = isAppleFM ? fmReservedResponseTokens : externalReservedResponseTokens
        let latencyCeiling = isAppleFM ? fmInputCeilingTokens : externalInputCeilingTokens

        if let normalizedWindow = Self.normalizedContextWindowTokens(capabilities.contextWindowTokens) {
            let windowAvailableForInput = max(1, normalizedWindow - reserved)
            return (min(latencyCeiling, windowAvailableForInput), reserved)
        }

        return (latencyCeiling, reserved)
    }

    public func buildTurnPrompt(
        snapshot: ObservationSnapshot,
        userUtterance: String,
        activeCustomRules: [String],
        stepHistorySummary: [String],
        capabilities: CapabilityDescriptor,
        isAppleFM: Bool,
        tokenCounter: @Sendable (PromptPayload) async -> Int
    ) async -> BudgetedTurnPrompt {
        let (inputCeiling, maxResponseTokens) = effectiveInputTokenCeiling(
            capabilities: capabilities,
            isAppleFM: isAppleFM
        )

        var boundedRules = Self.trimCustomRulesToCap(
            activeCustomRules,
            maxTokens: customRulesLimitTokens
        )
        var boundedHistory = Self.trimStepHistoryToCap(
            stepHistorySummary,
            maxEntries: stepHistoryMaxEntries,
            maxTokens: stepHistoryLimitTokens
        )
        let rankedCandidates = Self.rankCandidates(
            snapshot.candidates,
            frontmostPID: snapshot.frontmostPID,
            frontmostWindowID: snapshot.windowID,
            limit: candidateLimit
        )

        let fullPayload = makePayload(
            snapshot: snapshot,
            userUtterance: userUtterance,
            activeCustomRules: boundedRules,
            stepHistorySummary: boundedHistory,
            candidates: rankedCandidates,
            capabilities: capabilities
        )
        let fullTokens = await tokenCounter(fullPayload)
        if fullTokens <= inputCeiling {
            return BudgetedTurnPrompt(
                payload: fullPayload,
                estimatedInputTokens: fullTokens,
                maxResponseTokens: maxResponseTokens,
                includedCandidateCount: rankedCandidates.count
            )
        }

        // Binary search the largest prefix of rankedCandidates fitting within inputCeiling.
        var low = 0
        var high = rankedCandidates.count
        var bestCount: Int?
        var bestPayload: PromptPayload?
        var bestTokens: Int?

        while low <= high {
            let mid = (low + high) / 2
            let candidateSlice = Array(rankedCandidates.prefix(mid))
            let trialPayload = makePayload(
                snapshot: snapshot,
                userUtterance: userUtterance,
                activeCustomRules: boundedRules,
                stepHistorySummary: boundedHistory,
                candidates: candidateSlice,
                capabilities: capabilities
            )
            let trialTokens = await tokenCounter(trialPayload)
            if trialTokens <= inputCeiling {
                bestCount = mid
                bestPayload = trialPayload
                bestTokens = trialTokens
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        if let bestCount, let bestPayload, let bestTokens {
            return BudgetedTurnPrompt(
                payload: bestPayload,
                estimatedInputTokens: bestTokens,
                maxResponseTokens: maxResponseTokens,
                includedCandidateCount: bestCount
            )
        }

        // Even 0 candidates exceeded inputCeiling: shed history, then custom rules, then trim utterance.
        if !boundedHistory.isEmpty {
            boundedHistory = []
            let noHistoryPayload = makePayload(
                snapshot: snapshot,
                userUtterance: userUtterance,
                activeCustomRules: boundedRules,
                stepHistorySummary: [],
                candidates: [],
                capabilities: capabilities
            )
            let tokens = await tokenCounter(noHistoryPayload)
            if tokens <= inputCeiling {
                return BudgetedTurnPrompt(
                    payload: noHistoryPayload,
                    estimatedInputTokens: tokens,
                    maxResponseTokens: maxResponseTokens,
                    includedCandidateCount: 0
                )
            }
        }

        if !boundedRules.isEmpty {
            boundedRules = []
            let noRulesPayload = makePayload(
                snapshot: snapshot,
                userUtterance: userUtterance,
                activeCustomRules: [],
                stepHistorySummary: [],
                candidates: [],
                capabilities: capabilities
            )
            let tokens = await tokenCounter(noRulesPayload)
            if tokens <= inputCeiling {
                return BudgetedTurnPrompt(
                    payload: noRulesPayload,
                    estimatedInputTokens: tokens,
                    maxResponseTokens: maxResponseTokens,
                    includedCandidateCount: 0
                )
            }
        }

        let characters = Array(userUtterance)
        var uLow = 0
        var uHigh = characters.count
        var fallbackPayload = makePayload(
            snapshot: snapshot,
            userUtterance: "",
            activeCustomRules: [],
            stepHistorySummary: [],
            candidates: [],
            capabilities: capabilities
        )
        var fallbackTokens = await tokenCounter(fallbackPayload)

        if fallbackTokens <= inputCeiling && !characters.isEmpty {
            while uLow <= uHigh {
                let mid = (uLow + uHigh) / 2
                let prefixUtterance = String(characters.prefix(mid))
                let trialPayload = makePayload(
                    snapshot: snapshot,
                    userUtterance: prefixUtterance,
                    activeCustomRules: [],
                    stepHistorySummary: [],
                    candidates: [],
                    capabilities: capabilities
                )
                let trialTokens = await tokenCounter(trialPayload)
                if trialTokens <= inputCeiling {
                    fallbackPayload = trialPayload
                    fallbackTokens = trialTokens
                    uLow = mid + 1
                } else {
                    uHigh = mid - 1
                }
            }
        }

        return BudgetedTurnPrompt(
            payload: fallbackPayload,
            estimatedInputTokens: fallbackTokens,
            maxResponseTokens: maxResponseTokens,
            includedCandidateCount: 0
        )
    }

    // MARK: - Deterministic Candidate Ranking (Top 60)

    public static func rankCandidates(
        _ candidates: [CandidateElement],
        frontmostPID: Int32? = nil,
        frontmostWindowID: UInt32? = nil,
        limit: Int = ContextBudgeter.maxCandidateCount
    ) -> [CandidateElement] {
        guard limit > 0, !candidates.isEmpty else {
            return []
        }

        let indexed = candidates.enumerated().map { (index, element) in
            RankedCandidate(
                originalIndex: index,
                element: element,
                priorityScore: candidatePriorityScore(
                    element,
                    frontmostPID: frontmostPID,
                    frontmostWindowID: frontmostWindowID
                )
            )
        }

        let sorted = indexed.sorted { lhs, rhs in
            if lhs.priorityScore != rhs.priorityScore {
                return lhs.priorityScore > rhs.priorityScore
            }
            let lhsMinY = Int(lhs.element.screenRectPt.minY.rounded())
            let rhsMinY = Int(rhs.element.screenRectPt.minY.rounded())
            if lhsMinY != rhsMinY {
                return lhsMinY < rhsMinY
            }
            let lhsMinX = Int(lhs.element.screenRectPt.minX.rounded())
            let rhsMinX = Int(rhs.element.screenRectPt.minX.rounded())
            if lhsMinX != rhsMinX {
                return lhsMinX < rhsMinX
            }
            if lhs.element.id != rhs.element.id {
                return lhs.element.id < rhs.element.id
            }
            return lhs.originalIndex < rhs.originalIndex
        }

        return sorted.prefix(limit).map(\.element)
    }

    // MARK: - Calibrated Token Heuristic

    public static func estimateTokensHeuristically(for payload: PromptPayload) -> Int {
        let rendered = PromptRenderer.render(payload: payload, includeSchemaGuidance: true)
        let textTokens = estimateTextTokens(rendered.fullText)
        let imageTokens = estimateImageTokens(
            hasROIImage: payload.roiImagePNG != nil,
            roiImageDimsPx: payload.roiImageDimsPx
        )
        return textTokens + imageTokens
    }

    public static func estimateTextTokens(_ text: String) -> Int {
        guard !text.isEmpty else {
            return 0
        }

        var weightedUnits = 0.0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3000...0x9FFF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0xFF00...0xFFEF).contains(v)
                || (0xAC00...0xD7AF).contains(v) {
                weightedUnits += 1.15
            } else if scalar.isASCII {
                if scalar == " " || scalar == "\n" || scalar == "\t" {
                    weightedUnits += 0.18
                } else {
                    weightedUnits += 0.28
                }
            } else {
                weightedUnits += 0.85
            }
        }

        return max(1, Int(ceil(weightedUnits)))
    }

    public static func estimateImageTokens(hasROIImage: Bool, roiImageDimsPx: CGSize?) -> Int {
        guard hasROIImage else {
            return 0
        }
        guard let dims = roiImageDimsPx, dims.width > 0, dims.height > 0 else {
            return 163
        }
        let longestEdge = max(dims.width, dims.height)
        if longestEdge <= 128 {
            return 19
        } else if longestEdge <= 256 {
            return 67
        } else if longestEdge <= 1024 {
            return 163
        } else {
            return 200
        }
    }

    // MARK: - Private Helpers

    private struct RankedCandidate {
        let originalIndex: Int
        let element: CandidateElement
        let priorityScore: Int
    }

    private static let interactiveRoles: Set<String> = [
        "AXButton",
        "AXPopUpButton",
        "AXMenuItem",
        "AXMenuButton",
        "AXRadioButton",
        "AXCheckBox",
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXComboBox",
        "AXLink",
        "AXTab",
        "AXSlider",
        "AXIncrementor",
        "AXDisclosureTriangle",
        "AXRow",
        "AXCell"
    ]

    private static func candidatePriorityScore(
        _ candidate: CandidateElement,
        frontmostPID: Int32?,
        frontmostWindowID: UInt32?
    ) -> Int {
        var score = 0

        let hasPositiveBounds = candidate.screenRectPt.width > 0.5 && candidate.screenRectPt.height > 0.5
        if hasPositiveBounds {
            score += 1_000
        }
        if candidate.focused {
            score += 800
        }
        if candidate.enabled {
            score += 400
        }
        if let frontmostWindowID, candidate.windowID == frontmostWindowID {
            score += 200
        }
        if let frontmostPID, candidate.pid == frontmostPID {
            score += 100
        }
        if interactiveRoles.contains(candidate.role) {
            score += 250
        }
        if hasNonEmptyText(candidate.title)
            || hasNonEmptyText(candidate.descriptionText)
            || hasNonEmptyText(candidate.valuePreview) {
            score += 300
        }
        if candidate.id.hasPrefix("#o") {
            score += 150
        }

        return score
    }

    private static func hasNonEmptyText(_ value: String?) -> Bool {
        guard let value else {
            return false
        }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func trimCustomRulesToCap(_ rules: [String], maxTokens: Int) -> [String] {
        guard maxTokens > 0, !rules.isEmpty else {
            return []
        }
        var kept: [String] = []
        var runningTokens = 0
        for rule in rules {
            let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                continue
            }
            let cost = estimateTextTokens(trimmed) + 2
            if runningTokens + cost <= maxTokens {
                kept.append(trimmed)
                runningTokens += cost
            } else {
                break
            }
        }
        return kept
    }

    private static func trimStepHistoryToCap(
        _ history: [String],
        maxEntries: Int,
        maxTokens: Int
    ) -> [String] {
        guard maxEntries > 0, maxTokens > 0, !history.isEmpty else {
            return []
        }
        let recent = Array(history.suffix(maxEntries))
        var keptReversed: [String] = []
        var runningTokens = 0

        for step in recent.reversed() {
            let sanitized = evictEmbeddedImagesFromHistoryLine(step)
            let trimmed = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                continue
            }
            let cost = estimateTextTokens(trimmed) + 2
            if runningTokens + cost <= maxTokens {
                keptReversed.append(trimmed)
                runningTokens += cost
            } else {
                break
            }
        }

        return keptReversed.reversed()
    }

    private static func evictEmbeddedImagesFromHistoryLine(_ line: String) -> String {
        guard line.lowercased().contains("data:image/") else {
            return line
        }
        let tokens = line.split(whereSeparator: \.isWhitespace)
        let filtered = tokens.compactMap { token -> String? in
            if token.lowercased().hasPrefix("data:image/") {
                return nil
            }
            if let range = token.range(of: "data:image/", options: [.caseInsensitive]) {
                let prefix = String(token[..<range.lowerBound])
                return prefix.isEmpty ? nil : prefix
            }
            return String(token)
        }
        return filtered.joined(separator: " ")
    }

    private static func parsePNGDimensionsPx(from pngData: Data) -> CGSize? {
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        let ihdrTag: [UInt8] = [0x49, 0x48, 0x44, 0x52]
        guard pngData.count >= 24 else {
            return nil
        }
        let headerBytes = Array(pngData.prefix(24))
        guard Array(headerBytes[0..<8]) == pngSignature,
              Array(headerBytes[12..<16]) == ihdrTag else {
            return nil
        }
        let width = (UInt32(headerBytes[16]) << 24)
            | (UInt32(headerBytes[17]) << 16)
            | (UInt32(headerBytes[18]) << 8)
            | UInt32(headerBytes[19])
        let height = (UInt32(headerBytes[20]) << 24)
            | (UInt32(headerBytes[21]) << 16)
            | (UInt32(headerBytes[22]) << 8)
            | UInt32(headerBytes[23])
        guard width > 0, height > 0 else {
            return nil
        }
        return CGSize(width: CGFloat(width), height: CGFloat(height))
    }

    private func makePayload(
        snapshot: ObservationSnapshot,
        userUtterance: String,
        activeCustomRules: [String],
        stepHistorySummary: [String],
        candidates: [CandidateElement],
        capabilities: CapabilityDescriptor
    ) -> PromptPayload {
        let attachedPNG: Data?
        let attachedDimsPx: CGSize?
        if capabilities.acceptsStillImages,
           let rawPNG = snapshot.roiImagePNG,
           !rawPNG.isEmpty {
            attachedPNG = rawPNG
            if let cropDims = snapshot.roiCrop?.imageSizePx,
               cropDims.width > 0,
               cropDims.height > 0 {
                attachedDimsPx = cropDims
            } else {
                attachedDimsPx = Self.parsePNGDimensionsPx(from: rawPNG)
            }
        } else {
            attachedPNG = nil
            attachedDimsPx = nil
        }

        return PromptPayload(
            systemContract: systemContract,
            activeCustomRules: activeCustomRules,
            stepHistorySummary: stepHistorySummary,
            userUtterance: userUtterance,
            candidates: candidates,
            roiImagePNG: attachedPNG,
            roiImageDimsPx: attachedDimsPx
        )
    }
}
