import CoreGraphics
import Foundation
import SkydiveCore

public struct VisualTurnEvaluation: Sendable, Equatable, Codable {
    public var requiresScreenPixels: Bool          // True if OCR triggered OR ROI image wanted
    public var wantsVisualAttachment: Bool         // DESIGN.md §5.4 Rows 2–4 (Row 3 superset aligned with §4.3(b))
    public var requiresVisualCanvasGrounding: Bool // Pure visual canvas target; blocks text-only models
    public var requestedCropScope: ROICropScope

    public init(
        requiresScreenPixels: Bool,
        wantsVisualAttachment: Bool,
        requiresVisualCanvasGrounding: Bool,
        requestedCropScope: ROICropScope
    ) {
        self.requiresScreenPixels = requiresScreenPixels
        self.wantsVisualAttachment = wantsVisualAttachment
        self.requiresVisualCanvasGrounding = requiresVisualCanvasGrounding
        self.requestedCropScope = requestedCropScope
    }
}

public enum VisualTurnPolicy: Sendable {
    public static let sparseAXThreshold = 8
    public static let sparseOCRThreshold = 4
    public static let focusedWindowMaxLongestEdgePx = 1_024
    public static let denseTargetMaxSquarePx = 640
    public static let postVerifyRetryMaxSquarePx = 512

    /// Read-only phonetic/katakana homophone alias map used ONLY for non-mutating visual-policy &
    /// candidate-term lookup (never mutates the user's transcript string; `DESIGN.md` / `M3_PLAN.md` H-M3-2).
    public static let nonMutatingASRHomophoneAliases: [String: [String]] = [
        "判例": ["凡例", "レジェンド", "legend"],
        "凡例": ["判例", "レジェンド", "legend"],
        "レジェンド": ["凡例", "判例", "legend"],
        "legend": ["凡例", "判例", "レジェンド"],
        "ナンバーズ": ["numbers"],
        "numbers": ["ナンバーズ"],
        "ファインダー": ["finder"],
        "finder": ["ファインダー"],
        "サファリ": ["safari"],
        "safari": ["サファリ"]
    ]

    /// Expands a normalized term into deterministic non-mutating search variants (itself + homophone substitutions).
    public static func expandedSearchVariants(forNormalizedTerm term: String) -> [String] {
        let normalized = normalizeUtterance(term)
        guard !normalized.isEmpty else {
            return []
        }
        var variants: [String] = [normalized]
        var seen: Set<String> = [normalized]

        if let directAliases = nonMutatingASRHomophoneAliases[normalized] {
            for alias in directAliases {
                let normalizedAlias = normalizeUtterance(alias)
                if !normalizedAlias.isEmpty && seen.insert(normalizedAlias).inserted {
                    variants.append(normalizedAlias)
                }
            }
        }

        for (sourceKey, aliases) in nonMutatingASRHomophoneAliases where normalized.contains(sourceKey) {
            for alias in aliases {
                let substituted = normalized.replacingOccurrences(of: sourceKey, with: normalizeUtterance(alias))
                if !substituted.isEmpty && seen.insert(substituted).inserted {
                    variants.append(substituted)
                }
            }
        }

        return variants
    }

    // MARK: - Clear Annotations Command Matcher (DESIGN.md §1.4 Q3, §8.2 T3 Trial A)

    public static func isClearAnnotationsCommand(_ utterance: String, hasActiveOverlays: Bool) -> Bool {
        guard hasActiveOverlays else {
            return false
        }

        let normalized = normalizeUtterance(utterance)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(Self.terminalPunctuation))
        guard !normalized.isEmpty, normalized.count <= 64 else {
            return false
        }

        // Reject negated utterances (e.g. "注釈を消さないで", "don't clear annotations").
        for negation in clearNegationMarkers where normalized.contains(negation) {
            return false
        }

        // Reject compound task commands that also request another action after clearing.
        for compoundMarker in compoundActionDisqualifiers where normalized.contains(compoundMarker) {
            return false
        }

        let hasJapaneseTarget = japaneseOverlayNouns.contains { normalized.contains($0) }
        let hasJapaneseClearVerb = japaneseClearVerbs.contains { normalized.contains($0) }
        if hasJapaneseTarget && hasJapaneseClearVerb {
            return true
        }

