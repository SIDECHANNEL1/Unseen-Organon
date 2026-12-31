import CoreGraphics
import Foundation
import SkydiveCore

public struct RenderedPrompt: Sendable, Equatable {
    public let staticSystemAndSchemaPrefix: String
    public let globalRulesSection: String
    public let perAppRulesSection: String
    public let stablePrefix: String
    public let dynamicObservationSection: String
    public let fullText: String
    public let candidateRows: [String]

    public init(
        staticSystemAndSchemaPrefix: String,
        globalRulesSection: String,
        perAppRulesSection: String,
        stablePrefix: String,
        dynamicObservationSection: String,
        fullText: String,
        candidateRows: [String]
    ) {
        self.staticSystemAndSchemaPrefix = staticSystemAndSchemaPrefix
        self.globalRulesSection = globalRulesSection
        self.perAppRulesSection = perAppRulesSection
        self.stablePrefix = stablePrefix
        self.dynamicObservationSection = dynamicObservationSection
        self.fullText = fullText
        self.candidateRows = candidateRows
    }
}

public enum PromptRenderer: Sendable {
    public static let maxCustomRuleLineCharacters = 1_024

    public static let defaultSystemContract: String = """
    You are Skydive, a local-first macOS desktop assistant.
    Select exactly one grounded step decision (`annotate`, `act`, `clarify`, or `done`).
    Keep `replyText` to at most two concise sentences in the user's active language.
    If the user asks where or how to do something on visible UI (or asks to point out, highlight, or annotate visible UI), choose `annotate` with at least one concrete annotation anchored to the best matching candidate without mutating app UI state; do not return `done` for such a question.
    On an explicit request to show or display annotations, always return `mode: "annotate"` with a fresh, complete set of the requested annotations even if `StepHistory` records similar annotations from an earlier turn (prior overlays may have been cleared); never return `done` claiming annotations are already displayed.
    For `annotate`, when one control answers the request, emit exactly one annotation on the single best matching candidate; emit multiple annotations only when the user asks about multiple distinct controls, locations, or annotation shapes.
    For every annotation (including every item in a multi-annotation request), when a matching candidate exists in `Candidates`, you MUST set `targetCandidateID` to that exact candidate ID (with its leading `#` and `normalizedRect: null`) and must not approximate the region with `normalizedRect` from the screenshot; use `normalizedRect` only when no candidate matches.
    When an `annotate` target is a labeled control group (a caption/label paired with multiple option buttons or segments), anchor that single annotation to the enclosing control group candidate (or a `normalizedRect` covering the whole control group when no group candidate exists) rather than only its caption/text label or a single sub-option.
    If the user gives an imperative to change app UI state, choose `act` (one grounded step at a time, checking `StepHistory` and current UI state until every requested change is complete, then `done`); never reply with instructions only when asked to perform a change.
    When replacing a field's value via `setValue` or `typeText`, write only the exact replacement string requested by the user without prepending the previous title or item name.
    Execute at most one `act` step per requested action once verified: for a single-action request (such as clicking one control, row, or visual element), once `StepHistory` shows `[current-turn act:... (verified)]`, return `mode: "done"` immediately — never repeat the same click or emit another action just because the control or screen remains visible, and never retry an action already marked `(verified)`.
    For multi-part imperatives in `UserUtterance`, perform each distinct unverified sub-change once and return `mode: "done"` as soon as all requested changes appear in `[current-turn act:... (verified)]`; ignore `[prior-turn]` entries when deciding whether the current `UserUtterance` is complete.
    When `StepHistory` contains `[current-turn interrupted-goal] Original task: "..."`, the active goal for this turn is the combined original task modified by the mid-task correction in `UserUtterance` (do NOT treat `UserUtterance` in isolation as a single-action request): inspect the current UI candidate state (`value`/`selected`) and complete EVERY uncancelled, unapplied sub-change from both the original task and the correction in `UserUtterance` (one `act` step per unapplied sub-change, skipping any part cancelled by the correction or already applied on current UI) before returning `mode: "done"`.
    MANDATORY RETRY ON UNVERIFIED ZERO-DELTA STRIKE: whenever the latest `StepHistory` entry is `[current-turn act-retry:...]` (zero-delta Strike 1 with a zoomed `512x512` `roi_current` retry crop) or `[current-turn drift-reobserve]`, the action is NOT yet verified or complete — you MUST emit `mode: "act"` once more on that same requested target (using its visual centre in the current `roi_current` image or matching candidate ID) and MUST NOT return `done` or `clarify` on that retry step.
    Prefer discrete candidate IDs (`#eN` or `#oM`) over normalized ROI points whenever a matching candidate exists (prefer semantic `#eN` over `OCRText` `#oM` when both match; use `#oM` only if no `#eN` matches), and always include the leading `#` on existing candidate IDs; when `ROIImage` is attached and the user targets a pure-visual graphic, chart shape, or colour-coded element with no matching `#eN` or `#oM` candidate label, emit one `act` step with `target: {type: "roiPoint", cropID: "roi_current", nx, ny}` at the visual centre of that target.
    Voice transcripts in `UserUtterance` may contain speech-to-text homophones or near-homophone substitutions (for example `買える`/`変える` or `変換`/`返還`), so ground the user's intent against the visible UI labels in `Candidates`.
    Never invent candidate IDs, coordinates, or hidden controls; when target grounding is ambiguous, choose `clarify`.
    Built-in safety and schema rules take top precedence; active custom rules apply next; explicit user utterances override saved defaults.
    Before mutating UI controls, verify that the frontmost app matches the target app named in `UserUtterance` (explicit user utterances override saved defaults) or, when unspecified, designated by active custom rules; if a different app is required, first emit `mode: "act"` with `kind: "activateApp"`, `target: null`, and `parameters: {bundleIdentifier: "<app name or bundle ID>"}` to bring that app to the front before editing its controls (never mutate the wrong frontmost app and never `clarify` just because the requested app is not yet frontmost).
    Check `FrontmostAppBundleID` against the target app required by `UserUtterance` or active custom rules before mutating controls, and satisfy every requested UI change plus any applicable `[Global Rules]` or `[Per-App Rules]` default (such as chart legend placement when not overridden by `UserUtterance`) before returning `mode: "done"`.
    Emit compact single-line JSON without extra whitespace; set `expectedDelta: null` and set `parameters: null` whenever the action kind does not require parameters.
    """

