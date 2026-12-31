import Foundation

internal struct HeredocCloserIndex {
    private struct Key: Hashable { let flags: UInt8; let bytes: [UInt8] }

    private let lineBytes: [[UInt8]]
    private let oddBS: [Bool]
    private let firstNonTab: [Int]
    private let firstParen: [Int]
    private let lastSingleQuoteLine: Int, lastDoubleQuoteLine: Int, lastBacktickLine: Int
    private let nextNonOdd: [Int]
    private let nextNonEmptyBS: [Int]
    private let nextNonTabBS: [Int]
    private let index: [Key: Int]
    private let buckets: [[Int]]
    private var cursors: [Int]
    private var parenFallbackRemaining: Int
    private var nestedAdvanceRemaining: Int

    static func hasHeredocStart(_ s: String) -> Bool {
        let u = s.unicodeScalars; var i = u.startIndex
        while i < u.endIndex && (u[i] == " " || u[i] == "\t") { i = u.index(after: i) }
        while i < u.endIndex && u[i] >= "0" && u[i] <= "9" { i = u.index(after: i) }
        guard i < u.endIndex, u[i] == "<" else { return false }
        let n = u.index(after: i)
        return n < u.endIndex && u[n] == "<"
    }

    static func endsWithOddBackslash(_ s: String) -> Bool {
        var count = 0
        for b in s.utf8.reversed() { if b == 0x5C { count += 1 } else { break } }
        return (count & 1) == 1
    }

    static func canContinueHeredocHeader(_ s: ShellLineState) -> Bool {
        !s.frames.isEmpty || s.hasPendingHeredoc || s.backslashContinues
    }

