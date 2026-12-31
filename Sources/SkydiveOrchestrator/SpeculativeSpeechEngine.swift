import CoreGraphics
import Foundation
import SkydiveCore

public enum ReversiblePreActionKind: Sendable, Equatable {
    case activateApplication(bundleIdentifier: String, appName: String)
    case focusContainerCandidate(candidateID: String, snapshotEpoch: UInt64)
    case scrollViewport(deltaXPt: Double, deltaYPt: Double)
}

public enum SpeculativeTransitionDirective: Sendable, Equatable {
    case noChange
    case triggerOnsetSnapshotCapture(utteranceID: UUID, speechStartTicks: UInt64)
    case presentOrUpdatePreviewTarget(
        target: SpeculativePreviewTarget,
        optionalReversiblePreAction: ReversiblePreActionKind?
    )
    case executeReversiblePreAction(
        utteranceID: UUID,
        action: ReversiblePreActionKind
    )
    case cancelPreviewAndPreActions(utteranceID: UUID, matchedNegationOrCorrection: String)
    case commitFinalUtteranceToPhase2(
        utteranceID: UUID,
        finalText: String,
        speechStartTicks: UInt64,
        speechEndTicks: UInt64
    )
}

public enum NegationAndCorrectionLexicon: Sendable {
    /// DESIGN.md §4.6 explicit tokens + Japanese clause-final morphological negations:
    public static let japaneseMarkers: [String] = [
        "やっぱり", "やっぱ", "違う", "ちがう", "じゃなくて", "ではなく", "じゃなく",
        "待って", "まって", "やめて", "止めて", "ストップ", "キャンセル",
        "しないで", "ないで", "削除しない", "消さない", "閉じない", "送らない", "送信しない",
        "公開しない", "変えない", "押さない", "クリックしない", "触らない"
    ]

    /// Matched strictly on ASCII word boundaries (`\b...\b` after NFKC + lowercasing, normalizing curly `’` -> `'`)
    /// so `"no"`, `"stop"`, `"wait"`, and `"cancel"` NEVER false-trigger on `"notes"`, `"numbers"`, `"stopwatch"`, or `"cancellation"`.
    public static let englishWordAndPhraseMarkers: [String] = [
        "no", "nope", "wait", "hold on", "instead", "don't", "dont", "do not",
        "never mind", "nevermind", "cancel", "stop", "not that", "skip that"
    ]

    private static let nonWaitMattePrefixes: Set<Character> = [
        "決", "始", "集", "溜", "詰", "染", "広", "高", "深", "強", "弱", "早", "固"
    ]

    /// Returns the first matched negation/correction marker in NFKC-normalized lowercase text, or `nil`.
    public static func firstMatch(in transcript: String) -> String? {
        let normalized = normalizeText(transcript)
        guard !normalized.isEmpty else {
            return nil
        }

        var earliestMatch: (lowerBound: String.Index, length: Int, marker: String)?

        for marker in japaneseMarkers {
            let normalizedMarker = normalizeText(marker)
            guard !normalizedMarker.isEmpty else {
                continue
            }
            var searchStart = normalized.startIndex
            while searchStart < normalized.endIndex,
                  let range = normalized.range(of: normalizedMarker, range: searchStart..<normalized.endIndex) {
                let isFalsePositive: Bool
                if normalizedMarker == "まって", range.lowerBound > normalized.startIndex {
                    let prevChar = normalized[normalized.index(before: range.lowerBound)]
                    isFalsePositive = nonWaitMattePrefixes.contains(prevChar)
                } else if normalizedMarker == "ないで", range.lowerBound > normalized.startIndex {
                    let prevChar = normalized[normalized.index(before: range.lowerBound)]
                    isFalsePositive = (prevChar == "つ" || prevChar == "繋")
                } else {
                    isFalsePositive = false
                }

                if !isFalsePositive {
                    earliestMatch = selectBetterMatch(
                        current: earliestMatch,
                        candidate: (range.lowerBound, normalizedMarker.count, marker)
                    )
                    break
                }
                searchStart = normalized.index(after: range.lowerBound)
            }
        }

        for marker in englishWordAndPhraseMarkers {
            let normalizedMarker = normalizeText(marker)
            guard !normalizedMarker.isEmpty else {
                continue
            }
            var searchStart = normalized.startIndex
            while searchStart < normalized.endIndex,
                  let range = normalized.range(of: normalizedMarker, range: searchStart..<normalized.endIndex) {
                if isOnASCIIWordBoundaries(range: range, in: normalized) {
                    earliestMatch = selectBetterMatch(
                        current: earliestMatch,
                        candidate: (range.lowerBound, normalizedMarker.count, marker)
                    )
                    break
                }
                searchStart = normalized.index(after: range.lowerBound)
            }
        }

        return earliestMatch?.marker
    }