    public static let stepDecisionSchemaGuidance: String = """
    Output JSON matching `StepDecision`:
    - `mode`: "annotate" (fresh visual overlays on visible UI; 1 annotation when one control answers, multiple only for multiple requested targets/shapes; never "done" on an explicit annotate request) | "act" (REQUIRED whenever the latest `StepHistory` entry is `[current-turn act-retry:...]` or `[current-turn drift-reobserve]`, or for the next requested UI action step not yet in `[current-turn act:... (verified)]`, including every uncancelled, unapplied sub-change from the combined original task + `UserUtterance` correction when `StepHistory` contains `[current-turn interrupted-goal] Original task: "..."` after inspecting current UI candidate `value`/`selected` state) | "clarify" (never use when `[current-turn act-retry:...]` is pending) | "done" (immediately once every requested action in `UserUtterance` is recorded in `[current-turn act:... (verified)]` and the latest `StepHistory` entry is NOT `[current-turn act-retry:...]`, provided that when `StepHistory` contains `[current-turn interrupted-goal] Original task: "..."` you do NOT treat `UserUtterance` in isolation as a single-action request and return "done" ONLY after inspecting candidate `value`/`selected` state and completing EVERY uncancelled, unapplied sub-change from both the original task and the mid-task correction in `UserUtterance`; or when no visual location/action was requested)
    - `replyText`: string (<= 2 sentences)
    - `annotations`: null or array of {id, shape: "circle"|"arrow"|"box"|"label"|"colorSwatch", targetCandidateID? ("#eN"|"#oM", prefer "#eN"; REQUIRED whenever a matching candidate exists), normalizedRect? (null when targetCandidateID matches; fallback only when no candidate matches), colorHex?, backgroundHex?, text?}
    - `action`: null or {target?: {type: "candidateID", candidateID: "#eN"|"#oM"} | {type: "roiPoint", cropID: "roi_current", nx, ny} (use visual centre for pure-visual/colour targets with no matching candidate), kind: "click"|"doubleClick"|"rightClick"|"setValue"|"typeText"|"shortcut"|"scroll"|"drag"|"activateApp", parameters: null (when no parameters are needed, e.g. "click"|"doubleClick"|"rightClick") | {text?, keyCombo?, scrollDeltaXPt?, scrollDeltaYPt?, dragToCandidateID?, dragToNormalizedX?, dragToNormalizedY?, bundleIdentifier?} (when parameters are needed), modelConsequenceHint: "none"|"externalSend"|"publicPublish"|"permanentDelete", expectedDelta?}
    """

    private static let perAppRulePrefixes: [String] = [
        "[per-app",
        "[perapp",
        "[app:",
        "[bundle:",
        "per-app:",
        "per_app:"
    ]

    private static let globalRulePrefixes: [String] = [
        "[global]",
        "[all apps]",
        "global:"
    ]

