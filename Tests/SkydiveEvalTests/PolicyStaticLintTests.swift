import Foundation
import XCTest

// MARK: - Swift Comment & String Lexical Partitioner

private struct ExtractedStringLiteral: Equatable {
    let line: Int
    let content: String
}

private struct PartitionedSwiftSource {
    /// Source text with all `//` and nested `/* ... */` comments stripped, and string-literal bodies replaced
    /// by empty `""` placeholders (preserving newlines so 1-based line numbers remain exact).
    let codeWithoutCommentsOrStrings: String
    /// Every non-comment Swift string literal (`"..."`, `"""..."""`, `#"..."#`) extracted with its 1-based start line.
    let stringLiterals: [ExtractedStringLiteral]
}

private enum SwiftLexicalPartitioner {
    static func partition(_ source: String) -> PartitionedSwiftSource {
        let chars = Array(source)
        var codeOut: [Character] = []
        codeOut.reserveCapacity(chars.count)
        var literals: [ExtractedStringLiteral] = []
        var line = 1

        _ = consumeCodeRegion(
            chars: chars,
            startIndex: 0,
            stopOnClosingParen: false,
            line: &line,
            codeOut: &codeOut,
            literals: &literals
        )

        return PartitionedSwiftSource(
            codeWithoutCommentsOrStrings: String(codeOut),
            stringLiterals: literals
        )
    }

    private static func consumeCodeRegion(
        chars: [Character],
        startIndex: Int,
        stopOnClosingParen: Bool,
        line: inout Int,
        codeOut: inout [Character],
        literals: inout [ExtractedStringLiteral]
    ) -> Int {
        var i = startIndex
        var parenDepth = 0

        while i < chars.count {
            let ch = chars[i]

            if ch == "\n" {
                line += 1
                codeOut.append("\n")
                i += 1
                continue
            }

            // Single-line comment: // ...
            if ch == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                i += 2
                while i < chars.count, chars[i] != "\n" {
                    i += 1
                }
                continue
            }

            // Nested Swift block comment: /* ... /* ... */ ... */
            if ch == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                i += 2
                var depth = 1
                codeOut.append(" ")
                while i < chars.count, depth > 0 {
                    if chars[i] == "\n" {
                        line += 1
                        codeOut.append("\n")
                        i += 1
                    } else if chars[i] == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                        depth += 1
                        i += 2
                    } else if chars[i] == "*", i + 1 < chars.count, chars[i + 1] == "/" {
                        depth -= 1
                        i += 2
                    } else {
                        i += 1
                    }
                }
                continue
            }

            // Extended raw string delimiter `#..."`, extended regex `#.../...#`, or standard `"` / `"""`
            if ch == "#" || ch == "\"" {
                var poundCount = 0
                var probe = i
                while probe < chars.count, chars[probe] == "#" {
                    poundCount += 1
                    probe += 1
                }
                if probe < chars.count, chars[probe] == "\"" {
                    i = consumeStringLiteral(
                        chars: chars,
                        quoteStartIndex: probe,
                        poundCount: poundCount,
                        line: &line,
                        codeOut: &codeOut,
                        literals: &literals
                    )
                    continue
                }
                if poundCount > 0, probe < chars.count, chars[probe] == "/" {
                    i = consumeExtendedRegexLiteral(
                        chars: chars,
                        slashStartIndex: probe,
                        poundCount: poundCount,
                        line: &line,
                        codeOut: &codeOut
                    )
                    continue
                }
            }

            if stopOnClosingParen {
                if ch == "(" {
                    parenDepth += 1
                } else if ch == ")" {
                    if parenDepth == 0 {
                        return i + 1
                    }
                    parenDepth -= 1
                }
            }

            codeOut.append(ch)
            i += 1
        }

        return i
    }

    private static func consumeStringLiteral(
        chars: [Character],
        quoteStartIndex: Int,
        poundCount: Int,
        line: inout Int,
        codeOut: inout [Character],
        literals: inout [ExtractedStringLiteral]
    ) -> Int {
        let startLine = line
        let isMultiline = (quoteStartIndex + 2 < chars.count)
            && chars[quoteStartIndex + 1] == "\""
            && chars[quoteStartIndex + 2] == "\""

        var i = quoteStartIndex + (isMultiline ? 3 : 1)
        var literalBuffer: [Character] = []

        // Emit an inert empty string token into the code stream so adjacency/syntax stays separated.
        codeOut.append("\"")
        codeOut.append("\"")

        while i < chars.count {
            let ch = chars[i]

            if ch == "\n" {
                line += 1
                codeOut.append("\n")
                literalBuffer.append("\n")
                i += 1
                continue
            }

            // Escape sequence `\` followed by `poundCount` `#`s
            if ch == "\\" {
                var escapeProbe = i + 1
                var matchedPounds = 0
                while matchedPounds < poundCount, escapeProbe < chars.count, chars[escapeProbe] == "#" {
                    matchedPounds += 1
                    escapeProbe += 1
                }
                if matchedPounds == poundCount, escapeProbe < chars.count {
                    if chars[escapeProbe] == "(" {
                        // String interpolation `\( ... )` contains active Swift expressions.
                        codeOut.append(" ")
                        i = consumeCodeRegion(
                            chars: chars,
                            startIndex: escapeProbe + 1,
                            stopOnClosingParen: true,
                            line: &line,
                            codeOut: &codeOut,
                            literals: &literals
                        )
                        codeOut.append(" ")
                        continue
                    } else {
                        if chars[escapeProbe] == "\n" {
                            line += 1
                            codeOut.append("\n")
                        }
                        literalBuffer.append(chars[escapeProbe])
                        i = escapeProbe + 1
                        continue
                    }
                }
            }

            // Closing delimiter check
            if isMultiline {
                if ch == "\"",
                   i + 2 < chars.count,
                   chars[i + 1] == "\"",
                   chars[i + 2] == "\"",
                   hasTrailingPounds(chars: chars, from: i + 3, count: poundCount) {
                    literals.append(ExtractedStringLiteral(line: startLine, content: String(literalBuffer)))
                    return i + 3 + poundCount
                }
            } else if ch == "\"",
                      hasTrailingPounds(chars: chars, from: i + 1, count: poundCount) {
                literals.append(ExtractedStringLiteral(line: startLine, content: String(literalBuffer)))
                return i + 1 + poundCount
            }

            literalBuffer.append(ch)
            i += 1
        }

        literals.append(ExtractedStringLiteral(line: startLine, content: String(literalBuffer)))
        return i
    }

    private static func consumeExtendedRegexLiteral(
        chars: [Character],
        slashStartIndex: Int,
        poundCount: Int,
        line: inout Int,
        codeOut: inout [Character]
    ) -> Int {
        var i = slashStartIndex + 1
        codeOut.append(" ")
        while i < chars.count {
            let ch = chars[i]
            if ch == "\n" {
                line += 1
                codeOut.append("\n")
                i += 1
                continue
            }
            if ch == "\\", i + 1 < chars.count {
                if chars[i + 1] == "\n" {
                    line += 1
                    codeOut.append("\n")
                }
                i += 2
                continue
            }
            if ch == "/", hasTrailingPounds(chars: chars, from: i + 1, count: poundCount) {
                return i + 1 + poundCount
            }
            i += 1
        }
        return i
    }

    private static func hasTrailingPounds(chars: [Character], from start: Int, count: Int) -> Bool {
        if count == 0 {
            return true
        }
        guard start + count <= chars.count else {
            return false
        }
        for offset in 0..<count where chars[start + offset] != "#" {
            return false
        }
        return true
    }
}