    init(lines: [String], droppedLines: [String], normText: String, stripPS2InState: Bool) {
        var rawEff: [String] = []
        if normText.isEmpty {
            rawEff = lines + droppedLines
        } else {
            var tLines = normText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if normText.unicodeScalars.last == "\n" && tLines.count > 1 { tLines.removeLast() }
            if droppedLines.isEmpty, let firstT = tLines.first {
                rawEff.reserveCapacity(lines.count + tLines.count - 1)
                rawEff.append(contentsOf: lines.dropLast())
                rawEff.append(lines[lines.count - 1] + firstT)
                rawEff.append(contentsOf: tLines.dropFirst())
            } else if let firstT = tLines.first, let lastDropped = droppedLines.last {
                rawEff.reserveCapacity(lines.count + droppedLines.count + tLines.count - 1)
                rawEff.append(contentsOf: lines)
                rawEff.append(contentsOf: droppedLines.dropLast())
                rawEff.append(lastDropped + firstT)
                rawEff.append(contentsOf: tLines.dropFirst())
            } else {
                rawEff = lines + droppedLines
            }
        }
        let n = rawEff.count
        var lBytes: [[UInt8]] = []; lBytes.reserveCapacity(n)
        var odd: [Bool] = []; odd.reserveCapacity(n)
        var fnt: [Int] = []; fnt.reserveCapacity(n)
        var fParen: [Int] = []; fParen.reserveCapacity(n)
        // At most 8 distinct key insertions occur per line, so reserveCapacity eliminates rehashing.
        var idxMap: [Key: Int] = [:]; idxMap.reserveCapacity(n * 8)
        var bkts: [[Int]] = []
        func addKey(_ flags: UInt8, _ bytes: [UInt8], line: Int) {
            let key = Key(flags: flags, bytes: bytes)
            if let id = idxMap[key] { bkts[id].append(line) }
            else { idxMap[key] = bkts.count; bkts.append([line]) }
        }
        var totalBytes = 0, lastSQ = -1, lastDQ = -1, lastBQ = -1
        var groupRaw: [UInt8] = [], groupTab: [UInt8] = [], groupHasNonTab = false, groupRecordedParen = false

        for i in 0..<n {
            let eff = stripPS2InState ? (ShellLineState.stripPS2Prompt(rawEff[i]) ?? rawEff[i]) : rawEff[i]
            let bytes = Array(eff.utf8)
            totalBytes += bytes.count
            var trailingBS = 0
            for b in bytes.reversed() { if b == 0x5C { trailingBS += 1 } else { break } }
            let isOdd = (trailingBS & 1) == 1
            let contentEnd = isOdd ? (bytes.count - 1) : bytes.count
            var nt = 0
            while nt < contentEnd && bytes[nt] == 0x09 { nt += 1 }
            let firstP = bytes.firstIndex(of: 0x29)
            if bytes.contains(0x27) { lastSQ = i }; if bytes.contains(0x22) { lastDQ = i }; if bytes.contains(0x60) { lastBQ = i }
            lBytes.append(bytes); odd.append(isOdd); fnt.append(nt); fParen.append(firstP ?? -1)

            // Quoted delimiter entries do not interpret trailing backslash as continuation.
            addKey(1, bytes, line: i)
            var qnt = 0
            while qnt < bytes.count && bytes[qnt] == 0x09 { qnt += 1 }
            addKey(3, Array(bytes[qnt...]), line: i)
            if let p = firstP {
                addKey(5, Array(bytes[..<p]), line: i)
                let tabPrefix = p > qnt ? Array(bytes[qnt..<p]) : []
                addKey(7, tabPrefix, line: i)
            }

            // Unquoted delimiter entries accumulate across backslash-continuation lines.
            let content = bytes[..<contentEnd]
            if !groupRecordedParen, let p = firstP {
                var pr = groupRaw; pr.append(contentsOf: content[..<p])
                addKey(4, pr, line: i)
                var pt = groupTab
                if groupHasNonTab {
                    pt.append(contentsOf: content[..<p])
                } else {
                    var k = content.startIndex
                    while k < p && content[k] == 0x09 { k += 1 }
                    pt.append(contentsOf: content[k..<p])
                }
                addKey(6, pt, line: i)
                groupRecordedParen = true
            }
            groupRaw.append(contentsOf: content)
            if groupHasNonTab {
                groupTab.append(contentsOf: content)
            } else {
                var k = content.startIndex
                while k < content.endIndex && content[k] == 0x09 { k += 1 }
                if k < content.endIndex {
                    groupHasNonTab = true
                    groupTab.append(contentsOf: content[k...])
                }
            }
            if !isOdd {
                addKey(0, groupRaw, line: i)
                addKey(2, groupTab, line: i)
                // Reassign to empty literals so COW storage shared with idxMap keys is not reallocated with old capacity.
                groupRaw = []
                groupTab = []
                groupHasNonTab = false
                groupRecordedParen = false
            }
        }

        var nNonOdd = [Int](repeating: n, count: n)
        var nNonEmpty = [Int](repeating: n, count: n)
        var nNonTab = [Int](repeating: n, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            let contentEnd = odd[i] ? (lBytes[i].count - 1) : lBytes[i].count
            nNonOdd[i] = !odd[i] ? i : (i + 1 < n ? nNonOdd[i + 1] : n)
            nNonEmpty[i] = (!odd[i] || contentEnd > 0) ? i : (i + 1 < n ? nNonEmpty[i + 1] : n)
            nNonTab[i] = (!odd[i] || fnt[i] < contentEnd) ? i : (i + 1 < n ? nNonTab[i + 1] : n)
        }
        self.lineBytes = lBytes
        self.oddBS = odd
        self.firstNonTab = fnt
        self.firstParen = fParen
        self.lastSingleQuoteLine = lastSQ; self.lastDoubleQuoteLine = lastDQ; self.lastBacktickLine = lastBQ
        self.nextNonOdd = nNonOdd
        self.nextNonEmptyBS = nNonEmpty
        self.nextNonTabBS = nNonTab
        self.index = idxMap
        self.buckets = bkts
        self.cursors = [Int](repeating: 0, count: bkts.count)
        self.parenFallbackRemaining = max(65_536, totalBytes * 2)
        self.nestedAdvanceRemaining = max(65_536, totalBytes * 2)
    }

    private mutating func firstMatch(flags: UInt8, bytes: [UInt8], floor: Int, searchFrom: Int, advanceCursor: Bool = true) -> Int? {
        guard let id = index[Key(flags: flags, bytes: bytes)] else { return nil }
        let arr = buckets[id]
        if !advanceCursor {
            var lo = 0, hi = arr.count
            while lo < hi {
                nestedAdvanceRemaining -= 1
                if nestedAdvanceRemaining < 0 { return nil }
                let mid = lo + ((hi - lo) >> 1)
                if arr[mid] < searchFrom { lo = mid + 1 } else { hi = mid }
            }
            return lo < arr.count ? arr[lo] : nil
        }
        var c = cursors[id]
        while c < arr.count && arr[c] < floor { c += 1 }
        cursors[id] = c
        var k = c
        while k < arr.count && arr[k] < searchFrom { k += 1 }
        return k < arr.count ? arr[k] : nil
    }

