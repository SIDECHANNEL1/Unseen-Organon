import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SkydiveCore

public struct LiveHitTestResult: Sendable, Equatable, Codable {
    public var role: String?, subrole: String?, title: String?, descriptionText: String?, identifier: String?, valuePreview: String?, bundleID: String?
    public var screenRectPt: CGRect?, ocrLabels: [String], axLookupSucceeded: Bool, axErrorRawValue: Int32?
    public var ocrLookupSucceeded: Bool { !ocrLabels.isEmpty }
    public var lookupSucceeded: Bool { axLookupSucceeded || ocrLookupSucceeded }
    public init(role: String? = nil, subrole: String? = nil, title: String? = nil, descriptionText: String? = nil, identifier: String? = nil, valuePreview: String? = nil, bundleID: String? = nil, screenRectPt: CGRect? = nil, ocrLabels: [String] = [], axLookupSucceeded: Bool = false, axErrorRawValue: Int32? = nil) {
        self.role = role; self.subrole = subrole; self.title = title; self.descriptionText = descriptionText; self.identifier = identifier; self.valuePreview = valuePreview; self.bundleID = bundleID; self.screenRectPt = screenRectPt; self.ocrLabels = ocrLabels; self.axLookupSucceeded = axLookupSucceeded; self.axErrorRawValue = axErrorRawValue
    }
}

public protocol LiveHitTesting: Sendable { func hitTest(quartzPoint: CGPoint, snapshot: ObservationSnapshot) -> LiveHitTestResult }
public struct LiveAXAndOCRHitTester: LiveHitTesting, Sendable {
    public static let defaultOCRTolerancePt: CGFloat = 4.0
    static let maxSecureOverlapChecks = 4_096
    public let ocrTolerancePt: CGFloat
    public init(ocrTolerancePt: CGFloat = defaultOCRTolerancePt) { self.ocrTolerancePt = max(0, ocrTolerancePt) }

    public func hitTest(quartzPoint: CGPoint, snapshot: ObservationSnapshot) -> LiveHitTestResult {
        var element: AXUIElement?
        let axStatus = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(quartzPoint.x), Float(quartzPoint.y), &element)
        let axOK = (axStatus == .success && element != nil)
        var role: String?, subrole: String?, title: String?, descriptionText: String?
        var identifier: String?, valuePreview: String?, bundleID: String?, screenRectPt: CGRect?
        if axOK, let resolved = element {
            role = Self.copyString(kAXRoleAttribute, from: resolved); subrole = Self.copyString(kAXSubroleAttribute, from: resolved)
            title = Self.copyString(kAXTitleAttribute, from: resolved); descriptionText = Self.copyString(kAXDescriptionAttribute, from: resolved)
            identifier = Self.copyString(kAXIdentifierAttribute, from: resolved); screenRectPt = Self.copyRect(from: resolved); var pid: pid_t = 0
            if AXUIElementGetPid(resolved, &pid) == .success, pid > 0 { bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier }
        }
        let isSecureElement = (role == "AXSecureTextField" || subrole == "AXSecureTextField")
        let nearSecure = Self.secureCandidateRects(in: snapshot, tolerancePt: ocrTolerancePt).contains { r in r.contains(quartzPoint) || (screenRectPt.map { !$0.isNull && !$0.isEmpty && r.intersects($0) } ?? false) }
        if axOK, let resolved = element, !isSecureElement && !nearSecure { valuePreview = Self.copyRawString(kAXValueAttribute, from: resolved) }
        let ocrLabels = isSecureElement ? [] : Self.overlappingOCRLabels(quartzPoint: quartzPoint, axRect: role == "AXWebArea" ? nil : screenRectPt, snapshot: snapshot, tolerancePt: ocrTolerancePt).labels
        return LiveHitTestResult(role: role, subrole: subrole, title: title, descriptionText: descriptionText, identifier: identifier, valuePreview: valuePreview, bundleID: bundleID, screenRectPt: screenRectPt, ocrLabels: ocrLabels, axLookupSucceeded: axOK, axErrorRawValue: axStatus.rawValue)
    }

    static func secureCandidateRects(in snapshot: ObservationSnapshot, tolerancePt: CGFloat = defaultOCRTolerancePt) -> [CGRect] {
        snapshot.candidates.compactMap { ($0.role == "AXSecureTextField" || $0.subrole == "AXSecureTextField") && !$0.screenRectPt.isNull && !$0.screenRectPt.isEmpty ? $0.screenRectPt.insetBy(dx: -tolerancePt, dy: -tolerancePt) : nil }
    }

    static func overlappingOCRLabels(quartzPoint: CGPoint?, axRect: CGRect?, snapshot: ObservationSnapshot, tolerancePt: CGFloat = defaultOCRTolerancePt) -> (labels: [String], capExceeded: Bool) {
        var secureRects: [CGRect]?, secureChecks = 0
        var rawCollected: [String] = []
        for candidate in snapshot.candidates where candidate.isOCRCandidate {
            guard !candidate.screenRectPt.isNull, !candidate.screenRectPt.isEmpty else { continue }
            let expanded = candidate.screenRectPt.insetBy(dx: -tolerancePt, dy: -tolerancePt)
            let hitPt = quartzPoint.map { expanded.contains($0) } ?? false
            let hitRect = axRect.map { !$0.isNull && !$0.isEmpty && expanded.intersects($0) } ?? false
            guard hitPt || hitRect else { continue }
            let rects = secureRects ?? { let r = secureCandidateRects(in: snapshot, tolerancePt: tolerancePt); secureRects = r; return r }()
            var blockedBySecure = false
            for rect in rects {
                secureChecks += 1
                if secureChecks > maxSecureOverlapChecks { return ([], true) }
                if rect.intersects(candidate.screenRectPt) { blockedBySecure = true; break }
            }
            guard !blockedBySecure else { continue }
            for raw in [candidate.title, candidate.descriptionText, candidate.valuePreview] {
                guard let raw else { continue }
                let normalized = LocalConsequenceClassifier.normalizeWhitespace(raw)
                if !normalized.isEmpty { rawCollected.append(normalized) }
            }
        }
        var collected: [String] = [], seen = Set<String>(minimumCapacity: rawCollected.count)
        for s in rawCollected where seen.insert(s).inserted { collected.append(s) }
        return (collected, false)
    }

    private static func copyString(_ attribute: String, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let string = value as? String else { return nil }
        let normalized = LocalConsequenceClassifier.normalizeWhitespace(string)
        return normalized.isEmpty ? nil : normalized
    }
    private static func copyRawString(_ attribute: String, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let string = value as? String, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return string
    }

    private static func copyRect(from element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?, sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success, AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success, let posVal = posRef, CFGetTypeID(posVal) == AXValueGetTypeID(), let sizeVal = sizeRef, CFGetTypeID(sizeVal) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &origin), AXValueGetValue(sizeVal as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }
}

public struct ConsequenceClassificationResult: Sendable, Equatable, Codable {
    public var localClass: ConsequenceClass, modelHint: ConsequenceClass, effectiveClass: ConsequenceClass
    public var matchedRule: String?, resolvedLabel: String?, hitTestedViaROIPoint: Bool, isFailClosedUnlabelled: Bool

