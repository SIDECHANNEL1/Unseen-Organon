import Foundation

internal struct ShellLineState {
    enum FrameKind: Equatable { case single, ansiC, double, cmdSub(Int), backtick }
    enum PreExistingCloseKind: Equatable { case quote, cmdSub }
    enum ProbeEvent: Equatable { case none, openedQuote, insideOtherQuote, unmatchedCloseParen }
    struct CaseEntry { var phase: UInt8; let parenDepth: Int }
    struct CmdScope {
        var casePhases: [CaseEntry] = []
        var atCmdPos = true, afterTime = false, pendingPrefixArg = false, pendingSemi = false, pendingDoubleSemi = false
        var hasWord = false, wordQuoted = false, wordTooLong = false, isAssign = false, validVarPrefix = true, pendingPlus = false
        var wordScalars: [UnicodeScalar] = []
        mutating func resetWord() { hasWord = false; wordQuoted = false; wordTooLong = false; isAssign = false; validVarPrefix = true; pendingPlus = false; wordScalars.removeAll(keepingCapacity: true) }
        mutating func resetCmdPos() { atCmdPos = true; afterTime = false; pendingPrefixArg = false }
        mutating func markQuotedWord() { hasWord = true; wordQuoted = true; validVarPrefix = false; pendingPlus = false }
        mutating func appendScalar(_ ch: UnicodeScalar) {
            if ch == "=" && !wordQuoted && !isAssign && hasWord && validVarPrefix { isAssign = true; pendingPlus = false }
            else if ch == "+" && !wordQuoted && !isAssign && hasWord && validVarPrefix && !pendingPlus { pendingPlus = true }
            else if !isAssign && validVarPrefix {
                if pendingPlus { validVarPrefix = false; pendingPlus = false }
                else if !((ch.value >= 65 && ch.value <= 90) || (ch.value >= 97 && ch.value <= 122) || ch == "_" || (hasWord && ch.value >= 48 && ch.value <= 57)) { validVarPrefix = false }
            }
            if !wordTooLong { if wordScalars.count < 8 { wordScalars.append(ch) } else { wordTooLong = true } }
            hasWord = true
        }
        func isCasePattern(parenDepth: Int) -> Bool {
            guard let last = casePhases.last, last.parenDepth == parenDepth else { return false }
            if last.phase == 4 { return true }
            return last.phase == 2 && !(hasWord && !wordQuoted && !wordTooLong && wordScalars == ["e", "s", "a", "c"])
        }
        mutating func flushWord(parenDepth: Int, canTrack: Bool, currentNesting: Int, maxDepth: Int) -> (caseDelta: Int, overflow: Bool) {
            guard hasWord else { return (0, false) }
            let word = wordTooLong ? "" : String(String.UnicodeScalarView(wordScalars))
            if let last = casePhases.last, last.parenDepth == parenDepth, last.phase != 3 {
                if last.phase == 0 { casePhases[casePhases.count - 1].phase = 1; atCmdPos = false; resetWord(); return (0, false) }
                if last.phase == 1 && !wordQuoted && !wordTooLong && word == "in" { casePhases[casePhases.count - 1].phase = 2; resetCmdPos(); resetWord(); return (0, false) }
                if last.phase == 2 || last.phase == 4 {
                    if last.phase == 2 && !wordQuoted && !wordTooLong && word == "esac" { _ = casePhases.popLast(); resetCmdPos(); resetWord(); return (-1, false) }
                    casePhases[casePhases.count - 1].phase = 4; resetWord(); return (0, false)
                }
            }
            var delta = 0
            if atCmdPos && !pendingPrefixArg && !wordQuoted && !wordTooLong {
                if word == "case" && canTrack {
                    guard currentNesting < maxDepth else { resetWord(); return (0, true) }
                    casePhases.append(CaseEntry(phase: 0, parenDepth: parenDepth)); delta = 1; afterTime = false
                } else if word == "esac" && casePhases.last?.parenDepth == parenDepth && casePhases.last?.phase == 3 {
                    _ = casePhases.popLast(); delta = -1; afterTime = false
                }
            }
            if atCmdPos {
                if pendingPrefixArg { pendingPrefixArg = false; afterTime = false }
                else if afterTime && !wordQuoted && !wordTooLong && (word == "-p" || word == "--") { if word == "--" { afterTime = false } }
                else if !wordQuoted && !wordTooLong && word == "time" { afterTime = true }
                else if !wordQuoted && !wordTooLong && word == "repeat" { pendingPrefixArg = true; afterTime = false }
                else if (!wordQuoted && !wordTooLong && (ShellLineState.compoundKeywords.contains(word) || word == "!")) || isAssign { afterTime = false }
                else { afterTime = false; atCmdPos = false }
            }
            resetWord(); return (delta, false)
        }
        mutating func popCases(minDepth: Int) -> (caseDelta: Int, overflow: Bool) {
            var delta = 0, bad = false
            while let last = casePhases.last, last.parenDepth >= minDepth {
                if last.phase == 2 || last.phase == 4 { bad = true }
                _ = casePhases.popLast(); delta -= 1
            }
            return (delta, bad)
        }
        mutating func setTopCasePhase(_ phase: UInt8, parenDepth: Int) {
            if let last = casePhases.last, last.parenDepth == parenDepth { casePhases[casePhases.count - 1].phase = phase }
        }
    }
    struct OpenFrame { var kind: FrameKind; let startLine: Int; var pendingDocs: [PendingDoc] = []; var scope = CmdScope() }
    struct PendingDoc { let delimScalars: [UnicodeScalar]; let stripTabs: Bool; let quoted: Bool; let allowParenClose: Bool; let startLine: Int }
    enum HeredocPhase { case none, oneLT, twoLT, delim(stripTabs: Bool, q: UnicodeScalar?, hasDelim: Bool, quoted: Bool) }
    private static let maxDepth = 16
    private static let compoundKeywords: Set<String> = ["{", "}", "if", "then", "else", "elif", "fi", "while", "until", "do", "done", "coproc", "esac"]
    let allowHeredocParenClose: Bool
    let treatHashAsComment: Bool
    var usedHeredocParenClose = false
    var sawHashComment = false
    var frames: [OpenFrame] = [], parenStarts: [Int] = [], totalParenDepth = 0, totalCaseDepth = 0, topScope = CmdScope()
    var activeHeredocs: [PendingDoc] = [], topPendingDocs: [PendingDoc] = [], pendingDocCount = 0, hdDelimScalars: [UnicodeScalar] = []
    var activeHeredocStartLine: Int? = nil, opContStartLine: Int? = nil, bsContStartLine: Int? = nil
    var opContinues = false, backslashContinues = false, contAtWordStart = true, overflow = false
    var hdPhase: HeredocPhase = .none, pendingDollar = false, pendingAmp = false
    var heredocContScalars: [UnicodeScalar] = [], heredocContOverflow = false, heredocContHasNonTab = false
    var completedLexemeBodies: [Range<Int>] = [], lastClosedInnerBodies: [Range<Int>] = []
    var firstPreExistingClose: (scalarOffset: Int, kind: PreExistingCloseKind)? = nil
    var lastMatchingRootClose: (scalarOffset: Int, kind: PreExistingCloseKind)? = nil
    var probeScalarOffset: Int? = nil
    var probeEvent: ProbeEvent = .none