    mutating func resetCursors() { for i in cursors.indices { cursors[i] = 0 } }

    mutating func closesAfter(
        doc: ShellLineState.PendingDoc,
        contScalars: [UnicodeScalar],
        contHasNonTab: Bool,
        contOverflow: Bool,
        closeLineOddBS: Bool,
        afterLineIdx: Int,
        advanceCursor: Bool = true
    ) -> (closeLine: Int?, usedParenClose: Bool, parenByteOffset: Int, overflow: Bool) {
        let n = lineBytes.count
        let floor = afterLineIdx + 1
        guard floor < n else { return (nil, false, 0, false) }
        let delimBytes = Array(String(String.UnicodeScalarView(doc.delimScalars)).utf8)
        var searchFrom = floor

        let prevOddLine = afterLineIdx >= 0 && afterLineIdx < n && oddBS[afterLineIdx]
        if !doc.quoted && (closeLineOddBS || prevOddLine) {
            var ovf = closeLineOddBS ? contOverflow : false
            var hasNonTab = closeLineOddBS ? contHasNonTab : false
            var matched = 0
            if closeLineOddBS && !ovf {
                let contBytes = Array(String(String.UnicodeScalarView(contScalars)).utf8)
                if contBytes.count > delimBytes.count || !delimBytes.starts(with: contBytes) {
                    ovf = true
                } else {
                    matched = contBytes.count
                }
            }
            if ovf {
                searchFrom = nextNonOdd[floor]
                if searchFrom < n { searchFrom += 1 }
            } else {
                var cur = floor
                while cur < n {
                    cur = (doc.stripTabs && !hasNonTab) ? nextNonTabBS[cur] : nextNonEmptyBS[cur]
                    guard cur < n else { return (nil, false, 0, false) }
                    if !advanceCursor {
                        nestedAdvanceRemaining -= 1
                        if nestedAdvanceRemaining < 0 { return (nil, false, 0, true) }
                    }
                    let bytes = lineBytes[cur]
                    let end = oddBS[cur] ? (bytes.count - 1) : bytes.count
                    var pos = (doc.stripTabs && !hasNonTab) ? firstNonTab[cur] : 0
                    while pos < end {
                        let b = bytes[pos]
                        if doc.allowParenClose && b == 0x29 && matched == delimBytes.count {
                            return (cur, true, pos, false)
                        }
                        hasNonTab = true
                        if matched < delimBytes.count && b == delimBytes[matched] {
                            matched += 1
                        } else {
                            ovf = true
                            break
                        }
                        pos += 1
                    }
                    if !oddBS[cur] {
                        if !ovf && matched == delimBytes.count { return (cur, false, 0, false) }
                        searchFrom = cur + 1
                        break
                    }
                    if ovf {
                        searchFrom = nextNonOdd[cur]
                        if searchFrom < n { searchFrom += 1 }
                        break
                    }
                    cur += 1
                }
                if cur >= n { return (nil, false, 0, false) }
            }
        }

        if searchFrom < n {
            let baseFlags: UInt8 = (doc.quoted ? 1 : 0) | (doc.stripTabs ? 2 : 0)
            let exactLine = firstMatch(flags: baseFlags, bytes: delimBytes, floor: floor, searchFrom: searchFrom, advanceCursor: advanceCursor)
            if !advanceCursor && nestedAdvanceRemaining < 0 { return (nil, false, 0, true) }
            var parenLine: Int? = nil
            var parenOff = -1
            if doc.allowParenClose {
                if !doc.quoted || !delimBytes.contains(0x29) {
                    parenLine = firstMatch(flags: baseFlags | 4, bytes: delimBytes, floor: floor, searchFrom: searchFrom, advanceCursor: advanceCursor)
                    if !advanceCursor && nestedAdvanceRemaining < 0 { return (nil, false, 0, true) }
                } else {
                    let limit = exactLine ?? n
                    for i in searchFrom..<limit {
                        let bytes = lineBytes[i]
                        let start = doc.stripTabs ? firstNonTab[i] : 0
                        parenFallbackRemaining -= max(1, min(bytes.count - start, delimBytes.count + 2))
                        if parenFallbackRemaining < 0 { return (nil, false, 0, true) }
                        let end = start + delimBytes.count
                        if end < bytes.count && bytes[end] == 0x29 && bytes[start..<end].elementsEqual(delimBytes) {
                            parenLine = i
                            parenOff = end
                            break
                        }
                    }
                }
            }
            if let p = parenLine, exactLine == nil || p < exactLine! {
                if parenOff < 0 {
                    let pOff = firstParen[p]
                    parenOff = pOff >= 0 ? pOff : lineBytes[p].count
                }
                return (p, true, parenOff, false)
            }
            if let e = exactLine { return (e, false, 0, false) }
        }
        return (nil, false, 0, false)
    }

