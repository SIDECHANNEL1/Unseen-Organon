import Foundation

enum TerminalCommandDangerAnalyzer {
    private enum Closer { case none, paren, arith }
    private enum Quote { case single, double, ansiC }
    private enum PendingTarget: Equatable { case none, drop, heredoc(stripTabs: Bool); var isHeredoc: Bool { if case .heredoc = self { return true }; return false } }
    private struct ShellToken { let text: String; let quoted: Bool; let isAssign: Bool; let hasDyn: Bool; let hasUnquotedGlob: Bool; let hasUnquotedBrace: Bool }
    private struct UnreadHeredoc { let delimiter: String; let quoted: Bool; let stripTabs: Bool }
    private struct LexResult { var nextIndex: Int; var segments: [[ShellToken]]; var failClosed: Bool }

    private static let maxNestingDepth = 16
    private static let wrappers: Set<String> = ["sudo", "env", "command", "exec", "nohup", "time", "builtin", "!", "noglob", "nocorrect", "xargs", "repeat", "nice", "caffeinate", "arch"]
    private static let wrapperShortValueFlags: [String: Set<Character>] = ["sudo": Set("ugphrtCDRTU"), "env": Set("uCPa"), "exec": Set("a"), "xargs": Set("ILnPSEJRdas"), "nice": Set("n"), "caffeinate": Set("tw"), "arch": Set("de")]
    private static let wrapperShortBoolFlags: [String: Set<Character>] = ["sudo": Set("AbBEHKklnNPSvV"), "env": Set("i0v"), "command": Set("pvV"), "exec": Set("cl"), "time": Set("pl"), "xargs": Set("0oprtx"), "caffeinate": Set("dimsu"), "arch": Set("ch")]
    private static let wrapperLongValueFlags: [String: Set<String>] = ["sudo": ["--user", "--group", "--prompt", "--host", "--role", "--type", "--close-from", "--chdir", "--chroot", "--command-timeout", "--other-user"], "env": ["--unset", "--chdir", "--argv0"], "xargs": ["--max-args", "--max-procs", "--max-chars", "--delimiter", "--arg-file", "--process-slot-var"], "nice": ["--adjustment"]]
    private static let wrapperLongBoolFlags: [String: Set<String>] = ["sudo": ["--askpass", "--background", "--bell", "--preserve-env", "--set-home", "--remove-timestamp", "--reset-timestamp", "--list", "--non-interactive", "--no-update", "--preserve-groups", "--stdin", "--validate", "--version"], "env": ["--ignore-environment", "--null", "--debug", "--version", "--block-signal", "--default-signal", "--ignore-signal"], "xargs": ["--null", "--open-tty", "--interactive", "--no-run-if-empty", "--verbose", "--exit", "--show-limits", "--version", "--eof", "--max-lines"], "nice": ["--version"]]
    private static let compoundKeywords: Set<String> = ["{", "}", "if", "then", "else", "elif", "fi", "while", "until", "do", "done", "coproc", "esac"]
    private static let failClosedCommands: Set<String> = ["sh", "bash", "zsh", "dash", "ksh", "fish", "ash", "csh", "tcsh", "eval", "source", ".", "su"]
    private static let alwaysDestructiveCommands: Set<String> = ["shred", "srm", "wipefs", "mkfs"]