    static func normalizeText(_ raw: String) -> String {
        raw.precomposedStringWithCompatibilityMapping
            .lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    static func isOnASCIIWordBoundaries(range: Range<String.Index>, in text: String) -> Bool {
        if range.lowerBound > text.startIndex {
            let prev = text[text.index(before: range.lowerBound)]
            if isASCIIWordCharacter(prev) {
                return false
            }
        }
        if range.upperBound < text.endIndex {
            let next = text[range.upperBound]
            if isASCIIWordCharacter(next) {
                return false
            }
        }
        return true
    }

    private static func isASCIIWordCharacter(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber || ch == "'")
    }

    private static func selectBetterMatch(
        current: (lowerBound: String.Index, length: Int, marker: String)?,
        candidate: (lowerBound: String.Index, length: Int, marker: String)
    ) -> (lowerBound: String.Index, length: Int, marker: String) {
        guard let current else {
            return candidate
        }
        if candidate.lowerBound < current.lowerBound {
            return candidate
        }
        if candidate.lowerBound == current.lowerBound && candidate.length > current.length {
            return candidate
        }
        return current
    }
}

public enum SpeculativeCandidateMatcher: Sendable {
    /// Read-only phonetic/katakana alias table used ONLY for local candidate matching (never mutates user transcript):
    /// Observed in M0 `docs/host-baseline.json`: `SpeechTranscriber` can transcribe "凡例" as "判例" and "Numbers" as "ナンバーズ".
    public static let nonMutatingASRHomophoneAliases: [String: [String]] = [
        "判例": ["凡例"],
        "凡例": ["判例"],
        "レジェンド": ["凡例", "legend"],
        "ナンバーズ": ["numbers"],
        "ファインダー": ["finder"],
        "サファリ": ["safari"],
        "メモ": ["notes", "note", "skydivenotefixture"]
    ]

    private static let nonPreviewContainerRoles: Set<String> = [
        "AXApplication",
        "AXWindow",
        "AXMenuBar",
        "AXScrollArea",
        "AXSplitGroup",
        "AXLayoutArea"
    ]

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

    private static let englishStopwords: Set<String> = [
        "click", "double", "right", "press", "tap", "select", "choose", "open",
        "activate", "focus", "type", "enter", "set", "change", "make", "move",
        "drag", "scroll", "annotate", "highlight", "show", "point", "where",
        "how", "what", "is", "are", "can", "do", "i", "the", "a", "an", "to",
        "on", "in", "at", "of", "for", "into", "from", "with", "and", "then",
        "please", "now", "button", "control", "item", "field"
    ]

    private static let japaneseCommandDelimiters: [String] = [
        "ダブルクリックして", "ダブルクリック", "右クリックして", "右クリック",
        "クリックして", "クリック", "押してください", "押して", "押す",
        "選択して", "選択", "選んで", "選ぶ", "開いて", "開く",
        "変えて", "変更して", "変更", "入力して", "入力",
        "配置して", "配置", "移動して", "移動", "スクロールして", "スクロール",
        "確認して", "確認", "教えて", "ください", "お願い", "どこで", "どこ", "どうやって",
        "にして", "して"
    ]

    private static let japaneseParticlesAndPunctuation: Set<Character> = [
        "を", "に", "へ", "で", "の", "が", "は", "と", "や", "も",
        "、", "。", "？", "！", "・", "：", "（", "）", "(", ")", "?", "!", ",", "."
    ]

