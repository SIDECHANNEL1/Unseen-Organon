import Foundation
import SkydiveCore
import SkydivePerception

/// Closed candidate table built locally from an `ObservationSnapshot`.
/// Keeps prebuilt `ActionSpec` payloads strictly on-host keyed by opaque option IDs.
public struct SelectorCandidateTable: Sendable, Equatable {
    public let snapshotEpoch: UInt64
    public let options: [DecisionOption]
    public let stateSummary: String

    public init(snapshotEpoch: UInt64, options: [DecisionOption], stateSummary: String) {
        self.snapshotEpoch = snapshotEpoch
        self.options = options
        self.stateSummary = stateSummary
    }

    public func option(withID id: String) -> DecisionOption? {
        options.first { $0.id == id }
    }
}

/// Result of running the Stage 2 `StepSelector` over a closed candidate table.
public enum StepSelectorOutcome: Sendable, Equatable {
    case selected(optionID: String, action: ActionSpec, confidence: Double, reason: String?)
    case reobserve(reason: String?)
    case abstain(reason: String?)
}

/// Provenance summary surfaced for the active Selector role.
public struct SelectorProvenance: Sendable, Equatable {
    public let role: ModelRole = .selector
    public let isLocalWeights: Bool
    public let transmittedSummary: String

    public init(isLocalWeights: Bool) {
        self.isLocalWeights = isLocalWeights
        self.transmittedSummary = isLocalWeights ? "0 bytes external" : "Text candidates only (no screenshot)"
    }
}

/// Builds opaque closed-set candidate tables without leaking tool names, coordinates,
/// or secure-field values to the Selector model (`docs/REALTIME_PERCEPTION_DESIGN.md` §3.3, §6.2).
public enum SelectorCandidateBuilder {
    public static let reobserveOptionID = "opt-reobserve"
    public static let abstainOptionID = "opt-abstain"

    public static func buildTable(
        from snapshot: ObservationSnapshot,
        maxCandidates: Int = 32,
        redactor: PrivacyRedactor = PrivacyRedactor()
    ) -> SelectorCandidateTable {
        let cap = max(1, min(maxCandidates, 64))
        let redactedSnapshot = redactor.redact(snapshot: snapshot).snapshot
        var options: [DecisionOption] = []
        var summaryLines: [String] = []
        if let appName = redactedSnapshot.frontmostAppName, !appName.isEmpty {
            summaryLines.append("app: \(redactor.redactText(appName).redacted)")
        }
        if let title = redactedSnapshot.windowTitle, !title.isEmpty {
            summaryLines.append("window: \(redactor.redactText(title).redacted)")
        }
        summaryLines.append("candidates:")

        for (index, candidate) in redactedSnapshot.candidates.prefix(cap).enumerated() {
            let opaqueID = "opt-\(index + 1)"
            let isSecure = redactor.isSecureField(candidate)
            let label = Self.sanitizedLabel(for: candidate, isSecure: isSecure, redactor: redactor)
            let safeRole = redactor.redactText(candidate.role).redacted
            let desc = redactor.redactText("\(safeRole): \(label)").redacted
            let action = ActionSpec(
                target: .candidateID(candidate.id),
                kind: .click,
                expectedDelta: "activate \(opaqueID)"
            )
            options.append(DecisionOption(id: opaqueID, description: desc, action: action))
            summaryLines.append("- \(opaqueID): \(desc)")
        }

        options.append(DecisionOption(id: reobserveOptionID, description: "Re-observe screen before acting", isReobserve: true))
        options.append(DecisionOption(id: abstainOptionID, description: "Abstain and escalate to planner", isAbstain: true))

        return SelectorCandidateTable(
            snapshotEpoch: redactedSnapshot.epoch,
            options: options,
            stateSummary: summaryLines.joined(separator: "\n")
        )
    }