    private static func resolveActiveAndOuterHeredocs(
        state c: inout ShellLineState,
        afterLineIdx startAfterLineIdx: Int,
        initialContScalars: [UnicodeScalar] = [],
        initialContHasNonTab: Bool = false,
        initialContOverflow: Bool = false,
        initialCloseLineOddBS: Bool = false,
        index: inout HeredocCloserIndex?,
        makeIndex: () -> HeredocCloserIndex
    ) -> (firstGroupCloseLine: Int?, lastCloseLine: Int?, usedParenClose: Bool, overflow: Bool) {
        if index == nil { index = makeIndex() }
        var curAfterLine = startAfterLineIdx
        var firstGroupClose: Int? = nil
        var lastClosed: Int? = nil
        var anyParen = false
        var isFirst = true
        if c.activeHeredocs.isEmpty || c.backslashContinues {
            var scanLine = startAfterLineIdx + 1
            let totalLines = index!.lineBytes.count
            while (c.activeHeredocs.isEmpty || c.backslashContinues) && c.hasPendingHeredoc && scanLine < totalLines {
                let bytes = index!.lineBytes[scanLine]
                index!.nestedAdvanceRemaining -= max(1, bytes.count)
                if index!.nestedAdvanceRemaining < 0 { return (nil, nil, false, true) }
                c.advance(line: String(decoding: bytes, as: UTF8.self), lineIdx: scanLine)
                if c.overflow { return (nil, nil, false, true) }
                curAfterLine = scanLine
                scanLine += 1
            }
            isFirst = false
        }
        while !c.activeHeredocs.isEmpty && !c.backslashContinues {
            let docs = c.activeHeredocs
            let useInit = isFirst
            let advCur = isFirst
            isFirst = false
            let r0 = index!.closesAfter(
                doc: docs[0],
                contScalars: useInit ? initialContScalars : [],
                contHasNonTab: useInit ? initialContHasNonTab : false,
                contOverflow: useInit ? initialContOverflow : false,
                closeLineOddBS: useInit ? initialCloseLineOddBS : false,
                afterLineIdx: curAfterLine,
                advanceCursor: advCur
            )
            if r0.overflow { return (nil, nil, false, true) }
            guard let firstClose = r0.closeLine else { break }
            if useInit { firstGroupClose = firstClose }
            var groupClose = firstClose
            var groupParen = r0.usedParenClose
            var groupParenOff = r0.parenByteOffset
            var allGroupClosed = true
            if !groupParen {
                for nextDoc in docs.dropFirst() {
                    let rNext = index!.closesAfter(
                        doc: nextDoc, contScalars: [], contHasNonTab: false, contOverflow: false,
                        closeLineOddBS: false, afterLineIdx: groupClose, advanceCursor: advCur
                    )
                    if rNext.overflow { return (nil, nil, false, true) }
                    if let cl = rNext.closeLine {
                        groupClose = cl
                        if rNext.usedParenClose { groupParen = true; groupParenOff = rNext.parenByteOffset; break }
                    } else {
                        allGroupClosed = false
                        break
                    }
                }
            }
            lastClosed = groupClose
            if groupParen { anyParen = true }
            guard allGroupClosed else { break }
            c.activeHeredocs.removeAll()
            c.activeHeredocStartLine = nil
            c.heredocContScalars = []
            c.heredocContOverflow = false
            c.heredocContHasNonTab = false
            if groupParen {
                c.usedHeredocParenClose = true
                let bytes = index!.lineBytes[groupClose]
                let off = min(groupParenOff, bytes.count)
                index!.nestedAdvanceRemaining -= max(1, bytes.count - off)
                if index!.nestedAdvanceRemaining < 0 { return (nil, nil, false, true) }
                let tail = String(decoding: bytes[off...], as: UTF8.self)
                c.advance(line: tail, lineIdx: groupClose)
                if c.overflow { return (nil, nil, false, true) }
                curAfterLine = groupClose
                if !c.activeHeredocs.isEmpty && !c.backslashContinues { continue }
            }
            guard c.hasPendingHeredoc else { break }
            var scanLine = groupClose + 1
            let totalLines = index!.lineBytes.count
            while c.activeHeredocs.isEmpty && c.hasPendingHeredoc && scanLine < totalLines {
                let bytes = index!.lineBytes[scanLine]
                index!.nestedAdvanceRemaining -= max(1, bytes.count)
                if index!.nestedAdvanceRemaining < 0 { return (nil, nil, false, true) }
                c.advance(line: String(decoding: bytes, as: UTF8.self), lineIdx: scanLine)
                if c.overflow { return (nil, nil, false, true) }
                curAfterLine = scanLine
                scanLine += 1
            }
            if c.activeHeredocs.isEmpty || c.backslashContinues { break }
        }
        return (firstGroupClose, lastClosed, anyParen, false)
    }