// MARK: - Policy Static Lint Engine

private struct PolicyViolation: Sendable, Equatable, CustomStringConvertible {
    let relativeFilePath: String
    let line: Int
    let ruleID: String
    let detail: String

    var description: String {
        "\(relativeFilePath):\(line) [\(ruleID)] \(detail)"
    }
}

private enum BannedTokenParts {
    static let nsAlert: String = ["NS", "Alert"].joined()
    static let nsBeginAlertSheet: String = ["NSBegin", "AlertSheet"].joined()
    static let nsBeginAnyAlertSheet: String = ["NSBegin", "(?:Informational|Critical)?", "AlertSheet"].joined()
    static let beginSheetModal: String = ["beginSheet", "Modal"].joined()
    static let alertModifier: String = ["al", "ert"].joined()
    static let confirmationDialog: String = ["confirmation", "Dialog"].joined()
    static let sheetModifier: String = ["sh", "eet"].joined()
    static let nsVisualEffectView: String = ["NSVisual", "EffectView"].joined()
    static let material: String = ["Mat", "erial"].joined()
    static let ultraThinMaterial: String = ["ultraThin", "Material"].joined()
    static let palt: String = ["pa", "lt"].joined()
    static let nsPasteboard: String = ["NSPaste", "board"].joined()
    static let pccLanguageModel: String = ["PrivateCloudCompute", "LanguageModel"].joined()
    static let pccEntitlement: String = ["com.apple.developer.", "private-cloud-compute"].joined()
    static let codex: String = ["co", "dex"].joined()
    static let codexRuntimeAuthRegex: String = ["codex-runtime-home", "/auth\\.json"].joined()
    static let claude: String = ["cla", "ude"].joined()
    static let hermes: String = ["her", "mes"].joined()
    static let opencodeShareDir: String = ["local/share/", "opencode"].joined()
    static let opencodeDB: String = ["opencode", ".db"].joined()
    static let opencodeDBRegex: String = ["opencode", "\\.db"].joined()
    static let nsScreen: String = ["NS", "Screen"].joined()
    static let mainProp: String = ["ma", "in"].joined()
    static let atState: String = ["@", "State"].joined()
    static let atEnvironment: String = ["@", "Environment"].joined()
    static let atBindable: String = ["@", "Bindable"].joined()
    static let atFocusState: String = ["@", "FocusState"].joined()
    static let atStateObject: String = ["@", "StateObject"].joined()
    static let atObservedObject: String = ["@", "ObservedObject"].joined()
    static let atEnvironmentObject: String = ["@", "EnvironmentObject"].joined()
    static let atPreviewable: String = ["@", "Previewable"].joined()
    static let poundPreview: String = ["#", "Preview"].joined()

    // M3 additions:
    static let skydiveAudioModule: String = ["Skydive", "Audio"].joined()
    static let lmStudioPort1234Regex: String = ["(?:127\\.0\\.0\\.1|localhost|\\[::1\\])", ":1234\\b"].joined()
    static let sfSpeechPrefix: String = ["SFSpeech", "(?:Recognizer|AudioBufferRecognitionRequest|URLRecognitionRequest)"].joined()
    static let sfSpeechRecognizer: String = ["SFSpeech", "Recognizer"].joined()
    static let sfSpeechAudioBufferReq: String = ["SFSpeech", "AudioBufferRecognitionRequest"].joined()
    static let sfSpeechURLReq: String = ["SFSpeech", "URLRecognitionRequest"].joined()
    static let waseiStatusToken: String = ["N", "G"].joined()
}

private enum PolicyStaticLinter {
    struct Rule: Sendable {
        let id: String
        let description: String
        let targetSubdirectoryPrefix: String?
        let codePattern: String?
        let stringPattern: String?
    }

    static let permittedSkydiveCoreImports: Set<String> = [
        "Darwin",
        "Foundation",
        "CoreGraphics",
        "Synchronization",
        "os"
    ]

    /// Frozen 3-file M1 allowlist for `skydiveeval-no-skydiveaudio-import` (`M3_PLAN.md` §2.1, §5.2, §8.3).
    static let legacyM1SkydiveAudioImportAllowlist: Set<String> = [
        "Sources/SkydiveEval/LiveTextClickGateRunner.swift",
        "Tests/SkydiveEvalTests/M1aLiveTextClickGateTests.swift",
        "Tests/SkydiveEvalTests/M1bSmokeGateTests.swift"
    ]

    private static let importDeclarationKinds: Set<String> = [
        "typealias", "struct", "class", "enum", "protocol", "let", "var", "func"
    ]