    private static func sanitizedLabel(for candidate: CandidateElement, isSecure: Bool, redactor: PrivacyRedactor) -> String {
        if let title = candidate.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return redactor.redactText(title).redacted
        }
        if let desc = candidate.descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            return redactor.redactText(desc).redacted
        }
        if !isSecure,
           let value = candidate.valuePreview?.trimmingCharacters(in: .whitespacesAndNewlines),
           !value.isEmpty {
            return String(redactor.redactText(value).redacted.prefix(80))
        }
        return isSecure ? "[secure field]" : "[unlabelled]"
    }
}

/// Stage 2 closed-set Selector that dispatches ONLY locally prebuilt `ActionSpec` entries
/// and fails closed to `.abstain` on unknown IDs, low confidence, malformed responses, or errors.
public actor StepSelector {
    public let backend: any TypedDecisionBackend
    public let confidenceThreshold: Double
    private let redactor: PrivacyRedactor

    public init(backend: any TypedDecisionBackend, confidenceThreshold: Double = 0.75, redactor: PrivacyRedactor = PrivacyRedactor()) {
        self.backend = backend
        self.confidenceThreshold = confidenceThreshold.isFinite ? min(max(confidenceThreshold, 0.0), 1.0) : 0.75
        self.redactor = redactor
    }

    public func provenance() async -> SelectorProvenance {
        let caps = await backend.capabilities()
        return SelectorProvenance(isLocalWeights: caps.isLocalWeights)
    }

    public func select(
        goal: String,
        table: SelectorCandidateTable,
        maxLatencyMs: Int? = nil,
        abortToken: AbortToken
    ) async throws -> StepSelectorOutcome {
        try abortToken.throwIfAborted()
        try Task.checkCancellation()

        let redactedGoal = redactor.redactText(goal.trimmingCharacters(in: .whitespacesAndNewlines)).redacted
        let sanitizedOptions = table.options.map {
            DecisionOption(
                id: $0.id,
                description: redactor.redactText($0.description).redacted,
                action: $0.action,
                isAbstain: $0.isAbstain,
                isReobserve: $0.isReobserve
            )
        }
        let question = TypedQuestion.choice(
            id: "next-step",
            instructions: redactedGoal,
            options: sanitizedOptions
        )
        let request = TypedDecisionRequest(
            snapshotEpoch: table.snapshotEpoch,
            state: redactor.redactText(table.stateSummary).redacted,
            questions: [question],
            maxLatencyMs: maxLatencyMs
        )

        let result: TypedDecisionResult
        do {
            result = try await backend.decideTyped(request, abortToken: abortToken)
        } catch let error as ProviderError {
            if case .cancelled = error { throw error }
            if abortToken.isAborted || Task.isCancelled { throw ProviderError.cancelled }
            return .abstain(reason: "selector_backend_error")
        } catch is CancellationError {
            throw ProviderError.cancelled
        } catch {
            if abortToken.isAborted || Task.isCancelled { throw ProviderError.cancelled }
            return .abstain(reason: "selector_backend_error")
        }

        try abortToken.throwIfAborted()
        try Task.checkCancellation()

        guard result.requestID == request.requestID else {
            return .abstain(reason: "request_id_mismatch")
        }
        guard !result.abstained, let chosenID = result.chosenOptionID else {
            return .abstain(reason: result.reason ?? "backend_abstained")
        }
        guard let option = table.option(withID: chosenID) else {
            return .abstain(reason: "unknown_option_id")
        }
        if option.isAbstain {
            return .abstain(reason: result.reason ?? "selected_abstain")
        }
        guard let confidence = result.confidence, confidence.isFinite, confidence >= 0.0, confidence <= 1.0 else {
            return .abstain(reason: "invalid_confidence")
        }
        guard confidence >= confidenceThreshold else {
            return .abstain(reason: "below_confidence_threshold")
        }
        if option.isReobserve {
            return .reobserve(reason: result.reason ?? "selected_reobserve")
        }
        guard let action = option.action else {
            return .abstain(reason: "missing_prebuilt_action")
        }
        return .selected(optionID: option.id, action: action, confidence: confidence, reason: result.reason)
    }
}
