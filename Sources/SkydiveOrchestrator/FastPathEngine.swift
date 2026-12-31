import Foundation
import SkydiveCore
import SkydiveMotor

/// 4-way local intent decision returned by `FastPathEngine`.
public enum FastPathRoute: Sendable, Equatable {
    case stop(matchedPhrase: String)
    case localAction(action: ActionSpec, classification: ConsequenceClassificationResult)
    case clarify(reason: String)
    case planner
}

/// Deterministic EN/JA 4-way fast-path router checked before invoking any LLM backend.
///
/// Safety invariants:
/// - Stop phrases are checked FIRST (target <= 10 ms) and invoke `onStop` immediately.
/// - Volatile speech (`isFinal == false`) permits only `.stop` or strictly reversible
///   non-mutating actions (`scroll`, `activateApp`) with `effectiveClass == .none`.
/// - Every `.localAction` passes through `LocalConsequenceClassifier` so Q5 actions
///   can never bypass `HighConsequenceGate`.
/// - Negations (e.g. `"削除しないで"`, `"don't click"`) always fall through to `.planner`.
public struct FastPathEngine: Sendable {
    public static let defaultAppBundleIDs: [String: String] = [
        "finder": "com.apple.finder",
        "safari": "com.apple.Safari",
        "mail": "com.apple.mail",
        "メール": "com.apple.mail",
        "notes": "com.apple.Notes",
        "メモ": "com.apple.Notes",
        "terminal": "com.apple.Terminal",
        "ターミナル": "com.apple.Terminal",
        "textedit": "com.apple.TextEdit",
        "テキストエディット": "com.apple.TextEdit",
        "calculator": "com.apple.calculator",
        "計算機": "com.apple.calculator",
        "settings": "com.apple.systempreferences",
        "system settings": "com.apple.systempreferences",
        "システム設定": "com.apple.systempreferences"
    ]

    private static let stopPhrasesEN: Set<String> = [
        "stop", "halt", "abort", "cancel", "cancel all", "stop now", "emergency stop", "freeze"
    ]
    private static let stopPhrasesJA: Set<String> = [
        "止めて", "とめて", "やめて", "中止", "停止", "ストップ", "緊急停止", "キャンセル", "全部止めて"
    ]
    private static let scrollDownPhrases: Set<String> = [
        "scroll down", "page down", "下にスクロール", "下へスクロール", "下スクロール"
    ]
    private static let scrollUpPhrases: Set<String> = [
        "scroll up", "page up", "上にスクロール", "上へスクロール", "上スクロール"
    ]
    private static let negationMarkersEN = ["don't ", "dont ", "do not ", "never ", "not "]
    private static let negationMarkersJA = ["しないで", "するな", "ずに", "押さない", "開かない", "消さない", "削除しない"]

    public let classifier: LocalConsequenceClassifier
    private let classifyAction: (@Sendable (ActionSpec, ObservationSnapshot) -> ConsequenceClassificationResult)?
    public let appBundleIDs: [String: String]
    public let scrollStepPt: Double

