import Foundation
import SkydiveCore

public struct TranscriptStore: Sendable, Equatable {
    public static let defaultMaxEntries = 100

    public let maxEntries: Int
    public private(set) var entries: [TranscriptEntry]
    private var streamingAssistantRawTextByTurn: [UUID: String]

    public init(
        maxEntries: Int = TranscriptStore.defaultMaxEntries,
        initialEntries: [TranscriptEntry] = []
    ) {
        let clampedMax = max(1, maxEntries)
        self.maxEntries = clampedMax
        self.entries = Array(initialEntries.suffix(clampedMax))
        self.streamingAssistantRawTextByTurn = [:]
    }

    @discardableResult
    public mutating func upsertVolatileUserText(
        _ text: String,
        turnID: UUID? = nil,
        modality: InputModality = .voice,
        timestamp: Date = Date()
    ) -> TranscriptEntry? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if let volatileIndex = findMatchingVolatileUserIndex(for: turnID) {
                entries.remove(at: volatileIndex)
            }
            return nil
        }

        if let volatileIndex = findMatchingVolatileUserIndex(for: turnID) {
            entries[volatileIndex].turnID = turnID ?? entries[volatileIndex].turnID
            entries[volatileIndex].text = trimmed
            entries[volatileIndex].isFinal = false
            entries[volatileIndex].modality = modality
            entries[volatileIndex].timestamp = timestamp
            return entries[volatileIndex]
        }

        let created = TranscriptEntry(
            turnID: turnID,
            role: .user,
            text: trimmed,
            isFinal: false,
            modality: modality,
            timestamp: timestamp
        )
        entries.append(created)
        trimToMaxEntries()
        return created
    }

    @discardableResult
    public mutating func recordFinalUserText(
        _ text: String,
        turnID: UUID,
        modality: InputModality,
        timestamp: Date = Date()
    ) -> TranscriptEntry? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        if let volatileIndex = findMatchingVolatileUserIndex(for: turnID) {
            entries[volatileIndex].turnID = turnID
            entries[volatileIndex].text = trimmed
            entries[volatileIndex].isFinal = true
            entries[volatileIndex].modality = modality
            entries[volatileIndex].timestamp = timestamp
            return entries[volatileIndex]
        }

        let created = TranscriptEntry(
            turnID: turnID,
            role: .user,
            text: trimmed,
            isFinal: true,
            modality: modality,
            timestamp: timestamp
        )
        entries.append(created)
        trimToMaxEntries()
        return created
    }

    @discardableResult
    public mutating func appendAssistantPreviewDelta(
        _ delta: String,
        turnID: UUID,
        modality: InputModality,
        timestamp: Date = Date()
    ) -> TranscriptEntry? {
        guard !delta.isEmpty else {
            return nil
        }

        let combined = streamingAssistantRawTextByTurn[turnID, default: ""] + delta
        streamingAssistantRawTextByTurn[turnID] = combined

        let concise = Self.conciseReplyText(from: combined, maxSentences: 2)
        guard !concise.isEmpty else {
            return nil
        }

        if let existingIndex = entries.lastIndex(where: { $0.role == .assistant && $0.turnID == turnID }) {
            entries[existingIndex].text = concise
            entries[existingIndex].isFinal = false
            entries[existingIndex].modality = modality
            entries[existingIndex].timestamp = timestamp
            return entries[existingIndex]
        }

        let created = TranscriptEntry(
            turnID: turnID,
            role: .assistant,
            text: concise,
            isFinal: false,
            modality: modality,
            timestamp: timestamp
        )
        entries.append(created)
        trimToMaxEntries()
        return created
    }

    @discardableResult
    public mutating func recordFinalAssistantReply(
        _ replyText: String,
        turnID: UUID,
        modality: InputModality,
        timestamp: Date = Date()
    ) -> TranscriptEntry? {
        streamingAssistantRawTextByTurn.removeValue(forKey: turnID)
        let concise = Self.conciseReplyText(from: replyText, maxSentences: 2)

        guard !concise.isEmpty else {
            discardVolatileAssistantPreview(turnID: turnID)
            return nil
        }

        if let existingIndex = entries.lastIndex(where: { $0.role == .assistant && $0.turnID == turnID }) {
            entries[existingIndex].text = concise
            entries[existingIndex].isFinal = true
            entries[existingIndex].modality = modality
            entries[existingIndex].timestamp = timestamp
            return entries[existingIndex]
        }

        let created = TranscriptEntry(
            turnID: turnID,
            role: .assistant,
            text: concise,
            isFinal: true,
            modality: modality,
            timestamp: timestamp
        )
        entries.append(created)
        trimToMaxEntries()
        return created
    }

    public mutating func discardVolatileAssistantPreview(turnID: UUID) {
        streamingAssistantRawTextByTurn.removeValue(forKey: turnID)
        entries.removeAll { entry in
            entry.role == .assistant && entry.turnID == turnID && !entry.isFinal
        }
    }

    public mutating func clear() {
        entries.removeAll(keepingCapacity: false)
        streamingAssistantRawTextByTurn.removeAll(keepingCapacity: false)
    }

    /// Clamps model replies to at most `maxSentences` (`<= 2` sentences per DESIGN.md §3.1)
    /// across Japanese (`。`, `！`, `？`) and English (`.`, `!`, `?` followed by whitespace or end),
    /// preserving decimal numbers, version numbers, and IPv4 literals.
    public static func conciseReplyText(from rawText: String, maxSentences: Int = 2) -> String {
        let collapsed = rawText
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        guard !collapsed.isEmpty else {
            return ""
        }

        let limit = max(1, maxSentences)
        let characters = Array(collapsed)
        var sentenceCount = 0
        var index = 0

        while index < characters.count {
            let ch = characters[index]
            let isJapaneseTerminator = (ch == "。" || ch == "！" || ch == "？")
            let isAsciiTerminator = (ch == "." || ch == "!" || ch == "?")

            if isJapaneseTerminator {
                var endIndex = index
                while endIndex + 1 < characters.count && isClosingQuoteOrBracket(characters[endIndex + 1]) {
                    endIndex += 1
                }
                sentenceCount += 1
                if sentenceCount >= limit {
                    return String(characters[0...endIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                index = endIndex + 1
                continue
            }

            if isAsciiTerminator {
                // Skip decimal points / IP addresses / dotted identifiers where terminator is followed by alphanumeric.
                var endIndex = index
                while endIndex + 1 < characters.count && (characters[endIndex + 1] == "." || characters[endIndex + 1] == "!" || characters[endIndex + 1] == "?") {
                    endIndex += 1
                }
                var afterQuotes = endIndex
                while afterQuotes + 1 < characters.count && isClosingQuoteOrBracket(characters[afterQuotes + 1]) {
                    afterQuotes += 1
                }

                let isAtEnd = (afterQuotes + 1 >= characters.count)
                let followedBySpace = !isAtEnd && characters[afterQuotes + 1].isWhitespace
                if isAtEnd || followedBySpace {
                    sentenceCount += 1
                    if sentenceCount >= limit {
                        return String(characters[0...afterQuotes]).trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    index = afterQuotes + 1
                    continue
                }
            }

            index += 1
        }

        return collapsed
    }

    private static func isClosingQuoteOrBracket(_ ch: Character) -> Bool {
        switch ch {
        case "\"", "'", "”", "’", "」", "』", ")", "）", "]":
            return true
        default:
            return false
        }
    }

    private func findMatchingVolatileUserIndex(for turnID: UUID?) -> Int? {
        if let turnID {
            if let exactIndex = entries.lastIndex(where: { $0.role == .user && !$0.isFinal && $0.turnID == turnID }) {
                return exactIndex
            }
        }
        if let lastIndex = entries.indices.last,
           entries[lastIndex].role == .user,
           !entries[lastIndex].isFinal,
           (entries[lastIndex].turnID == nil || entries[lastIndex].turnID == turnID) {
            return lastIndex
        }
        return nil
    }

    private mutating func trimToMaxEntries() {
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
    }
}