    init(allowHeredocParenClose: Bool = true, treatHashAsComment: Bool = true) {
        self.allowHeredocParenClose = allowHeredocParenClose
        self.treatHashAsComment = treatHashAsComment
    }

    private var nestingDepth: Int { frames.count + totalParenDepth + totalCaseDepth }
    private var inQuoteFrame: Bool { switch frames.last?.kind { case .single, .ansiC, .double, .backtick: true; case nil, .cmdSub: false } }
    private var activeParenDepth: Int { if case .cmdSub(let d) = frames.last?.kind { return d }; return parenStarts.count }
    private var canTrackCase: Bool { if case .cmdSub = frames.last?.kind { return true }; return !parenStarts.isEmpty }
    var isOpen: Bool { !frames.isEmpty || !parenStarts.isEmpty || hasPendingHeredoc || opContinues || backslashContinues }
    var hasUnclosedLexeme: Bool { !frames.isEmpty || hasPendingHeredoc || overflow }
    var hasPendingHeredoc: Bool { if !activeHeredocs.isEmpty || pendingDocCount > 0 { return true }; if case .none = hdPhase { return false }; return true }
    var currentOpenStartLine: Int? { [frames.first?.startLine, parenStarts.first, activeHeredocStartLine, topPendingDocs.first?.startLine, opContStartLine, bsContStartLine].compactMap { $0 }.min() }