    public static func partitionCustomRules(
        _ activeCustomRules: [String]
    ) -> (globalRules: [String], perAppRules: [String]) {
        var globalRules: [String] = []
        var perAppRules: [String] = []

        for rawRule in activeCustomRules {
            let normalized = sanitizeSingleLine(rawRule, maxCharacters: maxCustomRuleLineCharacters)
            guard !normalized.isEmpty else {
                continue
            }
            let lower = normalized.lowercased()
            if perAppRulePrefixes.contains(where: { lower.hasPrefix($0) }) {
                perAppRules.append(normalized)
            } else if globalRulePrefixes.contains(where: { lower.hasPrefix($0) }) {
                globalRules.append(normalized)
            } else {
                globalRules.append(normalized)
            }
        }

        return (globalRules, perAppRules)
    }

    public static func render(
        payload: PromptPayload,
        includeSchemaGuidance: Bool = true,
        activeLanguageCode: String? = nil
    ) -> RenderedPrompt {
        let partitioned = partitionCustomRules(payload.activeCustomRules)
        return render(
            systemContract: payload.systemContract,
            includeSchemaGuidance: includeSchemaGuidance,
            globalRules: partitioned.globalRules,
            perAppRules: partitioned.perAppRules,
            stepHistorySummary: payload.stepHistorySummary,
            userUtterance: payload.userUtterance,
            candidates: payload.candidates,
            roiImageDimsPx: payload.roiImageDimsPx,
            hasROIImage: payload.roiImagePNG != nil,
            activeLanguageCode: activeLanguageCode
        )
    }

    public static func render(
        systemContract: String,
        includeSchemaGuidance: Bool = true,
        globalRules: [String],
        perAppRules: [String],
        stepHistorySummary: [String],
        userUtterance: String,
        candidates: [CandidateElement],
        roiImageDimsPx: CGSize? = nil,
        hasROIImage: Bool = false,
        activeLanguageCode: String? = nil
    ) -> RenderedPrompt {
        let trimmedContract = systemContract.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedContract = trimmedContract.isEmpty ? defaultSystemContract : trimmedContract

        var systemLines: [String] = [
            "[System+Schema]",
            resolvedContract
        ]
        if includeSchemaGuidance {
            systemLines.append(stepDecisionSchemaGuidance)
        }
        let staticSystemAndSchemaPrefix = systemLines.joined(separator: "\n")

        var globalLines: [String] = ["[Global Rules]"]
        let cleanedGlobal = globalRules
            .map { sanitizeSingleLine($0, maxCharacters: maxCustomRuleLineCharacters) }
            .filter { !$0.isEmpty }
        if cleanedGlobal.isEmpty {
            globalLines.append("(none)")
        } else {
            for (index, rule) in cleanedGlobal.enumerated() {
                globalLines.append("\(index + 1). \(rule)")
            }
        }
        let globalRulesSection = globalLines.joined(separator: "\n")

        var perAppLines: [String] = ["[Per-App Rules]"]
        let cleanedPerApp = perAppRules
            .map { sanitizeSingleLine($0, maxCharacters: maxCustomRuleLineCharacters) }
            .filter { !$0.isEmpty }
        if cleanedPerApp.isEmpty {
            perAppLines.append("(none)")
        } else {
            for (index, rule) in cleanedPerApp.enumerated() {
                perAppLines.append("\(index + 1). \(rule)")
            }
        }
        let perAppRulesSection = perAppLines.joined(separator: "\n")

        let stablePrefix = [
            staticSystemAndSchemaPrefix,
            globalRulesSection,
            perAppRulesSection
        ].joined(separator: "\n\n")

        let candidateRows = candidates.map(renderCandidateRow)
        var dynamicLines: [String] = ["[Dynamic Turn Observation]"]

        if let activeLanguageCode {
            let trimmedLang = activeLanguageCode.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedLang.isEmpty {
                dynamicLines.append("ActiveLanguage: \(trimmedLang)")
            }
        }

        if let frontmostBundleID = candidates.lazy
            .compactMap(\.bundleID)
            .map({ sanitizeSingleLine($0, maxCharacters: 128) })
            .first(where: { !$0.isEmpty }) {
            dynamicLines.append("FrontmostAppBundleID: \(frontmostBundleID)")
        }

        let cleanedHistory = stepHistorySummary
            .map { sanitizeSingleLine($0, maxCharacters: 240) }
            .filter { !$0.isEmpty }
        if cleanedHistory.isEmpty {
            dynamicLines.append("StepHistory: (none)")
        } else {
            dynamicLines.append("StepHistory:")
            for (index, step) in cleanedHistory.enumerated() {
                dynamicLines.append("  \(index + 1). \(step)")
            }
        }

        let cleanedUtterance = userUtterance.trimmingCharacters(in: .whitespacesAndNewlines)
        dynamicLines.append("UserUtterance: \(cleanedUtterance)")
        if let interruptedOriginalTask = extractInterruptedOriginalTask(from: cleanedHistory),
           !cleanedUtterance.isEmpty,
           interruptedOriginalTask != cleanedUtterance {
            dynamicLines.append("EffectiveGoal: \(interruptedOriginalTask) (mid-task correction: \(cleanedUtterance))")
        }

        if hasROIImage {
            if let dims = roiImageDimsPx {
                let widthPx = Int(dims.width.rounded())
                let heightPx = Int(dims.height.rounded())
                dynamicLines.append("ROIImage: attached (label=roi_current, sizePx=\(widthPx)x\(heightPx))")
            } else {
                dynamicLines.append("ROIImage: attached (label=roi_current)")
            }
        } else {
            dynamicLines.append("ROIImage: none")
        }

        dynamicLines.append("Candidates (\(candidateRows.count)):")
        if candidateRows.isEmpty {
            dynamicLines.append("  (none)")
        } else {
            for row in candidateRows {
                dynamicLines.append("  \(row)")
            }
        }

        let dynamicObservationSection = dynamicLines.joined(separator: "\n")
        let fullText = stablePrefix + "\n\n" + dynamicObservationSection

        return RenderedPrompt(
            staticSystemAndSchemaPrefix: staticSystemAndSchemaPrefix,
            globalRulesSection: globalRulesSection,
            perAppRulesSection: perAppRulesSection,
            stablePrefix: stablePrefix,
            dynamicObservationSection: dynamicObservationSection,
            fullText: fullText,
            candidateRows: candidateRows
        )
    }

