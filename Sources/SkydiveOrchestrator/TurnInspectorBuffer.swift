import CoreGraphics
import Foundation
import SkydiveCore

/// Volatile in-memory 5-turn payload ring buffer backing the HUD Turn Payload Inspector (DESIGN.md §5.5).
/// Never persisted to disk; cleared on process exit or explicit `[ Clear In-Memory Turn Inspector ]`.
public struct TurnInspectorBuffer: Sendable, Equatable {
    public static let defaultCapacity = 5

    public let capacity: Int
    public private(set) var entries: [TurnInspectorEntry]

    public init(capacity: Int = TurnInspectorBuffer.defaultCapacity) {
        self.capacity = max(1, capacity)
        self.entries = []
    }

    public var count: Int {
        entries.count
    }

    public var isEmpty: Bool {
        entries.isEmpty
    }

    public var latestEntry: TurnInspectorEntry? {
        entries.last
    }

    public func entry(for turnID: UUID) -> TurnInspectorEntry? {
        entries.first { $0.turnID == turnID }
    }

    public mutating func record(_ entry: TurnInspectorEntry) {
        if let existingIndex = entries.firstIndex(where: { $0.turnID == entry.turnID }) {
            entries[existingIndex] = entry
            return
        }
        if entries.count >= capacity {
            let overflowCount = entries.count - capacity + 1
            entries.removeFirst(overflowCount)
        }
        entries.append(entry)
    }

    public mutating func updatePromptTokens(_ promptTokens: Int, for turnID: UUID) {
        guard let existingIndex = entries.firstIndex(where: { $0.turnID == turnID }) else {
            return
        }
        entries[existingIndex].promptTokens = promptTokens
    }

    /// Immediately prunes any disabled, edited, or deleted custom rule strings not present in
    /// `retainingActiveFormattedRules` from every buffered `TurnInspectorEntry` in place.
    public mutating func scrubInactiveCustomRules(retainingActiveFormattedRules: Set<String>) {
        let normalizedRetained = Set(
            retainingActiveFormattedRules
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        for index in entries.indices {
            entries[index].activeCustomRules.removeAll { rule in
                let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
                return !retainingActiveFormattedRules.contains(rule) && !normalizedRetained.contains(trimmed)
            }
            entries[index].activeCustomRuleCount = entries[index].activeCustomRules.count
        }
    }

    public mutating func clear() {
        entries.removeAll(keepingCapacity: false)
    }

    public static func formatCandidateRow(_ candidate: CandidateElement) -> String {
        var components: [String] = [candidate.id, candidate.role]
        if let subrole = candidate.subrole, !subrole.isEmpty {
            components.append("(\(subrole))")
        }
        if let title = candidate.title, !title.isEmpty {
            components.append("'\(title)'")
        } else if let descriptionText = candidate.descriptionText, !descriptionText.isEmpty {
            components.append("'\(descriptionText)'")
        }
        if let valuePreview = candidate.valuePreview, !valuePreview.isEmpty {
            components.append("value='\(valuePreview)'")
        }
        if !candidate.enabled {
            components.append("disabled")
        }
        if candidate.focused {
            components.append("focused")
        }
        let rect = candidate.screenRectPt
        let x = Int(rect.origin.x.rounded())
        let y = Int(rect.origin.y.rounded())
        let w = Int(rect.size.width.rounded())
        let h = Int(rect.size.height.rounded())
        components.append("[\(x),\(y) \(w)x\(h)]")
        return components.joined(separator: " ")
    }
}