        let englishWords = extractLatinTokens(from: normalized)
        if !englishWords.isEmpty {
            let wordSet = Set(englishWords)
            let hasEnglishVerb = !wordSet.isDisjoint(with: englishClearVerbs)
            let hasEnglishTarget = !wordSet.isDisjoint(with: englishOverlayNouns)
            let allowedWords = englishClearVerbs
                .union(englishOverlayNouns)
                .union(["all", "the", "active", "current", "on", "screen", "please", "now"])
            if hasEnglishVerb && hasEnglishTarget && wordSet.isSubset(of: allowedWords) {
                return true
            }
        }

        return false
    }

    // MARK: - §5.4 (+ §4.3(b) Superset) Visual Attachment & Fail-Closed Evaluation

    public static func evaluate(
        axActionableCount: Int,
        isPartialAXSnapshot: Bool,
        ocrStandaloneCount: Int,
        utteranceTermsMatchedInAXOrOCR: Bool,
        userUtterance: String,
        retryTargetRectQuartzPt: CGRect?
    ) -> VisualTurnEvaluation {
        let clampedAXCount = max(0, axActionableCount)
        let clampedOCRCount = max(0, ocrStandaloneCount)
        let isSparseAX = clampedAXCount < sparseAXThreshold
        let isSparseOCR = clampedOCRCount < sparseOCRThreshold
        let isVisualQuestion = isVisualLayoutChartOrColorQuestion(userUtterance)

        // DESIGN.md §5.4 Rows 1–4 (+ §4.3(b) superset on Row 3):
        let wantsVisualAttachment: Bool
        let requestedCropScope: ROICropScope

        if let retryRect = retryTargetRectQuartzPt {
            // Row 4: Post-Verify Zero-Delta Attempt 1 Retry -> tight 512x512 px crop around target rect.
            wantsVisualAttachment = true
            requestedCropScope = .postVerifyRetryTightCrop(
                targetRectQuartzPt: retryRect,
                maxSquarePx: postVerifyRetryMaxSquarePx
            )
        } else if isVisualQuestion {
            // Row 2: Visual / layout / chart / colour inspection question -> focused window or ROI (<= 1,024 px).
            wantsVisualAttachment = true
            requestedCropScope = .focusedWindowOrDirtyROI(
                maxLongestEdgePx: focusedWindowMaxLongestEdgePx
            )
        } else if isSparseAX && (isSparseOCR || !utteranceTermsMatchedInAXOrOCR) {
            // Row 3 (§5.4 + §4.3(b) superset): Sparse AX (< 8) AND (sparse OCR (< 4) OR unmatched utterance terms).
            wantsVisualAttachment = true
            requestedCropScope = .focusedWindowOrDirtyROI(
                maxLongestEdgePx: focusedWindowMaxLongestEdgePx
            )
        } else {
            // Row 1: Grounded discrete #eN / #oM match on non-visual command -> omit image.
            wantsVisualAttachment = false
            requestedCropScope = .omitted
        }

        // DESIGN.md §4.3 three-way Vision OCR trigger policy:
        // (a) < 8 actionable AX elements or partial walk, (b) utterance terms absent from labels, or (c) retry inspection.
        let ocrTriggered = isSparseAX
            || isPartialAXSnapshot
            || !utteranceTermsMatchedInAXOrOCR
            || (retryTargetRectQuartzPt != nil)
        let requiresScreenPixels = ocrTriggered || wantsVisualAttachment

        // DESIGN.md §5.4 Row 5 & M2_PLAN.md §3.5 Row 5 / Precedence 3 (R2-B1):
        // Pure visual canvas target absent from all `#eN`/`#oM` labels (or sparse AX with zero grounded
        // `#eN`/`#oM` candidates, or Vision OCR throw handled in `evaluate(snapshot:...)`) cannot be
        // grounded safely by a text-only model (`acceptsStillImages == false`). Sparse-AX native windows
        // whose referenced target IS grounded in `#eN`/`#oM` labels remain text-groundable without an image.
        let totalGroundedCandidateCount = clampedAXCount + clampedOCRCount
        let requiresVisualCanvasGrounding = isSparseAX
            && (totalGroundedCandidateCount == 0 || !utteranceTermsMatchedInAXOrOCR)

        return VisualTurnEvaluation(
            requiresScreenPixels: requiresScreenPixels,
            wantsVisualAttachment: wantsVisualAttachment,
            requiresVisualCanvasGrounding: requiresVisualCanvasGrounding,
            requestedCropScope: requestedCropScope
        )
    }

    public static func evaluate(
        snapshot: ObservationSnapshot,
        userUtterance: String,
        retryTargetRectQuartzPt: CGRect? = nil
    ) -> VisualTurnEvaluation {
        let axActionableCount = countActionableAXCandidates(in: snapshot.candidates)
        let inferredOCRCount = snapshot.candidates.filter(\.isOCRCandidate).count
        let effectiveOCRStandaloneCount = max(snapshot.ocrStandaloneCount, inferredOCRCount)
        let termsMatched = utteranceTermsMatchSnapshot(
            userUtterance: userUtterance,
            snapshot: snapshot
        )

        var result = evaluate(
            axActionableCount: axActionableCount,
            isPartialAXSnapshot: snapshot.isPartialSnapshot,
            ocrStandaloneCount: effectiveOCRStandaloneCount,
            utteranceTermsMatchedInAXOrOCR: termsMatched,
            userUtterance: userUtterance,
            retryTargetRectQuartzPt: retryTargetRectQuartzPt
        )
        let hasVisionRecognitionError = (snapshot.visionRecognitionErrorDescription?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        if snapshot.requiresVisualCanvasGrounding
            || (axActionableCount < sparseAXThreshold && hasVisionRecognitionError) {
            result.requiresVisualCanvasGrounding = true
            result.requiresScreenPixels = true
        }
        return result
    }

    // MARK: - Candidate Counting & Utterance Term Grounding Helpers

    public static func countActionableAXCandidates(in candidates: [CandidateElement]) -> Int {
        candidates.reduce(into: 0) { count, candidate in
            guard candidate.isAXCandidate,
                  candidate.enabled,
                  candidate.screenRectPt.width > 0.5,
                  candidate.screenRectPt.height > 0.5,
                  !nonActionableAXRoles.contains(candidate.role) else {
                return
            }
            count += 1
        }
    }

    public static func isVisualLayoutChartOrColorQuestion(_ utterance: String) -> Bool {
        let normalized = normalizeUtterance(utterance)
        guard !normalized.isEmpty else {
            return false
        }

        if japaneseVisualInspectionSubstrings.contains(where: { keyword in
            expandedSearchVariants(forNormalizedTerm: keyword).contains { normalized.contains($0) }
        }) {
            return true
        }
        if normalized.contains("色") && !normalized.contains("色々") {
            return true
        }

        let words = Set(extractLatinTokens(from: normalized))
        if !words.isDisjoint(with: englishVisualInspectionKeywords) {
            return true
        }

        if normalized.contains("how do i") || normalized.contains("where do i") || normalized.contains("what color") || normalized.contains("what colour") {
            return true
        }

        return false
    }

    public static func utteranceTermsMatchCandidates(
        userUtterance: String,
        candidates: [CandidateElement],
        windowOrAppContextStrings: [String] = []
    ) -> Bool {
        guard !candidates.isEmpty else {
            return false
        }

        let candidateHaystack = buildCandidateHaystack(from: candidates)
        guard !candidateHaystack.isEmpty else {
            return false
        }

        let normalizedUtterance = normalizeUtterance(userUtterance)
        guard !normalizedUtterance.isEmpty else {
            return true
        }

        let extractedTerms = extractContentTerms(from: normalizedUtterance)
        guard !extractedTerms.isEmpty else {
            // Generic utterance with no specific target noun (e.g. "状態を確認して"):
            // treat as grounded only when actionable AX or OCR candidates exist.
            return !candidateHaystack.isEmpty
        }

        let contextHaystack = windowOrAppContextStrings
            .map { normalizeUtterance($0) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        let hasCandidateMatch = extractedTerms.contains { term in
            termMatchesHaystack(term, in: candidateHaystack)
        }
        guard hasCandidateMatch else {
            return false
        }

        return extractedTerms.allSatisfy { term in
            termMatchesHaystack(term, in: candidateHaystack)
                || (!contextHaystack.isEmpty && termMatchesHaystack(term, in: contextHaystack))
        }
    }

    public static func utteranceTermsMatchSnapshot(
        userUtterance: String,
        snapshot: ObservationSnapshot
    ) -> Bool {
        var contextStrings: [String] = []
        if let appName = snapshot.frontmostAppName, !appName.isEmpty {
            contextStrings.append(appName)
        }
        if let windowTitle = snapshot.windowTitle, !windowTitle.isEmpty {
            contextStrings.append(windowTitle)
        }
        if let bundleID = snapshot.frontmostBundleID, !bundleID.isEmpty {
            contextStrings.append(bundleID)
        }
        return utteranceTermsMatchCandidates(
            userUtterance: userUtterance,
            candidates: snapshot.candidates,
            windowOrAppContextStrings: contextStrings
        )
    }

    // MARK: - Private Lexical Tables & Normalization

    private static let terminalPunctuation = CharacterSet(charactersIn: ".!?。！？、,")

    private static let nonActionableAXRoles: Set<String> = [
        "AXApplication",
        "AXWindow",
        "AXMenuBar",
        "AXMenu",
        "AXGroup",
        "AXSplitGroup",
        "AXLayoutArea",
        "AXScrollArea",
        "AXToolbar",
        "AXStaticText",
        "AXImage",
        "AXUnknown"
    ]

    private static let japaneseOverlayNouns: [String] = [
        "注釈",
        "オーバーレイ",
        "アノテーション"
    ]

    private static let japaneseClearVerbs: [String] = [
        "消し",
        "消す",
        "消去",
        "クリア",
        "削除",
        "非表示",
        "閉じ"
    ]

    private static let clearNegationMarkers: [String] = [
        "消さない",
        "消さず",
        "クリアしない",
        "削除しない",
        "閉じない",
        "don't",
        "dont",
        "do not",
        "never",
        "not "
    ]

    private static let compoundActionDisqualifiers: [String] = [
        "クリック",
        "押して",
        "開いて",
        "変えて",
        "にして",
        "入力",
        "保存",
        "click",
        "press",
        "select",
        "open",
        "type"
    ]

    private static let englishClearVerbs: Set<String> = [
        "clear",
        "dismiss",
        "remove",
        "hide"
    ]

    private static let englishOverlayNouns: Set<String> = [
        "annotation",
        "annotations",
        "overlay",
        "overlays",
        "callout",
        "callouts",
        "highlight",
        "highlights"
    ]

    private static let japaneseVisualInspectionSubstrings: [String] = [
        "どこで",
        "どうやって",
        "グラフ",
        "チャート",
        "凡例",
        "背景",
        "配色",
        "背景色",
        "コントラスト",
        "スウォッチ",
        "色見本",
        "レイアウト"
    ]

    private static let englishVisualInspectionKeywords: Set<String> = [
        "where",
        "chart",
        "legend",
        "color",
        "colour",
        "background",
        "swatch",
        "contrast",
        "layout"
    ]

    private static let englishCommandStopwords: Set<String> = [
        "click",
        "double",
        "doubleclick",
        "right",
        "rightclick",
        "press",
        "tap",
        "select",
        "choose",
        "open",
        "activate",
        "focus",
        "type",
        "enter",
        "set",
        "change",
        "make",
        "move",
        "drag",
        "scroll",
        "annotate",
        "highlight",
        "show",
        "point",
        "button",
        "control",
        "item",
        "element",
        "target",
        "window",
        "app",
        "application",
        "candidate",
        "titled",
        "named",
        "labeled",
        "labelled",
        "called",
        "the",
        "a",
        "an",
        "to",
        "on",
        "in",
        "inside",
        "within",
        "at",
        "of",
        "for",
        "into",
        "from",
        "with",
        "and",
        "then",
        "please",
        "now"
    ]

    private static let japaneseDelimiterPhrases: [String] = [
        "ダブルクリックして",
        "ダブルクリック",
        "右クリックして",
        "右クリック",
        "クリックして",
        "クリック",
        "押してください",
        "押して",
        "押す",
        "選択して",
        "選択",
        "選んで",
        "選ぶ",
        "開いて",
        "開く",
        "変えて",
        "変更して",
        "変更",
        "入力して",
        "入力",
        "配置して",
        "配置",
        "動かして",
        "移動して",
        "移動",
        "スクロールして",
        "スクロール",
        "ドラッグして",
        "ドラッグ",
        "確認して",
        "確認",
        "教えて",
        "ください",
        "お願い",
        "します",
        "どこで",
        "どこ",
        "どうやって",
        "ボタン",
        "コントロール",
        "フィールド",
        "メニュー",
        "ウィンドウ",
        "画面",
        "上の",
        "から",
        "まで",
        "にして",
        "して"
    ]

    private static let japaneseSingleCharParticles: Set<Character> = [
        "を", "に", "へ", "で", "の", "が", "は", "と", "や", "も",
        "、", "。", "？", "！", "・", "：", "（", "）", "(", ")", "?", "!", ",", "."
    ]

    private static func termMatchesHaystack(_ normalizedTerm: String, in haystack: String) -> Bool {
        guard !haystack.isEmpty else {
            return false
        }
        for variant in expandedSearchVariants(forNormalizedTerm: normalizedTerm) where haystack.contains(variant) {
            return true
        }
        return false
    }

    private static func normalizeUtterance(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func buildCandidateHaystack(from candidates: [CandidateElement]) -> String {
        var fragments: [String] = []
        fragments.reserveCapacity(candidates.count * 3)
        for candidate in candidates {
            fragments.append(candidate.id.lowercased())
            if let title = candidate.title, !title.isEmpty {
                fragments.append(normalizeUtterance(title))
            }
            if let desc = candidate.descriptionText, !desc.isEmpty {
                fragments.append(normalizeUtterance(desc))
            }
            if let value = candidate.valuePreview, !value.isEmpty {
                fragments.append(normalizeUtterance(value))
            }
        }
        return fragments.joined(separator: " ")
    }

    private static func extractLatinTokens(from normalized: String) -> [String] {
        var tokens: [String] = []
        var current: [Character] = []
        for ch in normalized {
            let isASCIIWord = ch.isASCII && (ch.isLetter || ch.isNumber || ch == "'" || ch == "#")
            if isASCIIWord {
                current.append(ch)
            } else if !current.isEmpty {
                let word = String(current).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                if !word.isEmpty {
                    tokens.append(word)
                }
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            let word = String(current).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            if !word.isEmpty {
                tokens.append(word)
            }
        }
        return tokens
    }

    private static func extractContentTerms(from normalized: String) -> [String] {
        var terms: [String] = []
        var working = normalized

        // 1. Extract explicitly quoted target names (`「...」`, `『...』`, `"..."`).
        let quotePairs: [(Character, Character)] = [
            ("「", "」"),
            ("『", "』"),
            ("\"", "\"")
        ]
        for (openQuote, closeQuote) in quotePairs {
            while let openIdx = working.firstIndex(of: openQuote),
                  let closeIdx = working[working.index(after: openIdx)...].firstIndex(of: closeQuote) {
                let inner = String(working[working.index(after: openIdx)..<closeIdx])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty {
                    terms.append(inner)
                }
                working.replaceSubrange(openIdx...closeIdx, with: " ")
            }
        }

        // 2. Extract Latin/digit tokens (excluding generic command verbs/stopwords).
        for token in extractLatinTokens(from: working) {
            guard !englishCommandStopwords.contains(token) else {
                continue
            }
            if token.count >= 2 || token.allSatisfy(\.isNumber) {
                terms.append(token)
            }
        }

        // 3. Remove ASCII characters and strip Japanese command phrases/particles to isolate CJK content stems.
        var nonASCIIChars: [Character] = []
        nonASCIIChars.reserveCapacity(working.count)
        for ch in working {
            if ch.isASCII {
                nonASCIIChars.append(" ")
            } else {
                nonASCIIChars.append(ch)
            }
        }
        var japaneseWorking = String(nonASCIIChars)
        for phrase in japaneseDelimiterPhrases {
            japaneseWorking = japaneseWorking.replacingOccurrences(of: phrase, with: " ")
        }

        var cjkBuffer: [Character] = []
        for ch in japaneseWorking {
            if ch.isWhitespace || japaneseSingleCharParticles.contains(ch) {
                if !cjkBuffer.isEmpty {
                    let stem = String(cjkBuffer)
                    if isMeaningfulJapaneseStem(stem) {
                        terms.append(stem)
                    }
                    cjkBuffer.removeAll(keepingCapacity: true)
                }
            } else {
                cjkBuffer.append(ch)
            }
        }
        if !cjkBuffer.isEmpty {
            let stem = String(cjkBuffer)
            if isMeaningfulJapaneseStem(stem) {
                terms.append(stem)
            }
        }

        // Deduplicate while preserving order.
        var seen: Set<String> = []
        return terms.filter { seen.insert($0).inserted }
    }

    private static func isMeaningfulJapaneseStem(_ stem: String) -> Bool {
        guard !stem.isEmpty else {
            return false
        }
        let fillerStems: Set<String> = ["これ", "それ", "あれ", "ここ", "そこ", "今", "状態", "テスト", "ターン", "ターゲット", "存在しない"]
        if fillerStems.contains(stem) {
            return false
        }
        if stem.count >= 2 {
            return true
        }
        // Single-character Kanji terms such as "上", "下", "右", "左", "色" are meaningful UI labels.
        guard let scalar = stem.unicodeScalars.first else {
            return false
        }
        return (0x4E00...0x9FFF).contains(scalar.value)
    }
}
