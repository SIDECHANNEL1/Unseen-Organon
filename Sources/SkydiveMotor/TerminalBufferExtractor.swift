import Foundation

enum TerminalBufferExtractor {
    private struct PromptWord0Info { let isBracket, isDoubleBracket, isDash, hasEq, isHash, hasGlob, isUserAtHost, isPath, isCmd, isCommonCmd, hasLetter: Bool; let lower: String }

    private enum PromptKind: Hashable { case strong, weakHost(String), weakUnicode }
    private struct EpochIdx: Equatable { let epoch: Int; let idx: Int }
    private struct PendingEntry { let kind: PromptKind; let idx: Int; let offsets: [String.Index]; let addedAtLine: Int; var states: [ShellLineState]; var everBalanced: Bool; var firstClosedLine: Int?; var afterValidPrompt: Bool; var closedAfterValidPrompt: Bool }
    private struct OpenCarriedEntry { let kind: PromptKind; let kindID: Int; let isConfirmed: Bool; let idx: Int; let offsets: [String.Index]; var states: [ShellLineState]; var closed: Bool; var closedAt: Int? = nil; var tailCands: [String] = []; var blockedLatest: [Int: Int] = [:]; var blockedOrder: [(kind: PromptKind, kindID: Int, idx: Int, offsets: [String.Index])] = []; var blockedHead: Int = 0; var blockedTailCands: [(kindID: Int, idx: Int, cands: [String])] = [] }

    static let commonNonPromptWords: Set<String> = [
        "echo", "printf", "print", "cat", "grep", "rg", "sed", "awk", "git", "curl", "wget", "python", "python3", "node", "ruby", "perl", "go", "cargo", "swift", "npm", "pnpm", "yarn",
        "docker", "kubectl", "ssh", "scp", "rsync", "cp", "mv", "mkdir", "touch", "chmod", "chown", "ln", "tar", "zip", "unzip", "kill", "pkill", "killall", "ls", "cd", "pwd", "export",
        "unset", "alias", "unalias", "set", "declare", "typeset", "local", "readonly", "read", "test", "true", "false", "sleep", "wait", "exit", "return"
    ]

    private static func classifyWord0(_ word: Substring) -> PromptWord0Info {
        let u = word.unicodeScalars, lower = word.lowercased()
        let isPath = word == "~" || word.hasPrefix("~/") || (word.hasPrefix("/") && !["/bin/", "/usr/bin/", "/sbin/", "/usr/sbin/"].contains(where: { word.hasPrefix($0) }))
        let hasGlob = u.contains(where: { $0 == "[" || $0 == "]" || $0 == "*" || $0 == "?" || $0 == "{" || $0 == "}" || $0 == "(" || $0 == ")" })
        return PromptWord0Info(isBracket: word.hasPrefix("["), isDoubleBracket: word.hasPrefix("[["), isDash: word.hasPrefix("-"), hasEq: u.contains("="), isHash: word.hasPrefix("#"), hasGlob: hasGlob, isUserAtHost: ShellLineState.isUserAtHostWord(word), isPath: isPath, isCmd: TerminalCommandDangerAnalyzer.isCommandOrWrapperToken(word), isCommonCmd: commonNonPromptWords.contains(lower), hasLetter: u.contains(where: { $0.properties.isAlphabetic }), lower: lower)
    }

    private static func isValidPromptPrefix(w0: PromptWord0Info?, wordCount: Int, sawDashWord: Bool, sawOtherCmdWord: Bool, sawOtherEqWord: Bool, sawOtherHashWord: Bool, openBr: Int, closeBr: Int, marker: UnicodeScalar, prev: UnicodeScalar?, nextIsEOL: Bool, isPctWord: Bool, allowBareHash: Bool) -> PromptKind? {
        guard let w = w0 else { return (marker != "#" || allowBareHash) ? .strong : nil }
        guard !sawDashWord, !w.isCmd, !w.hasEq, !w.isHash else { return nil }
        if w.isBracket { return (prev == "]" && openBr == 1 && closeBr == 1 && w.isUserAtHost && !w.isDoubleBracket) ? .strong : nil }
        if w.hasGlob { return nil }
        if wordCount == 1 && prev != " " && prev != "\t" {
            if w.isDash || w.isCommonCmd || isPctWord { return nil }
            return (w.isUserAtHost || w.isPath) ? .strong : (w.hasLetter ? .weakHost(w.lower) : nil)
        }
        if w.isUserAtHost { return .strong }; if w.isPath { return (marker != "#") ? .strong : nil }
        if wordCount == 2 && prev != " " && prev != "\t" && (marker == "%" || marker == "$" || marker == "#") { return (w.isDash || w.isCommonCmd || isPctWord || !w.hasLetter) ? nil : .weakHost(w.lower) }
        if marker == "❯" || marker == "➜" { return (w.hasLetter && !w.isDash && !w.isCommonCmd && !nextIsEOL && !sawOtherCmdWord && !sawOtherEqWord && !sawOtherHashWord) ? .weakUnicode : nil }
        return nil
    }

    private static func skipHorizWS(_ u: String.UnicodeScalarView, from idx: String.Index) -> String.Index {
        var end = idx; while end < u.endIndex && (u[end] == " " || u[end] == "\t") { end = u.index(after: end) }; return end
    }

    private static func promptSuffixOffsets(in line: String, allowBareHash: Bool) -> (offsets: [String.Index], kind: PromptKind, overflow: Bool) {
        let u = line.unicodeScalars; var i = u.startIndex, prev: UnicodeScalar? = nil
        guard i < u.endIndex, u[i] != " ", u[i] != "\t" else { return ([], .strong, false) }
        var w0Start: String.Index? = nil, w0Info: PromptWord0Info? = nil, curWordStart: String.Index? = nil, wordCount = 0, inWord = false, sawDashWord = false
        var sawOtherCmdWord = false, sawOtherEqWord = false, sawOtherHashWord = false, openBr = 0, closeBr = 0, curWordOnlyNum = true, curWordHasApos = false, prevWasAlphaNum = false
        let w0IsBracket = line.hasPrefix("[") && !line.hasPrefix("[["), lineStartsAsPath = line.hasPrefix("~/") || (line.hasPrefix("/") && !["/bin/", "/usr/bin/", "/sbin/", "/usr/sbin/"].contains(where: { line.hasPrefix($0) }))
        var w0AtState = 0, offsets: [String.Index] = [], numPctOffsets: [String.Index] = []
        var lineKind: PromptKind = .strong, hasOffsetKind = false, numPctOverflow = false, sawCmdAfterNumPct = false

        func recordKind(_ k: PromptKind) { if !hasOffsetKind || k == .strong { lineKind = k; hasOffsetKind = true } }
        func recordOtherWord(_ w: Substring) {
            if w.hasPrefix("#") { sawOtherHashWord = true }; if w.unicodeScalars.contains("=") { sawOtherEqWord = true }
            if TerminalCommandDangerAnalyzer.isCommandOrWrapperToken(w) { sawOtherCmdWord = true; if !numPctOffsets.isEmpty && offsets.isEmpty { sawCmdAfterNumPct = true } }
        }

        while i < u.endIndex {
            let s = u[i], next = u.index(after: i), isDelimAfter = next == u.endIndex || u[next] == " " || u[next] == "\t"
            if s == "'" {
                let prevOK = prevWasAlphaNum, nextOK: Bool = { guard next < u.endIndex else { return false }; let ngc = u[next].properties.generalCategory; return ngc != .nonspacingMark && ngc != .spacingMark && ngc != .enclosingMark && u[next].properties.isAlphabetic }()
                let isHost = wordCount == 1 ? (w0AtState >= 2) : (w0Info?.isUserAtHost == true), isPath1 = wordCount == 1 && lineStartsAsPath, isBracket = wordCount == 1 ? w0IsBracket : (w0Info?.isBracket == true)
                let isMarkerNext = next < u.endIndex && (u[next] == "%" || u[next] == "$" || u[next] == "#" || u[next] == "❯" || u[next] == "➜" || (isBracket && u[next] == "]"))
                if !(offsets.isEmpty && inWord && prevOK && (isHost || isPath1) && (nextOK || isDelimAfter || isMarkerNext)) { break }
                curWordHasApos = true
            } else if s == "\"" || s == "`" || s == ";" || s == "|" || s == "&" || s == "<" || s == ">" || s == "\\" { break }

            if s == "#" && !inWord {
                if i == u.startIndex { if allowBareHash && isDelimAfter { offsets.append(skipHorizWS(u, from: next)); recordKind(.strong) }; break }
                if !offsets.isEmpty { break }
                if !numPctOffsets.isEmpty && !isDelimAfter { let nx = u[next]; if !(nx >= "0" && nx <= "9") { break } }
                if isDelimAfter {
                    if let k = isValidPromptPrefix(w0: w0Info, wordCount: wordCount, sawDashWord: sawDashWord, sawOtherCmdWord: sawOtherCmdWord, sawOtherEqWord: sawOtherEqWord, sawOtherHashWord: sawOtherHashWord, openBr: openBr, closeBr: closeBr, marker: s, prev: prev, nextIsEOL: next == u.endIndex, isPctWord: false, allowBareHash: allowBareHash) {
                        offsets.append(skipHorizWS(u, from: next)); recordKind(k)
                    }; break
                }
            }

            if (s == "%" || s == "$" || s == "#" || s == "❯" || s == "➜") && isDelimAfter {
                let info = w0Info ?? w0Start.map { classifyWord0(line[$0..<i]) }
                let aposMarkerOK = !(inWord && curWordHasApos) || (info?.isUserAtHost == true && (info?.isBracket != true || prev == "]")) || (wordCount == 1 && info?.isPath == true)
                if aposMarkerOK {
                    var otherCmd = sawOtherCmdWord, otherEq = sawOtherEqWord, otherHash = sawOtherHashWord
                    if inWord && wordCount >= 2, let st = curWordStart {
                        let cur = line[st..<i]; if cur.hasPrefix("#") { otherHash = true }; if cur.unicodeScalars.contains("=") { otherEq = true }; if TerminalCommandDangerAnalyzer.isCommandOrWrapperToken(cur) { otherCmd = true }
                    }
                    let isPct = s == "%" && prev != " " && prev != "\t" && curWordOnlyNum && (curWordStart.map { ShellLineState.isPercentageWord(line[$0..<i]) } ?? false)
                    if let k = isValidPromptPrefix(w0: info, wordCount: wordCount, sawDashWord: sawDashWord, sawOtherCmdWord: otherCmd, sawOtherEqWord: otherEq, sawOtherHashWord: otherHash, openBr: openBr, closeBr: closeBr, marker: s, prev: prev, nextIsEOL: next == u.endIndex, isPctWord: isPct, allowBareHash: allowBareHash) {
                        let end = skipHorizWS(u, from: next)
                        if isPct { if numPctOffsets.count < 8 { numPctOffsets.append(end) } else { numPctOverflow = true } }
                        else { offsets.append(end); recordKind(k); if offsets.count > 8 { return ([], .strong, true) } }
                    }
                }
            }

            if s == "[" { openBr += 1 } else if s == "]" { closeBr += 1 }
            if s == " " || s == "\t" {
                if inWord {
                    if wordCount == 1 && w0Info == nil, let st = w0Start { w0Info = classifyWord0(line[st..<i]) }
                    else if wordCount >= 2, let st = curWordStart { recordOtherWord(line[st..<i]) }
                    inWord = false; prevWasAlphaNum = false
                }
            } else {
                if !inWord {
                    wordCount += 1; inWord = true; curWordStart = i; curWordOnlyNum = true; curWordHasApos = false
                    if wordCount == 1 { w0Start = i } else if s == "-" { sawDashWord = true }
                }
                if !((s >= "0" && s <= "9") || s == ".") { curWordOnlyNum = false }
                let gc = s.properties.generalCategory
                if gc != .nonspacingMark && gc != .spacingMark && gc != .enclosingMark { prevWasAlphaNum = s.properties.isAlphabetic || (s >= "0" && s <= "9") }
                if wordCount == 1 && w0AtState >= 0 {
                    if w0AtState == 0 { if s == "@" { w0AtState = (w0Start.map { i > $0 } ?? false) ? 1 : -1 } else if s == "/" || s == "~" || s == "=" || s == ":" { w0AtState = -1 } }
                    else if w0AtState == 1 { w0AtState = (s == "/" || s == "~" || s == "=" || s == "@" || s == ":") ? -1 : 2 }
                    else if w0AtState == 2 { if s == ":" { w0AtState = 3 } else if s == "/" || s == "~" || s == "=" || s == "@" { w0AtState = -1 } }
                }
            }
            prev = s; i = next
        }

        if !offsets.isEmpty {
            if sawCmdAfterNumPct { return (numPctOverflow || (numPctOffsets.count + offsets.count) > 8) ? ([], .strong, true) : (numPctOffsets + offsets, lineKind, false) }
            return (offsets, lineKind, false)
        }
        return numPctOverflow ? ([], .strong, true) : (numPctOffsets, .strong, false)
    }

