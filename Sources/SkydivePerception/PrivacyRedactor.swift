import Foundation
import SkydiveCore

/// Summary of redactions applied to a candidate element or observation snapshot.
public struct RedactionAuditSummary: Sendable, Equatable, Codable {
    public var secureFieldCount: Int
    public var secretPatternCount: Int
    public var didRedact: Bool { secureFieldCount > 0 || secretPatternCount > 0 }
    public static let empty = RedactionAuditSummary(secureFieldCount: 0, secretPatternCount: 0)

    public init(secureFieldCount: Int = 0, secretPatternCount: Int = 0) {
        self.secureFieldCount = max(0, secureFieldCount)
        self.secretPatternCount = max(0, secretPatternCount)
    }

    public static func + (lhs: RedactionAuditSummary, rhs: RedactionAuditSummary) -> RedactionAuditSummary {
        RedactionAuditSummary(secureFieldCount: lhs.secureFieldCount + rhs.secureFieldCount, secretPatternCount: lhs.secretPatternCount + rhs.secretPatternCount)
    }

    public static func += (lhs: inout RedactionAuditSummary, rhs: RedactionAuditSummary) { lhs = lhs + rhs }
}

/// Redacts secure input fields and embedded secret patterns prior to model egress.
public struct PrivacyRedactor: Sendable, Equatable {
    public static let securePlaceholder = "⟦secure⟧"
    public static let secretPlaceholder = "⟦redacted⟧"