    static func extendActiveHeredocBody(bodySt: inout ShellLineState, localBodies: inout [Range<Int>], scanEnd: Int, midCount: Int, closeLine: String, tailAfterClose: [String], recordMain: Bool, addLineIdx: Int, stripPS2InState: Bool, index: inout HeredocCloserIndex?, makeIndex: () -> HeredocCloserIndex) -> (closeLine: Int?, usedParenClose: Bool, overflow: Bool) {
        guard bodySt.hasPendingHeredoc else { return (nil, false, false) }
        let activeStLine: Int? = bodySt.activeHeredocs.isEmpty ? nil : bodySt.activeHeredocStartLine
        if let st = activeStLine, st > scanEnd + midCount { return (nil, false, false) }
        if !recordMain {
            var closedAt: Int? = nil
            for (ti, tl) in tailAfterClose.enumerated() {
                let curLineIdx = scanEnd + midCount + 1 + ti
                let prevCount = bodySt.activeHeredocs.count
                let prevStart = bodySt.activeHeredocStartLine
                let ef = stripPS2InState ? (ShellLineState.stripPS2Prompt(tl) ?? tl) : tl
                bodySt.advance(line: ef, lineIdx: curLineIdx)
                if bodySt.overflow { return (nil, false, true) }
                if prevCount > 0 && (bodySt.activeHeredocs.count < prevCount || bodySt.activeHeredocStartLine != prevStart) { closedAt = curLineIdx }
                if !bodySt.hasPendingHeredoc { break }
            }
            localBodies = bodySt.completedLexemeBodies
            return (closedAt, bodySt.usedHeredocParenClose, false)
        }
        let startedOnClose = activeStLine.map { $0 == scanEnd + midCount } ?? true
        let res = resolveActiveAndOuterHeredocs(
            state: &bodySt,
            afterLineIdx: addLineIdx,
            initialContScalars: startedOnClose ? [] : bodySt.heredocContScalars,
            initialContHasNonTab: startedOnClose ? false : bodySt.heredocContHasNonTab,
            initialContOverflow: startedOnClose ? false : bodySt.heredocContOverflow,
            initialCloseLineOddBS: startedOnClose ? false : endsWithOddBackslash(closeLine),
            index: &index,
            makeIndex: makeIndex
        )
        if let stLine = activeStLine, let firstClose = res.firstGroupCloseLine {
            let hi = min(scanEnd, firstClose)
            if stLine + 1 < hi {
                var upper = hi
                while let last = localBodies.last, last.lowerBound >= stLine + 1 {
                    upper = max(upper, last.upperBound)
                    localBodies.removeLast()
                }
                if let last = localBodies.last, last.upperBound >= stLine + 1 {
                    localBodies[localBodies.count - 1] = last.lowerBound..<max(last.upperBound, upper)
                } else {
                    localBodies.append((stLine + 1)..<upper)
                }
            }
        }
        return (res.lastCloseLine, res.usedParenClose, res.overflow)
    }