    private static func extractPass(lines: [String], droppedLines: [String], stripPS2InState: Bool, normText: String, effectiveAppend: String, allowHeredocParenClose: Bool, treatHashAsComment: Bool) -> (candidates: [String], endedOpen: Bool, failClosed: Bool, usedHeredocParenClose: Bool, sawHashComment: Bool, completedPrompt: Bool) {
        var state = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment), stateBeforeLast: ShellLineState? = nil
        var lastPromptOffset: String.Index? = nil, lastAllowContr = false, lastLineWasPrompt = false
        var lastPromptEverClosed = false, lastPromptClosedBeforeLast = false
        var wasOpenBeforeLast = false, openedFromNonPromptBeforeLast = false, scannedBeforeLast = false, prevStartBeforeLast: Int? = nil, preRootKindBeforeLast: ShellLineState.FrameKind? = nil
        var hadHeredocBeforeLast = false, rescueStartLine: Int? = nil, rescueCompletedBodies: [Range<Int>] = [], skipOpenStartLine: Int? = nil, skipOpenStartBeforeLast: Int? = nil
        var lastLineClosedCandidates: [String] = [], pendingEntries: [PendingEntry] = [], pendingEntriesBeforeLast: [PendingEntry] = [], lastRescuedEnd = 0
        var inPromptCmd = true, sawNonPromptLine = false, openedFromNonPrompt = false, firstPromptWasWeakAfterNonPrompt = false, sessionKind: PromptKind? = nil
        var validPrompts: [(idx: Int, offsets: [String.Index])] = [], altHistory: [(kind: PromptKind, idx: Int, offsets: [String.Index], endCap: Int?, minEnd: Int)] = []
        var preWeakAltHistory: [(kind: PromptKind, idx: Int, offsets: [String.Index], endCap: Int?, minEnd: Int)] = [], preWeakClosedPending: [(kind: PromptKind, idx: Int, offsets: [String.Index], closedAt: Int, endCap: Int)] = []
        var latestByKind: [PromptKind: EpochIdx] = [:]; latestByKind.reserveCapacity(lines.count + 1)
        var curEpoch = 0, preWeakEpoch = -1, preWeakMinIdx = 0, altMinIdx = 0, rescueUsedHeredocParenClose = false, rescueSawHashComment = false; var hdCloserIndex: HeredocCloserIndex? = nil; var outerHeredocSkipUntil = 0, outerCont: ShellLineState? = nil

