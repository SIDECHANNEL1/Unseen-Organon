import Foundation

/// Role assigned to a model participating in Skydive's layered decision pipeline.
public enum ModelRole: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case planner
    case selector
    case safety
    case verifier
}

/// Capabilities declared by a closed-set `TypedDecisionBackend` (`docs/REALTIME_PERCEPTION_DESIGN.md` §6.2).
public struct TypedDecisionCapabilities: Sendable, Equatable, Hashable, Codable {
    public var supportsChoice: Bool
    public var supportsScore: Bool
    public var supportsNoul: Bool
    public var maxImagesPerRequest: Int
    public var acceptsVideo: Bool
    public var acceptsVisionTokenDeltas: Bool
    public var supportsAbstain: Bool
    public var isLocalWeights: Bool
    public var typicalLatencyMs: Int?
    public var maxStateTokens: Int?

    public init(
        supportsChoice: Bool = true,
        supportsScore: Bool = false,
        supportsNoul: Bool = false,
        maxImagesPerRequest: Int = 0,
        acceptsVideo: Bool = false,
        acceptsVisionTokenDeltas: Bool = false,
        supportsAbstain: Bool = true,
        isLocalWeights: Bool = true,
        typicalLatencyMs: Int? = nil,
        maxStateTokens: Int? = nil
    ) {
        self.supportsChoice = supportsChoice
        self.supportsScore = supportsScore
        self.supportsNoul = supportsNoul
        self.maxImagesPerRequest = max(0, maxImagesPerRequest)
        self.acceptsVideo = acceptsVideo
        self.acceptsVisionTokenDeltas = acceptsVisionTokenDeltas
        self.supportsAbstain = supportsAbstain
        self.isLocalWeights = isLocalWeights
        self.typicalLatencyMs = typicalLatencyMs
        self.maxStateTokens = maxStateTokens
    }
}

/// One opaque option in a closed candidate table built locally by the host.
///
/// The `action` payload stays local to the orchestrator and is never serialized
/// to the decision model; the chooser only sees `id`, `description`, and control flags.
public struct DecisionOption: Sendable, Equatable, Codable, Identifiable {
    public var id: String
    public var description: String
    public var action: ActionSpec?
    public var isAbstain: Bool
    public var isReobserve: Bool

    public init(
        id: String,
        description: String,
        action: ActionSpec? = nil,
        isAbstain: Bool = false,
        isReobserve: Bool = false
    ) {
        self.id = id
        self.description = description
        self.action = action
        self.isAbstain = isAbstain
        self.isReobserve = isReobserve
    }
}

/// Typed single-forward-pass question submitted to a `TypedDecisionBackend`.
public enum TypedQuestion: Sendable, Equatable, Codable {
    case choice(id: String, instructions: String, options: [DecisionOption])
    case score(id: String, instructions: String, levels: [String])
    case noul(id: String, instructions: String)

    public var questionID: String {
        switch self {
        case .choice(let id, _, _), .score(let id, _, _), .noul(let id, _):
            return id
        }
    }
}

/// Closed-set request sent to a Selector/Safety `TypedDecisionBackend`.
public struct TypedDecisionRequest: Sendable, Equatable, Codable {
    public var requestID: UUID
    public var snapshotEpoch: UInt64
    public var state: String
    public var questions: [TypedQuestion]
    public var maxLatencyMs: Int?

    public init(
        requestID: UUID = UUID(),
        snapshotEpoch: UInt64,
        state: String,
        questions: [TypedQuestion],
        maxLatencyMs: Int? = nil
    ) {
        self.requestID = requestID
        self.snapshotEpoch = snapshotEpoch
        self.state = state
        self.questions = questions
        self.maxLatencyMs = maxLatencyMs
    }
}

/// Bounded result returned by a `TypedDecisionBackend`. Never carries free-form actions.
public struct TypedDecisionResult: Sendable, Equatable, Codable {
    public var requestID: UUID
    public var chosenOptionID: String?
    public var confidence: Double?
    public var probabilities: [String: Double]
    public var abstained: Bool
    public var reason: String?

    public init(
        requestID: UUID,
        chosenOptionID: String? = nil,
        confidence: Double? = nil,
        probabilities: [String: Double] = [:],
        abstained: Bool = false,
        reason: String? = nil
    ) {
        self.requestID = requestID
        self.chosenOptionID = chosenOptionID
        self.confidence = confidence
        self.probabilities = probabilities
        self.abstained = abstained
        self.reason = reason
    }
}

/// Sibling protocol to `ModelBackend` for closed-set typed decisions.
public protocol TypedDecisionBackend: Sendable {
    var id: BackendID { get }
    func capabilities() async -> TypedDecisionCapabilities
    func decideTyped(
        _ request: TypedDecisionRequest,
        abortToken: AbortToken
    ) async throws -> TypedDecisionResult
}