    static func filterOutsideAllBodies<T>(_ items: [T], stateBodies: [[Range<Int>]], index: (T) -> Int, shouldCheck: (T) -> Bool) -> [T] {
        guard !items.isEmpty, !stateBodies.isEmpty, !stateBodies.contains(where: \.isEmpty) else { return items }
        var cursors = [Int](repeating: 0, count: stateBodies.count)
        var kept: [T] = []
        kept.reserveCapacity(items.count)
        for item in items {
            guard shouldCheck(item) else { kept.append(item); continue }
            let idx = index(item)
            var insideAll = true
            for si in stateBodies.indices {
                let bodies = stateBodies[si]
                var bi = cursors[si]
                while bi < bodies.count && bodies[bi].upperBound <= idx { bi += 1 }
                cursors[si] = bi
                if !(bi < bodies.count && bodies[bi].contains(idx)) { insideAll = false }
            }
            if !insideAll { kept.append(item) }
        }
        return kept
    }

    static func isInQuoteFrame(_ s: ShellLineState) -> Bool {
        switch s.frames.last?.kind { case .single, .ansiC, .double, .backtick: return true; case nil, .cmdSub: return false }
    }

    static func isCmdSubStatementAllowed(_ ef: String, isCmdLine: Bool, hasHDStart: Bool) -> Bool {
        if isCmdLine || hasHDStart { return true }
        let u = ef.unicodeScalars; var lo = u.startIndex, hi = u.endIndex
        while lo < hi && (u[lo] == " " || u[lo] == "\t") { lo = u.index(after: lo) }
        while hi > lo && (u[u.index(before: hi)] == " " || u[u.index(before: hi)] == "\t") { hi = u.index(before: hi) }
        let t = String(u[lo..<hi])
        if t.isEmpty || t.hasPrefix("#") { return true }
        if t.hasPrefix(")") {
            let tu = t.unicodeScalars; var p = tu.startIndex
            while p < tu.endIndex && (tu[p] == ")" || tu[p] == "\"" || tu[p] == ";" || tu[p] == "|" || tu[p] == "&" || tu[p] == " " || tu[p] == "\t") { p = tu.index(after: p) }
            if p == tu.endIndex || tu[p] == "#" { return true }
            let rest = String(tu[p...]); return ShellLineState.looksLikeShellCommandOpener(rest) || hasHeredocStart(rest)
        }
        if t == "fi" || t == "done" || t == "esac" || t == "then" || t == "else" || t == "do" || t == "{" || t == "}" || t == "(" { return true }
        let tu = t.unicodeScalars; if tu.contains(where: { $0 == " " || $0 == "\t" || $0 == ":" || $0 == "<" || $0 == ">" }) { return false }
        if (t.hasPrefix("/") && tu.count >= 2) || ((t.hasPrefix("./") || t.hasPrefix("~/")) && tu.count >= 3) || (t.hasPrefix("../") && tu.count >= 4) { return true }
        guard let f = tu.first else { return false }
        return ((f >= "a" && f <= "z") || f == "_") && tu.allSatisfy({ ($0 >= "A" && $0 <= "Z") || ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "." || $0 == "_" || $0 == "+" || $0 == "-" }) && !ShellLineState.diagnosticLeadingWords.contains(t.lowercased())
    }

    static func canKeepContState(_ s: ShellLineState, afterLineIdx: Int, index: inout HeredocCloserIndex?, makeIndex: () -> HeredocCloserIndex) -> (keep: Bool, overflow: Bool) {
        if s.hasPendingHeredoc { return (true, false) }
        if s.backslashContinues && !isInQuoteFrame(s) { return (true, false) }
        guard !s.frames.isEmpty else { return (false, false) }
        if !isInQuoteFrame(s) { return (true, false) }
        if index == nil { index = makeIndex() }
        let origKind = s.frames.last?.kind
        let lastQ: Int = { switch origKind { case .single, .ansiC: return index!.lastSingleQuoteLine; case .double: return index!.lastDoubleQuoteLine; case .backtick: return index!.lastBacktickLine; case nil, .cmdSub: return -1 } }()
        guard afterLineIdx < lastQ else { return (false, false) }
        var probe = s; probe.completedLexemeBodies = []; probe.lastClosedInnerBodies = []
        let limit = min(index!.lineBytes.count, lastQ + 1)
        for scanLine in (afterLineIdx + 1)..<limit {
            let bytes = index!.lineBytes[scanLine]
            index!.nestedAdvanceRemaining -= max(1, bytes.count)
            if index!.nestedAdvanceRemaining < 0 { return (false, true) }
            let lineStr = String(decoding: bytes, as: UTF8.self)
            probe.advance(line: lineStr, lineIdx: scanLine)
            if probe.overflow { return (false, true) }
            if !isInQuoteFrame(probe) || probe.hasPendingHeredoc { return (true, false) }
            if probe.firstPreExistingClose != nil {
                if probe.frames.last?.kind != origKind { return (true, false) }
                var hasLL = false; if bytes.count >= 2 { for k in 1..<bytes.count where bytes[k - 1] == 0x3C && bytes[k] == 0x3C { hasLL = true; break } }
                if !hasLL { return (true, false) }
                var f = ShellLineState(allowHeredocParenClose: probe.allowHeredocParenClose, treatHashAsComment: probe.treatHashAsComment); f.advance(line: lineStr, lineIdx: scanLine, allowContractionSkip: true); if f.overflow { return (false, true) }
                if !f.hasPendingHeredoc { return (true, false) }
            }
        }
        return (false, false)
    }