    /// Emits a pure Quartz `SpeculativePreviewTarget` (using `SpeculativePreviewGeometry.clampedHighlightRect` from `SkydiveCore`);
    /// display assignment and `"Preview"` badge clamping happen once on `@MainActor` inside `OverlayPresenting.setSpeculativePreview`.
    public static func matchBestCandidate(
        volatileTranscript: String,
        in snapshot: ObservationSnapshot,
        utteranceID: UUID,
        nowContinuousTicks: UInt64
    ) -> SpeculativePreviewTarget? {
        let normalizedTranscript = NegationAndCorrectionLexicon.normalizeText(volatileTranscript)
        guard !normalizedTranscript.isEmpty,
              NegationAndCorrectionLexicon.firstMatch(in: volatileTranscript) == nil else {
            return nil
        }

        let transcriptVariants = expandTranscriptVariants(normalizedTranscript)
        let extractedQueryTerms = extractCandidateQueryTerms(from: normalizedTranscript)

        struct ScoredMatch {
            let candidate: CandidateElement
            let textMatchScore: Int
            let tieBreakerScore: Int
            let matchedTerm: String
            let normalizedPrimaryLabel: String
        }

        var scored: [ScoredMatch] = []
        scored.reserveCapacity(snapshot.candidates.count)

        for candidate in snapshot.candidates {
            guard candidate.enabled,
                  !nonPreviewContainerRoles.contains(candidate.role),
                  candidate.screenRectPt.width > 0.5,
                  candidate.screenRectPt.height > 0.5,
                  SpeculativePreviewGeometry.clampedHighlightRect(forAnchorQuartzPt: candidate.screenRectPt) != nil else {
                continue
            }

            let rawLabels: [(text: String, weightBonus: Int)] = [
                (candidate.title ?? "", 120),
                (candidate.descriptionText ?? "", 60),
                (candidate.valuePreview ?? "", 20)
            ]

            var bestTextScore = 0
            var bestTerm = ""
            var primaryLabel = ""

            for (rawLabel, bonus) in rawLabels {
                let normalizedLabel = NegationAndCorrectionLexicon.normalizeText(rawLabel)
                guard isEligibleCandidateLabel(normalizedLabel) else {
                    continue
                }
                if primaryLabel.isEmpty {
                    primaryLabel = normalizedLabel
                }

                // 1. Direct or homophone-alias presence of the full candidate label in the volatile transcript.
                for (variantIndex, transcriptVariant) in transcriptVariants.enumerated() {
                    if containsTermCleanly(term: normalizedLabel, in: transcriptVariant) {
                        let aliasPenalty = variantIndex == 0 ? 0 : 40
                        let score = 900 + bonus + (normalizedLabel.count * 30) - aliasPenalty
                        if score > bestTextScore {
                            bestTextScore = score
                            bestTerm = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                }

                // 2. Extracted query term matching candidate label (exact equality or clean containment).
                for queryTerm in extractedQueryTerms {
                    for queryVariant in expandTermVariants(queryTerm) {
                        guard isEligibleCandidateLabel(queryVariant) else {
                            continue
                        }
                        if normalizedLabel == queryVariant {
                            let score = 1_100 + bonus + (queryVariant.count * 30)
                            if score > bestTextScore {
                                bestTextScore = score
                                bestTerm = queryTerm
                            }
                        } else if containsTermCleanly(term: queryVariant, in: normalizedLabel) {
                            let score = 520 + bonus + (queryVariant.count * 24)
                            if score > bestTextScore {
                                bestTextScore = score
                                bestTerm = queryTerm
                            }
                        }
                    }
                }
            }

            guard bestTextScore > 0 else {
                continue
            }

            var tieBreaker = 0
            if interactiveRoles.contains(candidate.role) {
                tieBreaker += 80
            }
            if candidate.isAXCandidate {
                tieBreaker += 40
            }
            if let frontmostWindowID = snapshot.windowID, candidate.windowID == frontmostWindowID {
                tieBreaker += 20
            }

            scored.append(
                ScoredMatch(
                    candidate: candidate,
                    textMatchScore: bestTextScore,
                    tieBreakerScore: tieBreaker,
                    matchedTerm: bestTerm.isEmpty ? (candidate.title ?? candidate.id) : bestTerm,
                    normalizedPrimaryLabel: primaryLabel
                )
            )
        }

        guard !scored.isEmpty else {
            return nil
        }

        scored.sort { lhs, rhs in
            let lhsTotal = lhs.textMatchScore + lhs.tieBreakerScore
            let rhsTotal = rhs.textMatchScore + rhs.tieBreakerScore
            if lhsTotal != rhsTotal {
                return lhsTotal > rhsTotal
            }
            if lhs.textMatchScore != rhs.textMatchScore {
                return lhs.textMatchScore > rhs.textMatchScore
            }
            return lhs.candidate.id < rhs.candidate.id
        }

        let top = scored[0]
        // Refuse to guess if two distinct same-tier candidates share identical top score and identical label.
        if scored.count >= 2 {
            let runnerUp = scored[1]
            let topTotal = top.textMatchScore + top.tieBreakerScore
            let runnerUpTotal = runnerUp.textMatchScore + runnerUp.tieBreakerScore
            if topTotal == runnerUpTotal
                && top.normalizedPrimaryLabel == runnerUp.normalizedPrimaryLabel
                && top.candidate.id != runnerUp.candidate.id {
                return nil
            }
        }

        return SpeculativePreviewTarget(
            utteranceID: utteranceID,
            snapshotEpoch: snapshot.epoch,
            candidateID: top.candidate.id,
            anchorRectQuartzPt: top.candidate.screenRectPt,
            matchedTerm: top.matchedTerm,
            matchedAtContinuousTicks: nowContinuousTicks
        )
    }

    private static func expandTranscriptVariants(_ normalizedTranscript: String) -> [String] {
        var variants: [String] = [normalizedTranscript]
        var seen: Set<String> = [normalizedTranscript]
        for (source, targets) in nonMutatingASRHomophoneAliases {
            let normalizedSource = NegationAndCorrectionLexicon.normalizeText(source)
            guard !normalizedSource.isEmpty, normalizedTranscript.contains(normalizedSource) else {
                continue
            }
            for target in targets {
                let normalizedTarget = NegationAndCorrectionLexicon.normalizeText(target)
                let replaced = normalizedTranscript.replacingOccurrences(of: normalizedSource, with: normalizedTarget)
                if !replaced.isEmpty && seen.insert(replaced).inserted {
                    variants.append(replaced)
                }
            }
        }
        return variants
    }

    private static func expandTermVariants(_ term: String) -> [String] {
        var variants: [String] = [term]
        var seen: Set<String> = [term]
        if let direct = nonMutatingASRHomophoneAliases[term] {
            for alias in direct {
                let norm = NegationAndCorrectionLexicon.normalizeText(alias)
                if !norm.isEmpty && seen.insert(norm).inserted {
                    variants.append(norm)
                }
            }
        }
        for (source, targets) in nonMutatingASRHomophoneAliases where term.contains(source) {
            for target in targets {
                let normTarget = NegationAndCorrectionLexicon.normalizeText(target)
                let replaced = term.replacingOccurrences(of: source, with: normTarget)
                if !replaced.isEmpty && seen.insert(replaced).inserted {
                    variants.append(replaced)
                }
            }
        }
        return variants
    }

    private static func isEligibleCandidateLabel(_ normalized: String) -> Bool {
        guard !normalized.isEmpty else {
            return false
        }
        if normalized.count >= 2 {
            return true
        }
        guard let scalar = normalized.unicodeScalars.first else {
            return false
        }
        // Single-character Kanji controls such as "上", "下", "右", "左" are valid discrete controls.
        return (0x4E00...0x9FFF).contains(scalar.value)
    }

    private static func containsTermCleanly(term: String, in text: String) -> Bool {
        guard !term.isEmpty, !text.isEmpty else {
            return false
        }
        let isPureASCII = term.unicodeScalars.allSatisfy(\.isASCII)
        if isPureASCII {
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let range = text.range(of: term, range: searchStart..<text.endIndex) {
                if NegationAndCorrectionLexicon.isOnASCIIWordBoundaries(range: range, in: text) {
                    return true
                }
                searchStart = text.index(after: range.lowerBound)
            }
            return false
        }
        return text.contains(term)
    }

    private static func extractCandidateQueryTerms(from normalized: String) -> [String] {
        var terms: [String] = []
        var working = normalized

        let quotePairs: [(Character, Character)] = [
            ("「", "」"),
            ("『", "』"),
            ("\"", "\"")
        ]
        for (openQ, closeQ) in quotePairs {
            while let openIdx = working.firstIndex(of: openQ),
                  let closeIdx = working[working.index(after: openIdx)...].firstIndex(of: closeQ) {
                let quoted = String(working[working.index(after: openIdx)..<closeIdx])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !quoted.isEmpty {
                    terms.append(quoted)
                }
                working.replaceSubrange(openIdx...closeIdx, with: " ")
            }
        }

        // Extract ASCII words.
        var asciiToken: [Character] = []
        for ch in working {
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_") {
                asciiToken.append(ch)
            } else if !asciiToken.isEmpty {
                let word = String(asciiToken)
                if word.count >= 2 && !englishStopwords.contains(word) {
                    terms.append(word)
                }
                asciiToken.removeAll(keepingCapacity: true)
            }
        }
        if !asciiToken.isEmpty {
            let word = String(asciiToken)
            if word.count >= 2 && !englishStopwords.contains(word) {
                terms.append(word)
            }
        }

        // Extract Japanese content stems without stripping domain nouns like "テストメモ".
        var cjkWorking = String(working.map { $0.isASCII ? Character(" ") : $0 })
        for delimiter in japaneseCommandDelimiters {
            cjkWorking = cjkWorking.replacingOccurrences(of: delimiter, with: " ")
        }

        var stemBuffer: [Character] = []
        for ch in cjkWorking {
            if ch.isWhitespace || japaneseParticlesAndPunctuation.contains(ch) {
                if !stemBuffer.isEmpty {
                    let stem = String(stemBuffer)
                    if isEligibleCandidateLabel(stem) {
                        terms.append(stem)
                    }
                    stemBuffer.removeAll(keepingCapacity: true)
                }
            } else {
                stemBuffer.append(ch)
            }
        }
        if !stemBuffer.isEmpty {
            let stem = String(stemBuffer)
            if isEligibleCandidateLabel(stem) {
                terms.append(stem)
            }
        }

        var seen: Set<String> = []
        return terms.filter { seen.insert($0).inserted }
    }
}

// MARK: - Phase 1 Speculative Speech State Machine & 6-Condition Reversible Pre-Action Gate

public struct SpeculativeSpeechEngine: Sendable {
    public static let multiClausePauseFloorNanoseconds: UInt64 = 300_000_000 // >= 300 ms