    private mutating func addCompletedBody(_ range: Range<Int>) {
        lastClosedInnerBodies = []
        var upper = range.upperBound
        while let last = completedLexemeBodies.last, last.lowerBound >= range.lowerBound {
            upper = max(upper, last.upperBound)
            lastClosedInnerBodies.append(completedLexemeBodies.removeLast())
        }
        if lastClosedInnerBodies.count > 1 { lastClosedInnerBodies.reverse() }
        if let last = completedLexemeBodies.last, last.upperBound >= range.lowerBound {
            completedLexemeBodies[completedLexemeBodies.count - 1] = last.lowerBound..<max(last.upperBound, upper)
        } else { completedLexemeBodies.append(range.lowerBound..<upper) }
    }
    private mutating func closeHeredoc(at lineIdx: Int) {
        activeHeredocs.removeFirst()
        if let st = activeHeredocStartLine, st < lineIdx { addCompletedBody((st + 1)..<(lineIdx + 1)) }
        activeHeredocStartLine = activeHeredocs.isEmpty ? nil : lineIdx
    }
    private mutating func closeHeredocsForParenClose(at lineIdx: Int) {
        activeHeredocs.removeAll()
        if let st = activeHeredocStartLine, st + 1 < lineIdx { addCompletedBody((st + 1)..<lineIdx) }
        activeHeredocStartLine = nil
        usedHeredocParenClose = true
    }
    private static func quoteCloseGroup(_ k: FrameKind) -> UInt8 {
        switch k { case .single, .ansiC: 1; case .double: 2; case .backtick: 3; case .cmdSub: 0 }
    }
    private mutating func popFrame(at lineIdx: Int, scalarOffset: Int, remainingPreExisting: inout Int, singleRootQuoteGroup: UInt8) {
        let popped = frames.removeLast()
        pendingDocCount -= popped.pendingDocs.count
        totalCaseDepth -= popped.scope.casePhases.count
        let isQuote: Bool = { switch popped.kind { case .single, .ansiC, .double, .backtick: true; case .cmdSub: false } }()
        if frames.count < remainingPreExisting {
            if firstPreExistingClose == nil { firstPreExistingClose = (scalarOffset, isQuote ? .quote : .cmdSub) }
            remainingPreExisting = frames.count
        }
        if singleRootQuoteGroup != 0 && frames.isEmpty && Self.quoteCloseGroup(popped.kind) == singleRootQuoteGroup {
            lastMatchingRootClose = (scalarOffset, .quote)
        }
        if (frames.isEmpty || isQuote) && popped.startLine + 1 < lineIdx { addCompletedBody((popped.startLine + 1)..<lineIdx) }
    }
    private mutating func resetHeredocCont() {
        heredocContScalars = []; heredocContOverflow = false; heredocContHasNonTab = false
    }
    private mutating func flushDelim(stripTabs: Bool, hasDelim: Bool, quoted: Bool, lineIdx: Int) -> Bool {
        defer { hdDelimScalars = [] }
        guard hasDelim else { return false }
        guard activeHeredocs.count + pendingDocCount < Self.maxDepth else { overflow = true; return false }
        let allowParen: Bool = allowHeredocParenClose && { if case .cmdSub(0) = frames.last?.kind { return true }; return false }()
        let doc = PendingDoc(delimScalars: hdDelimScalars, stripTabs: stripTabs, quoted: quoted, allowParenClose: allowParen, startLine: lineIdx)
        if frames.isEmpty { topPendingDocs.append(doc) } else { frames[frames.count - 1].pendingDocs.append(doc) }
        pendingDocCount += 1; return true
    }
    private func activeIsCasePattern() -> Bool {
        let pd = activeParenDepth
        return frames.isEmpty ? topScope.isCasePattern(parenDepth: pd) : frames[frames.count - 1].scope.isCasePattern(parenDepth: pd)
    }
    private func activeCaseIsPhase(_ phase: UInt8) -> Bool {
        let pd = activeParenDepth
        let last = frames.isEmpty ? topScope.casePhases.last : frames[frames.count - 1].scope.casePhases.last
        return last?.parenDepth == pd && last?.phase == phase
    }
    private func activeHasWord() -> Bool { frames.isEmpty ? topScope.hasWord : frames[frames.count - 1].scope.hasWord }
    private func activePendingSemi() -> Bool { frames.isEmpty ? topScope.pendingSemi : frames[frames.count - 1].scope.pendingSemi }
    private func activePendingDoubleSemi() -> Bool { frames.isEmpty ? topScope.pendingDoubleSemi : frames[frames.count - 1].scope.pendingDoubleSemi }
    private mutating func mutateActiveScope(_ body: (inout CmdScope) -> Void) {
        if frames.isEmpty { body(&topScope) } else { body(&frames[frames.count - 1].scope) }
    }
    private mutating func flushActiveWord() {
        let pd = activeParenDepth, canTrack = canTrackCase, depth = nestingDepth
        let r: (caseDelta: Int, overflow: Bool)
        if frames.isEmpty { r = topScope.flushWord(parenDepth: pd, canTrack: canTrack, currentNesting: depth, maxDepth: Self.maxDepth) }
        else { r = frames[frames.count - 1].scope.flushWord(parenDepth: pd, canTrack: canTrack, currentNesting: depth, maxDepth: Self.maxDepth) }
        totalCaseDepth += r.caseDelta
        if r.overflow { overflow = true }
    }