    static func containsDestructiveCommand(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars); if scalars.contains(where: { $0.value == 0 }) { return true }
        for (treatHashAsComment, allowHeredocParenClose) in [(true, true), (true, false), (false, true), (false, false)] {
            var budget = 8 * scalars.count + 256
            let parsed = lexScalars(scalars, range: 0..<scalars.count, initialCloser: .none, treatHashAsComment: treatHashAsComment, allowHeredocParenClose: allowHeredocParenClose, depth: 0, budget: &budget)
            if parsed.failClosed { return true }
            for tokens in parsed.segments {
                budget -= 1; if budget <= 0 { return true }
                if isDangerousSegment(tokens, budget: &budget) { return true }
            }
        }
        return false
    }

    private static func baseName(_ s: String) -> String {
        (s.utf8.split(separator: 0x2F).last.map { String(decoding: $0, as: UTF8.self) } ?? s).lowercased()
    }
    static func isCommandOrWrapperToken(_ raw: Substring) -> Bool {
        let c = baseName(String(raw))
        return wrappers.contains(c) || failClosedCommands.contains(c) || alwaysDestructiveCommands.contains(c) || c == "rm" || c == "find" || c == "gfind" || c == "dd" || c == "diskutil" || c.hasPrefix("mkfs.") || c.hasPrefix("newfs_")
    }

    private static func commandName(_ tok: ShellToken) -> String {
        let raw = tok.text
        let stripped = (!tok.quoted && raw.hasPrefix("{") && !raw.contains("}") && raw.count > 1) ? String(raw.dropFirst()) : raw
        return baseName(stripped)
    }

    private static func isDangerousCommandGlob(_ tok: ShellToken) -> Bool {
        if tok.hasUnquotedBrace { return true }
        guard tok.hasUnquotedGlob else { return false }
        return !(!tok.quoted && !tok.hasDyn && (tok.text == "[" || tok.text == "[["))
    }

    private static func isNiceAdj(_ f: String) -> Bool { let b = Array(f.utf8); guard b.count >= 2, b[0] == 45 else { return false }; let s = (b[1] == 45 || b[1] == 43) ? 2 : 1; return s < b.count && b[s...].allSatisfy { $0 >= 48 && $0 <= 57 } }
    private static func isDangerousSegment(_ tokens: [ShellToken], budget: inout Int) -> Bool {
        var idx = 0, xargsActive = false, xargsReplStr: String? = nil
        while idx < tokens.count {
            while idx < tokens.count {
                budget -= 1; if budget <= 0 { return true }
                let tok = tokens[idx]
                if (!tok.quoted && !tok.hasDyn && compoundKeywords.contains(tok.text)) || tok.isAssign { idx += 1; continue }
                break
            }
            guard idx < tokens.count else { return false }
            let tok = tokens[idx]
            if tok.hasDyn || isDangerousCommandGlob(tok) { return true }
            let norm = commandName(tok)
            guard wrappers.contains(norm) && ((norm != "!" && norm != "repeat") || !tok.quoted) else { break }
            if xargsActive { return true }
            if norm == "xargs" { xargsActive = true }
            idx += 1
            if norm == "repeat" { if idx < tokens.count { let cnt = tokens[idx]; if cnt.hasDyn || cnt.hasUnquotedBrace || cnt.hasUnquotedGlob { return true }; idx += 1 }; continue }
            let shortV = wrapperShortValueFlags[norm] ?? [], shortB = wrapperShortBoolFlags[norm] ?? []
            let longV = wrapperLongValueFlags[norm] ?? [], longB = wrapperLongBoolFlags[norm] ?? []
            var isCommandLookupOnly = false
            while idx < tokens.count {
                budget -= 1; if budget <= 0 { return true }
                let fTok = tokens[idx], f = fTok.text
                if fTok.hasDyn || fTok.hasUnquotedBrace || fTok.hasUnquotedGlob { return true }
                if f == "--" { idx += 1; break }
                if norm == "nice" && isNiceAdj(f) { idx += 1; continue }
                if norm == "arch" && f == "-arch" { if idx + 1 < tokens.count { let n = tokens[idx + 1]; if n.hasDyn || n.hasUnquotedBrace || n.hasUnquotedGlob { return true } }; idx += 2; continue }
                if norm == "arch" && ["-32", "-64", "-arm64", "-arm64e", "-x86_64", "-x86_64h", "-i386", "-ppc", "-ppc64"].contains(f) { idx += 1; continue }
                if norm == "env" && (f == "-" || fTok.isAssign) { idx += 1; continue }
                if norm == "sudo" && !f.hasPrefix("-") && f.contains("=") && !f.hasPrefix("=") { idx += 1; continue }
                if !f.hasPrefix("-") || f == "-" { break }
                if norm == "env" && (f == "--split-string" || f.hasPrefix("--split-string=")) { return true }
                if norm == "sudo" && (f == "--shell" || f.hasPrefix("--shell=") || f == "--login" || f.hasPrefix("--login=")) { return true }
                if norm == "xargs" && f == "--replace" { xargsReplStr = "{}"; idx += 1; continue }
                if norm == "xargs" && f.hasPrefix("--replace=") { xargsReplStr = String(f.dropFirst("--replace=".count)); idx += 1; continue }
                if f.hasPrefix("--") {
                    if let eq = f.firstIndex(of: "=") {
                        let optName = String(f[..<eq])
                        guard longV.contains(optName) || longB.contains(optName) else { return true }
                        idx += 1
                    } else if longV.contains(f) {
                        if idx + 1 < tokens.count {
                            let n = tokens[idx + 1]
                            if n.hasDyn || n.hasUnquotedBrace || n.hasUnquotedGlob { return true }
                        }
                        idx += 2
                    } else if longB.contains(f) {
                        idx += 1
                    } else {
                        return true
                    }
                } else {
                    var takesNext = false
                    let chars = Array(f.dropFirst())
                    for (pos, ch) in chars.enumerated() {
                        budget -= 1; if budget <= 0 { return true }
                        if norm == "env" && ch == "S" { return true }
                        if norm == "sudo" && (ch == "s" || ch == "i") { return true }
                        if norm == "command" && (ch == "v" || ch == "V") { isCommandLookupOnly = true; continue }
                        if norm == "xargs" && ch == "i" {
                            let rest = String(chars[(pos + 1)...])
                            xargsReplStr = rest.isEmpty ? "{}" : rest; break
                        }
                        if norm == "xargs" && (ch == "e" || ch == "l") { break }
                        if shortV.contains(ch) {
                            if pos == chars.count - 1 {
                                if idx + 1 < tokens.count {
                                    let n = tokens[idx + 1]
                                    if n.hasDyn || n.hasUnquotedBrace || n.hasUnquotedGlob { return true }
                                    if norm == "xargs" && (ch == "I" || ch == "J") { xargsReplStr = n.text }
                                }
                                takesNext = true
                            } else if norm == "xargs" && (ch == "I" || ch == "J") {
                                xargsReplStr = String(chars[(pos + 1)...])
                            }
                            break
                        }
                        guard shortB.contains(ch) else { return true }
                    }
                    idx += takesNext ? 2 : 1
                }
            }
            if norm == "command" && isCommandLookupOnly { return false }
            if norm == "env" || norm == "sudo" {
                while idx < tokens.count {
                    budget -= 1; if budget <= 0 { return true }
                    let aTok = tokens[idx]
                    if aTok.text.contains("=") && !aTok.text.hasPrefix("=") {
                        if aTok.hasDyn || aTok.hasUnquotedBrace || aTok.hasUnquotedGlob { return true }
                        idx += 1; continue
                    }
                    break
                }
            }
        }
        guard idx < tokens.count else { return false }
        let cmdTok = tokens[idx]
        if cmdTok.hasDyn || isDangerousCommandGlob(cmdTok) { return true }
        if let repl = xargsReplStr, !repl.isEmpty, cmdTok.text.contains(repl) { return true }
        let cmd = commandName(cmdTok)
        if failClosedCommands.contains(cmd) || alwaysDestructiveCommands.contains(cmd) || cmd.hasPrefix("mkfs.") || cmd.hasPrefix("newfs_") { return true }
        let rest = tokens[(idx + 1)...]
        if cmd == "diskutil" {
            if xargsActive { return true }
            for t in rest { budget -= 1; if budget <= 0 { return true }; if t.hasDyn || t.hasUnquotedBrace || t.hasUnquotedGlob || t.text.lowercased().hasPrefix("erase") { return true } }
        } else if cmd == "dd" {
            if xargsActive { return true }
            for t in rest { budget -= 1; if budget <= 0 { return true }; let l = t.text.lowercased(); if t.hasDyn || t.hasUnquotedBrace || t.hasUnquotedGlob || l.hasPrefix("if=") || l.hasPrefix("of=") { return true } }
        } else if cmd == "rm" {
            var rec = false, force = false, sawDoubleDash = false
            for t in rest {
                budget -= 1; if budget <= 0 { return true }
                let hasRepl = xargsReplStr.map { !$0.isEmpty && t.text.contains($0) } ?? false
                if t.text == "--" && !t.hasDyn && !t.hasUnquotedBrace && !t.hasUnquotedGlob && !hasRepl { sawDoubleDash = true; break }
                if t.hasDyn || t.hasUnquotedBrace || t.hasUnquotedGlob || (xargsActive && hasRepl) { return true }
                if t.text == "--recursive" { rec = true }
                else if t.text == "--force" { force = true }
                else if t.text.hasPrefix("-") && !t.text.hasPrefix("--") {
                    if t.text.contains("r") || t.text.contains("R") { rec = true }
                    if t.text.contains("f") { force = true }
                }
            }
            if (xargsActive && !sawDoubleDash) || (rec && force) { return true }
        } else if cmd == "find" || cmd == "gfind" {
            if xargsActive { return true }
            for t in rest { budget -= 1; if budget <= 0 { return true }; if t.hasDyn || t.hasUnquotedBrace || t.hasUnquotedGlob || ["-delete", "-exec", "-execdir", "-ok", "-okdir"].contains(t.text) { return true } }
        }
        return false
    }

    private static func isNL(_ s: UnicodeScalar) -> Bool { s == "\n" || s == "\r" }
    private static func isShellSpace(_ s: UnicodeScalar) -> Bool { s == " " || s == "\t" }
    private static func nlLen(_ scalars: [UnicodeScalar], at idx: Int, end: Int) -> Int {
        guard idx < end, isNL(scalars[idx]) else { return 0 }; return (scalars[idx] == "\r" && idx + 1 < end && scalars[idx + 1] == "\n") ? 2 : 1
    }
    private static func skipCont(_ scalars: [UnicodeScalar], from idx: Int, end: Int, budget: inout Int) -> Int {
        var j = idx
        while j < end, scalars[j] == "\\", nlLen(scalars, at: j + 1, end: end) > 0 {
            budget -= 1; if budget <= 0 { return end }
            j += 1 + nlLen(scalars, at: j + 1, end: end)
        }
        return j
    }
    private static func hexVal(_ s: UnicodeScalar) -> UInt32? { switch s.value { case 48...57: s.value - 48; case 65...70: s.value - 55; case 97...102: s.value - 87; default: nil } }
    private static func skipSimpleParamExpansion(_ scalars: [UnicodeScalar], from openBraceIdx: Int, end: Int, budget: inout Int) -> Int? {
        var k = openBraceIdx + 1
        guard k < end, budget > 0 else { return nil }
        if scalars[k] == "#" { k += 1; if k < end && scalars[k] == "}" { return k + 1 } }
        guard k < end else { return nil }
        let first = scalars[k], fv = first.value
        if (fv >= 65 && fv <= 90) || (fv >= 97 && fv <= 122) || first == "_" {
            k += 1
            while k < end {
                budget -= 1; if budget <= 0 { return nil }
                let c = scalars[k], cv = c.value
                if (cv >= 65 && cv <= 90) || (cv >= 97 && cv <= 122) || (cv >= 48 && cv <= 57) || c == "_" { k += 1 } else { break }
            }
        } else if fv >= 48 && fv <= 57 {
            k += 1
            while k < end && scalars[k].value >= 48 && scalars[k].value <= 57 { budget -= 1; if budget <= 0 { return nil }; k += 1 }
        } else if first == "@" || first == "*" || first == "#" || first == "?" || first == "-" || first == "$" || first == "!" { k += 1 }
        else { return nil }
        return (k < end && scalars[k] == "}") ? (k + 1) : nil
    }
    private static func isVarStartAfterDollar(_ c: UnicodeScalar) -> Bool {
        let v = c.value
        return c == "{" || (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || c == "_" || (v >= 48 && v <= 57)
            || c == "@" || c == "*" || c == "#" || c == "?" || c == "-" || c == "$" || c == "!"
    }
    private static func isIOFD(_ s: String) -> Bool {
        let sc = Array(s.unicodeScalars)
        if !sc.isEmpty && sc.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) { return true }
        return sc.count >= 3 && sc.first == "{" && sc.last == "}" && sc[1..<(sc.count - 1)].allSatisfy {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122) || $0 == "_"
        }
    }
    private static func ansiCChar(_ scalars: [UnicodeScalar], index i: inout Int, end: Int, budget: inout Int) -> UnicodeScalar? {
        guard i < end else { return nil }; let e = scalars[i]; i += 1
        switch e {
        case "a": return "\u{7}"; case "b": return "\u{8}"; case "e", "E": return "\u{1B}"; case "f": return "\u{C}"
        case "n": return "\n"; case "r": return "\r"; case "t": return "\t"; case "v": return "\u{B}"
        case "c": guard i < end else { return nil }; let ctrl = scalars[i]; i += 1; return (ctrl == "\\" || (ctrl.value & 0x1F) == 0) ? nil : UnicodeScalar(ctrl.value & 0x1F)
        case "x", "u", "U":
            let maxD = e == "x" ? 2 : (e == "u" ? 4 : 8); var val: UInt32 = 0, n = 0
            while n < maxD && i < end, let d = hexVal(scalars[i]) { budget -= 1; if budget <= 0 { return nil }; val = val &* 16 &+ d; i += 1; n += 1 }
            return n > 0 ? UnicodeScalar(e == "x" ? (val & 0xFF) : val) : nil
        default:
            guard e.value >= 48 && e.value <= 55 else { return e }; var val = e.value - 48, n = 1
            while n < 3 && i < end, scalars[i].value >= 48 && scalars[i].value <= 55 { budget -= 1; if budget <= 0 { return nil }; val = val * 8 + (scalars[i].value - 48); i += 1; n += 1 }
            return UnicodeScalar(val & 0xFF)
        }
    }
    private static func stripLeadingTabsFromHeredocBody(_ scalars: [UnicodeScalar], range: Range<Int>, quoted: Bool, budget: inout Int) -> ([UnicodeScalar], Bool) {
        var out: [UnicodeScalar] = []; out.reserveCapacity(range.count)
        var j = range.lowerBound, atLineStart = true, logicalLineHasNonTab = false, bsCount = 0; let end = range.upperBound
        while j < end {
            budget -= 1; if budget <= 0 { return ([], true) }
            let c = scalars[j]
            if atLineStart && c == "\t" { j += 1; continue }
            let nl = nlLen(scalars, at: j, end: end)
            if nl > 0 {
                for k in j..<(j + nl) { out.append(scalars[k]) }; j += nl
                if !quoted && (bsCount & 1) == 1 { if bsCount > 1 { logicalLineHasNonTab = true }; atLineStart = !logicalLineHasNonTab }
                else { atLineStart = true; logicalLineHasNonTab = false }
                bsCount = 0; continue
            }
            atLineStart = false
            if !quoted && c == "\\" { bsCount += 1; if bsCount >= 2 { logicalLineHasNonTab = true } }
            else { bsCount = 0; logicalLineHasNonTab = true }
            out.append(c); j += 1
        }
        return (out, false)
    }
    private static func readOneHeredocBody(_ scalars: [UnicodeScalar], from startIdx: Int, end: Int, doc: UnreadHeredoc, allowParenClose: Bool, budget: inout Int) -> (nextIndex: Int, bodyRange: Range<Int>, customScalars: [UnicodeScalar]?, hitParenClose: Bool, overflow: Bool) {
        let delimScalars = Array(doc.delimiter.unicodeScalars)
        var i = startIdx, bodyEnd = startIdx, hitParenClose = false
        while i < end {
            budget -= 1; if budget <= 0 { return (end, startIdx..<startIdx, nil, false, true) }
            let logicalStart = i
            var logical: [UnicodeScalar] = [], leadingTabs = 0, bsParity = false, closedAtParen: Int? = nil
            while i < end {
                budget -= 1; if budget <= 0 { return (end, startIdx..<startIdx, nil, false, true) }
                let c = scalars[i], nl = nlLen(scalars, at: i, end: end)
                if nl > 0 { i += nl; if !doc.quoted && bsParity { logical.removeLast(); bsParity = false; continue }; break }
                if allowParenClose && c == ")" && (logical.count - leadingTabs) == delimScalars.count && logical[leadingTabs...].elementsEqual(delimScalars) { closedAtParen = i; break }
                if !doc.quoted { if c == "\\" { bsParity.toggle() } else { bsParity = false } }
                if doc.stripTabs && c == "\t" && leadingTabs == logical.count { leadingTabs += 1 }
                logical.append(c); i += 1
            }
            if let rp = closedAtParen { bodyEnd = logicalStart; i = rp; hitParenClose = true; break }
            if (logical.count - leadingTabs) == delimScalars.count && logical[leadingTabs...].elementsEqual(delimScalars) { bodyEnd = logicalStart; break }
            bodyEnd = i
        }
        let bodyRange = startIdx..<bodyEnd
        if doc.stripTabs {
            let (stripped, overflow) = stripLeadingTabsFromHeredocBody(scalars, range: bodyRange, quoted: doc.quoted, budget: &budget)
            if overflow { return (i, 0..<0, nil, false, true) }
            return (i, 0..<stripped.count, stripped, hitParenClose, false)
        }
        return (i, bodyRange, nil, hitParenClose, false)
    }
    private static func scanUnquotedHeredocBody(_ bodyScalars: [UnicodeScalar], range bodyRange: Range<Int>, treatHashAsComment: Bool, allowHeredocParenClose: Bool, depth: Int, budget: inout Int, segments: inout [[ShellToken]]) -> Bool {
        var j = bodyRange.lowerBound; let bodyEnd = bodyRange.upperBound
        while j < bodyEnd {
            budget -= 1; if budget <= 0 { return true }
            let c = bodyScalars[j]
            if c == "\\" { if j + 1 < bodyEnd { let step = nlLen(bodyScalars, at: j + 1, end: bodyEnd); j += step > 0 ? (1 + step) : 2 } else { j += 1 }; continue }
            if c == "`" { return true }
            if c == "$" {
                let k1 = skipCont(bodyScalars, from: j + 1, end: bodyEnd, budget: &budget)
                if k1 < bodyEnd && bodyScalars[k1] == "(" {
                    let k2 = skipCont(bodyScalars, from: k1 + 1, end: bodyEnd, budget: &budget)
                    let isArith = k2 < bodyEnd && bodyScalars[k2] == "("
                    let subStart = isArith ? (k2 + 1) : (k1 + 1)
                    let sub = lexScalars(bodyScalars, range: subStart..<bodyEnd, initialCloser: isArith ? .arith : .paren, treatHashAsComment: treatHashAsComment, allowHeredocParenClose: allowHeredocParenClose, depth: depth + 1, budget: &budget)
                    if sub.failClosed { return true }
                    segments.append(contentsOf: sub.segments); j = max(subStart, sub.nextIndex); continue
                } else if k1 < bodyEnd && bodyScalars[k1] == "{" {
                    guard let after = skipSimpleParamExpansion(bodyScalars, from: k1, end: bodyEnd, budget: &budget) else { return true }
                    j = after; continue
                }
            }
            j += 1
        }
        return false
    }

    private static func lexScalars(_ scalars: [UnicodeScalar], range: Range<Int>, initialCloser: Closer, treatHashAsComment: Bool, allowHeredocParenClose: Bool, depth: Int, budget: inout Int) -> LexResult {
        if depth > maxNestingDepth || budget <= 0 { return LexResult(nextIndex: range.upperBound, segments: [], failClosed: true) }
        let stopWhenEmpty = initialCloser != .none
        struct Frame {
            var tokens: [ShellToken] = [], cur = "", hasToken = false, hasQuoted = false, curIsAssign = false, curValidVarPrefix = true, curPendingPlus = false
            var curHasDyn = false, curHasUnquotedGlob = false, curHasUnquotedBrace = false, curSawOpenBrace = false, curSawBraceSep = false, curPrevDot = false
            var pendingTarget: PendingTarget = .none, quote: Quote? = nil, parenDepth = 0
            var closer: Closer; var arithStart: Int? = nil
            var unreadHeredocs: [UnreadHeredoc] = [], casePhases: [UInt8] = [], atCmdPos = true, afterTime = false, pendingPrefixArg = false, justClosedCasePat = false
        }
        let end = range.upperBound
        var segments: [[ShellToken]] = [], stack: [Frame] = [Frame(closer: initialCloser, arithStart: initialCloser == .arith ? range.lowerBound : nil)]
        var i = range.lowerBound
        var totalFrameDepth = 0, totalParenDepth = 0, totalCaseDepth = 0, nestingOverflow = false
        func currentNesting() -> Int { depth + totalFrameDepth + totalParenDepth + totalCaseDepth }
        func canNestMore() -> Bool { currentNesting() < maxNestingDepth }
        func pushFrame(_ frame: Frame) { stack.append(frame); totalFrameDepth += 1 }
        func popFrame() {
            if let popped = stack.popLast() { totalFrameDepth -= 1; totalParenDepth -= popped.parenDepth; totalCaseDepth -= popped.casePhases.count; if popped.casePhases.contains(2) || popped.casePhases.contains(4) { nestingOverflow = true } }
        }
        func resetToken(_ f: inout Frame) {
            f.cur = ""; f.hasToken = false; f.hasQuoted = false; f.curIsAssign = false; f.curValidVarPrefix = true; f.curPendingPlus = false
            f.curHasDyn = false; f.curHasUnquotedGlob = false; f.curHasUnquotedBrace = false; f.curSawOpenBrace = false; f.curSawBraceSep = false; f.curPrevDot = false
        }
        func flushToken(_ f: inout Frame) {
            guard f.hasToken else { return }
            switch f.pendingTarget {
            case .none:
                if f.closer != .arith, let phase = f.casePhases.last, phase != 3 {
                    if phase == 0 {
                        f.casePhases[f.casePhases.count - 1] = 1
                        f.tokens.append(ShellToken(text: f.cur, quoted: f.hasQuoted, isAssign: f.curIsAssign, hasDyn: f.curHasDyn, hasUnquotedGlob: f.curHasUnquotedGlob, hasUnquotedBrace: f.curHasUnquotedBrace))
                        f.atCmdPos = false; resetToken(&f); return
                    }
                    if phase == 1 && !f.hasQuoted && !f.curHasDyn && f.cur == "in" {
                        f.casePhases[f.casePhases.count - 1] = 2; f.tokens = []; f.atCmdPos = true; f.afterTime = false; f.pendingPrefixArg = false; resetToken(&f); return
                    }
                    if phase == 2 || phase == 4 {
                        if phase == 2 && !f.hasQuoted && !f.curHasDyn && f.cur == "esac" { _ = f.casePhases.popLast(); totalCaseDepth -= 1; f.tokens = []; f.atCmdPos = true; f.afterTime = false; f.pendingPrefixArg = false }
                        else { f.casePhases[f.casePhases.count - 1] = 4 }
                        resetToken(&f); return
                    }
                }
                if f.closer != .arith && f.atCmdPos && !f.pendingPrefixArg && !f.hasQuoted && !f.curHasDyn {
                    if f.cur == "case" { guard canNestMore() else { nestingOverflow = true; return }; f.casePhases.append(0); totalCaseDepth += 1; f.afterTime = false }
                    else if f.cur == "esac" && f.casePhases.last == 3 { _ = f.casePhases.popLast(); totalCaseDepth -= 1; f.afterTime = false }
                }
                let tok = ShellToken(text: f.cur, quoted: f.hasQuoted, isAssign: f.curIsAssign, hasDyn: f.curHasDyn, hasUnquotedGlob: f.curHasUnquotedGlob, hasUnquotedBrace: f.curHasUnquotedBrace)
                if f.atCmdPos {
                    if f.pendingPrefixArg {
                        if tok.hasDyn || tok.hasUnquotedBrace || tok.hasUnquotedGlob { nestingOverflow = true; return }
                        f.pendingPrefixArg = false; f.afterTime = false
                    }
                    else if f.afterTime && !tok.quoted && !tok.hasDyn && (tok.text == "-p" || tok.text == "--") { if tok.text == "--" { f.afterTime = false } }
                    else if !tok.quoted && !tok.hasDyn && tok.text == "time" { f.afterTime = true }
                    else if !tok.quoted && !tok.hasDyn && tok.text == "repeat" { f.pendingPrefixArg = true; f.afterTime = false }
                    else if (!tok.quoted && !tok.hasDyn && (compoundKeywords.contains(tok.text) || tok.text == "!")) || tok.isAssign { f.afterTime = false }
                    else { f.afterTime = false; f.atCmdPos = false }
                }
                f.tokens.append(tok)
            case .drop: f.pendingTarget = .none
            case .heredoc(let stripTabs): if f.cur.unicodeScalars.contains(where: isNL) { nestingOverflow = true; return }; f.unreadHeredocs.append(UnreadHeredoc(delimiter: f.cur, quoted: f.hasQuoted, stripTabs: stripTabs)); f.pendingTarget = .none
            }
            resetToken(&f)
        }
        func flushSeg(_ f: inout Frame) {
            flushToken(&f); f.pendingTarget = .none; f.atCmdPos = true; f.afterTime = false; f.pendingPrefixArg = false; f.justClosedCasePat = false
            if !f.tokens.isEmpty { segments.append(f.tokens); f.tokens = [] }
        }
        func isCasePattern(_ f: Frame) -> Bool { f.closer != .arith && (f.casePhases.last == 4 || (f.casePhases.last == 2 && !(f.hasToken && !f.hasQuoted && !f.curHasDyn && f.cur == "esac"))) }

        while i < end {
            budget -= 1; if budget <= 0 || nestingOverflow { return LexResult(nextIndex: end, segments: [], failClosed: true) }
            let ch = scalars[i]; i += 1; if ch.value == 0 { return LexResult(nextIndex: i, segments: [], failClosed: true) }; let top = stack.count - 1
            if (stack[top].quote == nil || stack[top].quote == .double) && ch == "\\" {
                var bs = 1
                while i < end {
                    budget -= 1; if budget <= 0 { return LexResult(nextIndex: end, segments: [], failClosed: true) }
                    if scalars[i] == "\\" { bs += 1; i += 1 }
                    else if (bs & 1) == 1, let len = Optional(nlLen(scalars, at: i, end: end)), len > 0 { bs -= 1; i += len }
                    else { break }
                }
                if bs == 0 { continue }
                stack[top].justClosedCasePat = false
                if (bs & 1) == 0 { stack[top].cur.append(String(repeating: "\\", count: bs / 2)); stack[top].hasToken = true; stack[top].hasQuoted = true; stack[top].curValidVarPrefix = false; stack[top].curPendingPlus = false; continue }
                if bs > 1 { stack[top].cur.append(String(repeating: "\\", count: (bs - 1) / 2)) }
                if i < end {
                    let next = scalars[i]; i += 1
                    if stack[top].quote == .double && next != "$" && next != "`" && next != "\"" && next != "\\" { stack[top].cur.append("\\") }
                    stack[top].cur.unicodeScalars.append(next)
                } else { stack[top].cur.append("\\") }
                stack[top].hasToken = true; stack[top].hasQuoted = true; stack[top].curValidVarPrefix = false; stack[top].curPendingPlus = false; continue
            }
            if let q = stack[top].quote {
                switch q {
                case .single: if ch == "'" { stack[top].quote = nil } else { stack[top].cur.unicodeScalars.append(ch); stack[top].hasToken = true }
                case .ansiC: if ch == "'" { stack[top].quote = nil } else if ch == "\\" { guard let c = ansiCChar(scalars, index: &i, end: end, budget: &budget), c.value != 0 else { return LexResult(nextIndex: i, segments: [], failClosed: true) }; stack[top].cur.unicodeScalars.append(c); stack[top].hasToken = true } else { stack[top].cur.unicodeScalars.append(ch); stack[top].hasToken = true }
                case .double:
                    if ch == "\"" { stack[top].quote = nil }
                    else if ch == "`" { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                    else if ch == "$" {
                        let k1 = skipCont(scalars, from: i, end: end, budget: &budget)
                        if k1 < end && scalars[k1] == "(" {
                            guard canNestMore(), !stack[top].pendingTarget.isHeredoc else { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                            let k2 = skipCont(scalars, from: k1 + 1, end: end, budget: &budget)
                            let isArith = k2 < end && scalars[k2] == "("
                            stack[top].hasToken = true; stack[top].curHasDyn = true; stack[top].curValidVarPrefix = false; stack[top].curPendingPlus = false
                            i = isArith ? (k2 + 1) : (k1 + 1); pushFrame(Frame(closer: isArith ? .arith : .paren, arithStart: isArith ? i : nil))
                        } else if k1 < end && scalars[k1] == "{" {
                            guard let after = skipSimpleParamExpansion(scalars, from: k1, end: end, budget: &budget) else { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                            stack[top].cur.append("$"); stack[top].cur.unicodeScalars.append(contentsOf: scalars[k1..<after]); stack[top].hasToken = true; stack[top].curHasDyn = true; stack[top].curValidVarPrefix = false; stack[top].curPendingPlus = false; i = after
                        } else {
                            if k1 < end && isVarStartAfterDollar(scalars[k1]) { stack[top].curHasDyn = true; stack[top].curValidVarPrefix = false; stack[top].curPendingPlus = false }
                            stack[top].cur.unicodeScalars.append(ch); stack[top].hasToken = true
                        }
                    } else { stack[top].cur.unicodeScalars.append(ch); stack[top].hasToken = true }
                }
                continue
            }
            if !isShellSpace(ch) && ch != "|" { stack[top].justClosedCasePat = false }
            if ch == "'" || ch == "\"" { stack[top].quote = ch == "'" ? .single : .double; stack[top].hasToken = true; stack[top].hasQuoted = true; stack[top].curValidVarPrefix = false; stack[top].curPendingPlus = false; continue }
            if ch == "$" {
                let k1 = skipCont(scalars, from: i, end: end, budget: &budget)
                if k1 < end {
                    if scalars[k1] == "(" {
                        guard canNestMore(), !stack[top].pendingTarget.isHeredoc else { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                        let k2 = skipCont(scalars, from: k1 + 1, end: end, budget: &budget)
                        let isArith = k2 < end && scalars[k2] == "("
                        stack[top].hasToken = true; stack[top].curHasDyn = true; stack[top].curValidVarPrefix = false; stack[top].curPendingPlus = false
                        i = isArith ? (k2 + 1) : (k1 + 1); pushFrame(Frame(closer: isArith ? .arith : .paren, arithStart: isArith ? i : nil)); continue
                    } else if scalars[k1] == "{" {
                        guard let after = skipSimpleParamExpansion(scalars, from: k1, end: end, budget: &budget) else { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                        stack[top].cur.append("$"); stack[top].cur.unicodeScalars.append(contentsOf: scalars[k1..<after]); stack[top].hasToken = true; stack[top].curHasDyn = true; stack[top].curValidVarPrefix = false; stack[top].curPendingPlus = false; i = after; continue
                    } else if scalars[k1] == "'" || scalars[k1] == "\"" {
                        guard !stack[top].pendingTarget.isHeredoc else { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                        i = k1 + 1; stack[top].quote = scalars[k1] == "'" ? .ansiC : .double; stack[top].hasToken = true; stack[top].hasQuoted = true; stack[top].curValidVarPrefix = false; stack[top].curPendingPlus = false; continue
                    } else if isVarStartAfterDollar(scalars[k1]) {
                        stack[top].curHasDyn = true; stack[top].curValidVarPrefix = false; stack[top].curPendingPlus = false
                    }
                }
                stack[top].cur.unicodeScalars.append(ch); stack[top].hasToken = true; continue
            }
            if ch == "`" { return LexResult(nextIndex: i, segments: [], failClosed: true) }
            if treatHashAsComment && stack[top].closer != .arith && ch == "#" && !stack[top].hasToken { while i < end && !isNL(scalars[i]) { budget -= 1; if budget <= 0 { return LexResult(nextIndex: end, segments: [], failClosed: true) }; i += 1 }; continue }
            if ch == "(" {
                if isCasePattern(stack[top]) {
                    if stack[top].casePhases.last == 2 && !stack[top].hasToken { stack[top].casePhases[stack[top].casePhases.count - 1] = 4; continue }
                    return LexResult(nextIndex: i, segments: [], failClosed: true)
                }
                if stack[top].closer != .arith {
                    flushSeg(&stack[top]); if nestingOverflow { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                    if stack[top].casePhases.last == 2 && !stack[top].hasToken { stack[top].casePhases[stack[top].casePhases.count - 1] = 4; continue }
                    let k1 = skipCont(scalars, from: i, end: end, budget: &budget)
                    if k1 < end && scalars[k1] == "(" {
                        guard canNestMore() else { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                        i = k1 + 1; pushFrame(Frame(closer: .arith, arithStart: i)); continue
                    }
                    guard canNestMore() else { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                    stack[top].parenDepth += 1; totalParenDepth += 1
                } else {
                    guard canNestMore() else { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                    stack[top].parenDepth += 1; totalParenDepth += 1
                }
                continue
            }
            if ch == ")" {
                if isCasePattern(stack[top]) { resetToken(&stack[top]); stack[top].tokens = []; stack[top].atCmdPos = true; stack[top].afterTime = false; stack[top].pendingPrefixArg = false; stack[top].pendingTarget = .none; stack[top].casePhases[stack[top].casePhases.count - 1] = 3; stack[top].justClosedCasePat = true; continue }
                flushSeg(&stack[top])
                if nestingOverflow { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                if stack[top].parenDepth > 0 { stack[top].parenDepth -= 1; totalParenDepth -= 1 }
                else if stack[top].closer == .arith {
                    let k = skipCont(scalars, from: i, end: end, budget: &budget)
                    if k < end && scalars[k] == ")" { i = k + 1; popFrame(); if nestingOverflow { return LexResult(nextIndex: i, segments: [], failClosed: true) }; if stopWhenEmpty && stack.isEmpty { return LexResult(nextIndex: i, segments: segments, failClosed: false) } }
                    else {
                        if let start = stack[top].arithStart, start < i - 1 {
                            let sub = lexScalars(scalars, range: start..<(i - 1), initialCloser: .none, treatHashAsComment: treatHashAsComment, allowHeredocParenClose: allowHeredocParenClose, depth: currentNesting() + 1, budget: &budget)
                            if sub.failClosed { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                            segments.append(contentsOf: sub.segments)
                        }
                        stack[top].closer = .paren; stack[top].arithStart = nil
                    }
                } else if stack[top].closer == .paren { popFrame(); if nestingOverflow { return LexResult(nextIndex: i, segments: [], failClosed: true) }; if stopWhenEmpty && stack.isEmpty { return LexResult(nextIndex: i, segments: segments, failClosed: false) } }
                continue
            }
            if ch == "&" {
                let k = skipCont(scalars, from: i, end: end, budget: &budget)
                if k < end && scalars[k] == ">" {
                    if stack[top].closer == .arith { flushToken(&stack[top]); continue }
                    flushToken(&stack[top]); i = k + 1
                    let k2 = skipCont(scalars, from: i, end: end, budget: &budget); if k2 < end && scalars[k2] == ">" { i = k2 + 1 }
                    let k3 = skipCont(scalars, from: i, end: end, budget: &budget); if k3 < end { if scalars[k3] == "!" { return LexResult(nextIndex: i, segments: [], failClosed: true) }; if scalars[k3] == "|" { i = k3 + 1 } }
                    stack[top].pendingTarget = .drop; continue
                }
                if k < end && scalars[k] == "&" { i = k + 1 }
                flushSeg(&stack[top]); continue
            }
            if ch == "<" || ch == ">" {
                if stack[top].closer == .arith { flushToken(&stack[top]); continue }
                var k = skipCont(scalars, from: i, end: end, budget: &budget)
                if k < end && scalars[k] == "(" { guard canNestMore(), !stack[top].pendingTarget.isHeredoc else { return LexResult(nextIndex: i, segments: [], failClosed: true) }; i = k + 1; stack[top].hasToken = true; stack[top].curHasDyn = true; stack[top].curValidVarPrefix = false; stack[top].curPendingPlus = false; pushFrame(Frame(closer: .paren)); continue }
                if stack[top].hasToken {
                    if stack[top].pendingTarget == .none && !stack[top].hasQuoted && !stack[top].curHasDyn && isIOFD(stack[top].cur) { resetToken(&stack[top]) }
                    else { flushToken(&stack[top]) }
                }
                if ch == "<", k < end, scalars[k] == "<" {
                    i = k + 1; let k2 = skipCont(scalars, from: i, end: end, budget: &budget)
                    if k2 < end && scalars[k2] == "<" { i = k2 + 1; stack[top].pendingTarget = .drop }
                    else if k2 < end && scalars[k2] == "-" { i = k2 + 1; stack[top].pendingTarget = .heredoc(stripTabs: true) }
                    else { stack[top].pendingTarget = .heredoc(stripTabs: false) }
                } else {
                    if ch == ">" {
                        if k < end && scalars[k] == ">" { i = k + 1; k = skipCont(scalars, from: i, end: end, budget: &budget) }
                        if k < end && scalars[k] == "&" { i = k + 1; k = skipCont(scalars, from: i, end: end, budget: &budget) }
                        if k < end && scalars[k] == "!" { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                        if k < end && scalars[k] == "|" { i = k + 1 }
                    } else if k < end && (scalars[k] == "&" || scalars[k] == ">") { i = k + 1 }
                    stack[top].pendingTarget = .drop
                }
                continue
            }
            if isNL(ch) {
                if ch == "\r" && i < end && scalars[i] == "\n" { i += 1 }
                flushSeg(&stack[top])
                if nestingOverflow { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                let docs = stack[top].unreadHeredocs; stack[top].unreadHeredocs.removeAll()
                let allowParenClose = allowHeredocParenClose && (stack[top].closer == .paren && stack[top].parenDepth == 0)
                for doc in docs {
                    let read = readOneHeredocBody(scalars, from: i, end: end, doc: doc, allowParenClose: allowParenClose, budget: &budget)
                    i = read.nextIndex; if read.overflow { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                    if !doc.quoted && scanUnquotedHeredocBody(read.customScalars ?? scalars, range: read.bodyRange, treatHashAsComment: treatHashAsComment, allowHeredocParenClose: allowHeredocParenClose, depth: currentNesting(), budget: &budget, segments: &segments) { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                    if read.hitParenClose { break }
                }
                continue
            }
            if ch == ";" {
                flushSeg(&stack[top])
                if nestingOverflow { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                if stack[top].casePhases.last == 3 {
                    let k = skipCont(scalars, from: i, end: end, budget: &budget)
                    if k < end && (scalars[k] == ";" || scalars[k] == "&" || scalars[k] == "|") {
                        i = k + 1
                        if scalars[k] == ";" { let k2 = skipCont(scalars, from: i, end: end, budget: &budget); if k2 < end && scalars[k2] == "&" { i = k2 + 1 } }
                        stack[top].casePhases[stack[top].casePhases.count - 1] = 2
                    }
                }
                continue
            }
            if ch == "|" {
                if isCasePattern(stack[top]) { resetToken(&stack[top]); stack[top].casePhases[stack[top].casePhases.count - 1] = 4; continue }
                if stack[top].justClosedCasePat { return LexResult(nextIndex: i, segments: [], failClosed: true) }
                let k = skipCont(scalars, from: i, end: end, budget: &budget)
                if k < end && (scalars[k] == "|" || scalars[k] == "&") { i = k + 1 }
                flushSeg(&stack[top]); continue
            }
            if isShellSpace(ch) { flushToken(&stack[top]); stack[top].curValidVarPrefix = true; stack[top].curPendingPlus = false; continue }
            if ch.properties.isWhitespace { return LexResult(nextIndex: i, segments: [], failClosed: true) }
            if ch == "=" && !stack[top].hasToken { stack[top].curHasDyn = true; stack[top].curValidVarPrefix = false }
            if ch == "=" && !stack[top].hasQuoted && !stack[top].curIsAssign && !stack[top].cur.isEmpty && stack[top].curValidVarPrefix { stack[top].curIsAssign = true; stack[top].curPendingPlus = false }
            else if ch == "+" && !stack[top].hasQuoted && !stack[top].curIsAssign && !stack[top].cur.isEmpty && stack[top].curValidVarPrefix && !stack[top].curPendingPlus { stack[top].curPendingPlus = true }
            else if !stack[top].curIsAssign && stack[top].curValidVarPrefix {
                if stack[top].curPendingPlus { stack[top].curValidVarPrefix = false; stack[top].curPendingPlus = false }
                else if !((ch.value >= 65 && ch.value <= 90) || (ch.value >= 97 && ch.value <= 122) || ch == "_" || (!stack[top].cur.isEmpty && ch.value >= 48 && ch.value <= 57)) { stack[top].curValidVarPrefix = false }
            }
            if ch == "*" || ch == "?" || ch == "[" { stack[top].curHasUnquotedGlob = true }
            else if ch == "{" { stack[top].curSawOpenBrace = true }
            else if stack[top].curSawOpenBrace && (ch == "," || (ch == "." && stack[top].curPrevDot)) { stack[top].curSawBraceSep = true }
            else if ch == "}" && stack[top].curSawOpenBrace && stack[top].curSawBraceSep { stack[top].curHasUnquotedBrace = true }
            stack[top].curPrevDot = (ch == ".")
            stack[top].cur.unicodeScalars.append(ch); stack[top].hasToken = true
        }
        while !stack.isEmpty { flushSeg(&stack[stack.count - 1]); popFrame(); if nestingOverflow { return LexResult(nextIndex: i, segments: [], failClosed: true) } }
        return LexResult(nextIndex: i, segments: segments, failClosed: false)
    }
}