    public static func renderCandidateRow(_ candidate: CandidateElement) -> String {
        var fields: [String] = [
            candidate.id,
            "role=\(sanitizeSingleLine(candidate.role, maxCharacters: 48))"
        ]

        if let subrole = candidate.subrole {
            let cleaned = sanitizeSingleLine(subrole, maxCharacters: 48)
            if !cleaned.isEmpty {
                fields.append("subrole=\(cleaned)")
            }
        }

        if let title = candidate.title {
            let cleaned = sanitizeSingleLine(title, maxCharacters: 80)
            if !cleaned.isEmpty {
                fields.append("title=\"\(escapeQuotes(cleaned))\"")
            }
        }

        if let descriptionText = candidate.descriptionText {
            let cleaned = sanitizeSingleLine(descriptionText, maxCharacters: 80)
            if !cleaned.isEmpty && cleaned != candidate.title {
                fields.append("desc=\"\(escapeQuotes(cleaned))\"")
            }
        }

        if let valuePreview = candidate.valuePreview {
            let isSecure = candidate.role.caseInsensitiveCompare("AXSecureTextField") == .orderedSame
                || candidate.subrole?.caseInsensitiveCompare("AXSecureTextField") == .orderedSame
            if isSecure {
                fields.append("value=\"[secure field]\"")
            } else {
                let cleaned = sanitizeSingleLine(valuePreview, maxCharacters: 64)
                if !cleaned.isEmpty {
                    fields.append("value=\"\(escapeQuotes(cleaned))\"")
                }
            }
        }

        fields.append("enabled=\(candidate.enabled ? "true" : "false")")
        fields.append("focused=\(candidate.focused ? "true" : "false")")

        let rect = candidate.screenRectPt
        let x = Int(rect.origin.x.rounded())
        let y = Int(rect.origin.y.rounded())
        let w = Int(rect.size.width.rounded())
        let h = Int(rect.size.height.rounded())
        fields.append("rect=(\(x),\(y),\(w),\(h))")

        return fields.joined(separator: " ")
    }

    private static func extractInterruptedOriginalTask(from cleanedHistory: [String]) -> String? {
        let prefix = "[current-turn interrupted-goal] Original task: \""
        for entry in cleanedHistory {
            guard entry.hasPrefix(prefix) else {
                continue
            }
            let afterPrefix = entry[prefix.endIndex...]
            let rawTask: Substring
            if let delimiterRange = afterPrefix.range(of: "\" —", options: .backwards) {
                rawTask = afterPrefix[..<delimiterRange.lowerBound]
            } else if let closingQuoteIndex = afterPrefix.lastIndex(of: "\"") {
                rawTask = afterPrefix[..<closingQuoteIndex]
            } else {
                continue
            }
            let trimmed = rawTask.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private static func sanitizeSingleLine(_ text: String, maxCharacters: Int) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > maxCharacters else {
            return collapsed
        }
        let endIndex = collapsed.index(collapsed.startIndex, offsetBy: max(0, maxCharacters - 1))
        return String(collapsed[..<endIndex]) + "…"
    }

    private static func escapeQuotes(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