    private static let japaneseMutatingVerbFragments: [String] = [
        "削除", "消", "閉", "送信", "公開", "保存", "変え", "変更", "入力", "書", "移動",
        "クリック", "押", "ドラッグ", "ペースト", "貼り付け", "切り取り"
    ]

    private static let englishMutatingVerbs: Set<String> = [
        "delete", "remove", "clear", "close", "send", "publish", "save",
        "change", "edit", "set", "type", "move", "click", "doubleclick",
        "rightclick", "press", "drag", "paste", "cut", "submit"
    ]

    private static let containerFocusRoles: Set<String> = [
        "AXGroup",
        "AXScrollArea",
        "AXOutline",
        "AXTable",
        "AXList",
        "AXWebArea"
    ]

    public private(set) var phase1State: SpeculativePhase1State = .inactive
    private var activeUtteranceID: UUID?
    private var activeSpeechStartTicks: UInt64 = 0
    private var lastVolatileEmittedTicks: UInt64?
    private var lastClause1Text: String?
    private var hasExecutedReversiblePreAction: Bool = false
    private var currentPreviewTarget: SpeculativePreviewTarget?
    private var currentRenderedRing: SpeculativePreviewRing?

    public init() {}

    public mutating func reset() {
        phase1State = .inactive
        activeUtteranceID = nil
        activeSpeechStartTicks = 0
        lastVolatileEmittedTicks = nil
        lastClause1Text = nil
        hasExecutedReversiblePreAction = false
        currentPreviewTarget = nil
        currentRenderedRing = nil
    }