    mutating func advance(line: String, lineIdx: Int = 0, allowContractionSkip: Bool = false) {
        firstPreExistingClose = nil; lastMatchingRootClose = nil; probeEvent = .none; lastClosedInnerBodies = []
        var remainingPreExisting = frames.count
        let singleRootQuoteGroup: UInt8 = (frames.count == 1) ? Self.quoteCloseGroup(frames[0].kind) : 0
        let u = line.unicodeScalars
        var resumeIndex: String.UnicodeScalarView.Index? = nil
        if let doc = activeHeredocs.first {
            if !doc.quoted {
                var trailingBS = 0
                for s in u.reversed() { if s == "\\" { trailingBS += 1 } else { break } }
                let oddBS = (trailingBS & 1) == 1
                let endIdx = oddBS ? u.index(before: u.endIndex) : u.endIndex
                var si = u.startIndex
                while si < endIdx {
                    let s = u[si]
                    if doc.allowParenClose && !heredocContOverflow && s == ")" && heredocContScalars.count == doc.delimScalars.count && heredocContScalars.elementsEqual(doc.delimScalars) {
                        resetHeredocCont(); closeHeredocsForParenClose(at: lineIdx); resumeIndex = si; break
                    }
                    if !heredocContOverflow {
                        if doc.stripTabs && !heredocContHasNonTab && s == "\t" { si = u.index(after: si); continue }
                        heredocContHasNonTab = true
                        if heredocContScalars.count < doc.delimScalars.count { heredocContScalars.append(s) } else { heredocContOverflow = true }
                    }
                    si = u.index(after: si)
                }
                if resumeIndex == nil {
                    if oddBS { return }
                    let matched = !heredocContOverflow && heredocContScalars.count == doc.delimScalars.count && heredocContScalars.elementsEqual(doc.delimScalars)
                    resetHeredocCont(); if matched { closeHeredoc(at: lineIdx) }; return
                }
            } else {
                resetHeredocCont()
                var si = u.startIndex
                if doc.stripTabs { while si < u.endIndex && u[si] == "\t" { si = u.index(after: si) } }
                var k = 0, cur = si
                while k < doc.delimScalars.count && cur < u.endIndex && u[cur] == doc.delimScalars[k] { k += 1; cur = u.index(after: cur) }
                if k == doc.delimScalars.count {
                    if cur == u.endIndex { closeHeredoc(at: lineIdx); return }
                    if doc.allowParenClose && u[cur] == ")" { closeHeredocsForParenClose(at: lineIdx); resumeIndex = cur }
                }
                if resumeIndex == nil { return }
            }
        }
        var atWordStart = resumeIndex != nil ? false : (backslashContinues ? contAtWordStart : true)
        backslashContinues = false; bsContStartLine = nil
        let baseOffset = resumeIndex.map { u.distance(from: u.startIndex, to: $0) } ?? 0
        let sc = resumeIndex.map { Array(u[$0...]) } ?? Array(u), n = sc.count
        var i = 0, trailingOp = false, sawNonCommentToken = false

        while i < n {
            let curOff = baseOffset + i
            let ch = sc[i]; i += 1
            switch frames.last?.kind {
            case .single:
                if ch == "'" { popFrame(at: lineIdx, scalarOffset: curOff, remainingPreExisting: &remainingPreExisting, singleRootQuoteGroup: singleRootQuoteGroup); atWordStart = false; trailingOp = false; sawNonCommentToken = true }
                else if curOff == probeScalarOffset { probeEvent = .insideOtherQuote }
            case .ansiC:
                if ch == "\\" { if i == n { backslashContinues = true; bsContStartLine = lineIdx } else { i += 1 } }
                else if ch == "'" { popFrame(at: lineIdx, scalarOffset: curOff, remainingPreExisting: &remainingPreExisting, singleRootQuoteGroup: singleRootQuoteGroup); atWordStart = false; trailingOp = false; sawNonCommentToken = true }
                else if curOff == probeScalarOffset { probeEvent = .insideOtherQuote }
            case .double:
                if pendingDollar {
                    if ch == "\\" && i == n { backslashContinues = true; bsContStartLine = lineIdx; break }
                    pendingDollar = false
                    if ch == "(" { guard nestingDepth < Self.maxDepth else { overflow = true; return }; frames.append(OpenFrame(kind: .cmdSub(0), startLine: lineIdx)); atWordStart = true; trailingOp = false; sawNonCommentToken = true; continue }
                    i -= 1; continue
                }
                if ch == "\\" { if i == n { backslashContinues = true; bsContStartLine = lineIdx } else { i += 1 } }
                else if ch == "\"" { popFrame(at: lineIdx, scalarOffset: curOff, remainingPreExisting: &remainingPreExisting, singleRootQuoteGroup: singleRootQuoteGroup); atWordStart = false; trailingOp = false; sawNonCommentToken = true }
                else if ch == "$" { pendingDollar = true }
                else if ch == "`" { guard nestingDepth < Self.maxDepth else { overflow = true; return }; if curOff == probeScalarOffset { probeEvent = .openedQuote }; frames.append(OpenFrame(kind: .backtick, startLine: lineIdx)) }
                else if curOff == probeScalarOffset { probeEvent = .insideOtherQuote }
            case .backtick:
                if ch == "\\" { if i == n { backslashContinues = true; bsContStartLine = lineIdx } else { i += 1 } }
                else if ch == "`" { popFrame(at: lineIdx, scalarOffset: curOff, remainingPreExisting: &remainingPreExisting, singleRootQuoteGroup: singleRootQuoteGroup); atWordStart = false; trailingOp = false; sawNonCommentToken = true }
                else if curOff == probeScalarOffset { probeEvent = .insideOtherQuote }
            case nil, .cmdSub:
                switch hdPhase {
                case .none: break
                case .oneLT:
                    if ch == "\\" && i == n { backslashContinues = true; bsContStartLine = lineIdx; break }
                    if ch == "<" { hdPhase = .twoLT; continue }
                    hdPhase = .none; i -= 1; continue
                case .twoLT:
                    if ch == "\\" && i == n { backslashContinues = true; bsContStartLine = lineIdx; break }
                    if ch == "<" { hdPhase = .none; trailingOp = false; atWordStart = true; sawNonCommentToken = true; continue }
                    hdDelimScalars = []
                    if ch == "-" { hdPhase = .delim(stripTabs: true, q: nil, hasDelim: false, quoted: false); continue }
                    hdPhase = .delim(stripTabs: false, q: nil, hasDelim: false, quoted: false)
                    if ch == " " || ch == "\t" { continue }
                    i -= 1; continue
                case .delim(let stripTabs, var q, var hasDelim, var quoted):
                    if let activeQ = q {
                        if activeQ == "\"" && ch == "\\" {
                            if i == n { backslashContinues = true; bsContStartLine = lineIdx; break }
                            let nx = sc[i]; if nx != "$" && nx != "`" && nx != "\"" && nx != "\\" { hdDelimScalars.append("\\") }
                            hdDelimScalars.append(nx); i += 1
                        } else if ch == activeQ { q = nil } else { hdDelimScalars.append(ch) }
                    } else if !hasDelim && (ch == " " || ch == "\t") {
                    } else if ch == "\\" {
                        if i == n { backslashContinues = true; bsContStartLine = lineIdx; break }
                        hasDelim = true; quoted = true; hdDelimScalars.append(sc[i]); i += 1
                    } else if ch == " " || ch == "\t" || ch == ";" || ch == "|" || ch == "&" || ch == "<" || ch == ">" || ch == "(" || ch == ")" {
                        _ = flushDelim(stripTabs: stripTabs, hasDelim: hasDelim, quoted: quoted, lineIdx: lineIdx)
                        if overflow { return }
                        hdPhase = .none; trailingOp = false; atWordStart = true; sawNonCommentToken = true; i -= 1; continue
                    } else if ch == "'" || ch == "\"" { if curOff == probeScalarOffset { probeEvent = .openedQuote }; hasDelim = true; quoted = true; q = ch }
                    else { hasDelim = true; hdDelimScalars.append(ch) }
                    hdPhase = .delim(stripTabs: stripTabs, q: q, hasDelim: hasDelim, quoted: quoted); continue
                }
                if backslashContinues { break }
                if pendingDollar {
                    if ch == "\\" && i == n { backslashContinues = true; bsContStartLine = lineIdx; break }
                    pendingDollar = false
                    if ch == "'" { guard nestingDepth < Self.maxDepth else { overflow = true; return }; if curOff == probeScalarOffset { probeEvent = .openedQuote }; frames.append(OpenFrame(kind: .ansiC, startLine: lineIdx)); atWordStart = false; trailingOp = false; sawNonCommentToken = true; continue }
                    if ch == "(" { guard nestingDepth < Self.maxDepth else { overflow = true; return }; frames.append(OpenFrame(kind: .cmdSub(0), startLine: lineIdx)); atWordStart = true; trailingOp = false; sawNonCommentToken = true; continue }
                    atWordStart = false; trailingOp = false; sawNonCommentToken = true; i -= 1; continue
                }
                if pendingAmp {
                    if ch == "\\" && i == n { backslashContinues = true; bsContStartLine = lineIdx; break }
                    pendingAmp = false
                    if ch == "&" { trailingOp = true; atWordStart = true; sawNonCommentToken = true; continue }
                    trailingOp = false; atWordStart = true; sawNonCommentToken = true; i -= 1; continue
                }
                if activePendingDoubleSemi() {
                    if ch == "\\" && i == n { backslashContinues = true; bsContStartLine = lineIdx; break }
                    let pd = activeParenDepth
                    mutateActiveScope { $0.pendingDoubleSemi = false; $0.setTopCasePhase(2, parenDepth: pd) }
                    if ch == "&" { trailingOp = false; atWordStart = true; sawNonCommentToken = true; continue }
                    i -= 1; continue
                }
                if activePendingSemi() {
                    if ch == "\\" && i == n { backslashContinues = true; bsContStartLine = lineIdx; break }
                    let pd = activeParenDepth
                    mutateActiveScope { $0.pendingSemi = false }
                    if ch == ";" { mutateActiveScope { $0.pendingDoubleSemi = true }; trailingOp = false; atWordStart = true; sawNonCommentToken = true; continue }
                    if ch == "&" || ch == "|" { mutateActiveScope { $0.setTopCasePhase(2, parenDepth: pd) }; trailingOp = false; atWordStart = true; sawNonCommentToken = true; continue }
                    i -= 1; continue
                }
                if ch == " " || ch == "\t" { flushActiveWord(); if overflow { return }; atWordStart = true; continue }
                if treatHashAsComment && ch == "#" && atWordStart { sawHashComment = true; i = n; break }
                if ch == "\\" {
                    if i == n { backslashContinues = true; bsContStartLine = lineIdx; break }
                    mutateActiveScope { $0.markQuotedWord() }
                    i += 1; atWordStart = false; trailingOp = false; sawNonCommentToken = true; continue
                }
                if ch == "$" { mutateActiveScope { $0.markQuotedWord() }; pendingDollar = true; atWordStart = false; trailingOp = false; sawNonCommentToken = true }
                else if ch == "<" { flushActiveWord(); if overflow { return }; hdPhase = .oneLT; atWordStart = false; trailingOp = false; sawNonCommentToken = true }
                else if ch == "&" { flushActiveWord(); if overflow { return }; mutateActiveScope { $0.resetCmdPos() }; pendingAmp = true; atWordStart = true; sawNonCommentToken = true }
                else if ch == "'" {
                    let isAlpha: (UnicodeScalar) -> Bool = { ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122) }
                    if allowContractionSkip && frames.isEmpty && i >= 2 && i < n && isAlpha(sc[i - 2]) && isAlpha(sc[i]) { mutateActiveScope { $0.markQuotedWord() }; atWordStart = false; trailingOp = false; sawNonCommentToken = true; continue }
                    guard nestingDepth < Self.maxDepth else { overflow = true; return }
                    mutateActiveScope { $0.markQuotedWord() }
                    if curOff == probeScalarOffset { probeEvent = .openedQuote }
                    frames.append(OpenFrame(kind: .single, startLine: lineIdx)); atWordStart = false; trailingOp = false; sawNonCommentToken = true
                } else if ch == "\"" { guard nestingDepth < Self.maxDepth else { overflow = true; return }; mutateActiveScope { $0.markQuotedWord() }; if curOff == probeScalarOffset { probeEvent = .openedQuote }; frames.append(OpenFrame(kind: .double, startLine: lineIdx)); atWordStart = false; trailingOp = false; sawNonCommentToken = true }
                else if ch == "`" { guard nestingDepth < Self.maxDepth else { overflow = true; return }; mutateActiveScope { $0.markQuotedWord() }; if curOff == probeScalarOffset { probeEvent = .openedQuote }; frames.append(OpenFrame(kind: .backtick, startLine: lineIdx)); atWordStart = false; trailingOp = false; sawNonCommentToken = true }
                else if ch == "(" {
                    if activeIsCasePattern() {
                        if activeCaseIsPhase(2) && !activeHasWord() {
                            let pd = activeParenDepth; mutateActiveScope { $0.setTopCasePhase(4, parenDepth: pd) }
                            atWordStart = true; trailingOp = false; sawNonCommentToken = true; continue
                        }
                        overflow = true; return
                    }
                    flushActiveWord(); if overflow { return }
                    if activeCaseIsPhase(2) {
                        let pd = activeParenDepth; mutateActiveScope { $0.setTopCasePhase(4, parenDepth: pd) }
                        atWordStart = true; trailingOp = false; sawNonCommentToken = true; continue
                    }
                    mutateActiveScope { $0.resetCmdPos() }
                    guard nestingDepth < Self.maxDepth else { overflow = true; return }
                    totalParenDepth += 1
                    if case .cmdSub(let d) = frames.last?.kind { frames[frames.count - 1].kind = .cmdSub(d + 1) } else { parenStarts.append(lineIdx) }
                    atWordStart = true; trailingOp = false; sawNonCommentToken = true
                } else if ch == ")" {
                    if activeIsCasePattern() {
                        let pd = activeParenDepth
                        mutateActiveScope { $0.resetWord(); $0.resetCmdPos(); $0.setTopCasePhase(3, parenDepth: pd) }
                        atWordStart = true; trailingOp = false; sawNonCommentToken = true; continue
                    }
                    flushActiveWord(); if overflow { return }
                    mutateActiveScope { $0.resetCmdPos() }
                    if case .cmdSub(let d) = frames.last?.kind {
                        if d > 0 {
                            let r = frames[frames.count - 1].scope.popCases(minDepth: d)
                            totalCaseDepth += r.caseDelta; if r.overflow { overflow = true; return }
                            frames[frames.count - 1].kind = .cmdSub(d - 1); totalParenDepth -= 1; atWordStart = true
                        } else {
                            if frames[frames.count - 1].scope.casePhases.contains(where: { $0.phase == 2 || $0.phase == 4 }) { overflow = true; return }
                            popFrame(at: lineIdx, scalarOffset: curOff, remainingPreExisting: &remainingPreExisting, singleRootQuoteGroup: singleRootQuoteGroup); atWordStart = false
                        }
                    } else {
                        if !parenStarts.isEmpty {
                            let r = topScope.popCases(minDepth: parenStarts.count)
                            totalCaseDepth += r.caseDelta; if r.overflow { overflow = true; return }
                            parenStarts.removeLast(); totalParenDepth -= 1
                        } else if curOff == probeScalarOffset { probeEvent = .unmatchedCloseParen }
                        atWordStart = true
                    }
                    trailingOp = false; sawNonCommentToken = true
                } else if ch == "|" {
                    if activeIsCasePattern() {
                        let pd = activeParenDepth; mutateActiveScope { $0.resetWord(); $0.setTopCasePhase(4, parenDepth: pd) }
                        atWordStart = true; trailingOp = false; sawNonCommentToken = true; continue
                    }
                    flushActiveWord(); if overflow { return }
                    mutateActiveScope { $0.resetCmdPos() }
                    if i < n && (sc[i] == "|" || sc[i] == "&") { i += 1 }
                    trailingOp = true; atWordStart = true; sawNonCommentToken = true
                } else if ch == ";" {
                    flushActiveWord(); if overflow { return }
                    let isCaseArmBody = activeCaseIsPhase(3)
                    mutateActiveScope { $0.resetCmdPos(); if isCaseArmBody { $0.pendingSemi = true } }
                    trailingOp = false; atWordStart = true; sawNonCommentToken = true
                } else { mutateActiveScope { $0.appendScalar(ch) }; atWordStart = false; trailingOp = false; sawNonCommentToken = true }
            }
            if backslashContinues { break }
        }
        if !backslashContinues {
            pendingDollar = false; pendingAmp = false
            if !inQuoteFrame {
                flushActiveWord(); if overflow { return }
                let pd = activeParenDepth
                mutateActiveScope { if $0.pendingDoubleSemi { $0.setTopCasePhase(2, parenDepth: pd) }; $0.pendingSemi = false; $0.pendingDoubleSemi = false; $0.resetCmdPos() }
            }
            if case .delim(let stripTabs, let q, let hasDelim, let quoted) = hdPhase {
                if flushDelim(stripTabs: stripTabs, hasDelim: hasDelim, quoted: quoted, lineIdx: lineIdx) { trailingOp = false; sawNonCommentToken = true }
                if overflow { return }
                if let openQ = q { guard nestingDepth < Self.maxDepth else { overflow = true; return }; frames.append(OpenFrame(kind: openQ == "'" ? .single : .double, startLine: lineIdx)) }
            }
            hdPhase = .none; hdDelimScalars = []
        }
        contAtWordStart = backslashContinues ? atWordStart : true
        if trailingOp { opContinues = true; if opContStartLine == nil { opContStartLine = lineIdx } }
        else if sawNonCommentToken { opContinues = false; opContStartLine = nil }
        if !backslashContinues && !inQuoteFrame {
            if frames.isEmpty && !topPendingDocs.isEmpty {
                if activeHeredocs.isEmpty { activeHeredocStartLine = lineIdx }
                activeHeredocs.append(contentsOf: topPendingDocs); pendingDocCount -= topPendingDocs.count; topPendingDocs.removeAll()
            } else if !frames.isEmpty && !frames[frames.count - 1].pendingDocs.isEmpty {
                if activeHeredocs.isEmpty { activeHeredocStartLine = lineIdx }
                let count = frames[frames.count - 1].pendingDocs.count
                activeHeredocs.append(contentsOf: frames[frames.count - 1].pendingDocs); pendingDocCount -= count; frames[frames.count - 1].pendingDocs.removeAll()
            }
        }
    }

    private static func splitNorm(_ text: String, keepSingleEmpty: Bool) -> [Substring] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var hLines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        if normalized.unicodeScalars.last == "\n" && (!keepSingleEmpty || hLines.count > 1) { hLines.removeLast() }
        return hLines
    }
    static func hasUnclosedQuoteOrHeredoc(_ text: String, allowHeredocParenClose: Bool, treatHashAsComment: Bool) -> Bool {
        var state = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment)
        for line in splitNorm(text, keepSingleEmpty: false) { state.advance(line: String(line)); if state.overflow { return true } }
        return state.hasUnclosedLexeme
    }
    static func isOpenAfter(_ text: String, allowHeredocParenClose: Bool, treatHashAsComment: Bool) -> Bool {
        var state = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment)
        for line in splitNorm(text, keepSingleEmpty: true) { state.advance(line: String(line)); if state.overflow { return true } }
        return state.isOpen
    }
    static func everBalancedLexeme(_ text: String, allowHeredocParenClose: Bool, treatHashAsComment: Bool) -> Bool {
        var state = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment)
        for line in splitNorm(text, keepSingleEmpty: true) { state.advance(line: String(line)); if state.overflow || !state.hasUnclosedLexeme { return true } }
        return false
    }
    static func everFullyClosed(_ text: String, allowHeredocParenClose: Bool, treatHashAsComment: Bool) -> Bool {
        var state = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment)
        for line in splitNorm(text, keepSingleEmpty: true) { state.advance(line: String(line)); if state.overflow { return false }; if !state.hasUnclosedLexeme && !state.isOpen { return true } }
        return false
    }

    private static let ps2Prompts = [
        "quote>", "dquote>", "bquote>", "heredoc>", "cmdsubst>", "pipe>", "subsh>",
        "for>", "while>", "if>", "case>", "else>", "elif>", "then>", "cursh>", "brace>"
    ]

    static func stripPS2Prompt(_ line: String) -> String? {
        if line == ">" { return "" }
        if line.hasPrefix("> ") || line.hasPrefix(">\t") { return String(line.dropFirst(2)) }
        for p in ps2Prompts {
            if line == p { return "" }
            if line.hasPrefix(p + " ") || line.hasPrefix(p + "\t") { return String(line.dropFirst(p.count + 1)) }
        }
        return nil
    }

    static func appendTailCandidates(_ heads: [String], tailLines: [String], suffix: String = "") -> [String] {
        let ps2Lines = tailLines.map { stripPS2Prompt($0) ?? $0 }
        let ps2Suf: String = suffix.contains("\n") ? { let p = suffix.split(separator: "\n", omittingEmptySubsequences: false); return String(p[0]) + "\n" + p.dropFirst().map { let s = String($0); return stripPS2Prompt(s) ?? s }.joined(separator: "\n") }() : suffix
        let rawTail = (tailLines.isEmpty ? "" : ("\n" + tailLines.joined(separator: "\n"))) + suffix
        let ps2Tail = (ps2Lines.isEmpty ? "" : ("\n" + ps2Lines.joined(separator: "\n"))) + ps2Suf
        return heads.flatMap { ps2Tail.utf8.elementsEqual(rawTail.utf8) ? [$0 + rawTail] : [$0 + rawTail, $0 + ps2Tail] }
    }

    static func probeAt(_ suffix: String, relClose: Int, allowHeredocParenClose: Bool, treatHashAsComment: Bool) -> ProbeEvent {
        var s = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment)
        s.probeScalarOffset = relClose; s.advance(line: suffix)
        return s.overflow ? .none : s.probeEvent
    }

    static func probeAcceptsClose(_ ev: ProbeEvent, kind: PreExistingCloseKind) -> Bool {
        kind == .cmdSub ? (ev != .unmatchedCloseParen) : (ev != .openedQuote)
    }

    static func probeCloseOK(_ text: String, relClose: Int, kind: PreExistingCloseKind, allowHeredocParenClose: Bool, treatHashAsComment: Bool) -> Bool {
        probeAcceptsClose(probeAt(text, relClose: relClose, allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment), kind: kind)
    }

    static func isUserAtHostWord(_ word: Substring) -> Bool {
        let u = word.unicodeScalars
        guard let at = u.firstIndex(of: "@"), at > u.startIndex else { return false }
        let afterAt = u.index(after: at), hostEnd = afterAt < u.endIndex ? (u[afterAt...].firstIndex(of: ":") ?? u.endIndex) : u.endIndex
        guard afterAt < hostEnd else { return false }
        return !u[..<at].contains(where: { $0 == "/" || $0 == "~" || $0 == "=" || $0 == ":" }) && !u[afterAt..<hostEnd].contains(where: { $0 == "/" || $0 == "~" || $0 == "=" || $0 == "@" })
    }

    static func isPercentageWord(_ word: Substring) -> Bool {
        let bytes = Array(word.utf8)
        guard let last = bytes.last, last >= 48 && last <= 57 else { return false }
        var dotIdx: Int? = nil
        for (idx, b) in bytes.enumerated() {
            if b == 46 { if dotIdx != nil { return false }; dotIdx = idx }
            else if b < 48 || b > 57 { return false }
        }
        let intEnd = dotIdx ?? bytes.count; guard intEnd > 0 else { return false }
        var s = 0; while s < intEnd && bytes[s] == 48 { s += 1 }
        if intEnd - s > 3 { return false }
        var val = 0; for k in s..<intEnd { val = val * 10 + Int(bytes[k] - 48) }
        if val > 100 { return false }
        if val == 100, let d = dotIdx { return bytes[(d + 1)...].allSatisfy { $0 == 48 } }
        return true
    }

    static let diagnosticLeadingWords: Set<String> = [
        "error", "warning", "warn", "fatal", "panic", "exception", "traceback", "syntax", "parse",
        "unmatched", "unterminated", "unexpected", "missing", "invalid", "illegal", "unknown",
        "failed", "failure", "cannot", "could", "unable", "permission", "denied", "no", "not",
        "note", "hint", "help", "info", "debug", "notice", "line"
    ]

    private static func isAssignWord(_ word: Substring) -> Bool {
        let wu = word.unicodeScalars; guard !word.hasSuffix(":"), let eq = wu.firstIndex(of: "="), eq > wu.startIndex else { return false }
        let beforeEq = wu.index(before: eq), prefEnd = (beforeEq > wu.startIndex && wu[beforeEq] == "+") ? beforeEq : eq, f = wu[wu.startIndex]
        return ((f >= "A" && f <= "Z") || (f >= "a" && f <= "z") || f == "_") && wu[wu.index(after: wu.startIndex)..<prefEnd].allSatisfy { ($0 >= "A" && $0 <= "Z") || ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "_" }
    }

    static func looksLikeShellCommandOpener(_ line: String) -> Bool {
        let u = line.unicodeScalars; var i = u.startIndex
        while i < u.endIndex && (u[i] == " " || u[i] == "\t") { i = u.index(after: i) }
        var end = i, prevEsc = false
        while end < u.endIndex {
            let c = u[end]
            if c == "\\" { end = u.index(after: end); if end < u.endIndex { end = u.index(after: end) }; prevEsc = true; continue }
            if c == " " || c == "\t" || c == "'" || c == "\"" || c == "`" || c == ";" || c == "|" || c == "&" || c == "<" || c == ">" || c == "(" || c == ")" { break }
            prevEsc = false; end = u.index(after: end)
        }
        let leadCmdSub = i < u.endIndex && ((end == u.index(after: i) && u[i] == "$" && end < u.endIndex && u[end] == "(") || (end == i && u[i] == "\"" && line[i...].hasPrefix("\"$(")))
        guard leadCmdSub || end > i else { return false }
        let w0 = line[i..<end], wu = w0.unicodeScalars, isAssign = isAssignWord(w0)
        if !leadCmdSub && !isAssign {
            guard end < u.endIndex && (u[end] == " " || u[end] == "\t" || u[end] == ";" || u[end] == "|" || u[end] == "&" || u[end] == "<" || u[end] == ">") else { return false }
            if w0 != ":" {
                guard !wu.contains(":") else { return false }
                if w0.hasPrefix("/") { guard wu.count >= 2 else { return false } }
                else if w0.hasPrefix("./") || w0.hasPrefix("~/") || w0.hasPrefix("../") { guard wu.count >= (w0.hasPrefix("../") ? 4 : 3) else { return false } }
                else {
                    let lower = w0.lowercased(); guard !diagnosticLeadingWords.contains(lower) else { return false }
                    if !TerminalBufferExtractor.commonNonPromptWords.contains(lower) && !TerminalCommandDangerAnalyzer.isCommandOrWrapperToken(w0) {
                        let f = wu[wu.startIndex]
                        guard ((f >= "a" && f <= "z") || f == "_") && wu.allSatisfy({ ($0 >= "A" && $0 <= "Z") || ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "." || $0 == "_" || $0 == "+" || $0 == "-" }) else { return false }
                    }
                }
            }
        }
        var p = end, atCmdPos = isAssign || w0 == ":" || leadCmdSub, sawSep = false, parenDepth = 0
        while p < u.endIndex {
            while p < u.endIndex && (u[p] == " " || u[p] == "\t") { p = u.index(after: p); sawSep = true; prevEsc = false }
            guard p < u.endIndex else { break }
            let c = u[p]
            if c == "\\" { p = u.index(after: p); if p < u.endIndex { p = u.index(after: p) }; if parenDepth == 0 && atCmdPos && sawSep { atCmdPos = false }; sawSep = false; prevEsc = true; continue }
            if c == "'" || c == "\"" || c == "`" {
                let ansiC = c == "'" && !prevEsc && p > u.startIndex && u[u.index(before: p)] == "$"
                prevEsc = false; p = u.index(after: p); var closed = false
                while p < u.endIndex {
                    let qc = u[p]; p = u.index(after: p)
                    if qc == "\\" && (c != "'" || ansiC) { if p < u.endIndex { p = u.index(after: p) } } else if qc == c { closed = true; break }
                }
                guard closed else { break }
                if p < u.endIndex && u[p] == ":" && parenDepth == 0 { return false }
                if parenDepth == 0 && atCmdPos && sawSep { atCmdPos = false }; sawSep = false; continue
            }
            prevEsc = false
            if c == "(" { parenDepth += 1; p = u.index(after: p); sawSep = false; continue }
            if c == ")" { if parenDepth > 0 { parenDepth -= 1 }; p = u.index(after: p); sawSep = false; continue }
            if parenDepth > 0 { p = u.index(after: p); continue }
            if c == ";" || c == "|" || c == "&" { p = u.index(after: p); atCmdPos = true; sawSep = true; continue }
            let tokStart = p
            while p < u.endIndex {
                let tc = u[p]
                if tc == "\\" { p = u.index(after: p); if p < u.endIndex { p = u.index(after: p) }; prevEsc = true; continue }
                if tc == " " || tc == "\t" || tc == "'" || tc == "\"" || tc == "`" || tc == ";" || tc == "|" || tc == "&" || tc == "(" || tc == ")" { break }
                prevEsc = false; p = u.index(after: p)
            }
            if p > tokStart {
                if u[u.index(before: p)] == ":" { return false }
                if atCmdPos && sawSep { let tok = line[tokStart..<p]; if !isAssignWord(tok) { atCmdPos = false; if diagnosticLeadingWords.contains(tok.lowercased()) { return false } } }
            }
            sawSep = false
        }
        return true
    }
}