    private static let editableInputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]

    // Sorted longest-first so label-stripping consumes full terms cleanly.
    private static let sensitiveJapaneseSubstrings: [String] = [
        "セキュリティコード", "クレジットカード", "マイナンバー", "シークレット", "パスフレーズ", "パスワード",
        "認証コード", "確認コード", "パスコード", "ワンタイム", "カード番号", "api キー", "トークン",
        "暗証番号", "認証番号", "apiキー", "秘密鍵"
    ]
    private static let safeJapaneseFramingPhrases: [String] = [
        "を入力してください", "を入力", "入力欄", "確認用", "再入力", "新しい", "現在の", "フィールド",
        "入力", "確認", "現在", "必須", "任意", "欄", "の"
    ]
    private static let safeEnglishFramingWords: Set<String> = [
        "enter", "input", "type", "confirm", "re", "retype", "new", "current", "old", "your", "the", "a",
        "an", "for", "field", "box", "required", "optional", "master", "login", "account", "code", "number", "key",
        "empty", "vault", "configured", "sign", "in", "signin"
    ]
    private static let safeTitleOnlyPhrases: Set<String> = [
        "login", "account", "vault", "vault key", "sign in", "signin", "authentication", "security", "credentials", "configured"
    ]

    private static let sensitiveEnglishLabelRegex: NSRegularExpression = compileRegex(
        #"(?<![a-z0-9])(?:one time code|verification code|authentication code|security code|api key|access token|client secret|card number|credit card|private key|password|passcode|passphrase|secret|token|apikey|pin|otp|2fa|totp|cvv|cvc|ssn)(?![a-z0-9])"#
    )
    private static let authBearerRegex: NSRegularExpression = compileRegex(
        #"(?i)(?<![A-Za-z0-9])authorization(?=\s*:\s*((?:bearer\s+)+[^\s⟦⟧]+))"#
    )
    private static let standaloneBearerRegex: NSRegularExpression = compileRegex(
        #"(?i)(?<![A-Za-z0-9])bearer(?=[ \t]+([A-Za-z0-9._~+/=-]{6,}))"#
    )
    private static let staticSecretRegexes: [NSRegularExpression] = [
        #"(?<![A-Za-z0-9])sk-ant-[A-Za-z0-9_-]{16,}"#,
        #"(?<![A-Za-z0-9])sk-[A-Za-z0-9_-]{16,}"#,
        #"(?<![A-Za-z0-9])sk_(?:live|test)_[A-Za-z0-9]{16,}"#,
        #"(?<![A-Za-z0-9])AIza[0-9A-Za-z_-]{20,}"#,
        #"(?<![A-Za-z0-9])gh[pousr]_[A-Za-z0-9]{20,}"#,
        #"(?<![A-Za-z0-9])xox[baprs]-[A-Za-z0-9-]{12,}"#
    ].map { compileRegex($0) }

    internal static var compiledDetectorRegexCount: Int {
        ([sensitiveEnglishLabelRegex, authBearerRegex, standaloneBearerRegex] + staticSecretRegexes).count
    }

    public init() {}

    // MARK: - Public Instance API

    public func isSecureField(_ candidate: CandidateElement) -> Bool {
        if candidate.role == "AXSecureTextField" || candidate.subrole == "AXSecureTextField" { return true }
        guard Self.editableInputRoles.contains(candidate.role) else { return false }
        if let title = candidate.title, Self.matchesSensitiveFieldLabel(title) { return true }
        if let desc = candidate.descriptionText, Self.matchesSensitiveFieldLabel(desc) { return true }
        return false
    }

    public func redactText(_ text: String) -> (redacted: String, matches: Int) {
        guard !text.isEmpty else { return (text, 0) }
        var current = text, totalMatches = 0
        for _ in 0..<8 {
            let nsText = current as NSString
            let spans = Self.collectSecretSpans(in: current, nsText: nsText, protected: Self.protectedPlaceholderRanges(in: nsText))
            let step = Self.applyMergedReplacements(in: current, expandedSpans: spans, replacement: Self.secretPlaceholder)
            guard step.matches > 0 else { break }
            current = step.redacted; totalMatches += step.matches
        }
        return (current, totalMatches)
    }

    public func redact(candidate: CandidateElement) -> (candidate: CandidateElement, summary: RedactionAuditSummary) {
        var updated = candidate
        var secureFieldCount = 0
        var secretPatternCount = 0

        if isSecureField(candidate) {
            let sec = redactAsSecureField(&updated)
            secureFieldCount = sec.secureFieldCount
            secretPatternCount += sec.secretPatternCount
        } else {
            if let title = candidate.title {
                let res = redactText(title); if res.matches > 0 { updated.title = res.redacted; secretPatternCount += res.matches }
            }
            if let desc = candidate.descriptionText {
                let res = redactText(desc); if res.matches > 0 { updated.descriptionText = res.redacted; secretPatternCount += res.matches }
            }
            if let val = candidate.valuePreview {
                let res = redactText(val); if res.matches > 0 { updated.valuePreview = res.redacted; secretPatternCount += res.matches }
            }
            if isSecureField(updated) {
                let sec = redactAsSecureField(&updated)
                secureFieldCount = sec.secureFieldCount
                secretPatternCount += sec.secretPatternCount
            }
        }
        return (updated, RedactionAuditSummary(secureFieldCount: secureFieldCount, secretPatternCount: secretPatternCount))
    }

    private func redactAsSecureField(_ updated: inout CandidateElement) -> RedactionAuditSummary {
        let trimmedValue = updated.valuePreview?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawValue: String? = {
            guard let value = trimmedValue, !value.isEmpty,
                  value != Self.securePlaceholder, value != Self.secretPlaceholder else { return nil }
            return value
        }()
        let valueNeedsRedaction = updated.valuePreview != Self.securePlaceholder
        if valueNeedsRedaction { updated.valuePreview = Self.securePlaceholder }
        var anySecureRedacted = valueNeedsRedaction
        var secretPatternCount = 0
        if let title = updated.title {
            let res = Self.sanitizeSecureFieldText(title, rawValue: rawValue, isDescription: false)
            updated.title = res.value; secretPatternCount += res.secretMatches
            anySecureRedacted = anySecureRedacted || res.secureRedacted
        }
        if let desc = updated.descriptionText {
            let res = Self.sanitizeSecureFieldText(desc, rawValue: rawValue, isDescription: true)
            updated.descriptionText = res.value; secretPatternCount += res.secretMatches
            anySecureRedacted = anySecureRedacted || res.secureRedacted
        }
        return RedactionAuditSummary(secureFieldCount: anySecureRedacted ? 1 : 0, secretPatternCount: secretPatternCount)
    }

    public func redact(snapshot: ObservationSnapshot) -> (snapshot: ObservationSnapshot, summary: RedactionAuditSummary) {
        var updated = snapshot
        var summary = RedactionAuditSummary.empty
        if let windowTitle = snapshot.windowTitle {
            let res = redactText(windowTitle)
            if res.matches > 0 { updated.windowTitle = res.redacted; summary.secretPatternCount += res.matches }
        }
        if let visionError = snapshot.visionRecognitionErrorDescription {
            let res = redactText(visionError)
            if res.matches > 0 { updated.visionRecognitionErrorDescription = res.redacted; summary.secretPatternCount += res.matches }
        }
        updated.candidates = snapshot.candidates.map { candidate in
            let res = redact(candidate: candidate); summary += res.summary; return res.candidate
        }
        return (updated, summary)
    }

    // MARK: - Static Convenience Forwarders

    public static func isSecureField(_ candidate: CandidateElement) -> Bool { PrivacyRedactor().isSecureField(candidate) }
    public static func redactText(_ text: String) -> (redacted: String, matches: Int) { PrivacyRedactor().redactText(text) }
    public static func redact(candidate: CandidateElement) -> (candidate: CandidateElement, summary: RedactionAuditSummary) { PrivacyRedactor().redact(candidate: candidate) }
    public static func redact(snapshot: ObservationSnapshot) -> (snapshot: ObservationSnapshot, summary: RedactionAuditSummary) { PrivacyRedactor().redact(snapshot: snapshot) }

    // MARK: - Regex & Label Normalization

    private static func compileRegex(_ pattern: String, options: NSRegularExpression.Options = []) -> NSRegularExpression {
        do { return try NSRegularExpression(pattern: pattern, options: options) }
        catch { preconditionFailure("PrivacyRedactor regex failed for '\(pattern)': \(error)") }
    }

    private static func normalizeForLabelMatching(_ raw: String) -> String {
        // Chain canonical composition after NFKC so halfwidth voiced katakana (e.g. "ﾊﾟｽﾜｰﾄﾞ") composes cleanly.
        let nfkc = raw.precomposedStringWithCompatibilityMapping.precomposedStringWithCanonicalMapping.lowercased()
        var out = String()
        out.reserveCapacity(nfkc.utf8.count)
        var pendingSpace = false
        for scalar in nfkc.unicodeScalars {
            let v = scalar.value
            let isSep = scalar.properties.isWhitespace || v == 0x5F || v == 0x2D
                || (0x2010...0x2015).contains(v) || v == 0x2212
            if isSep {
                if !out.isEmpty { pendingSpace = true }
            } else {
                if pendingSpace { out.append(" "); pendingSpace = false }
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func matchesSensitiveFieldLabel(_ raw: String) -> Bool {
        let normalized = normalizeForLabelMatching(raw)
        guard !normalized.isEmpty else { return false }
        if sensitiveJapaneseSubstrings.contains(where: { normalized.contains($0) }) { return true }
        return sensitiveEnglishLabelRegex.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) != nil
    }

    private static func isPureSafeSecureFieldLabel(_ raw: String) -> Bool {
        let normalized = normalizeForLabelMatching(raw).trimmingCharacters(in: CharacterSet(charactersIn: ":：* "))
        guard !normalized.isEmpty, matchesSensitiveFieldLabel(normalized) else { return false }
        var remainder = sensitiveEnglishLabelRegex.stringByReplacingMatches(in: normalized, range: NSRange(normalized.startIndex..., in: normalized), withTemplate: " ")
        for phrase in sensitiveJapaneseSubstrings { remainder = remainder.replacingOccurrences(of: phrase, with: " ") }
        for phrase in safeJapaneseFramingPhrases { remainder = remainder.replacingOccurrences(of: phrase, with: " ") }
        let punctuation = CharacterSet(charactersIn: " ()[]（）*:：/")
        return remainder.components(separatedBy: punctuation).allSatisfy { $0.isEmpty || safeEnglishFramingWords.contains($0) }
    }

    // MARK: - Secure Field Text Sanitization

    private static func isPlaceholderOnly(_ substring: Substring) -> Bool {
        let trimmed = substring.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed.replacingOccurrences(of: securePlaceholder, with: "").replacingOccurrences(of: secretPlaceholder, with: "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func isSafeSecureFieldLabel(_ raw: String, allowTitleOnlyFraming: Bool) -> Bool {
        let stripped = raw.replacingOccurrences(of: securePlaceholder, with: "").replacingOccurrences(of: secretPlaceholder, with: "")
        if isPureSafeSecureFieldLabel(stripped) { return true }
        guard allowTitleOnlyFraming else { return false }
        let normalized = normalizeForLabelMatching(stripped).trimmingCharacters(in: CharacterSet(charactersIn: ":：* "))
        return safeTitleOnlyPhrases.contains(normalized)
    }

    private static func redactAfterDelimiter(in text: String) -> (text: String, prefix: String, didRedact: Bool, hasDelimiter: Bool, valueEmpty: Bool) {
        guard let delimIdx = text.firstIndex(where: { $0 == ":" || $0 == "：" || $0 == "=" }) else {
            return (text, "", false, false, false)
        }
        let prefix = String(text[..<delimIdx])
        let afterDelim = text[text.index(after: delimIdx)...]
        let valueStart = afterDelim.firstIndex(where: { $0 != " " && $0 != "\t" }) ?? afterDelim.endIndex
        let leadingWS = afterDelim[..<valueStart]
        let valueRest = afterDelim[valueStart...]
        if valueRest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return (text, prefix, false, true, true) }
        if isPlaceholderOnly(valueRest) { return (text, prefix, false, true, false) }
        return (String(text[...delimIdx]) + String(leadingWS) + securePlaceholder, prefix, true, true, false)
    }

    private static func sanitizeSecureFieldText(_ text: String, rawValue: String?, isDescription: Bool) -> (value: String?, secretMatches: Int, secureRedacted: Bool) {
        let pre = redactText(text)
        var current = pre.redacted
        var secretMatches = pre.matches
        var secureRedacted = false

        if let rawValue {
            let stripped = replaceUnprotectedOccurrences(of: rawValue, with: securePlaceholder, in: current)
            if stripped.matches > 0 {
                current = stripped.redacted
                secureRedacted = true
                // Re-scan after stripping rawValue so newly exposed adjacent secrets are caught on pass 1.
                let post = redactText(current)
                current = post.redacted
                secretMatches += post.matches
            }
        }
        let delim = redactAfterDelimiter(in: current)
        if delim.didRedact { current = delim.text; secureRedacted = true }

        let trimmedOrig = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCurr = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedCurr.isEmpty { return (trimmedOrig.isEmpty ? current : (isDescription ? nil : securePlaceholder), secretMatches, secureRedacted) }
        if isPlaceholderOnly(trimmedCurr[...]) {
            if isDescription, let rawValue, trimmedOrig == rawValue { return (nil, secretMatches, true) }
            return (current, secretMatches, secureRedacted)
        }
        if delim.hasDelimiter && !delim.valueEmpty && isSafeSecureFieldLabel(delim.prefix, allowTitleOnlyFraming: true) {
            return (current, secretMatches, secureRedacted)
        }
        if isSafeSecureFieldLabel(current, allowTitleOnlyFraming: !isDescription) { return (current, secretMatches, secureRedacted) }
        return (isDescription ? nil : securePlaceholder, secretMatches, true)
    }

    // MARK: - Span Collection & Single-Pass Replacement

    private static func literalRanges(of target: String, in nsText: NSString) -> [NSRange] {
        var ranges: [NSRange] = []
        let fullLen = nsText.length
        var offset = 0
        while offset < fullLen {
            let found = nsText.range(of: target, options: .literal, range: NSRange(location: offset, length: fullLen - offset))
            guard found.location != NSNotFound else { break }
            ranges.append(found)
            offset = found.upperBound
        }
        return ranges
    }

    private static func protectedPlaceholderRanges(in nsText: NSString) -> [NSRange] {
        (literalRanges(of: securePlaceholder, in: nsText) + literalRanges(of: secretPlaceholder, in: nsText)).sorted { $0.location < $1.location }
    }

    private static func overlapsAny(_ range: NSRange, sortedRanges: [NSRange]) -> Bool {
        guard !sortedRanges.isEmpty else { return false }
        var low = 0, high = sortedRanges.count
        while low < high {
            let mid = (low + high) / 2
            if sortedRanges[mid].upperBound <= range.location { low = mid + 1 } else { high = mid }
        }
        return low < sortedRanges.count && sortedRanges[low].location < range.upperBound
    }

    private static func collectSecretSpans(in text: String, nsText: NSString, protected: [NSRange]) -> [NSRange] {
        let fullRange = NSRange(location: 0, length: nsText.length)
        var result: [NSRange] = []

        func appendExpanded(_ raw: NSRange, respectProtected: Bool) {
            guard raw.length > 0 else { return }
            let expanded = nsText.rangeOfComposedCharacterSequences(for: raw)
            if expanded.length > 0 && (!respectProtected || !overlapsAny(expanded, sortedRanges: protected)) {
                result.append(expanded)
            }
        }

        // PEM spans ignore protected markers so an embedded placeholder cannot bypass PEM redaction.
        for pem in scanPEMRanges(in: nsText) { appendExpanded(pem, respectProtected: false) }
        for match in authBearerRegex.matches(in: text, range: fullRange) {
            appendExpanded(match.range(at: 1), respectProtected: true)
        }
        for match in standaloneBearerRegex.matches(in: text, range: fullRange) {
            let tokenRange = match.range(at: 1)
            let tokenStr = nsText.substring(with: tokenRange)
            var endTrim = 0
            for scalar in tokenStr.unicodeScalars.reversed() { if scalar == "." { endTrim += 1 } else { break } }
            if isLikelyBearerToken(tokenStr.dropLast(endTrim)) {
                appendExpanded(NSRange(location: match.range.location, length: tokenRange.upperBound - match.range.location - endTrim), respectProtected: true)
            }
        }
        for jwt in scanJWTRanges(in: nsText) { appendExpanded(jwt, respectProtected: true) }
        for regex in staticSecretRegexes { for match in regex.matches(in: text, range: fullRange) { appendExpanded(match.range, respectProtected: true) } }
        for cardRange in scanCardRanges(in: text) { appendExpanded(cardRange, respectProtected: true) }
        return result
    }

    private static func replaceUnprotectedOccurrences(of target: String, with replacement: String, in text: String) -> (redacted: String, matches: Int) {
        guard !target.isEmpty, !text.isEmpty else { return (text, 0) }
        let nsText = text as NSString
        let protected = protectedPlaceholderRanges(in: nsText)
        let spans = literalRanges(of: target, in: nsText).compactMap { found -> NSRange? in
            let expanded = nsText.rangeOfComposedCharacterSequences(for: found)
            return expanded.length > 0 && !overlapsAny(expanded, sortedRanges: protected) ? expanded : nil
        }
        return applyMergedReplacements(in: text, expandedSpans: spans, replacement: replacement)
    }

    private static func applyMergedReplacements(in text: String, expandedSpans: [NSRange], replacement: String) -> (redacted: String, matches: Int) {
        guard !expandedSpans.isEmpty else { return (text, 0) }
        let sorted = expandedSpans.sorted { $0.location != $1.location ? $0.location < $1.location : $0.length > $1.length }
        var merged: [NSRange] = []
        merged.reserveCapacity(sorted.count)
        for span in sorted {
            if let last = merged.last, span.location < last.upperBound {
                merged[merged.count - 1] = NSRange(location: last.location, length: max(last.upperBound, span.upperBound) - last.location)
            } else {
                merged.append(span)
            }
        }
        var output = String()
        output.reserveCapacity(text.utf8.count)
        let utf16 = text.utf16
        var cursor = utf16.startIndex
        var cursorOffset = 0
        for span in merged {
            let startIdx = utf16.index(cursor, offsetBy: span.location - cursorOffset)
            output.append(contentsOf: text[cursor..<startIdx])
            output.append(replacement)
            cursor = utf16.index(startIdx, offsetBy: span.length)
            cursorOffset = span.location + span.length
        }
        output.append(contentsOf: text[cursor..<text.endIndex])
        return (output, merged.count)
    }

    // MARK: - Linear PEM, JWT & Bearer Scanners

    private static func scanPEMRanges(in nsText: NSString) -> [NSRange] {
        let fullLen = nsText.length
        var ranges: [NSRange] = []
        var searchOffset = 0
        while searchOffset < fullLen {
            let begin = nsText.range(of: "-----BEGIN ", options: .literal, range: NSRange(location: searchOffset, length: fullLen - searchOffset))
            guard begin.location != NSNotFound else { break }
            let labelStart = begin.upperBound
            let limit = min(fullLen, labelStart + 69)
            var idx = labelStart, labelEnd = NSNotFound, validLabel = true
            while idx < limit {
                let unit = nsText.character(at: idx)
                if unit == 0x0A || unit == 0x0D { break }
                if unit == 0x2D && idx + 5 <= fullLen && nsText.substring(with: NSRange(location: idx, length: 5)) == "-----" {
                    labelEnd = idx; break
                }
                if !((0x41...0x5A).contains(unit) || (0x30...0x39).contains(unit) || unit == 0x20) {
                    validLabel = false; break
                }
                idx += 1
            }
            let labelLen = labelEnd - labelStart
            guard validLabel, labelEnd != NSNotFound, labelLen > 0, labelLen <= 64 else {
                searchOffset = begin.upperBound; continue
            }
            let label = nsText.substring(with: NSRange(location: labelStart, length: labelLen))
            guard label.contains("PRIVATE KEY") else { searchOffset = begin.upperBound; continue }
            let headerEnd = labelEnd + 5
            let endRange = nsText.range(of: "-----END \(label)-----", options: .literal, range: NSRange(location: headerEnd, length: fullLen - headerEnd))
            if endRange.location != NSNotFound {
                ranges.append(NSRange(location: begin.location, length: endRange.upperBound - begin.location))
                searchOffset = endRange.upperBound
            } else {
                ranges.append(NSRange(location: begin.location, length: fullLen - begin.location))
                break
            }
        }
        return ranges
    }

    private static func scanJWTRanges(in nsText: NSString) -> [NSRange] {
        let len = nsText.length
        var out: [NSRange] = [], segs: [NSRange] = [], i = 0, segStart = -1
        func isB64(_ u: unichar) -> Bool {
            (0x41...0x5A).contains(u) || (0x61...0x7A).contains(u) || (0x30...0x39).contains(u) || u == 0x5F || u == 0x2D
        }
        func flush() {
            var k = 0
            while k + 2 < segs.count {
                let s0 = segs[k], s1 = segs[k + 1], s2 = segs[k + 2]
                if s0.length >= 3 && s1.length >= 2 && s2.length >= 8 && isValidJWTHeader(nsText.substring(with: s0)) {
                    out.append(NSRange(location: s0.location, length: s2.upperBound - s0.location))
                }
                k += 1
            }
            segs.removeAll(keepingCapacity: true)
        }
        while i < len {
            let u = nsText.character(at: i)
            if isB64(u) { if segStart < 0 { segStart = i } }
            else if segStart >= 0 {
                segs.append(NSRange(location: segStart, length: i - segStart)); segStart = -1
                if u != 0x2E { flush() }
            } else if !segs.isEmpty { flush() }
            i += 1
        }
        if segStart >= 0 { segs.append(NSRange(location: segStart, length: len - segStart)) }
        flush()
        return out
    }

    private static func isValidJWTHeader(_ segment: String) -> Bool {
        var b64 = segment.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem == 1 { return false }
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64),
              data.first(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }) == 0x7B,
              String(data: data, encoding: .utf8) != nil else { return false }
        return (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
    }

    private static func isLikelyBearerToken(_ token: Substring) -> Bool {
        guard token.count >= 6 else { return false }
        if token.count >= 16 { return true }
        var hasUpper = false, hasLower = false
        for scalar in token.unicodeScalars {
            let v = scalar.value
            if (0x30...0x39).contains(v) || [0x2E, 0x5F, 0x7E, 0x2B, 0x2F, 0x3D, 0x2D].contains(v) { return true }
            if (0x41...0x5A).contains(v) { hasUpper = true }
            if (0x61...0x7A).contains(v) { hasLower = true }
        }
        return hasUpper && hasLower
    }

    // MARK: - Unicode-Aware Linear Luhn Card Scanner

    private struct DigitGroup {
        var digits: [Int]
        var digitCount: Int
        var startUTF16, endUTF16: Int
        var attachedLeft, attachedRight: Bool
    }

    private static func decimalDigitValue(_ scalar: UnicodeScalar) -> Int? {
        guard scalar.properties.numericType == .decimal,
              let value = scalar.properties.numericValue,
              let digit = Int(exactly: value), (0...9).contains(digit) else { return nil }
        return digit
    }

    private static func isCardSeparator(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return v == 0x20 || v == 0x00A0 || v == 0x3000 || (0x2000...0x200A).contains(v) || v == 0x202F
            || v == 0x205F || v == 0x002D || v == 0xFF0D || (0x2010...0x2015).contains(v) || v == 0x2212
    }

    private static func isASCIILetter(_ scalar: UnicodeScalar) -> Bool { (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value) }

    private static func scanCardRanges(in text: String) -> [NSRange] {
        var chains: [[DigitGroup]] = []
        var chain: [DigitGroup] = []
        var active: DigitGroup?
        var sepCount = 0, utf16Pos = 0
        var prevScalar: UnicodeScalar?

        func flushChain() {
            if !chain.isEmpty { chains.append(chain); chain.removeAll(keepingCapacity: true) }
            sepCount = 0
        }

        for scalar in text.unicodeScalars {
            let width = scalar.utf16.count
            if let digit = decimalDigitValue(scalar) {
                if active != nil {
                    active!.digitCount += 1
                    if active!.digits.count <= 20 { active!.digits.append(digit) }
                    active!.endUTF16 = utf16Pos + width
                } else {
                    if sepCount > 3 { flushChain() }
                    active = DigitGroup(digits: [digit], digitCount: 1, startUTF16: utf16Pos, endUTF16: utf16Pos + width, attachedLeft: prevScalar.map(isASCIILetter) ?? false, attachedRight: false)
                    sepCount = 0
                }
            } else if active != nil {
                active!.attachedRight = isASCIILetter(scalar)
                chain.append(active!); active = nil
                if isCardSeparator(scalar) { sepCount = 1 } else { flushChain() }
            } else if !chain.isEmpty && isCardSeparator(scalar) {
                sepCount += 1; if sepCount > 3 { flushChain() }
            } else {
                flushChain()
            }
            prevScalar = scalar; utf16Pos += width
        }
        if let g = active { chain.append(g) }
        flushChain()

        var ranges: [NSRange] = []
        for c in chains where !isPureTimestampChain(c) {
            for i in 0..<c.count {
                if c[i].attachedLeft || c[i].digits.first == 0 { continue }
                var total = 0
                for j in i..<c.count {
                    total += c[j].digitCount
                    if total > 19 { break }
                    if total >= 13 && !c[j].attachedRight && !hasDatePrefix(c[i...j]) && isValidLuhn(c[i...j]) {
                        ranges.append(NSRange(location: c[i].startUTF16, length: c[j].endUTF16 - c[i].startUTF16))
                    }
                }
            }
        }
        return ranges
    }

    private static func groupInt(_ digits: [Int], from start: Int, count: Int) -> Int { digits[start..<(start + count)].reduce(0) { $0 * 10 + $1 } }
    private static func isValidDate(year: Int, month: Int, day: Int) -> Bool { (1900...2199).contains(year) && (1...12).contains(month) && (1...31).contains(day) }
    private static func isValidTime(hour: Int, minute: Int, second: Int) -> Bool { (0...23).contains(hour) && (0...59).contains(minute) && (0...59).contains(second) }

    private static func hasDatePrefix(_ slice: ArraySlice<DigitGroup>) -> Bool {
        let b = slice.startIndex
        if slice.count >= 3 && slice[b].digits.count == 4 && slice[b + 1].digits.count == 2 && slice[b + 2].digits.count == 2 {
            return isValidDate(year: groupInt(slice[b].digits, from: 0, count: 4), month: groupInt(slice[b + 1].digits, from: 0, count: 2), day: groupInt(slice[b + 2].digits, from: 0, count: 2))
        }
        if slice.count >= 2 && slice[b].digits.count == 8 && slice[b + 1].digits.count == 6 {
            let d = slice[b].digits, t = slice[b + 1].digits
            return isValidDate(year: groupInt(d, from: 0, count: 4), month: groupInt(d, from: 4, count: 2), day: groupInt(d, from: 6, count: 2))
                && isValidTime(hour: groupInt(t, from: 0, count: 2), minute: groupInt(t, from: 2, count: 2), second: groupInt(t, from: 4, count: 2))
        }
        return false
    }

    private static func isPureTimestampChain(_ chain: [DigitGroup]) -> Bool {
        if chain.count == 2 && chain[0].digits.count == 8 && chain[1].digits.count == 6 { return hasDatePrefix(chain[...]) }
        guard (chain.count == 6 || chain.count == 7), hasDatePrefix(chain[...]) else { return false }
        for idx in 3..<6 where chain[idx].digits.count != 2 { return false }
        if chain.count == 7 && !(1...3).contains(chain[6].digits.count) { return false }
        return isValidTime(hour: groupInt(chain[3].digits, from: 0, count: 2), minute: groupInt(chain[4].digits, from: 0, count: 2), second: groupInt(chain[5].digits, from: 0, count: 2))
    }

    private static func isValidLuhn(_ groups: ArraySlice<DigitGroup>) -> Bool {
        var sum = 0, shouldDouble = false
        for group in groups.reversed() {
            for digit in group.digits.reversed() {
                let d = shouldDouble ? (digit * 2 > 9 ? digit * 2 - 9 : digit * 2) : digit
                sum += d; shouldDouble.toggle()
            }
        }
        return sum % 10 == 0
    }
}