    static func resetUnpromptedBodyIfDisallowed(ef: String, isCmdLine: Bool, isPrompt: Bool = false, bodyFromUnprompted: inout Bool, bodySt: inout ShellLineState, sawHashComment: inout Bool, usedHeredocParenClose: inout Bool) {
        guard bodyFromUnprompted && bodySt.hasUnclosedLexeme && !isInQuoteFrame(bodySt) && !bodySt.backslashContinues && !bodySt.hasPendingHeredoc && (isPrompt || !isCmdSubStatementAllowed(ef, isCmdLine: isCmdLine, hasHDStart: hasHeredocStart(ef))) else { return }
        if bodySt.usedHeredocParenClose { usedHeredocParenClose = true }; if bodySt.sawHashComment { sawHashComment = true }
        let prev = bodySt.completedLexemeBodies; bodySt = ShellLineState(allowHeredocParenClose: bodySt.allowHeredocParenClose, treatHashAsComment: bodySt.treatHashAsComment); bodySt.completedLexemeBodies = prev; bodyFromUnprompted = false
    }

    static func advanceOpenBody(ef: String, lineIdx: Int, bodyFromUnprompted: inout Bool, bodySt: inout ShellLineState, sawHashComment: inout Bool, usedHeredocParenClose: inout Bool, index: inout HeredocCloserIndex?, makeIndex: () -> HeredocCloserIndex) -> Bool {
        let wasInQ = isInQuoteFrame(bodySt) && !bodySt.hasPendingHeredoc
        bodySt.advance(line: ef, lineIdx: lineIdx); if bodySt.overflow { return true }
        if bodyFromUnprompted && isInQuoteFrame(bodySt) && !bodySt.hasPendingHeredoc && !(wasInQ && bodySt.firstPreExistingClose == nil) {
            let ck = canKeepContState(bodySt, afterLineIdx: lineIdx, index: &index, makeIndex: makeIndex); if ck.overflow { return true }
            if !ck.keep { if bodySt.usedHeredocParenClose { usedHeredocParenClose = true }; if bodySt.sawHashComment { sawHashComment = true }; let prev = bodySt.completedLexemeBodies; bodySt = ShellLineState(allowHeredocParenClose: bodySt.allowHeredocParenClose, treatHashAsComment: bodySt.treatHashAsComment); bodySt.completedLexemeBodies = prev; bodyFromUnprompted = false }
        }
        if !bodySt.hasUnclosedLexeme && !bodySt.backslashContinues { bodyFromUnprompted = false }
        return false
    }

    static func advanceWeakCont(ef: String, lineIdx: Int, isCmdLine: Bool, hasHDStart: Bool, weakCont: inout ShellLineState?, bodySt: inout ShellLineState, bodyFromUnprompted: inout Bool, sawHashComment: inout Bool, usedHeredocParenClose: inout Bool, index: inout HeredocCloserIndex?, makeIndex: () -> HeredocCloserIndex) -> Bool {
        guard var wc = weakCont else { return false }; weakCont = nil
        if !isInQuoteFrame(wc) && !wc.backslashContinues && !wc.hasPendingHeredoc && !isCmdSubStatementAllowed(ef, isCmdLine: isCmdLine, hasHDStart: hasHDStart) { return false }
        let wasInQ = isInQuoteFrame(wc) && !wc.hasPendingHeredoc
        wc.advance(line: ef, lineIdx: lineIdx); if wc.overflow { return true }
        if wc.sawHashComment { sawHashComment = true }
        if wc.hasPendingHeredoc {
            if bodySt.usedHeredocParenClose { usedHeredocParenClose = true }; if bodySt.sawHashComment { sawHashComment = true }
            let prev = bodySt.completedLexemeBodies; bodySt = wc; bodySt.completedLexemeBodies = prev; bodyFromUnprompted = true; return false
        }
        if wasInQ && isInQuoteFrame(wc) && wc.firstPreExistingClose == nil { weakCont = wc; return false }
        let ck = canKeepContState(wc, afterLineIdx: lineIdx, index: &index, makeIndex: makeIndex); if ck.overflow { return true }; if ck.keep { weakCont = wc }
        return false
    }