    public init(localClass: ConsequenceClass, modelHint: ConsequenceClass, effectiveClass: ConsequenceClass, matchedRule: String? = nil, resolvedLabel: String? = nil, hitTestedViaROIPoint: Bool = false, isFailClosedUnlabelled: Bool = false) {
        self.localClass = localClass; self.modelHint = modelHint; self.effectiveClass = effectiveClass; self.matchedRule = matchedRule; self.resolvedLabel = resolvedLabel; self.hitTestedViaROIPoint = hitTestedViaROIPoint; self.isFailClosedUnlabelled = isFailClosedUnlabelled
    }
}

public struct LocalConsequenceClassifier: Sendable {
    public static let defaultExemptLocalOnlyBundleIDs: Set<String> = ["com.apple.calculator", "com.apple.textedit", "com.apple.preview", "com.apple.stickies", "com.apple.clock", "com.apple.chess", "com.apple.grapher", "com.apple.digitalcolormeter", "com.apple.fontbook"]
    public static let defaultMailOrChatBundleIDs: Set<String> = ["com.apple.mail", "com.apple.mobilesms", "com.tinyspeck.slackmacgap", "com.hnc.discord", "com.microsoft.teams", "com.microsoft.teams2", "com.microsoft.outlook", "com.readdle.smartemail-macos", "com.mimestream.mimestream", "org.mozilla.thunderbird", "ru.keepcoder.telegram", "net.whatsapp.whatsapp", "org.whispersystems.signal-desktop", "jp.naver.line.mac"]
    public static let defaultTerminalBundleIDs: Set<String> = ["com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable", "net.kovidgoyal.kitty", "com.mitchellh.ghostty", "org.alacritty"]

    private static let permanentDeleteEN = ["delete permanently", "permanently delete", "delete immediately", "delete forever", "empty trash", "empty bin", "force delete", "permanently remove", "erase", "destroy"]
    private static let permanentDeleteJA = ["完全に削除", "完全削除", "ゴミ箱を空にする", "すぐに削除", "今すぐ削除", "永久削除"]
    private static let reversibleDeleteEN = ["move to trash", "move to bin", "put in trash"]
    private static let reversibleDeleteJA = ["ゴミ箱に入れる", "ゴミ箱へ移動"]
    private static let publicPublishEN = ["post comment", "post reply", "add comment", "submit comment", "update post", "go live", "publish", "tweet", "comment", "share", "release", "deploy", "post"]
    private static let publicPublishJA = ["リプライを送信", "コメントする", "公開する", "投稿する", "共有する", "コメント", "リリース", "デプロイ", "ツイート", "ポスト", "公開", "投稿", "共有"]
    private static let externalSendEN = ["submit message", "send message", "send email", "send mail", "send reply", "send"]
    private static let externalSendJA = ["メッセージを送信", "メッセージ送信", "メールを送信", "メール送信", "返信を送信", "送信する", "送信"]
    private static let replyOpenEN = ["reply all", "reply"]
    private static let replyOpenJA = ["全員に返信", "返信する", "返信"]
    private static let replyReaderTitleEN = ["inbox", "thread", "mailbox", "message viewer", "received"]
    private static let replyReaderTitleJA = ["受信トレイ", "受信箱", "スレッド"]
    private static let replyReaderRoles: Set<String> = ["AXRow"]
    private static let replyComposeTitleEN = ["compose", "draft", "editor", "write", "comment", "post", "new message", "reply:"]
    private static let replyComposeTitleJA = ["作成", "下書き", "編集", "コメント", "投稿", "新規"]
    private static let replyComposerFieldEN = ["reply", "message", "comment", "body", "compose"]
    private static let replyComposerFieldJA = ["返信", "メッセージ", "コメント", "本文"]
    private static let replyUnsafeIDTokens = ["submit", "send", "post", "commit", "composer"]
    private static let benignSearchFieldEN = ["search", "find", "filter", "address", "url"]
    private static let benignSearchFieldJA = ["検索"]
    private static let singleLineEditableRoles: Set<String> = ["AXTextField", "AXComboBox", "AXSecureTextField"]
    private static let editableInputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField"]
    private static let passiveRoles: Set<String> = ["AXScrollBar", "AXSplitter"]
    private static let genericControlTokens: Set<String> = ["button", "btn", "icon", "image", "img", "control", "action", "unnamed", "unlabelled"]

    public let exemptLocalOnlyBundleIDs: Set<String>, mailOrChatBundleIDs: Set<String>, terminalBundleIDs: Set<String>
    public let unlabelledFailClosedClass: ConsequenceClass, hitTester: any LiveHitTesting