    public mutating func handleSpeechStarted(
        utteranceID: UUID,
        atContinuousTicks: UInt64
    ) -> SpeculativeTransitionDirective {
        activeUtteranceID = utteranceID
        activeSpeechStartTicks = atContinuousTicks
        lastVolatileEmittedTicks = nil
        lastClause1Text = nil
        hasExecutedReversiblePreAction = false
        currentPreviewTarget = nil
        currentRenderedRing = nil
        phase1State = .capturingOnset(
            utteranceID: utteranceID,
            speechStartContinuousTicks: atContinuousTicks
        )
        return .triggerOnsetSnapshotCapture(
            utteranceID: utteranceID,
            speechStartTicks: atContinuousTicks
        )
    }

    public mutating func recordRenderedPreviewRing(_ ring: SpeculativePreviewRing?) {
        currentRenderedRing = ring
        if case .previewing(let target, _, let executed) = phase1State {
            phase1State = .previewing(
                target: target,
                renderedRing: ring,
                executedReversibleAction: executed
            )
        }
    }

    public mutating func handleTranscriptSegment(
        _ segment: SpeechTranscriptSegment,
        snapshot: ObservationSnapshot?,
        runningApplications: [RunningApplicationDescriptor],
        isListeningAndActionPermitted: Bool
    ) -> SpeculativeTransitionDirective {
        if activeUtteranceID != segment.utteranceID {
            _ = handleSpeechStarted(
                utteranceID: segment.utteranceID,
                atContinuousTicks: segment.speechStartContinuousTicks
            )
        }

        if segment.isFinal {
            let startTicks = activeSpeechStartTicks > 0 ? activeSpeechStartTicks : segment.speechStartContinuousTicks
            let endTicks = segment.audioEndContinuousTicks ?? segment.emittedAtContinuousTicks
            reset()
            return .commitFinalUtteranceToPhase2(
                utteranceID: segment.utteranceID,
                finalText: segment.text,
                speechStartTicks: startTicks,
                speechEndTicks: endTicks
            )
        }

        // Once cancelled by negation/correction, suppress all further Phase 1 previews and pre-actions for this utterance.
        if case .cancelledByNegationOrCorrection(let cancelledID, _, _) = phase1State,
           cancelledID == segment.utteranceID {
            lastVolatileEmittedTicks = segment.emittedAtContinuousTicks
            return .noChange
        }

        // Immediate negation & correction cancellation (< 5 ms, 0 premature commits).
        if let matchedMarker = NegationAndCorrectionLexicon.firstMatch(in: segment.text) {
            phase1State = .cancelledByNegationOrCorrection(
                utteranceID: segment.utteranceID,
                matchedMarker: matchedMarker,
                cancelledAtContinuousTicks: segment.emittedAtContinuousTicks
            )
            currentPreviewTarget = nil
            currentRenderedRing = nil
            lastVolatileEmittedTicks = segment.emittedAtContinuousTicks
            return .cancelPreviewAndPreActions(
                utteranceID: segment.utteranceID,
                matchedNegationOrCorrection: matchedMarker
            )
        }

        let previousVolatileTicks = lastVolatileEmittedTicks
        lastVolatileEmittedTicks = segment.emittedAtContinuousTicks

        let reversibleAction = evaluateSixConditionReversiblePreActionGate(
            volatileText: segment.text,
            emittedAtTicks: segment.emittedAtContinuousTicks,
            previousVolatileTicks: previousVolatileTicks,
            snapshot: snapshot,
            runningApplications: runningApplications,
            isListeningAndActionPermitted: isListeningAndActionPermitted
        )
        if reversibleAction != nil {
            hasExecutedReversiblePreAction = true
        }

        let matchedTarget: SpeculativePreviewTarget?
        if let snapshot {
            matchedTarget = SpeculativeCandidateMatcher.matchBestCandidate(
                volatileTranscript: segment.text,
                in: snapshot,
                utteranceID: segment.utteranceID,
                nowContinuousTicks: segment.emittedAtContinuousTicks
            )
        } else {
            matchedTarget = nil
        }

        if let matchedTarget {
            let targetChanged = currentPreviewTarget?.candidateID != matchedTarget.candidateID
                || currentPreviewTarget?.snapshotEpoch != matchedTarget.snapshotEpoch
                || currentPreviewTarget?.anchorRectQuartzPt != matchedTarget.anchorRectQuartzPt
            currentPreviewTarget = matchedTarget
            phase1State = .previewing(
                target: matchedTarget,
                renderedRing: targetChanged ? nil : currentRenderedRing,
                executedReversibleAction: hasExecutedReversiblePreAction
            )
            if targetChanged || reversibleAction != nil {
                return .presentOrUpdatePreviewTarget(
                    target: matchedTarget,
                    optionalReversiblePreAction: reversibleAction
                )
            }
            return .noChange
        }

        if let reversibleAction {
            return .executeReversiblePreAction(
                utteranceID: segment.utteranceID,
                action: reversibleAction
            )
        }

        return .noChange
    }

