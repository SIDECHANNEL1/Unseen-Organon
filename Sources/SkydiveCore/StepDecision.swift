import CoreGraphics
import Foundation

public enum ConsequenceClass: String, Sendable, Equatable, Hashable, Codable, Comparable, CaseIterable {
    case none
    case externalSend
    case publicPublish
    case permanentDelete

    public var severityRank: Int {
        switch self {
        case .none:
            return 0
        case .externalSend:
            return 1
        case .publicPublish:
            return 2
        case .permanentDelete:
            return 3
        }
    }

    public static func < (lhs: ConsequenceClass, rhs: ConsequenceClass) -> Bool {
        lhs.severityRank < rhs.severityRank
    }
}

public struct AnnotationSpec: Sendable, Equatable, Codable, Identifiable {
    public enum Shape: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
        case circle
        case arrow
        case box
        case label
        case colorSwatch
    }

    public var id: String
    public var shape: Shape
    public var targetCandidateID: String?
    public var normalizedRect: CGRect?
    public var colorHex: String?
    public var backgroundHex: String?
    public var text: String?

    public init(
        id: String,
        shape: Shape,
        targetCandidateID: String? = nil,
        normalizedRect: CGRect? = nil,
        colorHex: String? = nil,
        backgroundHex: String? = nil,
        text: String? = nil
    ) {
        self.id = id
        self.shape = shape
        self.targetCandidateID = targetCandidateID
        self.normalizedRect = normalizedRect
        self.colorHex = colorHex
        self.backgroundHex = backgroundHex
        self.text = text
    }
}

public enum ActionTarget: Sendable, Equatable, Hashable, Codable {
    case candidateID(String)
    case roiPoint(cropID: String, nx: Double, ny: Double)

    private enum CodingKeys: String, CodingKey {
        case type
        case candidateID
        case cropID
        case nx
        case ny
    }

    private enum Discriminator: String, Codable {
        case candidateID
        case roiPoint
    }

    public init(from decoder: Decoder) throws {
        if let singleValue = try? decoder.singleValueContainer(),
           let rawCandidateID = try? singleValue.decode(String.self) {
            self = .candidateID(rawCandidateID)
            return
        }

        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let explicitType = try container.decodeIfPresent(Discriminator.self, forKey: .type) {
            switch explicitType {
            case .candidateID:
                let id = try container.decode(String.self, forKey: .candidateID)
                self = .candidateID(id)
                return
            case .roiPoint:
                let cropID = try container.decode(String.self, forKey: .cropID)
                let nx = try container.decode(Double.self, forKey: .nx)
                let ny = try container.decode(Double.self, forKey: .ny)
                self = .roiPoint(cropID: cropID, nx: nx, ny: ny)
                return
            }
        }

        if let id = try container.decodeIfPresent(String.self, forKey: .candidateID) {
            self = .candidateID(id)
            return
        }

        if let cropID = try container.decodeIfPresent(String.self, forKey: .cropID),
           let nx = try container.decodeIfPresent(Double.self, forKey: .nx),
           let ny = try container.decodeIfPresent(Double.self, forKey: .ny) {
            self = .roiPoint(cropID: cropID, nx: nx, ny: ny)
            return
        }

        throw DecodingError.dataCorrupted(
            DecodingError.Context(
                codingPath: decoder.codingPath,
                debugDescription: "ActionTarget requires either candidateID or (cropID, nx, ny)."
            )
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .candidateID(let id):
            try container.encode(Discriminator.candidateID, forKey: .type)
            try container.encode(id, forKey: .candidateID)
        case .roiPoint(let cropID, let nx, let ny):
            try container.encode(Discriminator.roiPoint, forKey: .type)
            try container.encode(cropID, forKey: .cropID)
            try container.encode(nx, forKey: .nx)
            try container.encode(ny, forKey: .ny)
        }
    }
}

public enum ActionKind: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case click
    case doubleClick
    case rightClick
    case setValue
    case typeText
    case shortcut
    case scroll
    case drag
    case activateApp
}

public struct ActionParameters: Sendable, Equatable, Hashable, Codable {
    public var text: String?
    public var keyCombo: String?
    public var scrollDeltaXPt: Double?
    public var scrollDeltaYPt: Double?
    public var dragToCandidateID: String?
    public var dragToNormalizedX: Double?
    public var dragToNormalizedY: Double?
    public var bundleIdentifier: String?

    public init(
        text: String? = nil,
        keyCombo: String? = nil,
        scrollDeltaXPt: Double? = nil,
        scrollDeltaYPt: Double? = nil,
        dragToCandidateID: String? = nil,
        dragToNormalizedX: Double? = nil,
        dragToNormalizedY: Double? = nil,
        bundleIdentifier: String? = nil
    ) {
        self.text = text
        self.keyCombo = keyCombo
        self.scrollDeltaXPt = scrollDeltaXPt
        self.scrollDeltaYPt = scrollDeltaYPt
        self.dragToCandidateID = dragToCandidateID
        self.dragToNormalizedX = dragToNormalizedX
        self.dragToNormalizedY = dragToNormalizedY
        self.bundleIdentifier = bundleIdentifier
    }

    public static let empty = ActionParameters()
}

public struct ActionSpec: Sendable, Equatable, Hashable, Codable {
    public var target: ActionTarget?
    public var kind: ActionKind
    public var parameters: ActionParameters
    public var modelConsequenceHint: ConsequenceClass
    public var expectedDelta: String?

    public init(
        target: ActionTarget? = nil,
        kind: ActionKind,
        parameters: ActionParameters = .empty,
        modelConsequenceHint: ConsequenceClass = .none,
        expectedDelta: String? = nil
    ) {
        self.target = target
        self.kind = kind
        self.parameters = parameters
        self.modelConsequenceHint = modelConsequenceHint
        self.expectedDelta = expectedDelta
    }
}

public struct StepDecision: Sendable, Equatable, Codable {
    public enum Mode: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
        case annotate
        case act
        case clarify
        case done
    }

    public var mode: Mode
    public var replyText: String
    public var annotations: [AnnotationSpec]?
    public var action: ActionSpec?

    public init(
        mode: Mode,
        replyText: String,
        annotations: [AnnotationSpec]? = nil,
        action: ActionSpec? = nil
    ) {
        self.mode = mode
        self.replyText = replyText
        self.annotations = annotations
        self.action = action
    }
}