    static func advanceUnpromptedBody(ef: String, lineIdx: Int, allowHeredocParenClose: Bool, treatHashAsComment: Bool, bodySt: inout ShellLineState, bodyFromUnprompted: inout Bool, sawHashComment: inout Bool, usedHeredocParenClose: inout Bool, index: inout HeredocCloserIndex?, makeIndex: () -> HeredocCloserIndex) -> Bool {
        var tmp = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment)
        tmp.advance(line: ef, lineIdx: lineIdx, allowContractionSkip: true); if tmp.overflow { return true }
        if tmp.sawHashComment { sawHashComment = true }
        let ck = canKeepContState(tmp, afterLineIdx: lineIdx, index: &index, makeIndex: makeIndex); if ck.overflow { return true }
        if ck.keep { if bodySt.usedHeredocParenClose { usedHeredocParenClose = true }; if bodySt.sawHashComment { sawHashComment = true }; let prev = bodySt.completedLexemeBodies; bodySt = tmp; bodySt.completedLexemeBodies = prev; bodyFromUnprompted = true }
        return false
    }

    static func advanceUnpromptedHeredoc(ef: String, lineIdx: Int, isCmdLine: Bool, allowHeredocParenClose: Bool, treatHashAsComment: Bool, unpromptedCont: inout ShellLineState?, index: inout HeredocCloserIndex?, makeIndex: () -> HeredocCloserIndex) -> (skipUntil: Int, sawHash: Bool, usedParenClose: Bool, overflow: Bool) {
        var cand: ShellLineState? = nil, wasInQ = false
        if var uc = unpromptedCont {
            unpromptedCont = nil
            if !isInQuoteFrame(uc) && !uc.backslashContinues && !uc.hasPendingHeredoc && !isCmdSubStatementAllowed(ef, isCmdLine: isCmdLine, hasHDStart: hasHeredocStart(ef)) { return (0, false, false, false) }
            wasInQ = isInQuoteFrame(uc) && !uc.hasPendingHeredoc; uc.advance(line: ef, lineIdx: lineIdx)
            if uc.overflow { return (0, false, false, true) }; cand = uc
        } else if isCmdLine || hasHeredocStart(ef) {
            var s = ShellLineState(allowHeredocParenClose: allowHeredocParenClose, treatHashAsComment: treatHashAsComment)
            s.advance(line: ef, lineIdx: lineIdx, allowContractionSkip: true); if s.overflow { return (0, false, false, true) }; cand = s
        }
        guard var c = cand else { return (0, false, false, false) }
        if !c.activeHeredocs.isEmpty && !c.backslashContinues {
            let res = resolveActiveAndOuterHeredocs(state: &c, afterLineIdx: lineIdx, index: &index, makeIndex: makeIndex); if res.overflow { return (0, false, false, true) }
            if let end = res.lastCloseLine, c.activeHeredocs.isEmpty { let ck = canKeepContState(c, afterLineIdx: end, index: &index, makeIndex: makeIndex); if ck.overflow { return (0, false, false, true) }; if ck.keep { unpromptedCont = c } }
            return (res.lastCloseLine.map { $0 + 1 } ?? 0, c.sawHashComment, res.usedParenClose || c.usedHeredocParenClose, false)
        }
        if wasInQ && isInQuoteFrame(c) && c.firstPreExistingClose == nil { unpromptedCont = c; return (0, c.sawHashComment, false, false) }
        let ck = canKeepContState(c, afterLineIdx: lineIdx, index: &index, makeIndex: makeIndex); if ck.overflow { return (0, false, false, true) }
        if ck.keep { unpromptedCont = c }; return (0, c.sawHashComment, false, false)
    }
}