    // MARK: - Conservative 6-Condition Reversible Pre-Action Gate (DESIGN.md §4.6, M3_PLAN.md §3.3)

    private mutating func evaluateSixConditionReversiblePreActionGate(
        volatileText: String,
        emittedAtTicks: UInt64,
        previousVolatileTicks: UInt64?,
        snapshot: ObservationSnapshot?,
        runningApplications: [RunningApplicationDescriptor],
        isListeningAndActionPermitted: Bool
    ) -> ReversiblePreActionKind? {
        // At most once per utterance & Condition (vi): state == .listening && permissionMonitor.preflightAction().isGranted
        guard !hasExecutedReversiblePreAction, isListeningAndActionPermitted else {
            lastClause1Text = nil
            return nil
        }

        // Condition (ii): zero negation or correction markers anywhere in volatile text.
        guard NegationAndCorrectionLexicon.firstMatch(in: volatileText) == nil else {
            return nil
        }

        // Condition (i): explicit clause separator ("、", ",", "から", "そして", "then ") + genuine >= 300 ms inter-token pause.
        guard let split = Self.splitFirstExplicitClause(in: volatileText) else {
            lastClause1Text = nil
            return nil
        }

        let clause1 = split.clause1
        guard !clause1.isEmpty else {
            lastClause1Text = nil
            return nil
        }

        // Never fire on the first volatile event introducing a clause separator or revising Clause 1;
        // require a subsequent volatile event preserving the exact same Clause 1 after a >= 300 ms pause.
        guard let previousClause1 = lastClause1Text, previousClause1 == clause1 else {
            lastClause1Text = clause1
            return nil
        }

        guard let previousVolatileTicks else {
            return nil
        }
        let elapsedPauseNs = MonotonicTime.elapsedNanoseconds(
            from: previousVolatileTicks,
            to: emittedAtTicks
        )
        guard elapsedPauseNs >= Self.multiClausePauseFloorNanoseconds else {
            return nil
        }

        // Condition (iii): Clause 1 contains zero mutating or destructive verbs.
        guard !Self.containsMutatingOrDestructiveVerb(in: clause1) else {
            return nil
        }

        // Conditions (iv) & (v): Clause 1 matches an explicit reversible app-fronting, container-focus, or viewport scroll intent.
        if let appAction = Self.matchReversibleAppActivation(in: clause1, runningApplications: runningApplications, frontmostBundleID: snapshot?.frontmostBundleID) {
            return appAction
        }
        if let scrollAction = Self.matchReversibleViewportScroll(in: clause1) {
            return scrollAction
        }
        if let snapshot, let focusAction = Self.matchReversibleContainerFocus(in: clause1, snapshot: snapshot) {
            return focusAction
        }

        return nil
    }