    private static func normalizeAppBundleIDs(_ raw: [String: String]) -> [String: String] {
        Dictionary(
            raw.sorted { $0.key < $1.key }.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    public init(
        classifier: LocalConsequenceClassifier = LocalConsequenceClassifier(),
        appBundleIDs: [String: String] = defaultAppBundleIDs,
        scrollStepPt: Double = 360.0
    ) {
        self.classifier = classifier
        self.appBundleIDs = Self.normalizeAppBundleIDs(appBundleIDs)
        self.scrollStepPt = scrollStepPt
        self.classifyAction = nil
    }

    init(
        classifier: LocalConsequenceClassifier = LocalConsequenceClassifier(),
        appBundleIDs: [String: String] = defaultAppBundleIDs,
        scrollStepPt: Double = 360.0,
        classifyAction: (@Sendable (ActionSpec, ObservationSnapshot) -> ConsequenceClassificationResult)?
    ) {
        self.classifier = classifier
        self.appBundleIDs = Self.normalizeAppBundleIDs(appBundleIDs)
        self.scrollStepPt = scrollStepPt
        self.classifyAction = classifyAction
    }

    private func evaluate(_ action: ActionSpec, snapshot: ObservationSnapshot) -> ConsequenceClassificationResult {
        let local = classifier.classify(action: action, snapshot: snapshot)
        if local.effectiveClass != .none { return local }
        if let injected = classifyAction?(action, snapshot), injected.effectiveClass != .none { return injected }
        return local
    }

    public func route(
        utterance: String,
        isFinal: Bool,
        snapshot: ObservationSnapshot,
        onStop: (() -> Void)? = nil
    ) -> FastPathRoute {
        let normalized = Self.normalize(utterance)
        guard !normalized.isEmpty else { return .planner }

        // 1. Highest priority: immediate EN/JA stop phrases.
        if Self.stopPhrasesEN.contains(normalized) || Self.stopPhrasesJA.contains(normalized) {
            onStop?()
            return .stop(matchedPhrase: normalized)
        }

        // Guard against negated utterances (e.g. "削除しないで", "don't click Send").
        if Self.containsNegation(normalized) {
            return .planner
        }

        // 2. Strictly reversible scroll intents (volatile speech permits only .none classification).
        if Self.scrollDownPhrases.contains(normalized) {
            let action = ActionSpec(kind: .scroll, parameters: .init(scrollDeltaXPt: 0, scrollDeltaYPt: -scrollStepPt))
            let classification = evaluate(action, snapshot: snapshot)
            if !isFinal && classification.effectiveClass != .none { return .planner }
            return .localAction(action: action, classification: classification)
        }
        if Self.scrollUpPhrases.contains(normalized) {
            let action = ActionSpec(kind: .scroll, parameters: .init(scrollDeltaXPt: 0, scrollDeltaYPt: scrollStepPt))
            let classification = evaluate(action, snapshot: snapshot)
            if !isFinal && classification.effectiveClass != .none { return .planner }
            return .localAction(action: action, classification: classification)
        }

        // 3. Reversible app-activation intents (volatile speech permits only .none classification).
        if let appName = Self.extractOpenAppTarget(from: normalized),
           let bundleID = appBundleIDs[appName] {
            let action = ActionSpec(kind: .activateApp, parameters: .init(bundleIdentifier: bundleID))
            let classification = evaluate(action, snapshot: snapshot)
            if !isFinal && classification.effectiveClass != .none { return .planner }
            return .localAction(action: action, classification: classification)
        }

        // 4. Final-only exact single-candidate clicks (never during volatile speech!).
        guard isFinal, let labelQuery = Self.extractClickLabel(from: normalized) else {
            return .planner
        }
        let matches = snapshot.candidates.filter { candidate in
            let fields = [candidate.title, candidate.descriptionText].compactMap { $0.map(Self.normalize) }
            return fields.contains(labelQuery)
        }
        guard !matches.isEmpty else { return .planner }
        if matches.count > 1 {
            return .clarify(reason: "Multiple visible controls match '\(labelQuery)'. Please specify which one.")
        }
        let targetCandidate = matches[0]
        let action = ActionSpec(target: .candidateID(targetCandidate.id), kind: .click)
        // Always classify through LocalConsequenceClassifier so Q5 never bypasses HighConsequenceGate.
        let classification = evaluate(action, snapshot: snapshot)
        return .localAction(action: action, classification: classification)
    }

    private static func normalize(_ raw: String) -> String {
        let trimSet = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: ".,!?;:。、！？「」『』\"'"))
        return raw.trimmingCharacters(in: trimSet)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func containsNegation(_ normalized: String) -> Bool {
        negationMarkersEN.contains { normalized.contains($0) }
            || negationMarkersJA.contains { normalized.contains($0) }
    }

    private static func extractOpenAppTarget(from normalized: String) -> String? {
        if normalized.hasPrefix("open ") {
            let target = String(normalized.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            return target.isEmpty ? nil : target
        }
        for suffix in ["を開いて", "をひらいて", "を起動して", "開いて"] {
            if normalized.hasSuffix(suffix) {
                let target = String(normalized.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                return target.isEmpty ? nil : target
            }
        }
        return nil
    }

    private static func extractClickLabel(from normalized: String) -> String? {
        for prefix in ["click ", "press ", "tap "] {
            if normalized.hasPrefix(prefix) {
                let label = String(normalized.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                return label.isEmpty ? nil : label
            }
        }
        for suffix in ["をクリック", "を押して", "をタップ", "を選択して"] {
            if normalized.hasSuffix(suffix) {
                let label = String(normalized.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                return label.isEmpty ? nil : label
            }
        }
        return nil
    }
}