        func isConsistentPrompt(_ kind: PromptKind) -> Bool { switch kind { case .strong: return true; case .weakHost(let h): return sessionKind == nil || sessionKind == .weakHost(h); case .weakUnicode: return sessionKind == nil || sessionKind == .weakUnicode } }
        func isConfirmedSessionPrompt(_ kind: PromptKind) -> Bool { kind == .strong || (sessionKind != nil && sessionKind == kind) }
        func isUnclosed(_ text: String) -> Bool { ShellLineState.hasUnclosedQuoteOrHeredoc(text, allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment) }
        func isOpen(_ text: String) -> Bool { ShellLineState.isOpenAfter(text, allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment) }
        func isEverBalanced(_ text: String) -> Bool { ShellLineState.everBalancedLexeme(text, allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment) }
        func isEverFullyClosed(_ text: String) -> Bool { ShellLineState.everFullyClosed(text, allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment) }
        func probeCloseOK(_ text: String, relClose: Int, kind: ShellLineState.PreExistingCloseKind) -> Bool { ShellLineState.probeCloseOK(text, relClose: relClose, kind: kind, allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment) }
        var cmdLineCache: [Int: Bool] = [:]
        func isShellCmdLine(_ lineIdx: Int) -> Bool { if let c = cmdLineCache[lineIdx] { return c }; let v = lineIdx >= 0 && lineIdx < lines.count && ShellLineState.looksLikeShellCommandOpener(lines[lineIdx]); cmdLineCache[lineIdx] = v; return v }
        func onPendingClosed(kind: PromptKind, idx: Int, pruneBefore: Int = Int.max) {
            let conf = isConfirmedSessionPrompt(kind)
            if pruneBefore >= 0 { pendingEntries.removeAll { $0.addedAtLine < pruneBefore && ($0.firstClosedLine ?? Int.max) < idx && (conf || $0.kind == kind) && !$0.states.contains(where: { $0.overflow || $0.hasUnclosedLexeme || $0.isOpen }) } }
            if preWeakEpoch >= 0 {
                if kind == .strong { preWeakMinIdx = max(preWeakMinIdx, idx); preWeakClosedPending.removeAll { $0.closedAt < idx } }
                else { preWeakClosedPending.removeAll { $0.kind == kind && $0.closedAt < idx }; if let prev = latestByKind[kind], prev.epoch == preWeakEpoch && prev.idx < idx { latestByKind[kind] = EpochIdx(epoch: -1, idx: -1) } }
            }
            if conf { altMinIdx = max(altMinIdx, idx) }
            else if let prev = latestByKind[kind], prev.epoch == curEpoch && prev.idx < idx { latestByKind[kind] = EpochIdx(epoch: -1, idx: -1) }
        }
        func advancePending(_ line: String, lineIdx: Int, deferClose: Bool = false) -> Bool {
            let eff = stripPS2InState ? (ShellLineState.stripPS2Prompt(line) ?? line) : line; var closedNow: [(PromptKind, Int, Int)] = []
            for j in pendingEntries.indices where pendingEntries[j].addedAtLine != lineIdx && pendingEntries[j].firstClosedLine == nil {
                let prevClosed = pendingEntries[j].states.filter { !$0.overflow && !$0.hasUnclosedLexeme }.count
                for k in pendingEntries[j].states.indices where !pendingEntries[j].states[k].overflow { pendingEntries[j].states[k].advance(line: eff) }
                if pendingEntries[j].states.contains(where: { $0.overflow }) { return true }
                let nowClosed = pendingEntries[j].states.filter { !$0.overflow && !$0.hasUnclosedLexeme }.count
                if nowClosed > 0 { pendingEntries[j].everBalanced = true }
                if !pendingEntries[j].states.contains(where: { $0.overflow || $0.hasUnclosedLexeme || $0.isOpen }) && pendingEntries[j].firstClosedLine == nil { pendingEntries[j].firstClosedLine = lineIdx; if !deferClose { closedNow.append((pendingEntries[j].kind, pendingEntries[j].idx, pendingEntries[j].addedAtLine)) } }
                if nowClosed > prevClosed && pendingEntries[j].afterValidPrompt { pendingEntries[j].closedAfterValidPrompt = true }
            }
            for (k, i, a) in closedNow { onPendingClosed(kind: k, idx: i, pruneBefore: a) }; return false
        }
        func addPending(kind: PromptKind, idx: Int, offsets: [String.Index], addedAtLine: Int, states: [ShellLineState], everBalanced: Bool, firstClosedLine: Int?) -> Bool {
            if pendingEntries.contains(where: { $0.idx == idx }) { return false }
            if firstClosedLine != nil && !(addedAtLine == lines.count - 1 && !normText.isEmpty && droppedLines.isEmpty) { onPendingClosed(kind: kind, idx: idx, pruneBefore: addedAtLine) }
            guard pendingEntries.count < 8 else { return true }
            pendingEntries.append(PendingEntry(kind: kind, idx: idx, offsets: offsets, addedAtLine: addedAtLine, states: states, everBalanced: everBalanced, firstClosedLine: firstClosedLine, afterValidPrompt: false, closedAfterValidPrompt: false)); return false
        }
        func pruneAfterValidPrompt(on line: String, allowBareHash: Bool, maxUTF8Offset: Int = Int.max) -> Bool {
            guard pendingEntries.contains(where: { $0.afterValidPrompt && !$0.states.contains(where: { $0.overflow || $0.hasUnclosedLexeme || $0.isOpen }) }) else { return false }
            let pScan = promptSuffixOffsets(in: line, allowBareHash: allowBareHash); if pScan.overflow { return true }
            if !pScan.offsets.isEmpty && isConsistentPrompt(pScan.kind) && pScan.offsets.contains(where: { line.utf8.distance(from: line.startIndex, to: $0) <= maxUTF8Offset }) { pendingEntries.removeAll { $0.afterValidPrompt && !$0.states.contains(where: { $0.overflow || $0.hasUnclosedLexeme || $0.isOpen }) } }; return false
        }
        func recordAlt(kind: PromptKind, idx: Int, offsets: [String.Index], clearOnConsistent: Bool, preserveAddedAt: Int = -1, endCap: Int? = nil, minEnd: Int = 0) {
            if clearOnConsistent && kind == .strong { preWeakAltHistory.removeAll(keepingCapacity: true); preWeakClosedPending.removeAll(keepingCapacity: true); preWeakEpoch = -1; preWeakMinIdx = 0 }
            if clearOnConsistent && isConfirmedSessionPrompt(kind) { altHistory.removeAll(keepingCapacity: true); altMinIdx = 0; pendingEntries.removeAll { $0.addedAtLine != preserveAddedAt && ($0.firstClosedLine ?? Int.max) < idx && !$0.states.contains(where: { $0.overflow || $0.hasUnclosedLexeme || $0.isOpen }) }; curEpoch += 1 }
            latestByKind[kind] = EpochIdx(epoch: curEpoch, idx: idx); altHistory.append((kind, idx, offsets, endCap, minEnd))
        }
        func rescuePrompts(scanFrom: Int, scanEnd: Int, innerBodies: [Range<Int>], midLines: [String], closeLine: String, effCheckOff: Int, closeKind: ShellLineState.PreExistingCloseKind, sameQuoteFlip: Bool, tailAfterClose: [String], recordMain: Bool = false, closeSupersedeKind: PromptKind? = nil, closeHasPrompt: Bool = false, addLineIdx: Int = -1) -> (rescued: Bool, addedImm: Bool, overflow: Bool, closeInHeredoc: Bool) {
            func initSt(_ offs: [String.Index], _ li: Int) -> [ShellLineState] { offs.map { off in var s = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment); s.advance(line: String(lines[li][off...])); return s } }
            var compIdx = 0
            var openConf: (kind: PromptKind, idx: Int, offsets: [String.Index], states: [ShellLineState])? = nil, closedConf: (kind: PromptKind, idx: Int, offsets: [String.Index], closedAt: Int, endCap: Int?)? = nil
            var openWeaks: [(kind: PromptKind, idx: Int, offsets: [String.Index], states: [ShellLineState])] = []
            var closedWeaks: [(kind: PromptKind, idx: Int, offsets: [String.Index], closedAt: Int, endCap: Int?)] = [], latestClosedWeak: [PromptKind: EpochIdx] = [:], cwEpoch = 0, uncappedClosedFrom = 0; latestClosedWeak.reserveCapacity(max(0, scanEnd - scanFrom))
            func advOpenConf(_ li: Int) -> Bool {
                guard var oc = openConf else { return false }; openConf = nil
                let ef = stripPS2InState ? (ShellLineState.stripPS2Prompt(lines[li]) ?? lines[li]) : lines[li]
                for k in oc.states.indices where !oc.states[k].overflow { oc.states[k].advance(line: ef) }
                if oc.states.contains(where: { $0.overflow }) { return true }
                if !oc.states.contains(where: { $0.hasUnclosedLexeme || $0.isOpen }) { closedConf = (oc.kind, oc.idx, oc.offsets, li, nil) } else { openConf = oc }
                return false
            }
            func advOpenWeaks(_ li: Int, skipIdx: Int = -1) -> Bool {
                let ef = stripPS2InState ? (ShellLineState.stripPS2Prompt(lines[li]) ?? lines[li]) : lines[li]; var wj = 0
                while wj < openWeaks.count {
                    if openWeaks[wj].idx == skipIdx { wj += 1; continue }
                    for k in openWeaks[wj].states.indices where !openWeaks[wj].states[k].overflow { openWeaks[wj].states[k].advance(line: ef) }
                    if openWeaks[wj].states.contains(where: { $0.overflow }) { return true }
                    if !openWeaks[wj].states.contains(where: { $0.hasUnclosedLexeme || $0.isOpen }) {
                        let w = openWeaks.remove(at: wj); closedWeaks.append((w.kind, w.idx, w.offsets, li, nil)); latestClosedWeak[w.kind] = EpochIdx(epoch: cwEpoch, idx: w.idx)
                    } else { wj += 1 }
                }; return false
            }
            var bodySt = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment), weakCont: ShellLineState? = nil, bCompIdx = 0, bodyFromUnprompted = false
            for rIdx in scanFrom..<scanEnd {
                while bCompIdx < innerBodies.count && innerBodies[bCompIdx].upperBound <= rIdx { bCompIdx += 1 }
                let ef = stripPS2InState ? (ShellLineState.stripPS2Prompt(lines[rIdx]) ?? lines[rIdx]) : lines[rIdx]
                let inInner = bCompIdx < innerBodies.count && innerBodies[bCompIdx].contains(rIdx), needReset = bodyFromUnprompted && bodySt.hasUnclosedLexeme && !HeredocCloserIndex.isInQuoteFrame(bodySt) && !bodySt.backslashContinues && !bodySt.hasPendingHeredoc
                let rScan: (offsets: [String.Index], kind: PromptKind, overflow: Bool) = (inInner || !(needReset || !(bodySt.hasUnclosedLexeme || bodySt.backslashContinues))) ? ([], .strong, false) : promptSuffixOffsets(in: lines[rIdx], allowBareHash: rIdx == 0); if rScan.overflow { return (false, false, true, false) }
                let isPrompt = !rScan.offsets.isEmpty && (isConsistentPrompt(rScan.kind) || rIdx > (validPrompts.last?.idx ?? -1)); if needReset { HeredocCloserIndex.resetUnpromptedBodyIfDisallowed(ef: ef, isCmdLine: !inInner && !isPrompt && isShellCmdLine(rIdx), isPrompt: isPrompt, bodyFromUnprompted: &bodyFromUnprompted, bodySt: &bodySt, sawHashComment: &rescueSawHashComment, usedHeredocParenClose: &rescueUsedHeredocParenClose) }
                if bodySt.hasUnclosedLexeme || bodySt.backslashContinues { weakCont = nil; if HeredocCloserIndex.advanceOpenBody(ef: ef, lineIdx: rIdx, bodyFromUnprompted: &bodyFromUnprompted, bodySt: &bodySt, sawHashComment: &rescueSawHashComment, usedHeredocParenClose: &rescueUsedHeredocParenClose, index: &hdCloserIndex, makeIndex: { HeredocCloserIndex(lines: lines, droppedLines: droppedLines, normText: normText, stripPS2InState: stripPS2InState) }) { return (false, false, true, false) } } else {
                    if isPrompt {
                        weakCont = nil
                        if isConfirmedSessionPrompt(rScan.kind) { bodyFromUnprompted = false; bodySt.advance(line: String(lines[rIdx][rScan.offsets[0]...]), lineIdx: rIdx) }
                        else {
                            var tmp = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment)
                            tmp.advance(line: String(lines[rIdx][rScan.offsets[0]...]), lineIdx: rIdx); if tmp.overflow { return (false, false, true, false) }
                            if tmp.sawHashComment { rescueSawHashComment = true }
                            if tmp.hasPendingHeredoc { if bodySt.usedHeredocParenClose { rescueUsedHeredocParenClose = true }; if bodySt.sawHashComment { rescueSawHashComment = true }; let prev = bodySt.completedLexemeBodies; bodySt = tmp; bodySt.completedLexemeBodies = prev; bodyFromUnprompted = true }
                            else { let ck = HeredocCloserIndex.canKeepContState(tmp, afterLineIdx: rIdx, index: &hdCloserIndex, makeIndex: { HeredocCloserIndex(lines: lines, droppedLines: droppedLines, normText: normText, stripPS2InState: stripPS2InState) }); if ck.overflow { return (false, false, true, false) }; if ck.keep { weakCont = tmp } }
                        }
                    } else if weakCont != nil { if HeredocCloserIndex.advanceWeakCont(ef: ef, lineIdx: rIdx, isCmdLine: !inInner && rScan.offsets.isEmpty && isShellCmdLine(rIdx), hasHDStart: !inInner && rScan.offsets.isEmpty && HeredocCloserIndex.hasHeredocStart(ef), weakCont: &weakCont, bodySt: &bodySt, bodyFromUnprompted: &bodyFromUnprompted, sawHashComment: &rescueSawHashComment, usedHeredocParenClose: &rescueUsedHeredocParenClose, index: &hdCloserIndex, makeIndex: { HeredocCloserIndex(lines: lines, droppedLines: droppedLines, normText: normText, stripPS2InState: stripPS2InState) }) { return (false, false, true, false) } } else if !inInner && rScan.offsets.isEmpty && (isShellCmdLine(rIdx) || HeredocCloserIndex.hasHeredocStart(ef)) { if HeredocCloserIndex.advanceUnpromptedBody(ef: ef, lineIdx: rIdx, allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment, bodySt: &bodySt, bodyFromUnprompted: &bodyFromUnprompted, sawHashComment: &rescueSawHashComment, usedHeredocParenClose: &rescueUsedHeredocParenClose, index: &hdCloserIndex, makeIndex: { HeredocCloserIndex(lines: lines, droppedLines: droppedLines, normText: normText, stripPS2InState: stripPS2InState) }) { return (false, false, true, false) } }
                }
                if bodySt.overflow { return (false, false, true, false) }
            }
            let preHD = bodySt.activeHeredocs.count, preHDStart = bodySt.activeHeredocStartLine; var closeInHeredoc = false; if preHD > 0 || (!closeHasPrompt && bodySt.hasUnclosedLexeme) {
                for (mi, ml) in midLines.enumerated() where bodySt.hasUnclosedLexeme { if bodyFromUnprompted && !HeredocCloserIndex.isInQuoteFrame(bodySt) && !bodySt.backslashContinues && !bodySt.hasPendingHeredoc { let mScan = promptSuffixOffsets(in: ml, allowBareHash: false); if mScan.overflow { return (false, false, true, false) }; let mIsP = !mScan.offsets.isEmpty && (isConsistentPrompt(mScan.kind) || (scanEnd + mi) > (validPrompts.last?.idx ?? -1)); HeredocCloserIndex.resetUnpromptedBodyIfDisallowed(ef: ml, isCmdLine: !mIsP && ShellLineState.looksLikeShellCommandOpener(ml), isPrompt: mIsP, bodyFromUnprompted: &bodyFromUnprompted, bodySt: &bodySt, sawHashComment: &rescueSawHashComment, usedHeredocParenClose: &rescueUsedHeredocParenClose); if !bodySt.hasUnclosedLexeme { break } }; bodySt.advance(line: ml, lineIdx: scanEnd + mi); if bodySt.overflow { return (false, false, true, false) } }
                if bodySt.hasUnclosedLexeme { HeredocCloserIndex.resetUnpromptedBodyIfDisallowed(ef: closeLine, isCmdLine: !closeHasPrompt && ShellLineState.looksLikeShellCommandOpener(closeLine), isPrompt: closeHasPrompt, bodyFromUnprompted: &bodyFromUnprompted, bodySt: &bodySt, sawHashComment: &rescueSawHashComment, usedHeredocParenClose: &rescueUsedHeredocParenClose) }; if bodySt.hasUnclosedLexeme { bodySt.advance(line: closeLine, lineIdx: scanEnd + midLines.count); if bodySt.overflow { return (false, false, true, false) }; if preHD > 0 && (bodySt.activeHeredocs.count < preHD || bodySt.activeHeredocStartLine != preHDStart) { closeInHeredoc = true } }
            }
            var localBodies = bodySt.completedLexemeBodies; var localCompIdx = 0
            if bodySt.hasPendingHeredoc { let ext = HeredocCloserIndex.extendActiveHeredocBody(bodySt: &bodySt, localBodies: &localBodies, scanEnd: scanEnd, midCount: midLines.count, closeLine: closeLine, tailAfterClose: tailAfterClose, recordMain: recordMain, addLineIdx: addLineIdx, stripPS2InState: stripPS2InState, index: &hdCloserIndex, makeIndex: { HeredocCloserIndex(lines: lines, droppedLines: droppedLines, normText: normText, stripPS2InState: stripPS2InState) }); if ext.overflow { return (false, false, true, false) }; if ext.usedParenClose { rescueUsedHeredocParenClose = true }; if let cLine = ext.closeLine { outerHeredocSkipUntil = max(outerHeredocSkipUntil, cLine + 1); if preHD > 0 { closeInHeredoc = true } } }
            if bodySt.usedHeredocParenClose { rescueUsedHeredocParenClose = true }; if bodySt.sawHashComment { rescueSawHashComment = true }; if recordMain && (outerHeredocSkipUntil > addLineIdx || closeInHeredoc) && bodySt.activeHeredocs.isEmpty { let ck = HeredocCloserIndex.canKeepContState(bodySt, afterLineIdx: max(addLineIdx, outerHeredocSkipUntil - 1), index: &hdCloserIndex, makeIndex: { HeredocCloserIndex(lines: lines, droppedLines: droppedLines, normText: normText, stripPS2InState: stripPS2InState) }); if ck.overflow { return (false, false, true, false) }; if ck.keep { outerCont = bodySt } }
            for rIdx in scanFrom..<scanEnd {
                while compIdx < innerBodies.count && innerBodies[compIdx].upperBound <= rIdx { compIdx += 1 }
                while localCompIdx < localBodies.count && localBodies[localCompIdx].upperBound <= rIdx { localCompIdx += 1 }
                if (compIdx < innerBodies.count && innerBodies[compIdx].contains(rIdx)) || (localCompIdx < localBodies.count && localBodies[localCompIdx].contains(rIdx)) { if advOpenConf(rIdx) || advOpenWeaks(rIdx) { return (false, false, true, false) }; continue }
                let confOpen = openConf != nil; var skipConf = false, skipW = -1
                if !confOpen || !closedWeaks.isEmpty {
                    let rScan = promptSuffixOffsets(in: lines[rIdx], allowBareHash: rIdx == 0); if rScan.overflow { return (false, false, true, false) }
                    if !rScan.offsets.isEmpty && (isConsistentPrompt(rScan.kind) || rIdx > (validPrompts.last?.idx ?? -1)) {
                        if isConfirmedSessionPrompt(rScan.kind) {
                            if !confOpen {
                                let cst = initSt(rScan.offsets, rIdx); if cst.contains(where: { $0.overflow }) { return (false, false, true, false) }
                                if cst.contains(where: { $0.hasUnclosedLexeme || $0.isOpen }) { openConf = (rScan.kind, rIdx, rScan.offsets, cst); closedConf = nil; skipConf = true }
                                else { closedConf = (rScan.kind, rIdx, rScan.offsets, rIdx, nil) }
                            }
                            closedWeaks.removeAll(keepingCapacity: true); cwEpoch += 1; uncappedClosedFrom = 0
                        } else if !confOpen {
                            if closedConf != nil && closedConf!.endCap == nil { closedConf!.endCap = rIdx }
                            while uncappedClosedFrom < closedWeaks.count { closedWeaks[uncappedClosedFrom].endCap = rIdx; uncappedClosedFrom += 1 }
                            if !openWeaks.contains(where: { $0.kind == rScan.kind }) {
                                let wst = initSt(rScan.offsets, rIdx); if wst.contains(where: { $0.overflow }) { return (false, false, true, false) }
                                if wst.contains(where: { $0.hasUnclosedLexeme || $0.isOpen }) {
                                    guard openWeaks.count < 8 else { return (false, false, true, false) }
                                    openWeaks.append((rScan.kind, rIdx, rScan.offsets, wst)); skipW = rIdx; latestClosedWeak[rScan.kind] = EpochIdx(epoch: cwEpoch, idx: rIdx)
                                } else { closedWeaks.append((rScan.kind, rIdx, rScan.offsets, rIdx, nil)); latestClosedWeak[rScan.kind] = EpochIdx(epoch: cwEpoch, idx: rIdx) }
                            }
                        }
                    }
                }
                if (!skipConf && advOpenConf(rIdx)) || advOpenWeaks(rIdx, skipIdx: skipW) { return (false, false, true, false) }
            }
            var ordered: [((kind: PromptKind, idx: Int, offsets: [String.Index]), [ShellLineState])] = (openConf.map { [((kind: $0.kind, idx: $0.idx, offsets: $0.offsets), $0.states)] } ?? []) + openWeaks.map { ((kind: $0.kind, idx: $0.idx, offsets: $0.offsets), $0.states) }
            ordered.sort(by: { $0.0.idx < $1.0.idx }); openConf = nil; openWeaks = []
            let effCloseSuper = closeInHeredoc ? nil : closeSupersedeKind, effClosePrompt = closeHasPrompt && !closeInHeredoc, closeIsConf = effCloseSuper.map(isConfirmedSessionPrompt) ?? false
            func closeSupersedesClosed(_ k: PromptKind) -> Bool { closeIsConf || (effCloseSuper != nil && effCloseSuper == k) }
            var survivingCW: [(kind: PromptKind, idx: Int, offsets: [String.Index], closedAt: Int, endCap: Int?)] = []
            if !closeIsConf && !closedWeaks.isEmpty { var bucket = [Int](repeating: -1, count: max(0, scanEnd - scanFrom)); for (wi, w) in closedWeaks.enumerated() where latestClosedWeak[w.kind] == EpochIdx(epoch: cwEpoch, idx: w.idx) && !closeSupersedesClosed(w.kind) { bucket[w.idx - scanFrom] = wi }; for wi in bucket where wi >= 0 { survivingCW.append(closedWeaks[wi]) } }
            var didRescued = false, didImm = false, rescuedImm: [(kind: PromptKind, idx: Int, offsets: [String.Index], endCap: Int?, minEnd: Int)] = []
            if let cc = closedConf, !closeSupersedesClosed(cc.kind) {
                didRescued = true
                if recordMain { didImm = true; rescuedImm.append((cc.kind, cc.idx, cc.offsets, cc.endCap ?? (effClosePrompt ? addLineIdx : nil), cc.closedAt > cc.idx ? (cc.closedAt + 1) : 0)) }
                else if let cap = cc.endCap ?? (effClosePrompt ? addLineIdx : nil) { onPendingClosed(kind: cc.kind, idx: cc.idx); let hi = max(cc.idx + 1, min(max(cap, cc.closedAt + 1), lines.count)); lastLineClosedCandidates.append(contentsOf: ShellLineState.appendTailCandidates(cc.offsets.map { String(lines[cc.idx][$0...]) }, tailLines: Array(lines[(cc.idx + 1)..<hi]), suffix: "")) }
                else { onPendingClosed(kind: cc.kind, idx: cc.idx); lastLineClosedCandidates.append(contentsOf: ShellLineState.appendTailCandidates(cc.offsets.map { String(lines[cc.idx][$0...]) }, tailLines: Array(lines[(cc.idx + 1)...]), suffix: effectiveAppend)) }
            }
            while !ordered.isEmpty {
                var (entry, st) = ordered.removeFirst()
                for ml in midLines { for k in st.indices where !st[k].overflow { st[k].advance(line: ml) } }
                let wasOpenBeforeClose = st.contains { $0.overflow || $0.hasUnclosedLexeme || $0.isOpen }, closeSuper = closeSupersedesClosed(entry.kind)
                if closeSuper && !wasOpenBeforeClose { continue }
                let closedBeforeClose = !wasOpenBeforeClose; var anyOK = false
                let allowQuoteAtCmdPos = closeKind == .quote && st.contains(where: { s in guard !s.overflow && s.activeHeredocs.isEmpty else { return false }; switch s.frames.last?.kind { case nil, .cmdSub: return true; default: return false } })
                for k in st.indices where !st[k].overflow { st[k].probeScalarOffset = effCheckOff; st[k].advance(line: closeLine); st[k].probeScalarOffset = nil; if ShellLineState.probeAcceptsClose(st[k].probeEvent, kind: closeKind) || (wasOpenBeforeClose && (st[k].firstPreExistingClose.map { $0.scalarOffset < effCheckOff } == true)) { anyOK = true } }
                if st.contains(where: { $0.overflow }) { return (false, false, true, false) }
                guard anyOK || sameQuoteFlip || closedBeforeClose || allowQuoteAtCmdPos else { continue }
                if recordMain {
                    didRescued = true; let stillOpen = st.contains { $0.hasUnclosedLexeme || $0.isOpen }
                    if !closeSuper && (closedBeforeClose || !stillOpen) { didImm = true; rescuedImm.append((entry.kind, entry.idx, entry.offsets, (effClosePrompt && closedBeforeClose) ? addLineIdx : nil, wasOpenBeforeClose ? (addLineIdx + 1) : 0)) }
                    else if addPending(kind: entry.kind, idx: entry.idx, offsets: entry.offsets, addedAtLine: addLineIdx, states: st, everBalanced: closedBeforeClose || st.contains { !$0.hasUnclosedLexeme }, firstClosedLine: stillOpen ? nil : addLineIdx) { return (false, false, true, false) }
                    continue
                }
                var balanced = closedBeforeClose || st.contains { !$0.hasUnclosedLexeme }, fullyClosed = closedBeforeClose || !st.contains { $0.overflow || $0.hasUnclosedLexeme || $0.isOpen }
                for tl in tailAfterClose where !fullyClosed {
                    let ef = stripPS2InState ? (ShellLineState.stripPS2Prompt(tl) ?? tl) : tl
                    for k in st.indices where !st[k].overflow { st[k].advance(line: ef) }
                    if st.contains(where: { $0.overflow }) { return (false, false, true, false) }
                    if !balanced && st.contains(where: { !$0.hasUnclosedLexeme }) { balanced = true }; if !st.contains(where: { $0.overflow || $0.hasUnclosedLexeme || $0.isOpen }) { fullyClosed = true }
                }
                if balanced {
                    didRescued = true; if fullyClosed { onPendingClosed(kind: entry.kind, idx: entry.idx) }; let heads = entry.offsets.map { String(lines[entry.idx][$0...]) }
                    if effClosePrompt && !wasOpenBeforeClose { lastLineClosedCandidates.append(contentsOf: ShellLineState.appendTailCandidates(heads, tailLines: Array(lines[(entry.idx + 1)..<max(entry.idx + 1, min(addLineIdx, lines.count))]), suffix: "")) }
                    else { lastLineClosedCandidates.append(contentsOf: ShellLineState.appendTailCandidates(heads, tailLines: Array(lines[(entry.idx + 1)...]), suffix: effectiveAppend)) }
                }
            }
            if recordMain {
                if let maxConfIdx = rescuedImm.compactMap({ isConfirmedSessionPrompt($0.kind) ? $0.idx : nil }).max() {
                    if rescuedImm.contains(where: { $0.kind == .strong }) { preWeakAltHistory.removeAll(keepingCapacity: true); preWeakClosedPending.removeAll(keepingCapacity: true); preWeakEpoch = -1; preWeakMinIdx = 0 }
                    altHistory.removeAll(keepingCapacity: true); altMinIdx = 0; pendingEntries.removeAll { $0.addedAtLine != addLineIdx && ($0.firstClosedLine ?? Int.max) < maxConfIdx && !$0.states.contains(where: { $0.overflow || $0.hasUnclosedLexeme || $0.isOpen }) }; curEpoch += 1
                }
                rescuedImm.sort(by: { $0.idx < $1.idx }); var ci = 0, ri = 0
                while ci < survivingCW.count || ri < rescuedImm.count {
                    if ri >= rescuedImm.count || (ci < survivingCW.count && survivingCW[ci].idx < rescuedImm[ri].idx) { let w = survivingCW[ci]; ci += 1; didRescued = true; recordAlt(kind: w.kind, idx: w.idx, offsets: w.offsets, clearOnConsistent: false, endCap: w.endCap ?? (effClosePrompt ? addLineIdx : nil), minEnd: w.closedAt > w.idx ? (w.closedAt + 1) : 0) }
                    else { let r = rescuedImm[ri]; ri += 1; recordAlt(kind: r.kind, idx: r.idx, offsets: r.offsets, clearOnConsistent: false, endCap: r.endCap, minEnd: r.minEnd) }
                }
            } else {
                for w in survivingCW {
                    didRescued = true; onPendingClosed(kind: w.kind, idx: w.idx)
                    if let cap = w.endCap ?? (effClosePrompt ? addLineIdx : nil) { let hi = max(w.idx + 1, min(max(cap, w.closedAt + 1), lines.count)); lastLineClosedCandidates.append(contentsOf: ShellLineState.appendTailCandidates(w.offsets.map { String(lines[w.idx][$0...]) }, tailLines: Array(lines[(w.idx + 1)..<hi]), suffix: "")) }
                    else { lastLineClosedCandidates.append(contentsOf: ShellLineState.appendTailCandidates(w.offsets.map { String(lines[w.idx][$0...]) }, tailLines: Array(lines[(w.idx + 1)...]), suffix: effectiveAppend)) }
                }
            }
            return (didRescued, didImm, false, closeInHeredoc)
        }

        for idx in lines.indices {
            if state.overflow { return ([], true, true, false, false, false) }
            if idx == lines.count - 1 { stateBeforeLast = state; lastPromptClosedBeforeLast = lastPromptEverClosed; skipOpenStartBeforeLast = skipOpenStartLine }
            if idx < outerHeredocSkipUntil { if idx == lines.count - 1 { lastPromptOffset = nil; lastAllowContr = false; lastLineWasPrompt = false; pendingEntriesBeforeLast = pendingEntries.filter { $0.addedAtLine < idx } }; if advancePending(lines[idx], lineIdx: idx, deferClose: idx == lines.count - 1 && !normText.isEmpty && droppedLines.isEmpty) { return ([], true, true, false, false, false) }; continue }
            if state.isOpen {
                let scannedBefore = openedFromNonPrompt && state.frames.isEmpty && !state.hasPendingHeredoc
                let preHadHeredoc = !state.activeHeredocs.isEmpty, prevStart = state.currentOpenStartLine, preRootKind = state.frames.first?.kind
                if idx == lines.count - 1 { wasOpenBeforeLast = true; openedFromNonPromptBeforeLast = openedFromNonPrompt; scannedBeforeLast = scannedBefore; prevStartBeforeLast = prevStart; preRootKindBeforeLast = preRootKind; hadHeredocBeforeLast = preHadHeredoc }
                if scannedBefore {
                    let scan = promptSuffixOffsets(in: lines[idx], allowBareHash: idx == 0); if scan.overflow { return ([], true, true, false, false, false) }
                    if !scan.offsets.isEmpty { recordAlt(kind: scan.kind, idx: idx, offsets: scan.offsets, clearOnConsistent: true) }
                }
                let eff = stripPS2InState ? (ShellLineState.stripPS2Prompt(lines[idx]) ?? lines[idx]) : lines[idx]
                if idx == lines.count - 1 { lastPromptOffset = nil; lastAllowContr = false; lastLineWasPrompt = false }
                state.advance(line: eff, lineIdx: idx); inPromptCmd = state.isOpen
                if !state.isOpen { if !validPrompts.isEmpty { lastPromptEverClosed = true }; skipOpenStartLine = nil }
                var addedImm = false; let isLastCombined = idx == lines.count - 1 && !normText.isEmpty && droppedLines.isEmpty
                if !isLastCombined && openedFromNonPrompt && !scannedBefore && !preHadHeredoc, let close = state.firstPreExistingClose, (!state.isOpen || state.currentOpenStartLine != prevStart) {
                    let scan = promptSuffixOffsets(in: lines[idx], allowBareHash: idx == 0); if scan.overflow { return ([], true, true, false, false, false) }
                    let drop = lines[idx].utf8.count - eff.utf8.count
                    let firstOff = close.scalarOffset + drop, checkOff = (state.lastMatchingRootClose?.scalarOffset ?? close.scalarOffset) + drop
                    let nonCmdOpener = prevStart.map { $0 < lines.count && !isShellCmdLine($0) } == true
                    var imm: [String.Index] = [], pend: [String.Index] = []
                    if !scan.offsets.isEmpty {
                        for off in scan.offsets {
                            let offIdx = lines[idx].unicodeScalars.distance(from: lines[idx].unicodeScalars.startIndex, to: off)
                            if firstOff < offIdx { let suf = String(lines[idx][off...]); if !isUnclosed(suf + "\n") && !isOpen(suf + "\n") { imm.append(off) } else { pend.append(off) } }
                            else if nonCmdOpener && checkOff >= offIdx {
                                let suf = String(lines[idx][off...])
                                if probeCloseOK(suf, relClose: checkOff - offIdx, kind: close.kind) {
                                    if !isUnclosed(suf + "\n") && !isOpen(suf + "\n") { imm.append(off) } else { pend.append(off) }
                                }
                            }
                        }
                    }
                    if nonCmdOpener, let pStart = prevStart, pStart < lines.count {
                        let effCheckOff = state.lastMatchingRootClose?.scalarOffset ?? close.scalarOffset
                        let sameQuoteFlip = state.isOpen && state.frames.count == 1 && state.frames[0].kind == preRootKind && close.scalarOffset > 0
                        let scanFrom = max(pStart + 1, lastRescuedEnd); lastRescuedEnd = max(lastRescuedEnd, idx)
                        let r = rescuePrompts(scanFrom: scanFrom, scanEnd: idx, innerBodies: state.lastClosedInnerBodies, midLines: [], closeLine: eff, effCheckOff: effCheckOff, closeKind: close.kind, sameQuoteFlip: sameQuoteFlip, tailAfterClose: [], recordMain: true, closeSupersedeKind: imm.isEmpty ? nil : scan.kind, closeHasPrompt: !imm.isEmpty || !pend.isEmpty, addLineIdx: idx)
                        if r.overflow { return ([], true, true, false, false, false) }
                        if outerHeredocSkipUntil > idx || r.closeInHeredoc { state = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment); inPromptCmd = false; openedFromNonPrompt = false; skipOpenStartLine = nil; if r.closeInHeredoc { imm = []; pend = [] } }
                        if r.addedImm { addedImm = true }
                        if r.rescued && state.isOpen && state.currentOpenStartLine == idx { skipOpenStartLine = idx }
                    }
                    if !imm.isEmpty { addedImm = true; recordAlt(kind: scan.kind, idx: idx, offsets: imm, clearOnConsistent: true, preserveAddedAt: idx) }
                    if !pend.isEmpty {
                        let st = pend.map { off -> ShellLineState in var s = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment); s.advance(line: String(lines[idx][off...])); return s }
                        if st.contains(where: { $0.overflow }) || addPending(kind: scan.kind, idx: idx, offsets: pend, addedAtLine: idx, states: st, everBalanced: st.contains(where: { !$0.hasUnclosedLexeme }), firstClosedLine: nil) { return ([], true, true, false, false, false) }; if state.isOpen && state.currentOpenStartLine == idx { skipOpenStartLine = idx }
                    }
                }
                if !preHadHeredoc && !addedImm && state.firstPreExistingClose != nil && state.isOpen && state.currentOpenStartLine == idx && (!openedFromNonPrompt || (prevStart.map(isShellCmdLine) ?? false)) { skipOpenStartLine = idx }
                if !state.isOpen { openedFromNonPrompt = false }
                if !isLastCombined && pruneAfterValidPrompt(on: lines[idx], allowBareHash: idx == 0) { return ([], true, true, false, false, false) }
                if idx == lines.count - 1 { pendingEntriesBeforeLast = pendingEntries.filter { $0.addedAtLine < idx } }
                if advancePending(lines[idx], lineIdx: idx, deferClose: idx == lines.count - 1 && !normText.isEmpty && droppedLines.isEmpty) { return ([], true, true, false, false, false) }; continue
            }
            let scan = promptSuffixOffsets(in: lines[idx], allowBareHash: idx == 0); if scan.overflow { return ([], true, true, false, false, false) }
            if !scan.offsets.isEmpty && isConsistentPrompt(scan.kind) { outerCont = nil
                if sessionKind == nil && scan.kind != .strong && sawNonPromptLine { for pe in pendingEntries where pe.everBalanced && pe.kind != scan.kind && !pe.states.contains(where: { $0.overflow || $0.hasUnclosedLexeme || $0.isOpen }) { preWeakClosedPending.append((pe.kind, pe.idx, pe.offsets, pe.firstClosedLine ?? pe.addedAtLine, idx)) } }
                pendingEntries.removeAll { !$0.states.contains(where: { $0.overflow || $0.hasUnclosedLexeme || $0.isOpen }) }
                for j in pendingEntries.indices { pendingEntries[j].afterValidPrompt = true; pendingEntries[j].closedAfterValidPrompt = false }
                if sessionKind == nil {
                    sessionKind = scan.kind
                    if scan.kind != .strong && sawNonPromptLine {
                        firstPromptWasWeakAfterNonPrompt = true; preWeakEpoch = curEpoch; preWeakMinIdx = altMinIdx; altMinIdx = 0; latestByKind[scan.kind] = EpochIdx(epoch: -1, idx: -1); preWeakAltHistory = altHistory; altHistory = []
                    } else { altHistory.removeAll(keepingCapacity: true); altMinIdx = 0 }
                } else {
                    if scan.kind == .strong { preWeakAltHistory.removeAll(keepingCapacity: true); preWeakClosedPending.removeAll(keepingCapacity: true); preWeakEpoch = -1; preWeakMinIdx = 0 }
                    altHistory.removeAll(keepingCapacity: true); altMinIdx = 0
                }
                openedFromNonPrompt = false; skipOpenStartLine = nil; curEpoch += 1
                validPrompts.append((idx, scan.offsets))
                if idx == lines.count - 1 { lastPromptOffset = scan.offsets[0]; lastAllowContr = false; lastLineWasPrompt = true }
                state.advance(line: String(lines[idx][scan.offsets[0]...]), lineIdx: idx); inPromptCmd = state.isOpen
                lastPromptEverClosed = !state.isOpen
            } else if scan.offsets.isEmpty && outerCont != nil {
                let isComb = idx == lines.count - 1 && !normText.isEmpty && droppedLines.isEmpty, curRaw = isComb ? lines[idx] + (normText.firstIndex(of: "\n").map { String(normText[..<$0]) } ?? normText) : lines[idx], eff = stripPS2InState ? (ShellLineState.stripPS2Prompt(curRaw) ?? curRaw) : curRaw
                sawNonPromptLine = true; if idx == lines.count - 1 { lastPromptOffset = nil; lastAllowContr = false; lastLineWasPrompt = false }
                let u = HeredocCloserIndex.advanceUnpromptedHeredoc(ef: eff, lineIdx: idx, isCmdLine: isComb ? ShellLineState.looksLikeShellCommandOpener(curRaw) : isShellCmdLine(idx), allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment, unpromptedCont: &outerCont, index: &hdCloserIndex, makeIndex: { HeredocCloserIndex(lines: lines, droppedLines: droppedLines, normText: normText, stripPS2InState: stripPS2InState) }); if u.overflow { return ([], true, true, false, false, false) }; if u.sawHash { rescueSawHashComment = true }; if u.usedParenClose { rescueUsedHeredocParenClose = true }; outerHeredocSkipUntil = max(outerHeredocSkipUntil, u.skipUntil)
            } else {
                if !scan.offsets.isEmpty { outerCont = nil; recordAlt(kind: scan.kind, idx: idx, offsets: scan.offsets, clearOnConsistent: false) }
                let allowContr = !inPromptCmd; sawNonPromptLine = true
                let eff = stripPS2InState ? (ShellLineState.stripPS2Prompt(lines[idx]) ?? lines[idx]) : lines[idx]
                if idx == lines.count - 1 { lastPromptOffset = nil; lastAllowContr = allowContr; lastLineWasPrompt = false }
                state.advance(line: eff, lineIdx: idx, allowContractionSkip: allowContr); inPromptCmd = state.isOpen
                if !state.isOpen && !validPrompts.isEmpty { lastPromptEverClosed = true }
                if state.isOpen { openedFromNonPrompt = true }
            }
            if idx == lines.count - 1 { pendingEntriesBeforeLast = pendingEntries.filter { $0.addedAtLine < idx } }
            if advancePending(lines[idx], lineIdx: idx, deferClose: idx == lines.count - 1 && !normText.isEmpty && droppedLines.isEmpty) { return ([], true, true, false, false, false) }
        }
        if state.overflow { return ([], true, true, false, false, false) }

        var finalState = state, finalPromptEverClosed = lastPromptEverClosed, openCombLine: String? = nil, openTailLines: [String] = []
        if normText.isEmpty { openTailLines = droppedLines
            for (di, dl) in droppedLines.enumerated() { if finalState.overflow || advancePending(dl, lineIdx: lines.count + di) { return ([], true, true, false, false, false) }; finalState.advance(line: dl, lineIdx: lines.count); if !finalState.isOpen && !validPrompts.isEmpty { finalPromptEverClosed = true } }
        } else {
            var tLines = normText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if normText.unicodeScalars.last == "\n" && tLines.count > 1 { tLines.removeLast() }
            var postLines: [String] = [], postOpenFromNonPrompt = false
            if droppedLines.isEmpty, let firstT = tLines.first {
                finalState = stateBeforeLast!; stateBeforeLast = nil; pendingEntries = pendingEntriesBeforeLast; pendingEntriesBeforeLast = []; skipOpenStartLine = skipOpenStartBeforeLast
                finalPromptEverClosed = lastLineWasPrompt ? false : lastPromptClosedBeforeLast
                let combinedLine = lines[lines.count - 1] + firstT, usePromptOff = lastLineWasPrompt && lastPromptOffset != nil
                let effCombined = usePromptOff ? (String(lines[lines.count - 1][lastPromptOffset!...]) + firstT) : (stripPS2InState ? (ShellLineState.stripPS2Prompt(combinedLine) ?? combinedLine) : combinedLine)
                if lines.count - 1 >= outerHeredocSkipUntil { finalState.advance(line: effCombined, lineIdx: lines.count - 1, allowContractionSkip: !usePromptOff && lastAllowContr) }
                if wasOpenBeforeLast && pruneAfterValidPrompt(on: combinedLine, allowBareHash: lines.count == 1, maxUTF8Offset: lines[lines.count - 1].utf8.count) { return ([], true, true, false, false, false) }
                if advancePending(combinedLine, lineIdx: lines.count - 1) { return ([], true, true, false, false, false) }
                if !finalState.isOpen { if !validPrompts.isEmpty { finalPromptEverClosed = true }; skipOpenStartLine = nil }
                let afterFirstT = normText.firstIndex(of: "\n").map { String(normText[$0...]) } ?? ""; openCombLine = combinedLine
                if wasOpenBeforeLast && openedFromNonPromptBeforeLast && !scannedBeforeLast && !hadHeredocBeforeLast, let close = finalState.firstPreExistingClose, (!finalState.isOpen || finalState.currentOpenStartLine != prevStartBeforeLast) {
                    let scan = promptSuffixOffsets(in: combinedLine, allowBareHash: lines.count == 1); if scan.overflow { return ([], true, true, false, false, false) }
                    let drop = combinedLine.utf8.count - effCombined.utf8.count, firstOff = close.scalarOffset + drop, checkOff = (finalState.lastMatchingRootClose?.scalarOffset ?? close.scalarOffset) + drop, nonCmdOpener = prevStartBeforeLast.map { $0 < lines.count && !isShellCmdLine($0) } == true
                    var accepted = 0, closedCount = 0, closeCands: [String] = [], closeInHD = false
                    for off in scan.offsets {
                        let offIdx = combinedLine.unicodeScalars.distance(from: combinedLine.unicodeScalars.startIndex, to: off)
                        if firstOff < offIdx { let cands = ShellLineState.appendTailCandidates([String(combinedLine[off...])], tailLines: [], suffix: afterFirstT); closeCands.append(contentsOf: cands); accepted += 1; if cands.contains(where: isEverFullyClosed) { closedCount += 1 }; continue }
                        guard nonCmdOpener && checkOff >= offIdx else { continue }; let suf = String(combinedLine[off...]), cands = ShellLineState.appendTailCandidates([suf], tailLines: [], suffix: afterFirstT)
                        if probeCloseOK(suf, relClose: checkOff - offIdx, kind: close.kind) && cands.contains(where: isEverBalanced) { closeCands.append(contentsOf: cands); accepted += 1; if cands.contains(where: isEverFullyClosed) { closedCount += 1 } }
                    }
                    if nonCmdOpener, let prevStart = prevStartBeforeLast, prevStart < lines.count {
                        let sameQuoteFlip = finalState.isOpen && finalState.frames.count == 1 && finalState.frames[0].kind == preRootKindBeforeLast && close.scalarOffset > 0
                        let r = rescuePrompts(scanFrom: prevStart + 1, scanEnd: lines.count - 1, innerBodies: finalState.lastClosedInnerBodies, midLines: [], closeLine: effCombined, effCheckOff: finalState.lastMatchingRootClose?.scalarOffset ?? close.scalarOffset, closeKind: close.kind, sameQuoteFlip: sameQuoteFlip, tailAfterClose: Array(tLines.dropFirst()), closeSupersedeKind: (accepted > 0 && accepted == closedCount) ? scan.kind : nil, closeHasPrompt: accepted > 0, addLineIdx: lines.count - 1); if r.overflow { return ([], true, true, false, false, false) }
                        closeInHD = r.closeInHeredoc; if outerHeredocSkipUntil > lines.count - 1 || closeInHD { finalState = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment); skipOpenStartLine = nil }
                    }
                    if !closeInHD && accepted > 0 { lastLineClosedCandidates.append(contentsOf: closeCands); if accepted == closedCount { onPendingClosed(kind: scan.kind, idx: lines.count - 1) }; if finalState.isOpen && finalState.currentOpenStartLine == lines.count - 1 { skipOpenStartLine = lines.count - 1 } }
                }
                if wasOpenBeforeLast && !hadHeredocBeforeLast && lastLineClosedCandidates.isEmpty && finalState.firstPreExistingClose != nil && finalState.isOpen && finalState.currentOpenStartLine == lines.count - 1 && (!openedFromNonPromptBeforeLast || (prevStartBeforeLast.map(isShellCmdLine) ?? false)) { skipOpenStartLine = lines.count - 1 }
                postLines = Array(tLines.dropFirst()); openTailLines = postLines
                postOpenFromNonPrompt = lastLineClosedCandidates.isEmpty && rescueStartLine == nil && wasOpenBeforeLast && openedFromNonPromptBeforeLast && !scannedBeforeLast && finalState.isOpen && !finalState.frames.isEmpty && (finalState.currentOpenStartLine.map { $0 < lines.count } ?? false)
            } else if let firstT = tLines.first, let lastDropped = droppedLines.last {
                postLines = Array(droppedLines.dropLast()) + [lastDropped + firstT] + Array(tLines.dropFirst()); openTailLines = postLines
                postOpenFromNonPrompt = openedFromNonPrompt && finalState.isOpen && !finalState.frames.isEmpty && (finalState.currentOpenStartLine.map { $0 < lines.count } ?? false)
            }
            for pi in postLines.indices {
                if finalState.overflow { return ([], true, true, false, false, false) }
                let pl = postLines[pi], preStart = finalState.currentOpenStartLine, preHadHeredoc = !finalState.activeHeredocs.isEmpty, preRootKind = finalState.frames.first?.kind
                if lines.count + pi < outerHeredocSkipUntil { if advancePending(pl, lineIdx: lines.count + pi) { return ([], true, true, false, false, false) }; continue }
                finalState.advance(line: pl, lineIdx: lines.count); if advancePending(pl, lineIdx: lines.count + pi) { return ([], true, true, false, false, false) }
                if !finalState.isOpen { if !validPrompts.isEmpty { finalPromptEverClosed = true }; skipOpenStartLine = nil }
                if postOpenFromNonPrompt && !preHadHeredoc, let start = preStart, start < lines.count, (!finalState.isOpen || finalState.currentOpenStartLine != start) {
                    postOpenFromNonPrompt = false
                    if let close = finalState.firstPreExistingClose {
                        let scan = promptSuffixOffsets(in: pl, allowBareHash: false)
                        if scan.overflow { return ([], true, true, false, false, false) }
                        if scan.offsets.contains(where: { close.scalarOffset < pl.unicodeScalars.distance(from: pl.unicodeScalars.startIndex, to: $0) }) {
                            rescueStartLine = start; rescueCompletedBodies = finalState.lastClosedInnerBodies
                        } else if !isShellCmdLine(start) {
                            let sameQuoteFlip = finalState.isOpen && finalState.frames.count == 1 && finalState.frames[0].kind == preRootKind && close.scalarOffset > 0
                            if rescuePrompts(scanFrom: start + 1, scanEnd: lines.count, innerBodies: finalState.lastClosedInnerBodies, midLines: Array(postLines[..<pi]), closeLine: pl, effCheckOff: finalState.lastMatchingRootClose?.scalarOffset ?? close.scalarOffset, closeKind: close.kind, sameQuoteFlip: sameQuoteFlip, tailAfterClose: Array(postLines[(pi + 1)...])).overflow { return ([], true, true, false, false, false) }
                        }
                    }
                }
            }
        }
        if finalState.overflow { return ([], true, true, false, false, false) }

        var result: [String], lastAllUnclosed = false
        if let last = validPrompts.last {
            let lastCandidates = ShellLineState.appendTailCandidates(last.offsets.map { String(lines[last.idx][$0...]) }, tailLines: Array(lines[(last.idx + 1)...]), suffix: effectiveAppend)
            result = lastCandidates
            lastAllUnclosed = lastCandidates.allSatisfy { isUnclosed(normText.isEmpty ? ($0 + "\n") : $0) }
            if validPrompts.count > 1 && lastAllUnclosed, let first = validPrompts.first { result.append(contentsOf: ShellLineState.appendTailCandidates(first.offsets.map { String(lines[first.idx][$0...]) }, tailLines: Array(lines[(first.idx + 1)...]), suffix: effectiveAppend)) }
            if firstPromptWasWeakAfterNonPrompt, let firstIdx = validPrompts.first?.idx, firstIdx > 0 { result.append(contentsOf: ShellLineState.appendTailCandidates([lines[0]], tailLines: Array(lines[1..<firstIdx]))) }
        } else { result = ShellLineState.appendTailCandidates([lines[0]], tailLines: Array(lines.dropFirst()), suffix: effectiveAppend) }
        if !lastLineClosedCandidates.isEmpty { result.append(contentsOf: lastLineClosedCandidates) }
        func emitDisjoint(_ entries: [(kind: PromptKind, idx: Int, offsets: [String.Index], endCap: Int?, minEnd: Int)], endBound: Int = lines.count, tailSuffix: String = effectiveAppend) {
            let capBound = min(endBound, lines.count)
            for (pos, entry) in entries.enumerated() {
                let next = pos + 1 < entries.count; guard next || entry.idx != validPrompts.last?.idx else { continue }
                let hi = max(entry.idx + 1, min(max(entry.endCap ?? (next ? entries[pos + 1].idx : endBound), entry.minEnd), capBound))
                let suf = next ? ((entry.minEnd > 0 && entry.endCap == nil && hi == capBound) ? tailSuffix : "") : (entry.endCap != nil ? "" : tailSuffix)
                result.append(contentsOf: ShellLineState.appendTailCandidates(entry.offsets.map { String(lines[entry.idx][$0...]) }, tailLines: Array(lines[(entry.idx + 1)..<hi]), suffix: suf))
            }
        }
        func appendDisjointEntries(history: [(kind: PromptKind, idx: Int, offsets: [String.Index], endCap: Int?, minEnd: Int)], epoch: Int, endBound: Int = lines.count, tailSuffix: String = effectiveAppend, minIdx: Int = 0) { emitDisjoint(history.filter { max($0.idx, $0.minEnd - 1) >= minIdx && latestByKind[$0.kind] == EpochIdx(epoch: epoch, idx: $0.idx) }, endBound: endBound, tailSuffix: tailSuffix) }
        let altFinalEpoch = curEpoch; var openEpoch = -1, openHist: [(kind: PromptKind, idx: Int, offsets: [String.Index], endCap: Int?, minEnd: Int)] = [], openHistConfirmedIdx: Int? = nil, openCarried: [OpenCarriedEntry] = []
        let openStart: Int? = rescueStartLine ?? (finalState.isOpen ? finalState.currentOpenStartLine.flatMap { $0 < lines.count ? $0 : nil } : nil)
        if let startLine = openStart, max(validPrompts.last?.idx == startLine || (rescueStartLine == nil && skipOpenStartLine == startLine) ? startLine + 1 : startLine, 0) < lines.count {
            let scanStart = (validPrompts.last?.idx == startLine || (rescueStartLine == nil && skipOpenStartLine == startLine)) ? (startLine + 1) : startLine, completed = (rescueStartLine != nil) ? rescueCompletedBodies : finalState.completedLexemeBodies; var compIdx = 0, unpromptedCont: ShellLineState? = nil, unpromptedHDSkipUntil = 0
            hdCloserIndex?.resetCursors(); var kindIDs: [PromptKind: Int] = [:]; kindIDs.reserveCapacity(lines.count - scanStart + 2)
            func internKind(_ k: PromptKind) -> Int { switch k { case .strong: return 0; case .weakUnicode: return 1; case .weakHost: if let id = kindIDs[k] { return id }; let id = kindIDs.count + 2; kindIDs[k] = id; return id } }
            let sessionKindID = sessionKind.map(internKind); func isConfID(_ id: Int) -> Bool { id == 0 || (sessionKindID != nil && sessionKindID == id) }; curEpoch += 1; openEpoch = curEpoch
            func openBlockerSlot(for kindID: Int, before cIdx: Int) -> Int { var best = -1, bestIdx = -1; for j in openCarried.indices where !openCarried[j].closed && openCarried[j].idx < cIdx && (openCarried[j].isConfirmed || openCarried[j].kindID == kindID) && openCarried[j].idx > bestIdx { best = j; bestIdx = openCarried[j].idx }; return best }
            func pruneBlocked(slot j: Int, kindID: Int, conf: Bool, before cIdx: Int) { if conf { while openCarried[j].blockedHead < openCarried[j].blockedOrder.count && openCarried[j].blockedOrder[openCarried[j].blockedHead].idx < cIdx { let e = openCarried[j].blockedOrder[openCarried[j].blockedHead]; if openCarried[j].blockedLatest[e.kindID] == e.idx { openCarried[j].blockedLatest.removeValue(forKey: e.kindID) }; openCarried[j].blockedHead += 1 }; openCarried[j].blockedTailCands.removeAll { $0.idx < cIdx } } else { if let li = openCarried[j].blockedLatest[kindID], li < cIdx { openCarried[j].blockedLatest.removeValue(forKey: kindID) }; openCarried[j].blockedTailCands.removeAll { $0.kindID == kindID && $0.idx < cIdx } } }
            func supersedeInOpen(kind: PromptKind, kindID: Int, at cIdx: Int, clearOpenHist: Bool) {
                let conf = isConfID(kindID); openCarried.removeAll { $0.closed && ($0.closedAt ?? Int.max) < cIdx && (conf || $0.kindID == kindID) }; if conf && clearOpenHist { for j in openCarried.indices { openCarried[j].blockedLatest = [:]; openCarried[j].blockedOrder = []; openCarried[j].blockedHead = 0; openCarried[j].blockedTailCands = [] } } else { for j in openCarried.indices where openCarried[j].idx < cIdx { pruneBlocked(slot: j, kindID: kindID, conf: conf, before: cIdx) } }
                if kind == .strong { preWeakAltHistory.removeAll(keepingCapacity: true); preWeakClosedPending.removeAll(keepingCapacity: true); preWeakEpoch = -1; preWeakMinIdx = 0 }
                if conf { altHistory.removeAll(keepingCapacity: true); altMinIdx = 0; if clearOpenHist { openHist.removeAll(keepingCapacity: true); curEpoch += 1; openEpoch = curEpoch } else { openHist.removeAll { $0.idx < cIdx } }; openHistConfirmedIdx = max(openHistConfirmedIdx ?? -1, cIdx) }
                else { if preWeakEpoch >= 0 { preWeakClosedPending.removeAll { $0.kind == kind && $0.closedAt < cIdx } }; if let p = latestByKind[kind], ((preWeakEpoch >= 0 && p.epoch == preWeakEpoch) || p.epoch == altFinalEpoch || p.epoch == openEpoch) && p.idx < cIdx { latestByKind[kind] = EpochIdx(epoch: -1, idx: -1) }; pendingEntries.removeAll { ($0.firstClosedLine ?? Int.max) < cIdx && $0.kind == kind && !$0.states.contains(where: { $0.overflow || $0.hasUnclosedLexeme || $0.isOpen }) } }
            }
            func advOC(_ rawLine: String, lineIdx li: Int, skipIdx: Int = -1) -> Bool {
                let ef = stripPS2InState ? (ShellLineState.stripPS2Prompt(rawLine) ?? rawLine) : rawLine; var closedNow: [(PromptKind, Int, Int, [[Range<Int>]])] = []
                for j in openCarried.indices where !openCarried[j].closed && openCarried[j].idx != skipIdx {
                    for k in openCarried[j].states.indices where !openCarried[j].states[k].overflow { openCarried[j].states[k].advance(line: ef, lineIdx: li) }
                    if openCarried[j].states.contains(where: { $0.overflow }) { return true }
                    if !openCarried[j].states.contains(where: { $0.hasUnclosedLexeme || $0.isOpen }) { openCarried[j].closed = true; openCarried[j].closedAt = li; closedNow.append((openCarried[j].kind, openCarried[j].kindID, openCarried[j].idx, openCarried[j].states.map(\.completedLexemeBodies))) }
                }
                for (kind, kindID, cIdx, stateBodies) in closedNow {
                    guard let ci = openCarried.firstIndex(where: { $0.idx == cIdx }) else { continue }; let conf = isConfID(kindID)
                    if openCarried[ci].blockedHead < openCarried[ci].blockedOrder.count { let live = openCarried[ci].blockedHead == 0 ? openCarried[ci].blockedOrder : Array(openCarried[ci].blockedOrder[openCarried[ci].blockedHead...]); openCarried[ci].blockedOrder = HeredocCloserIndex.filterOutsideAllBodies(live, stateBodies: stateBodies, index: \.idx, shouldCheck: { conf || $0.kindID == kindID }); openCarried[ci].blockedHead = 0 }
                    openCarried[ci].blockedTailCands = HeredocCloserIndex.filterOutsideAllBodies(openCarried[ci].blockedTailCands, stateBodies: stateBodies, index: \.idx, shouldCheck: { conf || $0.kindID == kindID }); openCarried = HeredocCloserIndex.filterOutsideAllBodies(openCarried, stateBodies: stateBodies, index: \.idx, shouldCheck: { $0.idx != cIdx && (conf || $0.kindID == kindID) })
                    let bSlot = openBlockerSlot(for: kindID, before: cIdx); if bSlot < 0 { supersedeInOpen(kind: kind, kindID: kindID, at: cIdx, clearOpenHist: false) } else { let blocker = openCarried[bSlot].idx; pruneBlocked(slot: bSlot, kindID: kindID, conf: conf, before: cIdx); openCarried.removeAll { $0.closed && ($0.closedAt ?? -1) > blocker && ($0.closedAt ?? Int.max) < cIdx && (conf || $0.kindID == kindID) } }
                }; return false
            }
            for idx in scanStart..<lines.count {
                let useComb = idx == lines.count - 1 && openCombLine != nil, curLine = useComb ? openCombLine! : lines[idx]; while compIdx < completed.count && completed[compIdx].upperBound <= idx { compIdx += 1 }
                if idx < unpromptedHDSkipUntil || (compIdx < completed.count && completed[compIdx].contains(idx)) { if advOC(curLine, lineIdx: idx) { return ([], true, true, false, false, false) }; continue }
                var addedOCIdx = -1; let scan = promptSuffixOffsets(in: curLine, allowBareHash: idx == 0); if scan.overflow { return ([], true, true, false, false, false) }
                if !scan.offsets.isEmpty && (isConsistentPrompt(scan.kind) || idx > (validPrompts.last?.idx ?? -1)) {
                    unpromptedCont = nil; let kindID = internKind(scan.kind), conf = isConfID(kindID)
                    let st = scan.offsets.map { off -> ShellLineState in var s = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment); s.advance(line: String(curLine[off...]), lineIdx: idx); return s }
                    if st.contains(where: { $0.overflow }) { return ([], true, true, false, false, false) }
                    var nativeOffs: [String.Index] = [], tailCands: [String] = []; if useComb { let suf = normText.unicodeScalars.last == "\n" ? "\n" : ""; for off in scan.offsets { let d = curLine.utf8.distance(from: curLine.startIndex, to: off); if d <= lines[idx].utf8.count { nativeOffs.append(lines[idx].utf8.index(lines[idx].startIndex, offsetBy: d)) } else { tailCands.append(contentsOf: ShellLineState.appendTailCandidates([String(curLine[off...])], tailLines: openTailLines, suffix: suf)) } } } else { nativeOffs = scan.offsets }
                    if !st.contains(where: { $0.hasUnclosedLexeme || $0.isOpen }) {
                        let bSlot = openBlockerSlot(for: kindID, before: idx)
                        if bSlot < 0 { supersedeInOpen(kind: scan.kind, kindID: kindID, at: idx, clearOpenHist: true); for c in tailCands where isEverBalanced(c) { result.append(c) }; if !nativeOffs.isEmpty { latestByKind[scan.kind] = EpochIdx(epoch: openEpoch, idx: idx); openHist.append((scan.kind, idx, nativeOffs, nil, 0)) } }
                        else { let blocker = openCarried[bSlot].idx; if conf { openCarried[bSlot].blockedLatest = [:]; openCarried[bSlot].blockedOrder = []; openCarried[bSlot].blockedHead = 0; openCarried[bSlot].blockedTailCands = [] }; if !nativeOffs.isEmpty { openCarried[bSlot].blockedLatest[kindID] = idx; if openCarried[bSlot].blockedOrder.count > openCarried[bSlot].blockedHead && openCarried[bSlot].blockedOrder.last?.kindID == kindID { openCarried[bSlot].blockedOrder[openCarried[bSlot].blockedOrder.count - 1] = (scan.kind, kindID, idx, nativeOffs) } else { openCarried[bSlot].blockedOrder.append((scan.kind, kindID, idx, nativeOffs)) } }; if !tailCands.isEmpty { openCarried[bSlot].blockedTailCands.removeAll { $0.kindID == kindID }; openCarried[bSlot].blockedTailCands.append((kindID, idx, tailCands)) }; openCarried.removeAll { $0.closed && ($0.closedAt ?? -1) > blocker && ($0.closedAt ?? Int.max) < idx && (conf || $0.kindID == kindID) } }
                    } else if !nativeOffs.isEmpty || !tailCands.isEmpty { guard openCarried.count < 8 else { return ([], true, true, false, false, false) }; openCarried.append(OpenCarriedEntry(kind: scan.kind, kindID: kindID, isConfirmed: conf, idx: idx, offsets: nativeOffs, states: st, closed: false, tailCands: tailCands)); addedOCIdx = idx }
                } else if scan.offsets.isEmpty { let ef = stripPS2InState ? (ShellLineState.stripPS2Prompt(curLine) ?? curLine) : curLine, u = HeredocCloserIndex.advanceUnpromptedHeredoc(ef: ef, lineIdx: idx, isCmdLine: useComb ? ShellLineState.looksLikeShellCommandOpener(curLine) : isShellCmdLine(idx), allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment, unpromptedCont: &unpromptedCont, index: &hdCloserIndex, makeIndex: { HeredocCloserIndex(lines: lines, droppedLines: droppedLines, normText: normText, stripPS2InState: stripPS2InState) }); if u.overflow { return ([], true, true, false, false, false) }; if u.sawHash { rescueSawHashComment = true }; if u.usedParenClose { rescueUsedHeredocParenClose = true }; unpromptedHDSkipUntil = max(unpromptedHDSkipUntil, u.skipUntil) } else { unpromptedCont = nil }
                if advOC(curLine, lineIdx: idx, skipIdx: addedOCIdx) { return ([], true, true, false, false, false) }
            }
            for (ti, tl) in openTailLines.enumerated() { if advOC(tl, lineIdx: lines.count + ti) { return ([], true, true, false, false, false) } }
        }
        if !preWeakAltHistory.isEmpty && preWeakEpoch >= 0 { appendDisjointEntries(history: preWeakAltHistory, epoch: preWeakEpoch, endBound: validPrompts.first?.idx ?? lines.count, tailSuffix: "", minIdx: preWeakMinIdx) }
        for pe in preWeakClosedPending where preWeakEpoch >= 0 && (latestByKind[pe.kind].map { $0.epoch < preWeakEpoch || ($0.epoch == preWeakEpoch && $0.idx <= pe.closedAt) } ?? true) { let hi = max(pe.idx + 1, min(pe.endCap, lines.count)); result.append(contentsOf: ShellLineState.appendTailCandidates(pe.offsets.map { String(lines[pe.idx][$0...]) }, tailLines: Array(lines[(pe.idx + 1)..<hi]), suffix: "")) }
        appendDisjointEntries(history: altHistory, epoch: altFinalEpoch, minIdx: altMinIdx)
        for pe in pendingEntries where pe.idx != validPrompts.last?.idx {
            if pe.afterValidPrompt { guard pe.closedAfterValidPrompt || lastAllUnclosed else { continue } }
            else if let confIdx = openHistConfirmedIdx, pe.idx < confIdx, let closedAt = pe.firstClosedLine, closedAt < confIdx { continue }
            guard pe.everBalanced else { continue }
            let cands = ShellLineState.appendTailCandidates(pe.offsets.map { String(lines[pe.idx][$0...]) }, tailLines: Array(lines[(pe.idx + 1)...]), suffix: effectiveAppend)
            result.append(contentsOf: cands.filter { isEverBalanced($0) })
        }
        if !openHist.isEmpty { appendDisjointEntries(history: openHist, epoch: openEpoch) }
        for oc in openCarried { if oc.blockedHead < oc.blockedOrder.count { emitDisjoint(oc.blockedOrder[oc.blockedHead...].compactMap { oc.blockedLatest[$0.kindID] == $0.idx ? ($0.kind, $0.idx, $0.offsets, nil as Int?, 0) : nil }) }; for bt in oc.blockedTailCands { for c in bt.cands where isEverBalanced(c) { result.append(c) } }; if !oc.offsets.isEmpty { result.append(contentsOf: ShellLineState.appendTailCandidates(oc.offsets.map { String(lines[oc.idx][$0...]) }, tailLines: Array(lines[(oc.idx + 1)...]), suffix: effectiveAppend).filter { isEverBalanced($0) }) }; for tc in oc.tailCands where isEverBalanced(tc) { result.append(tc) } }
        return (result, finalState.hasUnclosedLexeme, false, state.usedHeredocParenClose || finalState.usedHeredocParenClose || rescueUsedHeredocParenClose, state.sawHashComment || finalState.sawHashComment || rescueSawHashComment, finalPromptEverClosed || (!validPrompts.isEmpty && !finalState.isOpen))
    }

    static func extractActiveTerminalCandidates(_ buffer: String, appending text: String) -> (candidates: [String], failClosed: Bool) {
        let rawNorm = buffer.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"), normText = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let rawLines = rawNorm.split(separator: "\n", omittingEmptySubsequences: false).map(String.init); var lines = rawLines
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        guard !lines.isEmpty else { return (ShellLineState.appendTailCandidates([""], tailLines: [], suffix: rawNorm + normText), false) }
        let droppedLines = Array(rawLines[lines.count...]), effectiveAppend = (droppedLines.isEmpty ? "" : ("\n" + droppedLines.joined(separator: "\n"))) + normText
        let rawPass = extractPass(lines: lines, droppedLines: droppedLines, stripPS2InState: false, normText: normText, effectiveAppend: effectiveAppend, allowHeredocParenClose: true, treatHashAsComment: true)
        let ps2Pass = extractPass(lines: lines, droppedLines: droppedLines, stripPS2InState: true, normText: normText, effectiveAppend: effectiveAppend, allowHeredocParenClose: true, treatHashAsComment: true)
        if rawPass.failClosed || ps2Pass.failClosed { return ([], true) }
        var allCandidates = (rawPass.endedOpen && !rawPass.completedPrompt && !ps2Pass.endedOpen) ? ps2Pass.candidates : (rawPass.candidates + ps2Pass.candidates)
        func runExtra(allowParen: Bool, treatHash: Bool) -> (failClosed: Bool, usedParen: Bool, sawHash: Bool) {
            let r = extractPass(lines: lines, droppedLines: droppedLines, stripPS2InState: false, normText: normText, effectiveAppend: effectiveAppend, allowHeredocParenClose: allowParen, treatHashAsComment: treatHash)
            let p = extractPass(lines: lines, droppedLines: droppedLines, stripPS2InState: true, normText: normText, effectiveAppend: effectiveAppend, allowHeredocParenClose: allowParen, treatHashAsComment: treatHash)
            if r.failClosed || p.failClosed { return (true, false, false) }
            if !r.endedOpen || r.completedPrompt { allCandidates.append(contentsOf: r.candidates) }; if !p.endedOpen || p.completedPrompt { allCandidates.append(contentsOf: p.candidates) }
            return (false, r.usedHeredocParenClose || p.usedHeredocParenClose, r.sawHashComment || p.sawHashComment)
        }
        let needNoParen = rawPass.usedHeredocParenClose || ps2Pass.usedHeredocParenClose; var needNoHash = rawPass.sawHashComment || ps2Pass.sawHashComment, needBoth = false
        if needNoParen { let ex = runExtra(allowParen: false, treatHash: true); if ex.failClosed { return ([], true) }; if ex.sawHash { needNoHash = true; needBoth = true } }
        if needNoHash { let ex = runExtra(allowParen: true, treatHash: false); if ex.failClosed { return ([], true) }; if needNoParen || ex.usedParen { needBoth = true } }
        if needBoth { if runExtra(allowParen: false, treatHash: false).failClosed { return ([], true) } }
        var merged: [String] = [], seen = Set<[UInt8]>(minimumCapacity: allCandidates.count)
        for c in allCandidates where seen.insert(Array(c.utf8)).inserted { merged.append(c) }
        return (merged, false)
    }
}
