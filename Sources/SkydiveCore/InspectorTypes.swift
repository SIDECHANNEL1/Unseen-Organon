import CoreGraphics
import Foundation

public struct TurnInspectorEntry: Sendable, Equatable, Codable, Identifiable {
    public var turnID: UUID
    public var id: UUID { turnID }
    public var timestamp: Date
    public var backendBrainLabel: String
    public var systemContractText: String
    public var activeCustomRules: [String] // [] in M1; exact rule texts in M3+
    public var activeCustomRuleCount: Int
    public var userTranscript: String
    public var candidateRowsSent: [String]
    public var imageAttached: Bool
    public var roiImagePNG: Data? // nil in M1; exact transmitted crop bytes in M2+
    public var imageDimsPx: CGSize?
    public var promptTokens: Int

    public init(
        turnID: UUID,
        timestamp: Date = Date(),
        backendBrainLabel: String,
        systemContractText: String,
        activeCustomRules: [String] = [],
        activeCustomRuleCount: Int = 0,
        userTranscript: String,
        candidateRowsSent: [String],
        imageAttached: Bool = false,
        roiImagePNG: Data? = nil,
        imageDimsPx: CGSize? = nil,
        promptTokens: Int
    ) {
        self.turnID = turnID
        self.timestamp = timestamp
        self.backendBrainLabel = backendBrainLabel
        self.systemContractText = systemContractText
        self.activeCustomRules = activeCustomRules
        self.activeCustomRuleCount = activeCustomRuleCount
        self.userTranscript = userTranscript
        self.candidateRowsSent = candidateRowsSent
        self.imageAttached = imageAttached
        self.roiImagePNG = roiImagePNG
        self.imageDimsPx = imageDimsPx
        self.promptTokens = promptTokens
    }
}

public enum TranscriptRole: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case user
    case assistant
}

public struct TranscriptEntry: Sendable, Equatable, Hashable, Codable, Identifiable {
    public var id: UUID
    public var turnID: UUID?
    public var role: TranscriptRole
    public var text: String
    public var isFinal: Bool
    public var modality: InputModality
    public var timestamp: Date

    public init(
        id: UUID = UUID(),
        turnID: UUID? = nil,
        role: TranscriptRole,
        text: String,
        isFinal: Bool = true,
        modality: InputModality = .text,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.turnID = turnID
        self.role = role
        self.text = text
        self.isFinal = isFinal
        self.modality = modality
        self.timestamp = timestamp
    }
}