    private static func compile(_ pattern: String) -> NSRegularExpression {
        // Patterns are static constants verified by unit tests below.
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: [])
    }

    private static let importStatementRegex: NSRegularExpression = compile(
        "\\bimport\\s+(?:(typealias|struct|class|enum|protocol|let|var|func)\\s+)?([A-Za-z_][A-Za-z0-9_]*)"
    )

    static let rules: [Rule] = makeRules()

    private static func makeRules() -> [Rule] {
        var list: [Rule] = []
        list.reserveCapacity(22)

        list.append(Rule(
            id: "banned-modal-nsalert",
            description: "AppKit modal alert class is banned (§6.1 #4)",
            targetSubdirectoryPrefix: nil,
            codePattern: "\\b\(BannedTokenParts.nsAlert)\\b",
            stringPattern: "^\(BannedTokenParts.nsAlert)$"
        ))
        list.append(Rule(
            id: "banned-modal-nsbeginalertsheet",
            description: "AppKit alert sheet function is banned (§6.1 #4)",
            targetSubdirectoryPrefix: nil,
            codePattern: "\\b\(BannedTokenParts.nsBeginAnyAlertSheet)\\b",
            stringPattern: "^\(BannedTokenParts.nsBeginAlertSheet)$"
        ))
        list.append(Rule(
            id: "banned-modal-beginsheetmodal",
            description: "AppKit modal sheet presentation is banned (§6.1 #4)",
            targetSubdirectoryPrefix: nil,
            codePattern: "\\b\(BannedTokenParts.beginSheetModal)\\b",
            stringPattern: nil
        ))
        list.append(Rule(
            id: "banned-swiftui-alert",
            description: "SwiftUI modal alert modifier is banned (§6.1 #4)",
            targetSubdirectoryPrefix: nil,
            codePattern: "\\.\\s*\(BannedTokenParts.alertModifier)\\s*\\(",
            stringPattern: nil
        ))
        list.append(Rule(
            id: "banned-swiftui-confirmation-dialog",
            description: "SwiftUI modal confirmationDialog modifier is banned (§6.1 #4)",
            targetSubdirectoryPrefix: nil,
            codePattern: "\\.\\s*\(BannedTokenParts.confirmationDialog)\\s*\\(",
            stringPattern: nil
        ))
        list.append(Rule(
            id: "banned-swiftui-sheet",
            description: "SwiftUI modal sheet modifier is banned (§6.1 #4)",
            targetSubdirectoryPrefix: nil,
            codePattern: "\\.\\s*\(BannedTokenParts.sheetModifier)\\s*\\(",
            stringPattern: nil
        ))
        list.append(Rule(
            id: "banned-blur-nsvisualeffectview",
            description: "AppKit blur visual effect view is banned (§6.1 #1)",
            targetSubdirectoryPrefix: nil,
            codePattern: "\\b\(BannedTokenParts.nsVisualEffectView)\\b",
            stringPattern: "^\(BannedTokenParts.nsVisualEffectView)$"
        ))
        list.append(Rule(
            id: "banned-blur-swiftui-material",
            description: "SwiftUI Material blur is banned (§6.1 #1)",
            targetSubdirectoryPrefix: nil,
            codePattern: "(?:\\.\\s*(?:ultraThin|thin|regular|thick|ultraThick)\(BannedTokenParts.material)\\b|\\b\(BannedTokenParts.material)\\b)",
            stringPattern: nil
        ))
        list.append(Rule(
            id: "banned-typography-palt",
            description: "Proportional Japanese punctuation OpenType feature is banned (§6.1 #3)",
            targetSubdirectoryPrefix: nil,
            codePattern: "\\b\(BannedTokenParts.palt)\\b",
            stringPattern: "\\b\(BannedTokenParts.palt)\\b"
        ))
        list.append(Rule(
            id: "banned-motor-nspasteboard",
            description: "Pasteboard access inside SkydiveMotor is banned (§4.7.2)",
            targetSubdirectoryPrefix: "SkydiveMotor/",
            codePattern: "\\b\(BannedTokenParts.nsPasteboard)\\b",
            stringPattern: "^\(BannedTokenParts.nsPasteboard)$"
        ))
        list.append(Rule(
            id: "banned-pcc-language-model",
            description: "Private Cloud Compute language model is banned in v1 (§3.5.1)",
            targetSubdirectoryPrefix: nil,
            codePattern: "\\b\(BannedTokenParts.pccLanguageModel)\\b",
            stringPattern: "(?:\(BannedTokenParts.pccLanguageModel)|\(BannedTokenParts.pccEntitlement))"
        ))
        list.append(Rule(
            id: "banned-credential-codex",
            description: "Third-party Codex CLI credential path is banned (§1.3, §3.2)",
            targetSubdirectoryPrefix: nil,
            codePattern: nil,
            stringPattern: "(?:~\\s*/\\.\(BannedTokenParts.codex)|(?:^|/)\\.\(BannedTokenParts.codex)(?:/|$)|\(BannedTokenParts.codexRuntimeAuthRegex))"
        ))
        list.append(Rule(
            id: "banned-credential-claude",
            description: "Third-party Claude CLI credential path is banned (§1.3, §3.2)",
            targetSubdirectoryPrefix: nil,
            codePattern: nil,
            stringPattern: "(?:~\\s*/\\.\(BannedTokenParts.claude)|(?:^|/)\\.\(BannedTokenParts.claude)(?:[/._-]|$))"
        ))
        list.append(Rule(
            id: "banned-credential-hermes",
            description: "Third-party Hermes credential path is banned (§1.3, §3.2)",
            targetSubdirectoryPrefix: nil,
            codePattern: nil,
            stringPattern: "(?:~\\s*/\\.\(BannedTokenParts.hermes)|(?:^|/)\\.\(BannedTokenParts.hermes)(?:/|$))"
        ))
        list.append(Rule(
            id: "banned-credential-opencode-dir",
            description: "Third-party OpenCode local share path is banned (§1.3, §3.2)",
            targetSubdirectoryPrefix: nil,
            codePattern: nil,
            stringPattern: "\\.\(BannedTokenParts.opencodeShareDir)"
        ))
        list.append(Rule(
            id: "banned-credential-opencode-db",
            description: "OpenCode credential database path is banned (§1.3, §3.2)",
            targetSubdirectoryPrefix: nil,
            codePattern: nil,
            stringPattern: BannedTokenParts.opencodeDBRegex
        ))
        list.append(Rule(
            id: "banned-nsscreen-main",
            description: "Active-key-window NSScreen.main query is banned; use QuartzScreenGeometry / CGDisplayBounds(CGMainDisplayID()).height (M2_PLAN §4.3 #2)",
            targetSubdirectoryPrefix: nil,
            codePattern: "\\b\(BannedTokenParts.nsScreen)\\s*\\.\\s*\(BannedTokenParts.mainProp)\\b",
            stringPattern: nil
        ))
        list.append(Rule(
            id: "banned-clt-swiftui-macros",
            description: "CLT Swift 6.4.2 SwiftUI macro property wrappers and \(BannedTokenParts.poundPreview) are banned across Sources/ (M2_PLAN §5.2, §6 #2)",
            targetSubdirectoryPrefix: nil,
            codePattern: "(?:" + "@" + "(?:State|Environment|Bindable|FocusState|StateObject|ObservedObject|EnvironmentObject|Previewable)\\b|\(BannedTokenParts.poundPreview)\\b)",
            stringPattern: nil
        ))
        list.append(Rule(
            id: "skydiveeval-no-lmstudio-default",
            description: "Hardcoded loopback:1234 LM Studio default endpoint literal is banned in SkydiveEval (M1_DECISIONS #4, M3_PLAN §5.2)",
            targetSubdirectoryPrefix: "SkydiveEval/",
            codePattern: nil,
            stringPattern: BannedTokenParts.lmStudioPort1234Regex
        ))
        list.append(Rule(
            id: "banned-cloud-speech-recognizer",
            description: "Server-capable \(BannedTokenParts.sfSpeechRecognizer) APIs are banned; use 100% on-device SpeechAnalyzer + SpeechTranscriber (M3_PLAN §5.2)",
            targetSubdirectoryPrefix: nil,
            codePattern: "\\b\(BannedTokenParts.sfSpeechPrefix)\\b",
            stringPattern: nil
        ))
        list.append(Rule(
            id: "banned-wasei-eigo-status-token",
            description: "Standalone two-letter wasei-eigo status token is banned (M3_PLAN §5.2, §7 #5)",
            targetSubdirectoryPrefix: nil,
            codePattern: nil,
            stringPattern: "^\\s*\(BannedTokenParts.waseiStatusToken)\\s*$|(?:[:=\\s\\[])\(BannedTokenParts.waseiStatusToken)(?:[\\]\\s.,;:]|$)"
        ))

        return list
    }

    static func extractImportedModules(fromCodeLines codeLines: [String]) -> [(line: Int, moduleName: String)] {
        var found: [(line: Int, moduleName: String)] = []
        for (zeroIdx, codeLine) in codeLines.enumerated() where !codeLine.isEmpty {
            let nsRange = NSRange(codeLine.startIndex..<codeLine.endIndex, in: codeLine)
            let matches = importStatementRegex.matches(in: codeLine, options: [], range: nsRange)
            for match in matches where match.numberOfRanges >= 3 {
                let moduleNSRange = match.range(at: 2)
                if let swiftRange = Range(moduleNSRange, in: codeLine) {
                    let modName = String(codeLine[swiftRange])
                    if !importDeclarationKinds.contains(modName) {
                        found.append((zeroIdx + 1, modName))
                    }
                }
            }
        }
        return found
    }

    static func scanSwiftSource(
        _ source: String,
        relativePathUnderSources: String
    ) -> [PolicyViolation] {
        // Always exclude read-only Milestone 0 Sources/SkydiveProbe/**
        if relativePathUnderSources == "SkydiveProbe"
            || relativePathUnderSources.hasPrefix("SkydiveProbe/") {
            return []
        }

        let repoRelativePath = "Sources/\(relativePathUnderSources)"
        let partitioned = SwiftLexicalPartitioner.partition(source)
        let codeLines = partitioned.codeWithoutCommentsOrStrings
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        var violations: [PolicyViolation] = []

        // M3 Rule: skydivecore-pure-imports
        if relativePathUnderSources.hasPrefix("SkydiveCore/") {
            for imported in extractImportedModules(fromCodeLines: codeLines)
            where !permittedSkydiveCoreImports.contains(imported.moduleName) {
                violations.append(
                    PolicyViolation(
                        relativeFilePath: repoRelativePath,
                        line: imported.line,
                        ruleID: "skydivecore-pure-imports",
                        detail: "Disallowed import '\(imported.moduleName)' in SkydiveCore (permitted: Darwin, Foundation, CoreGraphics, Synchronization, os)"
                    )
                )
            }
        }

        // M3 Rule: skydiveeval-no-skydiveaudio-import (Sources/SkydiveEval/** slice)
        if relativePathUnderSources.hasPrefix("SkydiveEval/") {
            violations.append(
                contentsOf: scanEvalFileForSkydiveAudioImport(
                    codeLines: codeLines,
                    repoRelativePath: repoRelativePath
                )
            )
        }

        for rule in rules {
            if let requiredPrefix = rule.targetSubdirectoryPrefix,
               !relativePathUnderSources.hasPrefix(requiredPrefix) {
                continue
            }

            if let codePattern = rule.codePattern {
                let codeRegex = compile(codePattern)
                for (zeroIdx, codeLine) in codeLines.enumerated() where !codeLine.isEmpty {
                    let nsRange = NSRange(codeLine.startIndex..<codeLine.endIndex, in: codeLine)
                    if codeRegex.firstMatch(in: codeLine, options: [], range: nsRange) != nil {
                        violations.append(
                            PolicyViolation(
                                relativeFilePath: repoRelativePath,
                                line: zeroIdx + 1,
                                ruleID: rule.id,
                                detail: rule.description
                            )
                        )
                    }
                }
            }

            if let stringPattern = rule.stringPattern {
                let stringRegex = compile(stringPattern)
                for literal in partitioned.stringLiterals where !literal.content.isEmpty {
                    let nsRange = NSRange(literal.content.startIndex..<literal.content.endIndex, in: literal.content)
                    if stringRegex.firstMatch(in: literal.content, options: [], range: nsRange) != nil {
                        violations.append(
                            PolicyViolation(
                                relativeFilePath: repoRelativePath,
                                line: literal.line,
                                ruleID: rule.id,
                                detail: rule.description
                            )
                        )
                    }
                }
            }
        }

        return violations
    }

    static func scanRepoRelativeEvalSourceForSkydiveAudioImport(
        _ source: String,
        repoRelativePath: String
    ) -> [PolicyViolation] {
        guard repoRelativePath.hasPrefix("Sources/SkydiveEval/")
            || repoRelativePath.hasPrefix("Tests/SkydiveEvalTests/") else {
            return []
        }
        let partitioned = SwiftLexicalPartitioner.partition(source)
        let codeLines = partitioned.codeWithoutCommentsOrStrings
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        return scanEvalFileForSkydiveAudioImport(codeLines: codeLines, repoRelativePath: repoRelativePath)
    }

    private static func scanEvalFileForSkydiveAudioImport(
        codeLines: [String],
        repoRelativePath: String
    ) -> [PolicyViolation] {
        if legacyM1SkydiveAudioImportAllowlist.contains(repoRelativePath) {
            return []
        }
        var violations: [PolicyViolation] = []
        for imported in extractImportedModules(fromCodeLines: codeLines)
        where imported.moduleName == BannedTokenParts.skydiveAudioModule {
            violations.append(
                PolicyViolation(
                    relativeFilePath: repoRelativePath,
                    line: imported.line,
                    ruleID: "skydiveeval-no-skydiveaudio-import",
                    detail: "Importing \(BannedTokenParts.skydiveAudioModule) is banned outside the frozen 3-file M1 SpeechReadinessProbe allowlist"
                )
            )
        }
        return violations
    }
}