    private static func splitFirstExplicitClause(
        in rawText: String
    ) -> (clause1: String, separator: String, clause2Remainder: String)? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        let punctuationSeparators = ["、", ","]
        for sep in punctuationSeparators {
            if let range = trimmed.range(of: sep) {
                let c1 = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let c2 = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !c1.isEmpty {
                    return (c1, sep, c2)
                }
            }
        }

        let connectorSeparators = ["そして", "てから", "から"]
        for sep in connectorSeparators {
            if let range = trimmed.range(of: sep) {
                let prefix = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let suffix = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !prefix.isEmpty {
                    let c1 = sep == "てから" ? (prefix + "て") : prefix
                    return (c1, sep, suffix)
                }
            }
        }

        let lower = trimmed.lowercased()
        if let thenRange = lower.range(of: "then ") {
            if NegationAndCorrectionLexicon.isOnASCIIWordBoundaries(
                range: thenRange.lowerBound..<lower.index(thenRange.lowerBound, offsetBy: 4),
                in: lower
            ) {
                let c1Offset = lower.distance(from: lower.startIndex, to: thenRange.lowerBound)
                let c2Offset = lower.distance(from: lower.startIndex, to: thenRange.upperBound)
                let c1End = trimmed.index(trimmed.startIndex, offsetBy: c1Offset)
                let c2Start = trimmed.index(trimmed.startIndex, offsetBy: c2Offset)
                let c1 = String(trimmed[..<c1End]).trimmingCharacters(in: .whitespacesAndNewlines)
                let c2 = String(trimmed[c2Start...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !c1.isEmpty {
                    return (c1, "then ", c2)
                }
            }
        }

        return nil
    }

    static func containsMutatingOrDestructiveVerb(in clause: String) -> Bool {
        let normalized = NegationAndCorrectionLexicon.normalizeText(clause)
        guard !normalized.isEmpty else {
            return false
        }
        for fragment in japaneseMutatingVerbFragments where normalized.contains(fragment) {
            return true
        }
        for verb in englishMutatingVerbs {
            var searchStart = normalized.startIndex
            while searchStart < normalized.endIndex,
                  let range = normalized.range(of: verb, range: searchStart..<normalized.endIndex) {
                if NegationAndCorrectionLexicon.isOnASCIIWordBoundaries(range: range, in: normalized) {
                    return true
                }
                searchStart = normalized.index(after: range.lowerBound)
            }
        }
        return false
    }

    private static func matchReversibleAppActivation(
        in clause1: String,
        runningApplications: [RunningApplicationDescriptor],
        frontmostBundleID: String?
    ) -> ReversiblePreActionKind? {
        guard !runningApplications.isEmpty else {
            return nil
        }
        let normalized = NegationAndCorrectionLexicon.normalizeText(clause1)
        let hasJapaneseActivationIntent = normalized.contains("開い")
            || normalized.contains("開く")
            || normalized.contains("前に出し")
            || normalized.contains("前面に")
            || normalized.contains("切り替え")
            || normalized.contains("アクティブに")
        let hasEnglishActivationIntent = containsASCIIWord("open", in: normalized)
            || containsASCIIWord("activate", in: normalized)
            || containsASCIIWord("focus", in: normalized)
            || normalized.contains("switch to")
            || normalized.contains("bring ")

        guard hasJapaneseActivationIntent || hasEnglishActivationIntent else {
            return nil
        }

        var matchedBundleIDs: Set<String> = []
        var chosenApp: (bundleID: String, appName: String)?

        for app in runningApplications {
            let bundleID = app.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bundleID.isEmpty else {
                continue
            }
            let candidates = [
                bundleID,
                app.localizedName ?? "",
                app.bundleDisplayName ?? ""
            ]
            for rawName in candidates {
                let normName = NegationAndCorrectionLexicon.normalizeText(rawName)
                guard normName.count >= 2 else {
                    continue
                }
                let matches: Bool
                if normName.unicodeScalars.allSatisfy(\.isASCII) {
                    matches = containsASCIIPhrase(normName, in: normalized)
                } else {
                    matches = normalized.contains(normName)
                }
                if matches {
                    matchedBundleIDs.insert(bundleID.lowercased())
                    let displayName = app.localizedName ?? app.bundleDisplayName ?? bundleID
                    chosenApp = (bundleID, displayName)
                    break
                }
            }
        }

        guard matchedBundleIDs.count == 1, let chosen = chosenApp else {
            return nil
        }
        if let frontmostBundleID,
           frontmostBundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == chosen.bundleID.lowercased() {
            return nil
        }
        return .activateApplication(bundleIdentifier: chosen.bundleID, appName: chosen.appName)
    }

    private static func matchReversibleViewportScroll(in clause1: String) -> ReversiblePreActionKind? {
        let normalized = NegationAndCorrectionLexicon.normalizeText(clause1)
        let hasScrollVerb = normalized.contains("スクロール") || containsASCIIWord("scroll", in: normalized)
        guard hasScrollVerb else {
            return nil
        }
        if normalized.contains("上") || containsASCIIWord("up", in: normalized) {
            return .scrollViewport(deltaXPt: 0.0, deltaYPt: 240.0)
        }
        if normalized.contains("下") || containsASCIIWord("down", in: normalized) {
            return .scrollViewport(deltaXPt: 0.0, deltaYPt: -240.0)
        }
        return nil
    }

    private static func matchReversibleContainerFocus(
        in clause1: String,
        snapshot: ObservationSnapshot
    ) -> ReversiblePreActionKind? {
        let normalized = NegationAndCorrectionLexicon.normalizeText(clause1)
        let hasFocusIntent = normalized.contains("フォーカス") || containsASCIIWord("focus", in: normalized)
        guard hasFocusIntent else {
            return nil
        }
        for candidate in snapshot.candidates where candidate.enabled && containerFocusRoles.contains(candidate.role) {
            let label = NegationAndCorrectionLexicon.normalizeText(candidate.title ?? candidate.descriptionText ?? "")
            guard label.count >= 2 else {
                continue
            }
            if normalized.contains(label) {
                return .focusContainerCandidate(candidateID: candidate.id, snapshotEpoch: snapshot.epoch)
            }
        }
        return nil
    }

    private static func containsASCIIWord(_ word: String, in normalized: String) -> Bool {
        containsASCIIPhrase(word, in: normalized)
    }

    private static func containsASCIIPhrase(_ phrase: String, in normalized: String) -> Bool {
        var searchStart = normalized.startIndex
        while searchStart < normalized.endIndex,
              let range = normalized.range(of: phrase, range: searchStart..<normalized.endIndex) {
            if NegationAndCorrectionLexicon.isOnASCIIWordBoundaries(range: range, in: normalized) {
                return true
            }
            searchStart = normalized.index(after: range.lowerBound)
        }
        return false
    }
}