    public init(exemptLocalOnlyBundleIDs: Set<String> = defaultExemptLocalOnlyBundleIDs, mailOrChatBundleIDs: Set<String> = defaultMailOrChatBundleIDs, terminalBundleIDs: Set<String> = defaultTerminalBundleIDs, unlabelledFailClosedClass: ConsequenceClass = .externalSend, hitTester: any LiveHitTesting = LiveAXAndOCRHitTester()) {
        self.exemptLocalOnlyBundleIDs = Set(exemptLocalOnlyBundleIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }); self.mailOrChatBundleIDs = Set(mailOrChatBundleIDs.map { $0.lowercased() }); self.terminalBundleIDs = Set(terminalBundleIDs.map { $0.lowercased() }); self.unlabelledFailClosedClass = unlabelledFailClosedClass == .none ? .externalSend : unlabelledFailClosedClass; self.hitTester = hitTester
    }

    public func classify(action: ActionSpec, snapshot: ObservationSnapshot) -> ConsequenceClassificationResult {
        let resolved = (action.kind == .drag && action.target == nil) ? .empty(bundleID: snapshot.frontmostBundleID, viaROI: false) : resolveTarget(target: action.target, snapshot: snapshot)
        let bundleID = (resolved.bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let frontmostBundleID = (snapshot.frontmostBundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matchesFrontmost = !bundleID.isEmpty && !frontmostBundleID.isEmpty && bundleID == frontmostBundleID
        let windowTitle = matchesFrontmost ? Self.normalizeWhitespace(snapshot.windowTitle ?? "") : ""
        let windowContext = matchesFrontmost ? Self.normalizeWhitespace("\(windowTitle) \(snapshot.frontmostAppName ?? "")").lowercased() : ""

        let outcome: (ConsequenceClass, String?, Bool) = switch action.kind {
        case .click, .doubleClick, .rightClick: classifyControlTrigger(bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot, resolved: resolved)
        case .shortcut: classifyShortcut(keyCombo: action.parameters.keyCombo, bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot, resolved: resolved, hasExplicitTarget: action.target != nil)
        case .typeText, .setValue: classifyTextOrValueAction(action: action, bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot, resolved: resolved)
        case .drag: classifyDragAction(action: action, source: resolved, bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot)
        default: (.none, nil, false)
        }
        // Additive-only model hint: model may elevate, never downgrade.
        return ConsequenceClassificationResult(localClass: outcome.0, modelHint: action.modelConsequenceHint, effectiveClass: max(outcome.0, action.modelConsequenceHint), matchedRule: outcome.1, resolvedLabel: resolved.visibleLabels.first, hitTestedViaROIPoint: resolved.hitTestedViaROIPoint, isFailClosedUnlabelled: outcome.2)
    }

    private struct ResolvedTarget {
        var role: String?, subrole: String?, bundleID: String?, directBundleID: String?, identifier: String?, visibleLabels: [String]
        var hitTestedViaROIPoint: Bool, axLookupSucceeded: Bool, hasResolvedTarget: Bool, overlapsSecureField: Bool = false, ocrScanCapExceeded: Bool = false, terminalInputBuffer: String? = nil, terminalBufferTruncated: Bool = false, isOCROnlyCandidate: Bool = false, isAlreadyFocused: Bool = false
        var isSecureTextField: Bool { role == "AXSecureTextField" || subrole == "AXSecureTextField" || (overlapsSecureField && (role.map { LocalConsequenceClassifier.editableInputRoles.contains($0) } ?? false)) }
        var hasUsableVisibleLabel: Bool { visibleLabels.contains { !LocalConsequenceClassifier.isGenericOrSymbolOnly($0) } }
        static func empty(bundleID: String?, viaROI: Bool) -> Self { Self(role: nil, subrole: nil, bundleID: bundleID, directBundleID: nil, identifier: nil, visibleLabels: [], hitTestedViaROIPoint: viaROI, axLookupSucceeded: false, hasResolvedTarget: false) }
    }

    private func isFailClosedApp(bundleID: String) -> Bool {
        let normalized = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty || !exemptLocalOnlyBundleIDs.contains(normalized)
    }

    private func resolveCandidate(_ c: CandidateElement, snapshot: ObservationSnapshot) -> ResolvedTarget {
        let secureRects = LiveAXAndOCRHitTester.secureCandidateRects(in: snapshot)
        let overlapsSecure = !c.screenRectPt.isNull && !c.screenRectPt.isEmpty && secureRects.contains(where: { $0.intersects(c.screenRectPt) })
        let isSecure = c.role == "AXSecureTextField" || c.subrole == "AXSecureTextField"
        var labels: [String] = (c.isOCRCandidate && overlapsSecure) ? [] : Self.candidateLabels(c, allowValue: !isSecure && !overlapsSecure)
        let hasUsable = labels.contains { !Self.isGenericOrSymbolOnly($0) }
        var ocrCapExceeded = false
        if c.isAXCandidate && !isSecure && (!Self.editableInputRoles.contains(c.role) || !hasUsable) {
            let ocr = LiveAXAndOCRHitTester.overlappingOCRLabels(quartzPoint: c.centerPointPt, axRect: c.role == "AXWebArea" ? nil : c.screenRectPt, snapshot: snapshot)
            ocrCapExceeded = ocr.capExceeded
            if !ocr.capExceeded { labels = Self.mergeUnique(labels, ocr.labels) }
        }
        let termBuf = (isSecure || overlapsSecure) ? nil : c.valuePreview
        return ResolvedTarget(role: c.role, subrole: c.subrole, bundleID: c.bundleID, directBundleID: c.bundleID, identifier: nil, visibleLabels: labels, hitTestedViaROIPoint: false, axLookupSucceeded: true, hasResolvedTarget: true, overlapsSecureField: isSecure || overlapsSecure, ocrScanCapExceeded: ocrCapExceeded, terminalInputBuffer: termBuf, terminalBufferTruncated: Self.isTruncatedValuePreview(termBuf), isOCROnlyCandidate: c.isOCRCandidate, isAlreadyFocused: c.focused)
    }

    private func resolveTarget(target: ActionTarget?, snapshot: ObservationSnapshot, fallbackToFrontmostBundleID: Bool = true) -> ResolvedTarget {
        let fallbackBundleID = fallbackToFrontmostBundleID ? snapshot.frontmostBundleID : nil
        switch target {
        case .candidateID(let id):
            guard let c = snapshot.candidate(withID: id) else { return .empty(bundleID: nil, viaROI: false) }
            return resolveCandidate(c, snapshot: snapshot)
        case .roiPoint(let cropID, let nx, let ny):
            guard let crop = snapshot.roiCrop, crop.cropID == cropID else { return .empty(bundleID: nil, viaROI: true) }
            let pt = crop.clampedQuartzPoint(normalizedX: nx, normalizedY: ny)
            let hit = hitTester.hitTest(quartzPoint: pt, snapshot: snapshot)
            let secureRects = LiveAXAndOCRHitTester.secureCandidateRects(in: snapshot, tolerancePt: LiveAXAndOCRHitTester.defaultOCRTolerancePt)
            let overlapsSecure = secureRects.contains { $0.contains(pt) }
            let rectOverlapsSecure = hit.screenRectPt.map { !$0.isNull && !$0.isEmpty && secureRects.contains(where: $0.intersects) } ?? false
            let isSecureHit = hit.role == "AXSecureTextField" || hit.subrole == "AXSecureTextField" || overlapsSecure
            let suppressHitOCR = isSecureHit || rectOverlapsSecure
            let allowVal = !Self.isEditableOrPassive(hit.role) && !suppressHitOCR && hit.role != "AXWebArea"
            let axStrings = Self.collectStrings([hit.title, hit.descriptionText, allowVal ? hit.valuePreview : nil])
            var labels = suppressHitOCR ? axStrings : Self.mergeUnique(axStrings, hit.ocrLabels)
            var ocrCapExceeded = false
            if !isSecureHit {
                let ocr = LiveAXAndOCRHitTester.overlappingOCRLabels(quartzPoint: pt, axRect: hit.role == "AXWebArea" ? nil : hit.screenRectPt, snapshot: snapshot)
                ocrCapExceeded = ocr.capExceeded
                labels = ocrCapExceeded ? axStrings : Self.mergeUnique(labels, ocr.labels)
            }
            let trimmedID = hit.identifier?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedID = (trimmedID?.isEmpty == false) ? trimmedID : nil
            let resolvedBundleID = hit.axLookupSucceeded ? hit.bundleID : nil
            let termBuf = suppressHitOCR ? nil : hit.valuePreview
            return ResolvedTarget(role: hit.role, subrole: hit.subrole, bundleID: resolvedBundleID, directBundleID: resolvedBundleID, identifier: normalizedID, visibleLabels: labels, hitTestedViaROIPoint: true, axLookupSucceeded: hit.axLookupSucceeded, hasResolvedTarget: hit.axLookupSucceeded || !labels.isEmpty || normalizedID != nil, overlapsSecureField: suppressHitOCR, ocrScanCapExceeded: ocrCapExceeded, terminalInputBuffer: termBuf, terminalBufferTruncated: false, isOCROnlyCandidate: !hit.axLookupSucceeded)
        case nil:
            guard let f = snapshot.candidates.first(where: \.focused) else { return .empty(bundleID: fallbackBundleID, viaROI: false) }
            return resolveCandidate(f, snapshot: snapshot)
        }
    }

    private func classifyControlTrigger(bundleID: String, windowTitle: String, windowContext: String, snapshot: ObservationSnapshot, resolved: ResolvedTarget) -> (ConsequenceClass, String?, Bool) {
        let isFailClosed = isFailClosedApp(bundleID: bundleID)
        // Editable fields accept focus without triggering publish/send classification.
        if (resolved.isSecureTextField || (resolved.role.map { Self.editableInputRoles.contains($0) } ?? false)), (!resolved.hitTestedViaROIPoint || resolved.axLookupSucceeded) {
            if resolved.ocrScanCapExceeded { return (unlabelledFailClosedClass, "fail_closed.ocr_scan_cap_exceeded", true) }
            return (.none, "role.editable_input_focus", false)
        }
        let visibleLower = resolved.visibleLabels.joined(separator: " | ").lowercased()
        let visibleCompactJA = Self.compactJA(resolved.visibleLabels)
        let idRawLower = (resolved.identifier ?? "").lowercased()
        let idNormalized = Self.normalizedIdentifierText(resolved.identifier ?? "")
        let dangerBundleID = Self.effectiveDangerBundleID(targetBundleID: bundleID, snapshot: snapshot)
        let dangerWindowContext = Self.effectiveDangerWindowContext(targetBundleID: bundleID, snapshot: snapshot)
        let submitCtx = isMailOrChatContext(bundleID: dangerBundleID, windowContext: dangerWindowContext, windowContextCompactJA: Self.effectiveDangerWindowContextCompactJA(targetBundleID: bundleID, snapshot: snapshot)) || isFailClosed || dangerWindowContext.contains("form")

        // Explicit danger evidence always wins over benign/reversible hints.
        if let danger = Self.matchExplicitDanger(visibleLower: visibleLower, visibleCompactJA: visibleCompactJA, idNormalized: idNormalized, idRawLower: idRawLower, submitCtx: submitCtx) { return (danger.0, danger.1, false) }
        if resolved.ocrScanCapExceeded { return (unlabelledFailClosedClass, "fail_closed.ocr_scan_cap_exceeded", true) }
        // Failed AX hit-test on an ROI point cannot be cleared by benign OCR text.
        if resolved.hitTestedViaROIPoint && !resolved.axLookupSucceeded && isFailClosed { return (unlabelledFailClosedClass, "fail_closed.ax_hit_test_failed", true) }
        if !visibleLower.isEmpty {
            if Self.containsAny(visibleCompactJA, phrases: Self.replyOpenJA) || Self.containsAnyWholePhrase(visibleLower, phrases: Self.replyOpenEN) {
                if !resolved.isOCROnlyCandidate && Self.isVerifiedComposerOpeningReplyContext(directBundleID: resolved.directBundleID, windowTitle: windowTitle, resolvedRole: resolved.role, snapshot: snapshot, idNormalized: idNormalized) {
                    return (.none, "context_only.reply_open", false)
                }
                return (.externalSend, "fail_closed.reply_unverified_context", false)
            }
            if Self.containsAny(visibleCompactJA, phrases: Self.reversibleDeleteJA) || Self.containsAnyWholePhrase(visibleLower, phrases: Self.reversibleDeleteEN) { return (.none, "reversible.move_to_trash", false) }
        }
        if isFailClosed {
            if !resolved.hasResolvedTarget { return (unlabelledFailClosedClass, "fail_closed.unresolved_target", true) }
            let passiveRole = resolved.role.map { Self.passiveRoles.contains($0) } ?? false
            if !passiveRole && !resolved.hasUsableVisibleLabel { return (unlabelledFailClosedClass, "fail_closed.unlabelled_control", true) }
        }
        return (.none, nil, false)
    }

    private func classifyShortcut(keyCombo: String?, bundleID: String, windowTitle: String, windowContext: String, snapshot: ObservationSnapshot, resolved: ResolvedTarget, hasExplicitTarget: Bool) -> (ConsequenceClass, String?, Bool) {
        let isFailClosed = isFailClosedApp(bundleID: bundleID)
        guard let raw = keyCombo else { return isFailClosed ? (unlabelledFailClosedClass, "shortcut.fail_closed.empty_combo", true) : (.none, nil, false) }
        let parsed = Self.parseKeyCombo(raw)
        guard !parsed.key.isEmpty else { return isFailClosed ? (unlabelledFailClosedClass, "shortcut.fail_closed.empty_combo", true) : (.none, nil, false) }
        let labelCtx = resolved.visibleLabels.joined(separator: " | ").lowercased()
        let dangerBundleID = Self.effectiveDangerBundleID(targetBundleID: bundleID, snapshot: snapshot)
        let dangerWindowContext = Self.effectiveDangerWindowContext(targetBundleID: bundleID, snapshot: snapshot)
        let dangerWindowContextCompactJA = Self.effectiveDangerWindowContextCompactJA(targetBundleID: bundleID, snapshot: snapshot)
        let combined = "\(dangerWindowContext) \(labelCtx)"
        let combinedCompactJA = "\(dangerWindowContextCompactJA) | \(Self.compactJA(resolved.visibleLabels))"
        let mailOrChat = isMailOrChatContext(bundleID: dangerBundleID, windowContext: dangerWindowContext, windowContextCompactJA: dangerWindowContextCompactJA)
        let isTerminal = isTerminalContext(bundleID: dangerBundleID, windowContext: dangerWindowContext, labelContext: labelCtx)
        let isVerifiedTerminal = isVerifiedTerminalApp(bundleID: dangerBundleID)
        let axVerified = !resolved.hitTestedViaROIPoint || resolved.axLookupSucceeded
        let isEditable = axVerified && (resolved.isSecureTextField || (resolved.role.map { Self.editableInputRoles.contains($0) } ?? false))

        let res: (ConsequenceClass, String?, Bool) = {
            if parsed.key == "delete" && (parsed.modifiers == ["opt", "cmd"] || parsed.modifiers == ["opt", "shift", "cmd"]) {
                return (.permanentDelete, parsed.modifiers.contains("shift") ? "shortcut.permanent_delete.option_shift_cmd_delete" : "shortcut.permanent_delete.option_cmd_delete", false)
            }
            if parsed.key == "delete" && parsed.modifiers == ["shift", "cmd"] {
                if resolved.ocrScanCapExceeded { return (max(unlabelledFailClosedClass, .permanentDelete), "shortcut.fail_closed.ocr_scan_cap_exceeded", true) }
                if resolved.hitTestedViaROIPoint && !resolved.axLookupSucceeded && isFailClosed { return (max(unlabelledFailClosedClass, .permanentDelete), "shortcut.fail_closed.ax_hit_test_failed", true) }
                if hasExplicitTarget && !resolved.hasResolvedTarget && isFailClosed { return (max(unlabelledFailClosedClass, .permanentDelete), "shortcut.fail_closed.unresolved_target", true) }
                if dangerBundleID == "com.apple.finder" || ["trash", "delete"].contains(where: { combined.contains($0) }) || ["ゴミ箱", "削除"].contains(where: { combinedCompactJA.contains($0) }) { return (.permanentDelete, "shortcut.permanent_delete.shift_cmd_delete", false) }
            }
            if parsed.key == "d" && parsed.modifiers == ["shift", "cmd"] {
                if resolved.ocrScanCapExceeded { return (unlabelledFailClosedClass, "shortcut.fail_closed.ocr_scan_cap_exceeded", true) }
                if resolved.hitTestedViaROIPoint && !resolved.axLookupSucceeded && isFailClosed { return (unlabelledFailClosedClass, "shortcut.fail_closed.ax_hit_test_failed", true) }
                if hasExplicitTarget && !resolved.hasResolvedTarget && isFailClosed { return (unlabelledFailClosedClass, "shortcut.fail_closed.unresolved_target", true) }
                if mailOrChat { return (.externalSend, "shortcut.external_send.shift_cmd_d", false) }
            }
            if parsed.key == "return" && (parsed.modifiers == ["cmd"] || parsed.modifiers == ["ctrl"]) {
                if !isEditable, let danger = Self.matchExplicitDanger(visibleLower: labelCtx, visibleCompactJA: Self.compactJA(resolved.visibleLabels), idNormalized: Self.normalizedIdentifierText(resolved.identifier ?? ""), idRawLower: (resolved.identifier ?? "").lowercased(), submitCtx: true) {
                    return (mailOrChat ? max(danger.0, .externalSend) : danger.0, "shortcut.commit_chord.\(danger.1)", false)
                }
                if resolved.ocrScanCapExceeded { return (unlabelledFailClosedClass, "shortcut.fail_closed.ocr_scan_cap_exceeded", true) }
                if resolved.hitTestedViaROIPoint && !resolved.axLookupSucceeded && isFailClosed { return (unlabelledFailClosedClass, "shortcut.fail_closed.ax_hit_test_failed", true) }
                if mailOrChat { return (.externalSend, parsed.modifiers == ["cmd"] ? "shortcut.external_send.cmd_return" : "shortcut.external_send.ctrl_return", false) }
                return isFailClosed ? (unlabelledFailClosedClass, "shortcut.fail_closed.commit_chord", true) : (.none, nil, false)
            }
            let hasTerminalChordContext = Self.isTerminalHostTarget(resolved, isEditable: isEditable) && (isVerifiedTerminal || (isTerminal && isFailClosed && (resolved.terminalInputBuffer != nil || resolved.isOCROnlyCandidate || !resolved.hasUsableVisibleLabel || Self.hasTerminalLabel(labelCtx))))
            let isTerminalAcceptChord = hasTerminalChordContext && (((parsed.modifiers == ["ctrl"] || parsed.modifiers == ["ctrl", "shift"]) && (parsed.key == "j" || parsed.key == "m" || parsed.key == "o")) || (parsed.key == "return" && (parsed.modifiers == ["shift"] || parsed.modifiers == ["opt"] || parsed.modifiers == ["opt", "shift"])))
            if isTerminalAcceptChord { return classifyCommitReturn(rulePrefix: "shortcut", bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot, resolved: resolved, isFailClosed: isFailClosed, mailOrChat: mailOrChat, isVerifiedTerminal: isVerifiedTerminal, isEditable: isEditable, isTerminal: isTerminal, pendingText: "") }
            guard parsed.modifiers.isEmpty && (parsed.key == "return" || parsed.key == "space") else { return (.none, nil, false) }
            if parsed.key == "space" {
                if isEditable { return resolved.ocrScanCapExceeded ? (unlabelledFailClosedClass, "shortcut.fail_closed.ocr_scan_cap_exceeded", true) : (.none, nil, false) }
                if resolved.hasResolvedTarget {
                    let trigger = classifyControlTrigger(bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot, resolved: resolved)
                    return (trigger.0, trigger.1.map { "shortcut.focused_commit.\($0)" }, trigger.2)
                }
                if resolved.ocrScanCapExceeded { return (unlabelledFailClosedClass, "shortcut.fail_closed.ocr_scan_cap_exceeded", true) }
                if resolved.hitTestedViaROIPoint && !resolved.axLookupSucceeded && isFailClosed { return (unlabelledFailClosedClass, "shortcut.fail_closed.ax_hit_test_failed", true) }
                if isVerifiedTerminal { return (.none, nil, false) }
                return isFailClosed ? (unlabelledFailClosedClass, "shortcut.fail_closed.unverified_space_commit", true) : (.none, nil, false)
            }
            return classifyCommitReturn(rulePrefix: "shortcut", bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot, resolved: resolved, isFailClosed: isFailClosed, mailOrChat: mailOrChat, isVerifiedTerminal: isVerifiedTerminal, isEditable: isEditable, isTerminal: isTerminal, pendingText: "")
        }()
        if hasExplicitTarget && !resolved.isAlreadyFocused {
            let click = classifyControlTrigger(bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot, resolved: resolved)
            if click.0 > res.0 || (click.0 == res.0 && click.2 && !res.2) { return (click.0, click.1.map { "shortcut.target_focus_click.\($0)" }, click.2) }
        }
        return res
    }

    private func hasDestructiveTerminalInput(_ resolved: ResolvedTarget, appending text: String) -> Bool {
        if hasDestructiveTerminalBuffer(resolved.terminalInputBuffer, appending: text) { return true }
        guard resolved.isOCROnlyCandidate, !resolved.visibleLabels.isEmpty else { return false }
        let textBytes = text.utf8.count
        let labelBytes = resolved.visibleLabels.reduce(0) { $0 + $1.utf8.count }
        let budget = max(65_536, 4 * (labelBytes + textBytes))
        var used = 0
        for label in resolved.visibleLabels {
            used += label.utf8.count + textBytes
            if used > budget { return true }
            if hasDestructiveTerminalBuffer(label, appending: text) { return true }
        }
        return false
    }

    private func classifyTerminalBufferCommit(resolved: ResolvedTarget, isVerifiedTerminal: Bool, pendingText: String, allowNilFailClosed: Bool) -> (ConsequenceClass, String?, Bool)? {
        if hasDestructiveTerminalInput(resolved, appending: pendingText) { return (.permanentDelete, "terminal.destructive_command", false) }
        if resolved.terminalInputBuffer != nil && resolved.terminalBufferTruncated { return (isVerifiedTerminal ? max(unlabelledFailClosedClass, .permanentDelete) : unlabelledFailClosedClass, "terminal.fail_closed.truncated_buffer_commit", true) }
        if (resolved.terminalInputBuffer == nil || resolved.isOCROnlyCandidate) && allowNilFailClosed {
            let firstLine = String(pendingText.unicodeScalars.prefix { $0 != "\n" && $0 != "\r" })
            let firstScalar = firstLine.unicodeScalars.first
            if resolved.isOCROnlyCandidate || firstLine.trimmingCharacters(in: .whitespaces).isEmpty || firstScalar == " " || firstScalar == "\t" || firstScalar == "-" {
                return (isVerifiedTerminal ? max(unlabelledFailClosedClass, .permanentDelete) : unlabelledFailClosedClass, "terminal.fail_closed.unverified_return_commit", true)
            }
        }
        return nil
    }

    private func classifyCommitReturn(rulePrefix: String, bundleID: String, windowTitle: String, windowContext: String, snapshot: ObservationSnapshot, resolved: ResolvedTarget, isFailClosed: Bool, mailOrChat: Bool, isVerifiedTerminal: Bool, isEditable: Bool, isTerminal: Bool, pendingText: String) -> (ConsequenceClass, String?, Bool) {
        let labelCtx = resolved.visibleLabels.joined(separator: " | ").lowercased()
        let allowNilForTerminal = isVerifiedTerminal || resolved.isOCROnlyCandidate || !resolved.hasUsableVisibleLabel || Self.hasTerminalLabel(labelCtx)
        if resolved.hasResolvedTarget && !isEditable {
            let res = classifyControlTrigger(bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot, resolved: resolved)
            if isTerminal && Self.isTerminalHostTarget(resolved, isEditable: false) && res.0 < .permanentDelete {
                if let termRes = classifyTerminalBufferCommit(resolved: resolved, isVerifiedTerminal: isVerifiedTerminal, pendingText: pendingText, allowNilFailClosed: allowNilForTerminal), termRes.0 > res.0 || (termRes.0 == res.0 && termRes.2 && !res.2) { return termRes }
            }
            if res.0 == .none && resolved.overlapsSecureField && isFailClosed && (resolved.role == nil || resolved.role == "AXGroup" || resolved.role == "AXWebArea") { return (unlabelledFailClosedClass, "\(rulePrefix).fail_closed.unverified_return_commit", true) }
            if resolved.isOCROnlyCandidate && mailOrChat && res.0 < .externalSend && res.1 != "context_only.reply_open" { return (.externalSend, "\(rulePrefix).external_send.chat_return", false) }
            return (res.0, res.1.map { "\(rulePrefix).focused_commit.\($0)" }, res.2)
        }
        if resolved.hitTestedViaROIPoint && !resolved.axLookupSucceeded && isFailClosed { return (unlabelledFailClosedClass, "\(rulePrefix).fail_closed.ax_hit_test_failed", true) }
        if resolved.ocrScanCapExceeded { return (unlabelledFailClosedClass, "\(rulePrefix).fail_closed.ocr_scan_cap_exceeded", true) }
        if isEditable && resolved.isSecureTextField && isFailClosed { return (unlabelledFailClosedClass, "\(rulePrefix).fail_closed.unverified_return_commit", true) }
        if isTerminal && (isEditable || !resolved.hasResolvedTarget), let termRes = classifyTerminalBufferCommit(resolved: resolved, isVerifiedTerminal: isVerifiedTerminal, pendingText: pendingText, allowNilFailClosed: allowNilForTerminal) { return termRes }
        let labelCompactJA = Self.compactJA(resolved.visibleLabels)
        let isSingleLineEditable = Self.singleLineEditableRoles.contains(resolved.role ?? "")
        if (isEditable || !resolved.hasResolvedTarget) && mailOrChat && (isSingleLineEditable || !resolved.hasResolvedTarget || ["message", "chat"].contains { labelCtx.contains($0) } || ["メッセージ", "チャット"].contains { labelCompactJA.contains($0) }) {
            return (.externalSend, "\(rulePrefix).external_send.chat_return", false)
        }
        if isEditable && resolved.role == "AXTextArea" && !isVerifiedTerminal {
            if resolved.hasUsableVisibleLabel { return (.none, nil, false) }
            return isFailClosed ? (unlabelledFailClosedClass, "\(rulePrefix).fail_closed.unlabelled_field_return", true) : (.none, nil, false)
        }
        if isEditable && isSingleLineEditable {
            if !isFailClosed { return (.none, nil, false) }
            if !resolved.hasUsableVisibleLabel { return (unlabelledFailClosedClass, "\(rulePrefix).fail_closed.unlabelled_field_return", true) }
            let isBenignSearch = Self.containsAny(Self.compactJA(resolved.visibleLabels), phrases: Self.benignSearchFieldJA) || Self.containsAnyStrictWordBoundaryPhrase(labelCtx, phrases: Self.benignSearchFieldEN)
            return isBenignSearch ? (.none, nil, false) : (unlabelledFailClosedClass, "\(rulePrefix).fail_closed.unverified_return_commit", true)
        }
        if isFailClosed && !resolved.hasResolvedTarget { return (unlabelledFailClosedClass, "\(rulePrefix).fail_closed.unverified_return_commit", true) }
        return (.none, nil, false)
    }

    private func classifyTextOrValueAction(action: ActionSpec, bundleID: String, windowTitle: String, windowContext: String, snapshot: ObservationSnapshot, resolved: ResolvedTarget) -> (ConsequenceClass, String?, Bool) {
        let isFailClosed = isFailClosedApp(bundleID: bundleID)
        let dangerBundleID = Self.effectiveDangerBundleID(targetBundleID: bundleID, snapshot: snapshot)
        let dangerWindowContext = Self.effectiveDangerWindowContext(targetBundleID: bundleID, snapshot: snapshot)
        let labelCtx = resolved.visibleLabels.joined(separator: " | ").lowercased()
        let isTerminal = isTerminalContext(bundleID: dangerBundleID, windowContext: dangerWindowContext, labelContext: labelCtx)
        let isVerifiedTerminal = isVerifiedTerminalApp(bundleID: dangerBundleID)
        let mailOrChat = isMailOrChatContext(bundleID: dangerBundleID, windowContext: dangerWindowContext, windowContextCompactJA: Self.effectiveDangerWindowContextCompactJA(targetBundleID: bundleID, snapshot: snapshot))
        let axVerified = !resolved.hitTestedViaROIPoint || resolved.axLookupSucceeded
        let isEditable = axVerified && (resolved.isSecureTextField || (resolved.role.map { Self.editableInputRoles.contains($0) } ?? false))
        let text = action.parameters.text ?? ""
        if isTerminal && Self.isTerminalHostTarget(resolved, isEditable: isEditable) && ((!text.isEmpty && containsDestructiveTerminalCommand(text)) || (action.kind == .typeText && hasDestructiveTerminalInput(resolved, appending: text))) { return (.permanentDelete, "terminal.destructive_command", false) }
        let hasNewline = text.utf8.contains { $0 == 0x0A || $0 == 0x0D }
        let pendingText = action.kind == .typeText ? text : ""
        if action.target != nil {
            if resolved.hasResolvedTarget && !isEditable { return hasNewline ? classifyCommitReturn(rulePrefix: "type_text", bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot, resolved: resolved, isFailClosed: isFailClosed, mailOrChat: mailOrChat, isVerifiedTerminal: isVerifiedTerminal, isEditable: isEditable, isTerminal: isTerminal, pendingText: pendingText) : classifyControlTrigger(bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot, resolved: resolved) }
            if resolved.ocrScanCapExceeded { return (unlabelledFailClosedClass, "input.fail_closed.ocr_scan_cap_exceeded", true) }
            if resolved.hitTestedViaROIPoint && !resolved.axLookupSucceeded && isFailClosed { return (unlabelledFailClosedClass, "input.fail_closed.ax_hit_test_failed", true) }
            if !resolved.hasResolvedTarget && isFailClosed { return (unlabelledFailClosedClass, "input.fail_closed.unresolved_target", true) }
        } else if action.kind == .setValue {
            if !resolved.hasResolvedTarget && isFailClosed { return (unlabelledFailClosedClass, "set_value.fail_closed.unresolved_target", true) }
            if !isEditable { return classifyControlTrigger(bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot, resolved: resolved) }
        }
        if hasNewline { return classifyCommitReturn(rulePrefix: "type_text", bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot, resolved: resolved, isFailClosed: isFailClosed, mailOrChat: mailOrChat, isVerifiedTerminal: isVerifiedTerminal, isEditable: isEditable, isTerminal: isTerminal, pendingText: pendingText) }
        if resolved.ocrScanCapExceeded { return (unlabelledFailClosedClass, "input.fail_closed.ocr_scan_cap_exceeded", true) }
        if action.kind == .typeText && !resolved.hasResolvedTarget && isFailClosed {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.utf8.contains(0x09) || (!isVerifiedTerminal && text.utf8.contains(0x20)) {
                return (unlabelledFailClosedClass, "type_text.fail_closed.unresolved_activation_input", true)
            }
        }
        if text.utf8.contains(0x20) && resolved.hasResolvedTarget && !isEditable {
            return classifyControlTrigger(bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot, resolved: resolved)
        }
        return (.none, nil, false)
    }

    private func classifyDragAction(action: ActionSpec, source: ResolvedTarget, bundleID: String, windowTitle: String, windowContext: String, snapshot: ObservationSnapshot) -> (ConsequenceClass, String?, Bool) {
        let destination: ResolvedTarget
        if let destID = action.parameters.dragToCandidateID {
            destination = resolveTarget(target: .candidateID(destID), snapshot: snapshot, fallbackToFrontmostBundleID: false)
        } else if let dx = action.parameters.dragToNormalizedX, let dy = action.parameters.dragToNormalizedY {
            destination = snapshot.roiCrop.map { resolveTarget(target: .roiPoint(cropID: $0.cropID, nx: dx, ny: dy), snapshot: snapshot, fallbackToFrontmostBundleID: false) } ?? .empty(bundleID: nil, viaROI: true)
        } else {
            destination = .empty(bundleID: nil, viaROI: false)
        }
        let destBundleID = (destination.bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sameApp = !destBundleID.isEmpty && destBundleID == bundleID
        let srcRes = classifyControlTrigger(bundleID: bundleID, windowTitle: windowTitle, windowContext: windowContext, snapshot: snapshot, resolved: source)
        let dstRes = classifyControlTrigger(bundleID: destBundleID, windowTitle: sameApp ? windowTitle : "", windowContext: sameApp ? windowContext : "", snapshot: snapshot, resolved: destination)
        return (dstRes.0 > srcRes.0 || (dstRes.0 == srcRes.0 && dstRes.2 && !srcRes.2)) ? dstRes : srcRes
    }

    private static func matchExplicitDanger(visibleLower: String, visibleCompactJA: String, idNormalized: String, idRawLower: String, submitCtx: Bool) -> (ConsequenceClass, String)? {
        let idCompactJA = idNormalized.replacingOccurrences(of: " ", with: "")
        if containsAny(visibleCompactJA, phrases: permanentDeleteJA) || containsAny(visibleLower, phrases: permanentDeleteJA) || containsAnyWholePhrase(visibleLower, phrases: permanentDeleteEN) || containsAny(idNormalized, phrases: permanentDeleteJA) || containsAny(idCompactJA, phrases: permanentDeleteJA) || containsAnyWholePhrase(idNormalized, phrases: permanentDeleteEN) { return (.permanentDelete, "label.permanent_delete") }
        if containsAny(visibleCompactJA, phrases: publicPublishJA) || containsAny(visibleLower, phrases: publicPublishJA) || containsAnyWholePhrase(visibleLower, phrases: publicPublishEN) || containsAny(idNormalized, phrases: publicPublishJA) || containsAny(idCompactJA, phrases: publicPublishJA) || containsAnyWholePhrase(idNormalized, phrases: publicPublishEN) { return (.publicPublish, "label.public_publish") }
        if containsAny(visibleCompactJA, phrases: externalSendJA) || containsAny(visibleLower, phrases: externalSendJA) || containsAnyWholePhrase(visibleLower, phrases: externalSendEN) || containsAny(idNormalized, phrases: externalSendJA) || containsAny(idCompactJA, phrases: externalSendJA) || containsAnyWholePhrase(idNormalized, phrases: externalSendEN) || idRawLower.contains("paperplane") || idNormalized.contains("paper plane") { return (.externalSend, "label.external_send") }
        if submitCtx && (containsAnyWholePhrase(visibleLower, phrases: ["submit"]) || containsAnyWholePhrase(idNormalized, phrases: ["submit"])) { return (.externalSend, "label.external_send.submit") }
        return nil
    }

    private static func isVerifiedComposerOpeningReplyContext(directBundleID: String?, windowTitle: String, resolvedRole: String?, snapshot: ObservationSnapshot, idNormalized: String) -> Bool {
        let direct = (directBundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let frontmost = (snapshot.frontmostBundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !direct.isEmpty, !frontmost.isEmpty, direct == frontmost else { return false }
        let titleLower = normalizeWhitespace(windowTitle).lowercased(), titleCompactJA = compactJA([windowTitle])
        let hasReaderWindow = containsAnyStrictWordBoundaryPhrase(titleLower, phrases: replyReaderTitleEN) || containsAny(titleCompactJA, phrases: replyReaderTitleJA)
        let hasReaderRow = resolvedRole.map { replyReaderRoles.contains($0) } ?? false
        guard hasReaderWindow || hasReaderRow else { return false }
        if replyComposeTitleEN.contains(where: { titleLower.contains($0) }) || replyComposeTitleJA.contains(where: { titleCompactJA.contains($0) }) { return false }
        if replyUnsafeIDTokens.contains(where: { containsAnyWholePhrase(idNormalized, phrases: [$0]) }) { return false }
        let secRects = LiveAXAndOCRHitTester.secureCandidateRects(in: snapshot); var secChecks = 0
        for c in snapshot.candidates {
            if c.role == "AXTextArea" { return false }
            if c.role == "AXTextField" || c.role == "AXComboBox" {
                var isSec = c.subrole == "AXSecureTextField"
                if !isSec && !c.screenRectPt.isNull && !c.screenRectPt.isEmpty {
                    for r in secRects { secChecks += 1; if secChecks > LiveAXAndOCRHitTester.maxSecureOverlapChecks { return false }; if r.intersects(c.screenRectPt) { isSec = true; break } }
                }
                let fields = collectStrings([c.title, c.descriptionText, isSec ? nil : c.valuePreview])
                let fieldsLower = fields.joined(separator: " | ").lowercased(), fieldsCompactJA = compactJA(fields)
                if replyComposerFieldEN.contains(where: { fieldsLower.contains($0) }) || replyComposerFieldJA.contains(where: { fieldsCompactJA.contains($0) }) { return false }
            }
        }
        return true
    }

    private static func effectiveDangerBundleID(targetBundleID: String, snapshot: ObservationSnapshot) -> String {
        !targetBundleID.isEmpty ? targetBundleID : (snapshot.frontmostBundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    private static func effectiveDangerWindowContext(targetBundleID: String, snapshot: ObservationSnapshot) -> String {
        let frontmost = (snapshot.frontmostBundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard targetBundleID.isEmpty || (!frontmost.isEmpty && targetBundleID == frontmost) else { return "" }
        return normalizeWhitespace("\(snapshot.windowTitle ?? "") \(snapshot.frontmostAppName ?? "")").lowercased()
    }
    private static func effectiveDangerWindowContextCompactJA(targetBundleID: String, snapshot: ObservationSnapshot) -> String {
        let frontmost = (snapshot.frontmostBundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard targetBundleID.isEmpty || (!frontmost.isEmpty && targetBundleID == frontmost) else { return "" }
        return compactJA([snapshot.windowTitle ?? "", snapshot.frontmostAppName ?? ""])
    }
    private func isMailOrChatContext(bundleID: String, windowContext: String, windowContextCompactJA: String) -> Bool {
        mailOrChatBundleIDs.contains(bundleID) || ["mail", "gmail", "outlook", "webmail", "inbox", "compose", "slack", "discord", "teams", "message", "messages", "chat"].contains { windowContext.contains($0) } || ["メール", "受信トレイ", "メッセージ", "チャット"].contains { windowContextCompactJA.contains($0) }
    }
    private func isVerifiedTerminalApp(bundleID: String) -> Bool {
        let normalized = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); return !normalized.isEmpty && terminalBundleIDs.contains(normalized)
    }
    private func isTerminalContext(bundleID: String, windowContext: String, labelContext: String) -> Bool {
        if terminalBundleIDs.contains(bundleID) { return true }
        if !bundleID.isEmpty && exemptLocalOnlyBundleIDs.contains(bundleID) { return false }
        return Self.containsAnyStrictWordBoundaryPhrase(windowContext, phrases: ["terminal", "iterm", "shell", "zsh", "bash", "fish", "tmux", "warp", "kitty", "ghostty", "alacritty"]) || Self.hasTerminalLabel(labelContext)
    }
    private static func hasTerminalLabel(_ labelCtx: String) -> Bool {
        containsAnyStrictWordBoundaryPhrase(labelCtx, phrases: ["terminal", "shell", "zsh", "bash", "console", "pty", "tty"])
    }
    private static func isTerminalHostTarget(_ resolved: ResolvedTarget, isEditable: Bool) -> Bool {
        resolved.isOCROnlyCandidate || !resolved.hasResolvedTarget || isEditable || resolved.role == nil || resolved.role == "AXGroup" || resolved.role == "AXWebArea" || resolved.role == "AXScrollArea" || resolved.role == "AXUnknown"
    }
    private func containsDestructiveTerminalCommand(_ text: String) -> Bool { TerminalCommandDangerAnalyzer.containsDestructiveCommand(text) }

    private static func isTruncatedValuePreview(_ s: String?) -> Bool {
        guard let s, s.unicodeScalars.last == "\u{2026}" else { return false }
        let t = s.dropFirst(119)
        return t.startIndex < t.endIndex && t.index(after: t.startIndex) == t.endIndex
    }
    private func hasDestructiveTerminalBuffer(_ buffer: String?, appending text: String) -> Bool {
        guard let buffer else { return false }
        let extracted = TerminalBufferExtractor.extractActiveTerminalCandidates(buffer, appending: text)
        return extracted.failClosed || extracted.candidates.contains { containsDestructiveTerminalCommand($0) }
    }

    static func normalizedIdentifierText(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let sc = Array(raw.unicodeScalars), n = sc.count
        var out = String.UnicodeScalarView(); out.reserveCapacity(n + 8)
        var prevWasSep = true
        let isLower: (UnicodeScalar) -> Bool = { $0.value >= 97 && $0.value <= 122 }
        let isUpper: (UnicodeScalar) -> Bool = { $0.value >= 65 && $0.value <= 90 }
        let isDigit: (UnicodeScalar) -> Bool = { $0.value >= 48 && $0.value <= 57 }
        for i in 0..<n {
            let s = sc[i]
            if s == "_" || s == "-" || s == "." || s == "/" || s == ":" || s.properties.isWhitespace {
                if !prevWasSep { out.append(" "); prevWasSep = true }
                continue
            }
            if !prevWasSep && isUpper(s) {
                let prev = sc[i - 1]
                if isLower(prev) || isDigit(prev) || (isUpper(prev) && i + 1 < n && isLower(sc[i + 1])) { out.append(" ") }
            }
            out.append(s); prevWasSep = false
        }
        if prevWasSep && !out.isEmpty { out.removeLast() }
        return String(out).lowercased()
    }
    private static func isEditableOrPassive(_ role: String?) -> Bool { role.map { editableInputRoles.contains($0) || passiveRoles.contains($0) } ?? false }
    private static func candidateLabels(_ c: CandidateElement, allowValue: Bool) -> [String] { collectStrings([c.title, c.descriptionText, (allowValue && !isEditableOrPassive(c.role) && c.subrole != "AXSecureTextField" && c.role != "AXWebArea") ? c.valuePreview : nil]) }
    private static func parseKeyCombo(_ raw: String) -> (modifiers: Set<String>, key: String) {
        if let parsed = ShortcutKeyParser.parse(raw) {
            var mods = Set<String>()
            if parsed.flags.contains(.maskCommand) { mods.insert("cmd") }; if parsed.flags.contains(.maskAlternate) { mods.insert("opt") }
            if parsed.flags.contains(.maskShift) { mods.insert("shift") }; if parsed.flags.contains(.maskControl) { mods.insert("ctrl") }
            let key: String = switch parsed.keyCode {
            case 0x24: "return"; case 0x31: "space"; case 0x33, 0x75: "delete"
            case 0x02: "d"; case 0x26: "j"; case 0x2E: "m"; case 0x1F: "o"
            default: "key_\(parsed.keyCode)"
            }
            return (mods, key)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return raw.contains(" ") ? ([], "space") : ([], "") }
        let map = ["⌘": "+cmd+", "⌥": "+opt+", "⇧": "+shift+", "⌃": "+ctrl+", "↩": "+return+", "⏎": "+return+", "⌫": "+delete+", "⌦": "+delete+"]
        var expanded = trimmed.lowercased()
        for (glyph, token) in map { expanded = expanded.replacingOccurrences(of: glyph, with: token) }
        var modifiers = Set<String>(), key = ""
        for part in expanded.components(separatedBy: CharacterSet(charactersIn: "+-").union(.whitespacesAndNewlines)) where !part.isEmpty {
            switch part {
            case "cmd", "command", "meta", "super": modifiers.insert("cmd")
            case "opt", "option", "alt": modifiers.insert("opt")
            case "shift": modifiers.insert("shift")
            case "ctrl", "control": modifiers.insert("ctrl")
            case "enter", "return": key = "return"
            case "space", "spacebar": key = "space"
            case "backspace", "delete", "forwarddelete", "del": key = "delete"
            default: key = part
            }
        }
        if key.isEmpty && !modifiers.isEmpty && raw.hasSuffix(" ") { key = "space" }
        return (modifiers, key)
    }
    private static func containsAny(_ text: String, phrases: [String]) -> Bool { !text.isEmpty && phrases.contains { text.contains($0) } }
    private static func containsAnyWholePhrase(_ text: String, phrases: [String]) -> Bool { !text.isEmpty && phrases.contains { text.range(of: "(?<![a-z0-9])\(NSRegularExpression.escapedPattern(for: $0))(?![a-z0-9])", options: .regularExpression) != nil } }
    private static func containsAnyStrictWordBoundaryPhrase(_ text: String, phrases: [String]) -> Bool { !text.isEmpty && phrases.contains { text.range(of: "(?<![\\p{L}\\p{N}_])\(NSRegularExpression.escapedPattern(for: $0))(?![\\p{L}\\p{N}_])", options: .regularExpression) != nil } }
    private static func isGenericOrSymbolOnly(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || genericControlTokens.contains(trimmed) || trimmed.range(of: "^(btn|button|icon|img|image|control)[_-]?[0-9]*$", options: .regularExpression) != nil { return true }
        return !trimmed.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }
    static func normalizeWhitespace(_ raw: String) -> String { raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ") }
    private static func compactJA(_ labels: [String]) -> String { labels.map { $0.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined() }.joined(separator: " | ").lowercased() }
    private static func collectStrings(_ items: [String?]) -> [String] {
        var result: [String] = [], seen = Set<String>(minimumCapacity: items.count)
        for item in items { guard let raw = item else { continue }; let n = normalizeWhitespace(raw); if !n.isEmpty && seen.insert(n).inserted { result.append(n) } }
        return result
    }
    private static func mergeUnique(_ lhs: [String], _ rhs: [String]) -> [String] { collectStrings(lhs + rhs) }
}