// MARK: - Test Suite

final class PolicyStaticLintTests: XCTestCase {
    private static let expectedNonProbeTargetDirectories: [String] = [
        "SkydiveCore",
        "SkydivePerception",
        "SkydiveAudio",
        "SkydiveMotor",
        "SkydiveProviders",
        "SkydiveOrchestrator",
        "SkydiveUI",
        "SkydiveEval",
        "SkydiveApp",
        "SkydiveHIDInjector",
        "SkydiveGridFixture",
        "SkydiveChartFixture",
        "SkydiveEditorFixture",
        "SkydiveCanvasFixture",
        "SkydiveNoteFixture"
    ]

    func testAll15NonProbeSourcesDirectoriesPassM3PolicyStaticLintAndFileCountFloors() throws {
        let repoRoot = try locateRepositoryRoot()
        let sourcesRoot = repoRoot.appendingPathComponent("Sources", isDirectory: true).standardizedFileURL

        var isDir: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: sourcesRoot.path, isDirectory: &isDir) && isDir.boolValue,
            "Sources directory must exist at repository root"
        )
        XCTAssertEqual(
            Self.expectedNonProbeTargetDirectories.count,
            15,
            "M3 static lint must cover all 15 non-SkydiveProbe target directories"
        )

        var filesScannedPerTarget: [String: Int] = [:]
        for targetDir in Self.expectedNonProbeTargetDirectories {
            let dirURL = sourcesRoot.appendingPathComponent(targetDir, isDirectory: true)
            var targetIsDir: ObjCBool = false
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: dirURL.path, isDirectory: &targetIsDir) && targetIsDir.boolValue,
                "Expected target directory Sources/\(targetDir) to exist"
            )
            filesScannedPerTarget[targetDir] = 0
        }

        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(
                at: sourcesRoot,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        )

        var scannedSwiftFiles = 0
        var skippedM0ProbeSwiftFiles = 0
        var allViolations: [PolicyViolation] = []

        let sourcesPrefix = sourcesRoot.path.hasSuffix("/") ? sourcesRoot.path : "\(sourcesRoot.path)/"

        for case let fileURL as URL in enumerator {
            let standardized = fileURL.standardizedFileURL
            guard standardized.pathExtension == "swift" else {
                continue
            }
            guard standardized.path.hasPrefix(sourcesPrefix) else {
                continue
            }

            let relativeUnderSources = String(standardized.path.dropFirst(sourcesPrefix.count))
            if relativeUnderSources == "SkydiveProbe" || relativeUnderSources.hasPrefix("SkydiveProbe/") {
                skippedM0ProbeSwiftFiles += 1
                continue
            }

            if let topTarget = relativeUnderSources.split(separator: "/").first.map(String.init) {
                filesScannedPerTarget[topTarget, default: 0] += 1
            }

            let contents = try String(contentsOf: standardized, encoding: .utf8)
            let fileViolations = PolicyStaticLinter.scanSwiftSource(
                contents,
                relativePathUnderSources: relativeUnderSources
            )
            allViolations.append(contentsOf: fileViolations)
            scannedSwiftFiles += 1
        }

        XCTAssertGreaterThanOrEqual(
            skippedM0ProbeSwiftFiles,
            1,
            "Read-only M0 Sources/SkydiveProbe/** must exist and be excluded from static lint"
        )
        for targetDir in Self.expectedNonProbeTargetDirectories {
            XCTAssertGreaterThanOrEqual(
                filesScannedPerTarget[targetDir] ?? 0,
                1,
                "Expected at least 1 Swift source file scanned in Sources/\(targetDir)"
            )
        }
        XCTAssertGreaterThanOrEqual(filesScannedPerTarget["SkydiveCore"] ?? 0, 14)
        XCTAssertGreaterThanOrEqual(filesScannedPerTarget["SkydiveEval"] ?? 0, 15)
        XCTAssertGreaterThanOrEqual(filesScannedPerTarget["SkydiveNoteFixture"] ?? 0, 1)
        XCTAssertEqual(
            scannedSwiftFiles,
            filesScannedPerTarget.values.reduce(0, +),
            "Every non-Probe Swift file under Sources/ must belong to one of the 15 known target directories"
        )
        XCTAssertGreaterThanOrEqual(
            scannedSwiftFiles,
            95,
            "Expected >= 95 non-Probe Swift files in WS-M3-5 isolated worktree (101 post-merge)"
        )
        XCTAssertTrue(
            allViolations.isEmpty,
            "M3 PolicyStaticLint violations (\(allViolations.count)):\n\(allViolations.map(\.description).joined(separator: "\n"))"
        )
    }

    // MARK: - M3 Rule 1: skydivecore-pure-imports (Positive & Negative Tests)

    func testSkydiveCorePureImportsAcceptsAllLandedCoreFilesIncludingMonotonicTimeDarwin() throws {
        let repoRoot = try locateRepositoryRoot()
        let coreDir = repoRoot.appendingPathComponent("Sources/SkydiveCore", isDirectory: true).standardizedFileURL
        let entries = try FileManager.default.contentsOfDirectory(at: coreDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        XCTAssertGreaterThanOrEqual(entries.count, 14)
        var sawMonotonicTimeDarwin = false

        for fileURL in entries {
            let source = try String(contentsOf: fileURL, encoding: .utf8)
            if fileURL.lastPathComponent == "MonotonicTime.swift", source.contains("import Darwin") {
                sawMonotonicTimeDarwin = true
            }
            let violations = PolicyStaticLinter.scanSwiftSource(
                source,
                relativePathUnderSources: "SkydiveCore/\(fileURL.lastPathComponent)"
            )
            XCTAssertEqual(violations, [], "Unexpected violation in \(fileURL.lastPathComponent)")
        }
        XCTAssertTrue(sawMonotonicTimeDarwin, "MonotonicTime.swift must retain permitted 'import Darwin'")

        let syntheticPureCore = """
        import CoreGraphics
        import Darwin
        import Foundation
        import Synchronization
        import os
        public struct PureCoreCheck: Sendable {}
        """
        XCTAssertEqual(
            PolicyStaticLinter.scanSwiftSource(
                syntheticPureCore,
                relativePathUnderSources: "SkydiveCore/PureCoreCheck.swift"
            ),
            []
        )
    }

    func testSkydiveCorePureImportsRejectsSpeechAVFAudioAppKitSwiftUIScreenCaptureKitVisionAndFoundationModels() {
        let disallowedModules = [
            "Speech",
            "AVFAudio",
            "AVFoundation",
            "AppKit",
            "SwiftUI",
            "ScreenCaptureKit",
            "Vision",
            "FoundationModels"
        ]

        for moduleName in disallowedModules {
            let snippet = """
            import Foundation
            import \(moduleName)
            public struct BadCoreDTO {}
            """
            let violations = PolicyStaticLinter.scanSwiftSource(
                snippet,
                relativePathUnderSources: "SkydiveCore/BadCoreDTO.swift"
            )
            XCTAssertTrue(
                violations.contains(where: { $0.ruleID == "skydivecore-pure-imports" }),
                "Expected skydivecore-pure-imports to reject 'import \(moduleName)', got \(violations)"
            )
        }
    }

    // MARK: - M3 Rule 2: skydiveeval-no-skydiveaudio-import (3-File Allowlist Positive & Negative Tests)

    func testSkydiveEvalNoSkydiveAudioImportAllowlistMatchesExactThreeLegacyM1FilesAndPassesRepoScan() throws {
        XCTAssertEqual(
            PolicyStaticLinter.legacyM1SkydiveAudioImportAllowlist,
            [
                "Sources/SkydiveEval/LiveTextClickGateRunner.swift",
                "Tests/SkydiveEvalTests/M1aLiveTextClickGateTests.swift",
                "Tests/SkydiveEvalTests/M1bSmokeGateTests.swift"
            ]
        )

        let repoRoot = try locateRepositoryRoot()
        for allowlistedRelPath in PolicyStaticLinter.legacyM1SkydiveAudioImportAllowlist {
            let fullURL = repoRoot.appendingPathComponent(allowlistedRelPath, isDirectory: false)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: fullURL.path),
                "Allowlisted legacy M1 file must exist: \(allowlistedRelPath)"
            )
            let contents = try String(contentsOf: fullURL, encoding: .utf8)
            XCTAssertTrue(
                contents.contains("import \(BannedTokenParts.skydiveAudioModule)"),
                "Allowlisted legacy M1 file \(allowlistedRelPath) is expected to import \(BannedTokenParts.skydiveAudioModule)"
            )
            XCTAssertEqual(
                PolicyStaticLinter.scanRepoRelativeEvalSourceForSkydiveAudioImport(
                    contents,
                    repoRelativePath: allowlistedRelPath
                ),
                []
            )
        }

        // Scan all files across both Sources/SkydiveEval/** and Tests/SkydiveEvalTests/**.
        var scannedEvalSourceFiles = 0
        var scannedEvalTestFiles = 0
        var violations: [PolicyViolation] = []

        for dirRel in ["Sources/SkydiveEval", "Tests/SkydiveEvalTests"] {
            let dirURL = repoRoot.appendingPathComponent(dirRel, isDirectory: true).standardizedFileURL
            let enumerator = try XCTUnwrap(
                FileManager.default.enumerator(
                    at: dirURL,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )
            )
            let repoPrefix = repoRoot.standardizedFileURL.path.hasSuffix("/")
                ? repoRoot.standardizedFileURL.path
                : "\(repoRoot.standardizedFileURL.path)/"

            for case let fileURL as URL in enumerator {
                let std = fileURL.standardizedFileURL
                guard std.pathExtension == "swift", std.path.hasPrefix(repoPrefix) else { continue }
                let repoRelPath = String(std.path.dropFirst(repoPrefix.count))
                let contents = try String(contentsOf: std, encoding: .utf8)
                violations.append(
                    contentsOf: PolicyStaticLinter.scanRepoRelativeEvalSourceForSkydiveAudioImport(
                        contents,
                        repoRelativePath: repoRelPath
                    )
                )
                if dirRel == "Sources/SkydiveEval" {
                    scannedEvalSourceFiles += 1
                } else {
                    scannedEvalTestFiles += 1
                }
            }
        }

        XCTAssertGreaterThanOrEqual(scannedEvalSourceFiles, 15)
        XCTAssertGreaterThanOrEqual(scannedEvalTestFiles, 10)
        XCTAssertTrue(
            violations.isEmpty,
            "Unexpected \(BannedTokenParts.skydiveAudioModule) imports in Eval sources/tests:\n\(violations.map(\.description).joined(separator: "\n"))"
        )
    }

    func testSkydiveEvalNoSkydiveAudioImportRejectsNonAllowlistedEvalSourceAndTestFiles() {
        let evalRunnerSnippet = """
        import Foundation
        import \(BannedTokenParts.skydiveAudioModule)
        public enum BadEvalRunner {}
        """
        let runnerViolations = PolicyStaticLinter.scanSwiftSource(
            evalRunnerSnippet,
            relativePathUnderSources: "SkydiveEval/T2Runner.swift"
        )
        XCTAssertTrue(
            runnerViolations.contains(where: { $0.ruleID == "skydiveeval-no-skydiveaudio-import" }),
            "Expected non-allowlisted Sources/SkydiveEval file to fail skydiveeval-no-skydiveaudio-import"
        )

        let evalTestSnippet = """
        import XCTest
        @testable import \(BannedTokenParts.skydiveAudioModule)
        final class BadM3Test: XCTestCase {}
        """
        let testViolations = PolicyStaticLinter.scanRepoRelativeEvalSourceForSkydiveAudioImport(
            evalTestSnippet,
            repoRelativePath: "Tests/SkydiveEvalTests/M3AudioAndMetricUnitTests.swift"
        )
        XCTAssertTrue(
            testViolations.contains(where: { $0.ruleID == "skydiveeval-no-skydiveaudio-import" }),
            "Expected non-allowlisted Tests/SkydiveEvalTests file to fail skydiveeval-no-skydiveaudio-import"
        )
    }

    // MARK: - M3 Rules 3, 4 & 5: LM Studio Default, Legacy Cloud Speech & Wasei-Eigo Status Token Tests

    func testM3LMStudioCloudSpeechAndWaseiStatusRulesEnforcePositiveAndNegativeCases() throws {
        let repoRoot = try locateRepositoryRoot()
        let liveGateURL = repoRoot.appendingPathComponent(
            "Sources/SkydiveEval/LiveTextClickGateRunner.swift",
            isDirectory: false
        )
        let liveGateSource = try String(contentsOf: liveGateURL, encoding: .utf8)
        XCTAssertEqual(
            PolicyStaticLinter.scanSwiftSource(
                liveGateSource,
                relativePathUnderSources: "SkydiveEval/LiveTextClickGateRunner.swift"
            ),
            [],
            "Landed LiveTextClickGateRunner port-1_234 guard must pass with 0 violations"
        )

        for badLiteral in [
            "\"http://127.0.0.1" + ":1234/v1\"",
            "\"localhost" + ":1234\"",
            "\"http://[::1]" + ":1234/v1/chat/completions\""
        ] {
            let fakeRunner = "let fallback = \(badLiteral)"
            let v = PolicyStaticLinter.scanSwiftSource(
                fakeRunner,
                relativePathUnderSources: "SkydiveEval/FakeRunner.swift"
            )
            XCTAssertTrue(
                v.contains(where: { $0.ruleID == "skydiveeval-no-lmstudio-default" }),
                "Expected skydiveeval-no-lmstudio-default on \(badLiteral), got \(v)"
            )
        }

        // Legacy cloud speech API positive (doc comment) & negative (active code) checks.
        let cleanSpeechDoc = """
        /// Uses on-device SpeechAnalyzer instead of \(BannedTokenParts.sfSpeechRecognizer).
        public struct OnDeviceOnly {}
        """
        XCTAssertEqual(
            PolicyStaticLinter.scanSwiftSource(
                cleanSpeechDoc,
                relativePathUnderSources: "SkydiveAudio/SpeechInputService.swift"
            ),
            []
        )

        for sfSymbol in [
            BannedTokenParts.sfSpeechRecognizer,
            BannedTokenParts.sfSpeechAudioBufferReq,
            BannedTokenParts.sfSpeechURLReq
        ] {
            let badSpeech = "let r = \(sfSymbol)()"
            let v = PolicyStaticLinter.scanSwiftSource(
                badSpeech,
                relativePathUnderSources: "SkydiveAudio/BadCloudSpeech.swift"
            )
            XCTAssertTrue(
                v.contains(where: { $0.ruleID == "banned-cloud-speech-recognizer" }),
                "Expected banned-cloud-speech-recognizer on \(sfSymbol), got \(v)"
            )
        }

        // Wasei-eigo status token positive ("PNG", "RUNNING", "LANGUAGE") & negative checks.
        let cleanWords = """
        let format = "PNG"
        let state = "RUNNING"
        let lang = "LANGUAGE"
        """
        XCTAssertEqual(
            PolicyStaticLinter.scanSwiftSource(
                cleanWords,
                relativePathUnderSources: "SkydiveEval/CleanWords.swift"
            ),
            [],
            "Ordinary English words containing substring letters must produce 0 false positives"
        )

        let badStatusSamples = [
            "let s = \"\(BannedTokenParts.waseiStatusToken)\"",
            "let s = \"Status: \(BannedTokenParts.waseiStatusToken)\"",
            "let s = \"[\(BannedTokenParts.waseiStatusToken)]\""
        ]
        for badStatus in badStatusSamples {
            let v = PolicyStaticLinter.scanSwiftSource(
                badStatus,
                relativePathUnderSources: "SkydiveEval/BadStatus.swift"
            )
            XCTAssertTrue(
                v.contains(where: { $0.ruleID == "banned-wasei-eigo-status-token" }),
                "Expected banned-wasei-eigo-status-token on \(badStatus), got \(v)"
            )
        }
    }

    // MARK: - Preserved M1/M2 Positive & Negative Self-Tests

    func testLinterIgnoresLegitimateCommentsProbeFilesAndNonMotorPasteboard() {
        var commentLines: [String] = []
        commentLines.reserveCapacity(12)
        commentLines.append("// Legitimate documentation comments must never trigger false positives:")
        commentLines.append(
            "/// Zero \(BannedTokenParts.nsAlert), \(BannedTokenParts.nsBeginAlertSheet), \(BannedTokenParts.beginSheetModal)."
        )
        commentLines.append(
            "/// Zero .\(BannedTokenParts.alertModifier)(, .\(BannedTokenParts.confirmationDialog)(, .\(BannedTokenParts.sheetModifier)(."
        )
        commentLines.append(
            "/* Outer comment /* Nested: \(BannedTokenParts.nsVisualEffectView), .\(BannedTokenParts.ultraThinMaterial), \(BannedTokenParts.palt) */"
        )
        commentLines.append(
            "   \(BannedTokenParts.nsPasteboard), \(BannedTokenParts.pccLanguageModel), \(BannedTokenParts.sfSpeechRecognizer),"
        )
        commentLines.append(
            "   ~/.\(BannedTokenParts.codex), ~/.\(BannedTokenParts.claude), ~/.\(BannedTokenParts.hermes), ~/.\(BannedTokenParts.opencodeShareDir), \(BannedTokenParts.opencodeDB) */"
        )
        commentLines.append("public struct CleanMotorHelper {")
        commentLines.append("    public let paletteName = \"Capri In You\"")
        commentLines.append("    public let asphaltHex = \"#0d131a\"")
        commentLines.append("}")
        let commentHeavySource = commentLines.joined(separator: "\n")

        XCTAssertEqual(
            PolicyStaticLinter.scanSwiftSource(
                commentHeavySource,
                relativePathUnderSources: "SkydiveMotor/CleanMotorHelper.swift"
            ),
            [],
            "Comments and unrelated words like 'palette'/'asphalt' must produce zero false positives"
        )

        // NSPasteboard is banned inside SkydiveMotor/**, but permitted in UI copy helpers outside SkydiveMotor.
        let uiCopyHelper = "let pb = \(BannedTokenParts.nsPasteboard).general"
        XCTAssertEqual(
            PolicyStaticLinter.scanSwiftSource(
                uiCopyHelper,
                relativePathUnderSources: "SkydiveUI/Settings/CopyHelper.swift"
            ),
            []
        )

        // Permitted SwiftUI / Observation / AppKit constructs must produce zero false positives.
        let permittedConstructs = """
        // Never use \(BannedTokenParts.nsScreen).\(BannedTokenParts.mainProp) or \(BannedTokenParts.atState) or \(BannedTokenParts.poundPreview)
        @Observable final class CleanStore {
            @ObservationIgnored var count = 0
        }
        struct CleanView {
            @Binding var text: String
            let screens = \(BannedTokenParts.nsScreen).screens.first
        }
        """
        XCTAssertEqual(
            PolicyStaticLinter.scanSwiftSource(
                permittedConstructs,
                relativePathUnderSources: "SkydiveUI/HUD/CleanView.swift"
            ),
            []
        )

        // Read-only M0 Sources/SkydiveProbe/** must always be skipped even if it contained banned tokens.
        let probeSample = "let alert = \(BannedTokenParts.nsAlert)()"
        XCTAssertEqual(
            PolicyStaticLinter.scanSwiftSource(
                probeSample,
                relativePathUnderSources: "SkydiveProbe/Main.swift"
            ),
            []
        )
    }

    func testLinterDetectsEveryBannedTokenCategoryInActiveCodeAndStrings() {
        struct DetectionCase {
            let relativePath: String
            let snippet: String
            let expectedRuleID: String
        }

        var cases: [DetectionCase] = []
        cases.reserveCapacity(28)
        cases.append(DetectionCase(
            relativePath: "SkydiveUI/HUD/View.swift",
            snippet: "let d = \(BannedTokenParts.nsAlert)()",
            expectedRuleID: "banned-modal-nsalert"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveUI/HUD/View.swift",
            snippet: "\(BannedTokenParts.nsBeginAlertSheet)()",
            expectedRuleID: "banned-modal-nsbeginalertsheet"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveUI/HUD/View.swift",
            snippet: "window.\(BannedTokenParts.beginSheetModal)(for: panel) { _ in }",
            expectedRuleID: "banned-modal-beginsheetmodal"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveUI/HUD/View.swift",
            snippet: "Text(\"x\").\(BannedTokenParts.alertModifier)(\"Title\", isPresented: $flag) {}",
            expectedRuleID: "banned-swiftui-alert"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveUI/HUD/View.swift",
            snippet: "Text(\"x\").\(BannedTokenParts.confirmationDialog)(\"Title\", isPresented: $flag) {}",
            expectedRuleID: "banned-swiftui-confirmation-dialog"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveUI/HUD/View.swift",
            snippet: "Text(\"x\").\(BannedTokenParts.sheetModifier)(isPresented: $flag) {}",
            expectedRuleID: "banned-swiftui-sheet"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveUI/HUD/Panel.swift",
            snippet: "let blur = \(BannedTokenParts.nsVisualEffectView)()",
            expectedRuleID: "banned-blur-nsvisualeffectview"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveUI/Theme/Theme.swift",
            snippet: "let bg = .\(BannedTokenParts.ultraThinMaterial)",
            expectedRuleID: "banned-blur-swiftui-material"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveUI/Theme/Theme.swift",
            snippet: "let surface: \(BannedTokenParts.material) = .regular",
            expectedRuleID: "banned-blur-swiftui-material"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveUI/Fonts/FontLoader.swift",
            snippet: "let featureTag = \"\(BannedTokenParts.palt)\"",
            expectedRuleID: "banned-typography-palt"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveMotor/ActionExecutor.swift",
            snippet: "let board = \(BannedTokenParts.nsPasteboard).general",
            expectedRuleID: "banned-motor-nspasteboard"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveProviders/AppleFMBackend.swift",
            snippet: "let model = \(BannedTokenParts.pccLanguageModel)()",
            expectedRuleID: "banned-pcc-language-model"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveProviders/KeychainSecretStore.swift",
            snippet: "let p = \"~/.\(BannedTokenParts.codex)/auth.json\"",
            expectedRuleID: "banned-credential-codex"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveProviders/KeychainSecretStore.swift",
            snippet: "let p = \"~/.\(BannedTokenParts.claude)\"",
            expectedRuleID: "banned-credential-claude"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveProviders/KeychainSecretStore.swift",
            snippet: "let p = \"~/.\(BannedTokenParts.hermes)/config.yaml\"",
            expectedRuleID: "banned-credential-hermes"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveProviders/KeychainSecretStore.swift",
            snippet: "let p = \"~/.\(BannedTokenParts.opencodeShareDir)\"",
            expectedRuleID: "banned-credential-opencode-dir"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveProviders/KeychainSecretStore.swift",
            snippet: "let db = \"\(BannedTokenParts.opencodeDB)\"",
            expectedRuleID: "banned-credential-opencode-db"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveUI/Overlay/OverlayWindow.swift",
            snippet: "let s = \(BannedTokenParts.nsScreen).\(BannedTokenParts.mainProp)",
            expectedRuleID: "banned-nsscreen-main"
        ))
        cases.append(DetectionCase(
            relativePath: "SkydiveUI/Overlay/OverlayWindow.swift",
            snippet: "let s = \(BannedTokenParts.nsScreen) . \(BannedTokenParts.mainProp)",
            expectedRuleID: "banned-nsscreen-main"
        ))
        for macroToken in [
            "\(BannedTokenParts.atState) private var flag = false",
            "\(BannedTokenParts.atEnvironment)(\\.colorScheme) var scheme",
            "\(BannedTokenParts.atBindable) var store: Store",
            "\(BannedTokenParts.atFocusState) var focused: Bool",
            "\(BannedTokenParts.atStateObject) var vm = VM()",
            "\(BannedTokenParts.atObservedObject) var vm: VM",
            "\(BannedTokenParts.atEnvironmentObject) var env: Env",
            "\(BannedTokenParts.atPreviewable) var sample = 1",
            "\(BannedTokenParts.poundPreview) { EmptyView() }"
        ] {
            cases.append(DetectionCase(
                relativePath: "SkydiveUI/HUD/View.swift",
                snippet: macroToken,
                expectedRuleID: "banned-clt-swiftui-macros"
            ))
        }

        for testCase in cases {
            let violations = PolicyStaticLinter.scanSwiftSource(
                testCase.snippet,
                relativePathUnderSources: testCase.relativePath
            )
            XCTAssertTrue(
                violations.contains(where: { $0.ruleID == testCase.expectedRuleID }),
                "Expected rule '\(testCase.expectedRuleID)' to fire on snippet: \(testCase.snippet); got \(violations)"
            )
        }
    }

    // MARK: - Repository Root Discovery

    private func locateRepositoryRoot() throws -> URL {
        let startingCandidates: [URL] = [
            URL(fileURLWithPath: #filePath).deletingLastPathComponent(),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        ]

        for start in startingCandidates {
            var cursor = start.standardizedFileURL
            for _ in 0..<8 {
                let packageManifest = cursor.appendingPathComponent("Package.swift", isDirectory: false)
                let coreDir = cursor.appendingPathComponent("Sources/SkydiveCore", isDirectory: true)
                if FileManager.default.fileExists(atPath: packageManifest.path),
                   FileManager.default.fileExists(atPath: coreDir.path) {
                    return cursor
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path {
                    break
                }
                cursor = parent
            }
        }

        throw NSError(
            domain: "PolicyStaticLintTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Could not locate Skydive repository root containing Package.swift"]
        )
    }
}
