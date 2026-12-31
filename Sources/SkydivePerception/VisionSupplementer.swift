import CoreGraphics
import Foundation
import SkydiveCore
import Vision

// MARK: - Vision Text Recognition Seam

public protocol TextRecognizing: Sendable {
    func recognizeText(in cgImage: CGImage) async throws -> [RecognizedTextBox]
}

/// Production Vision ANE/GPU recognizer: `VNRecognizeTextRequest`, `.accurate`, `["ja-JP", "en-US"]`, `usesLanguageCorrection = true`.
public struct LiveVisionTextRecognizer: TextRecognizing, Sendable {
    public static let canonicalLanguages: [String] = ["ja-JP", "en-US"]

    public init() {}

    public func recognizeText(in cgImage: CGImage) async throws -> [RecognizedTextBox] {
        try Task.checkCancellation()

        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()

            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = Self.canonicalLanguages
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
            try handler.perform([request])

            try Task.checkCancellation()

            let observations = request.results ?? []
            var boxes: [RecognizedTextBox] = []
            boxes.reserveCapacity(observations.count)

            for observation in observations {
                guard let top = observation.topCandidates(1).first else {
                    continue
                }
                let trimmed = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    continue
                }
                boxes.append(
                    RecognizedTextBox(
                        text: trimmed,
                        confidence: top.confidence,
                        visionBottomLeftNormalizedRect: observation.boundingBox
                    )
                )
            }

            return VisionSupplementer.refineRecognizedBoxesToGlyphInk(boxes, in: cgImage)
        }.value
    }
}

// MARK: - VisionSupplementer Actor

public actor VisionSupplementer {
    public static let sparseActionableAXThreshold: Int = 8
    public static let axMergeIoUThreshold: Double = 0.50
    public static let axContainedOCROverlapThreshold: Double = 0.80
    public static let maxCacheEntries: Int = 16
    /// Hard S3 input pixel cap: downscales longest edge to `<= 1,024 px` before `VNRecognizeTextRequest`
    /// to prevent unbounded full-display Retina OCR blow-ups and keep S3 p95 `<= 120 ms` (M0 warm p95: `97.1 ms`).
    public static let maxOCRInputLongestEdgePx: Int = 1_024
    public static let sameLineMergeMaxMidYDeltaPt: CGFloat = 6.0
    public static let sameLineMergeMaxXGapPt: CGFloat = 12.0

    private static let nonActionableAXRoles: Set<String> = [
        "AXStaticText",
        "AXImage",
        "AXHeading"
    ]

    private static let broadContainerAXRoles: Set<String> = [
        "AXWindow",
        "AXScrollArea",
        "AXSplitGroup",
        "AXWebArea",
        "AXApplication"
    ]

    private static let englishStopWords: Set<String> = [
        "a", "an", "and", "app", "application", "at", "button", "by", "can", "change",
        "choose", "click", "control", "do", "double", "drag", "element", "enter", "find",
        "for", "from", "go", "help", "how", "i", "icon", "in", "inspect", "into", "is",
        "it", "item", "left", "make", "me", "menu", "move", "of", "on", "open", "or",
        "please", "press", "right", "screen", "scroll", "select", "set", "show", "switch",
        "tap", "target", "that", "the", "this", "to", "turn", "type", "use", "using",
        "where", "which", "window", "with", "you"
    ]

    private static let japaneseGenericTokens: Set<String> = [
        "アプリ", "ウィンドウ", "クリック", "コントロール", "タップ", "ダブルクリック",
        "ドラッグ", "ボタン", "メニュー", "画面", "項目", "要素", "選択", "操作",
        "変更", "入力", "押す", "押して", "選ぶ", "選んで", "開く", "開いて", "変える",
        "変えて", "する", "して", "ください", "お願い", "お願いします", "どこ", "どこで",
        "どうやって", "なに", "何", "これ", "それ", "あれ", "この", "その", "あの",
        "今回", "やっぱり", "やはり"
    ]

    private static let japaneseGenericVerbPhrases: [String] = [
        "ダブルクリックして", "クリックして", "変更して", "入力して", "選択して",
        "押して", "押す", "選んで", "選ぶ", "開いて", "開く", "変えて", "変える", "書いて", "書く"
    ]

    private static let japaneseAttachableGenericSuffixes: [String] = [
        "ダブルクリック", "コントロール", "ウィンドウ", "クリック", "メニュー", "アプリ", "ボタン"
    ]

    private static let bilingualUITermAliases: [String: [String]] = [
        "右": ["right"],
        "左": ["left"],
        "上": ["top", "up"],
        "下": ["bottom", "down"],
        "棒グラフ": ["bar"],
        "折れ線": ["line"],
        "折れ線グラフ": ["line", "折れ線"],
        "面グラフ": ["area"],
        "凡例": ["legend"],
        "判例": ["legend", "凡例"],
        "レジェンド": ["legend", "凡例"],
        "削除": ["delete"],
        "保存": ["save"],
        "タイトル": ["title"],
        "グラフ": ["chart"],
        "メモ": ["note", "notes", "memo"]
    ]

    private static let quotedTypedValuePayloadRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "(?:「[^」]+」|『[^』]+』|\"[^\"]+\"|“[^”]+”|'[^']+'|‘[^’]+’)[ \\t]*(?=(?:と入力|を入力|と書いて|に変えて|に変更して))",
        options: []
    )

    private static let unquotedFieldTypedValuePayloadRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "((?:タイトル|名前|本文|テキスト)(?:を|だけ))[ \\t]*[^\\s、。！？,.!?「」『』\"“”'‘’をにへでがはとやもて]+[ \\t]*(?=(?:に変えて|に変更して|と入力|を入力|と書いて))",
        options: []
    )

    private struct CachedOCREntry: Sendable {
        let cropBounds: QuantizedQuartzRect
        let boxes: [RecognizedTextBox]
    }

    private struct InFlightSlot {
        let ticket: UInt64
        let epoch: UInt64
        let task: Task<[RecognizedTextBox], any Error>
    }

    private let recognizer: any TextRecognizing
    private let maxEntries: Int
    private let maxInputLongestEdgePx: Int
    private let clock: any PerceptionClock

    private var cache: [OCRCacheKey: CachedOCREntry] = [:]
    private var lruOrder: [OCRCacheKey] = []

    private var nextRequestTicket: UInt64 = 0
    private var latestRequestedTicket: UInt64 = 0
    private var latestRequestedEpoch: UInt64 = 0
    private var inFlightSlot: InFlightSlot?

    public init(
        recognizer: any TextRecognizing = LiveVisionTextRecognizer(),
        maxCacheEntries: Int = VisionSupplementer.maxCacheEntries,
        maxInputLongestEdgePx: Int = VisionSupplementer.maxOCRInputLongestEdgePx,
        clock: any PerceptionClock = SystemPerceptionClock()
    ) {
        self.recognizer = recognizer
        self.maxEntries = max(1, maxCacheEntries)
        self.maxInputLongestEdgePx = max(1, maxInputLongestEdgePx)
        self.clock = clock
    }

    public func clearCache() {
        cache.removeAll()
        lruOrder.removeAll()
    }

    public func cachedEntryCount() -> Int {
        cache.count
    }

    public static func actionableAXCandidateCount(in snapshot: ObservationSnapshot) -> Int {
        snapshot.candidates.reduce(into: 0) { count, candidate in
            if candidate.isAXCandidate,
               candidate.enabled,
               !nonActionableAXRoles.contains(candidate.role) {
                count += 1
            }
        }
    }

    public static func evaluateTriggers(
        axSnapshot: ObservationSnapshot,
        userUtterance: String,
        forceRegionInspection: Bool
    ) -> Set<VisionTriggerReason> {
        var reasons: Set<VisionTriggerReason> = []

        if axSnapshot.isPartialSnapshot
            || actionableAXCandidateCount(in: axSnapshot) < sparseActionableAXThreshold {
            reasons.insert(.sparseOrPartialAX)
        }

        let axCandidates = axSnapshot.candidates.filter(\.isAXCandidate)
        let extractedTerms = extractUtteranceContentTerms(from: userUtterance)
        if !extractedTerms.isEmpty,
           !allTermsMatch(terms: extractedTerms, against: axCandidates) {
            reasons.insert(.utteranceTermAbsentFromAX)
        }

        if forceRegionInspection {
            reasons.insert(.explicitRegionInspection)
        }

        return reasons
    }

    public static func utteranceTermsMatchCandidates(
        userUtterance: String,
        candidates: [CandidateElement]
    ) -> Bool {
        let extractedTerms = extractUtteranceContentTerms(from: userUtterance)
        guard !extractedTerms.isEmpty else {
            return !candidates.isEmpty
        }
        return allTermsMatch(terms: extractedTerms, against: candidates)
    }

    public static func downscaleForOCRIfNeeded(
        _ cgImage: CGImage,
        maxLongestEdgePx: Int = VisionSupplementer.maxOCRInputLongestEdgePx
    ) -> CGImage {
        let cap = max(1, maxLongestEdgePx)
        let width = cgImage.width
        let height = cgImage.height
        let longest = max(width, height)
        guard width > 0, height > 0, longest > cap else {
            return cgImage
        }

        let ratio = Double(cap) / Double(longest)
        let targetWidth = max(1, Int((Double(width) * ratio).rounded()))
        let targetHeight = max(1, Int((Double(height) * ratio).rounded()))
        return ROICropper.resizeCGImage(
            cgImage,
            widthPx: targetWidth,
            heightPx: targetHeight
        ) ?? cgImage
    }

    /// Enforces single-in-flight latest-wins backpressure: cancels any older-epoch in-flight OCR task
    /// when a newer epoch arrives so queued OCR work never exceeds `1`.
    public func supplement(
        axSnapshot: ObservationSnapshot,
        windowOrROICGImage: CGImage,
        cropTransform: CropTransform,
        lumaGridHash64x36: UInt64,
        userUtterance: String,
        forceRegionInspection: Bool = false
    ) async -> VisionSupplementResult {
        let startNs = clock.nowNanoseconds()
        let triggers = Self.evaluateTriggers(
            axSnapshot: axSnapshot,
            userUtterance: userUtterance,
            forceRegionInspection: forceRegionInspection
        )

        guard !triggers.isEmpty else {
            return VisionSupplementResult(
                triggerReasons: [],
                cacheHit: false,
                mergedCandidates: axSnapshot.candidates,
                mergedIntoAXCount: 0,
                standaloneOCRCount: 0,
                recognitionErrorDescription: nil,
                latencyNanoseconds: elapsedSince(startNs)
            )
        }

        // Reject stale epochs immediately if a strictly newer epoch has already entered OCR.
        if axSnapshot.epoch < latestRequestedEpoch {
            return VisionSupplementResult(
                triggerReasons: triggers,
                cacheHit: false,
                mergedCandidates: axSnapshot.candidates,
                mergedIntoAXCount: 0,
                standaloneOCRCount: 0,
                recognitionErrorDescription: nil,
                latencyNanoseconds: elapsedSince(startNs)
            )
        }

        let windowBoundsForKey = axSnapshot.windowBoundsQuartzPt ?? cropTransform.boundsPt
        let quantizedCropBounds = QuantizedQuartzRect(cropTransform.boundsPt)
        let cacheKey = OCRCacheKey(
            windowID: axSnapshot.windowID ?? 0,
            windowBoundsQuartzPt: windowBoundsForKey,
            quantized64x36LumaHash: lumaGridHash64x36
        )

        if let cached = lookupCachedEntry(for: cacheKey, expectedCropBounds: quantizedCropBounds) {
            let merged = Self.mergeRecognizedBoxes(
                cached.boxes,
                into: axSnapshot,
                cropTransform: cropTransform
            )
            return VisionSupplementResult(
                triggerReasons: triggers,
                cacheHit: true,
                mergedCandidates: merged.candidates,
                mergedIntoAXCount: merged.mergedIntoAXCount,
                standaloneOCRCount: merged.standaloneOCRCount,
                recognitionErrorDescription: nil,
                latencyNanoseconds: elapsedSince(startNs)
            )
        }

        nextRequestTicket &+= 1
        let myTicket = nextRequestTicket
        latestRequestedTicket = myTicket
        latestRequestedEpoch = max(latestRequestedEpoch, axSnapshot.epoch)

        // Cancel and drain any active older in-flight task so concurrent recognition never exceeds 1.
        while let existing = inFlightSlot {
            existing.task.cancel()
            _ = await existing.task.result
            if inFlightSlot?.ticket == existing.ticket {
                inFlightSlot = nil
            }
            // If an even newer request arrived while waiting for the cancelled task to unwind, bow out.
            if myTicket != latestRequestedTicket || axSnapshot.epoch < latestRequestedEpoch || Task.isCancelled {
                return VisionSupplementResult(
                    triggerReasons: triggers,
                    cacheHit: false,
                    mergedCandidates: axSnapshot.candidates,
                    mergedIntoAXCount: 0,
                    standaloneOCRCount: 0,
                    recognitionErrorDescription: nil,
                    latencyNanoseconds: elapsedSince(startNs)
                )
            }
        }

        // Re-check cache in case a same-key request populated it before unwinding.
        if let cached = lookupCachedEntry(for: cacheKey, expectedCropBounds: quantizedCropBounds) {
            let merged = Self.mergeRecognizedBoxes(
                cached.boxes,
                into: axSnapshot,
                cropTransform: cropTransform
            )
            return VisionSupplementResult(
                triggerReasons: triggers,
                cacheHit: true,
                mergedCandidates: merged.candidates,
                mergedIntoAXCount: merged.mergedIntoAXCount,
                standaloneOCRCount: merged.standaloneOCRCount,
                recognitionErrorDescription: nil,
                latencyNanoseconds: elapsedSince(startNs)
            )
        }

        let cappedImage = Self.downscaleForOCRIfNeeded(
            windowOrROICGImage,
            maxLongestEdgePx: maxInputLongestEdgePx
        )
        let activeRecognizer = recognizer
        let recognitionTask = Task<[RecognizedTextBox], any Error> {
            try Task.checkCancellation()
            return try await activeRecognizer.recognizeText(in: cappedImage)
        }
        inFlightSlot = InFlightSlot(
            ticket: myTicket,
            epoch: axSnapshot.epoch,
            task: recognitionTask
        )

        let taskResult = await withTaskCancellationHandler {
            await recognitionTask.result
        } onCancel: {
            recognitionTask.cancel()
        }

        if inFlightSlot?.ticket == myTicket {
            inFlightSlot = nil
        }

        // If superseded or cancelled mid-recognition, return clean unmutated AX candidates without false error.
        let wasSuperseded = (myTicket != latestRequestedTicket) || (axSnapshot.epoch < latestRequestedEpoch)
        if wasSuperseded || Task.isCancelled {
            return VisionSupplementResult(
                triggerReasons: triggers,
                cacheHit: false,
                mergedCandidates: axSnapshot.candidates,
                mergedIntoAXCount: 0,
                standaloneOCRCount: 0,
                recognitionErrorDescription: nil,
                latencyNanoseconds: elapsedSince(startNs)
            )
        }

        switch taskResult {
        case .success(let rawBoxes):
            storeCachedEntry(
                CachedOCREntry(cropBounds: quantizedCropBounds, boxes: rawBoxes),
                for: cacheKey
            )
            let merged = Self.mergeRecognizedBoxes(
                rawBoxes,
                into: axSnapshot,
                cropTransform: cropTransform
            )
            return VisionSupplementResult(
                triggerReasons: triggers,
                cacheHit: false,
                mergedCandidates: merged.candidates,
                mergedIntoAXCount: merged.mergedIntoAXCount,
                standaloneOCRCount: merged.standaloneOCRCount,
                recognitionErrorDescription: nil,
                latencyNanoseconds: elapsedSince(startNs)
            )

        case .failure(let error):
            if error is CancellationError {
                return VisionSupplementResult(
                    triggerReasons: triggers,
                    cacheHit: false,
                    mergedCandidates: axSnapshot.candidates,
                    mergedIntoAXCount: 0,
                    standaloneOCRCount: 0,
                    recognitionErrorDescription: nil,
                    latencyNanoseconds: elapsedSince(startNs)
                )
            }

            // Fail-closed per R2-B1 / §3.5 Precedence 3: record recognitionErrorDescription and emit 0 fabricated #oM candidates.
            let description = Self.describeRecognitionError(error)
            return VisionSupplementResult(
                triggerReasons: triggers,
                cacheHit: false,
                mergedCandidates: axSnapshot.candidates,
                mergedIntoAXCount: 0,
                standaloneOCRCount: 0,
                recognitionErrorDescription: description,
                latencyNanoseconds: elapsedSince(startNs)
            )
        }
    }

    // MARK: - LRU Cache Management

    private func lookupCachedEntry(
        for key: OCRCacheKey,
        expectedCropBounds: QuantizedQuartzRect
    ) -> CachedOCREntry? {
        guard let entry = cache[key], entry.cropBounds == expectedCropBounds else {
            return nil
        }
        lruOrder.removeAll { $0 == key }
        lruOrder.append(key)
        return entry
    }

    private func storeCachedEntry(_ entry: CachedOCREntry, for key: OCRCacheKey) {
        cache[key] = entry
        lruOrder.removeAll { $0 == key }
        lruOrder.append(key)
        while lruOrder.count > maxEntries {
            let evictedKey = lruOrder.removeFirst()
            cache.removeValue(forKey: evictedKey)
        }
    }

    private func elapsedSince(_ startNs: UInt64) -> UInt64 {
        let nowNs = clock.nowNanoseconds()
        return nowNs >= startNs ? (nowNs - startNs) : 0
    }

    // MARK: - Spatial IoU Deduplication & Reading-Order Emission

    private struct MappedOCRBox {
        let text: String
        let confidence: Float
        let quartzRectPt: CGRect
    }

    private struct PreOCRAXLabelSnapshot {
        let candidateIndex: Int
        let role: String
        let screenRectPt: CGRect
        let areaPt2: Double
        let hasOriginalLabel: Bool
        let normalizedTitle: String
        let normalizedDescription: String
    }

    private static func mergeRecognizedBoxes(
        _ boxes: [RecognizedTextBox],
        into axSnapshot: ObservationSnapshot,
        cropTransform: CropTransform
    ) -> (candidates: [CandidateElement], mergedIntoAXCount: Int, standaloneOCRCount: Int) {
        var mappedBoxes: [MappedOCRBox] = []
        mappedBoxes.reserveCapacity(boxes.count)

        for box in boxes {
            let trimmed = box.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                continue
            }
            let quartzRect = CoordinateMapper.quartzRect(
                fromVisionNormalizedRect: box.visionBottomLeftNormalizedRect,
                in: cropTransform
            )
            guard quartzRect.origin.x.isFinite,
                  quartzRect.origin.y.isFinite,
                  quartzRect.size.width.isFinite,
                  quartzRect.size.height.isFinite,
                  quartzRect.size.width > 0,
                  quartzRect.size.height > 0 else {
                continue
            }
            mappedBoxes.append(
                MappedOCRBox(
                    text: trimmed,
                    confidence: box.confidence,
                    quartzRectPt: quartzRect
                )
            )
        }

        // Deterministic top-to-bottom, left-to-right Quartz reading order.
        let orderedBoxes = sortInQuartzReadingOrder(mappedBoxes)

        var enrichedCandidates = axSnapshot.candidates
        let axIndices = enrichedCandidates.indices.filter { enrichedCandidates[$0].isAXCandidate }

        // Snapshot original AX title/descriptionText BEFORE OCR enrichment in this pass so an
        // initially unlabeled AX element that acquires an OCR title never swallows sub-badges.
        let preOCRAXSnapshots: [PreOCRAXLabelSnapshot] = axIndices.map { idx in
            let candidate = enrichedCandidates[idx]
            let rawTitle = candidate.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawDesc = candidate.descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return PreOCRAXLabelSnapshot(
                candidateIndex: idx,
                role: candidate.role,
                screenRectPt: candidate.screenRectPt,
                areaPt2: rectAreaPt2(candidate.screenRectPt),
                hasOriginalLabel: !rawTitle.isEmpty || !rawDesc.isEmpty,
                normalizedTitle: normalizeContainedLabelForMatch(rawTitle),
                normalizedDescription: normalizeContainedLabelForMatch(rawDesc)
            )
        }

        var mergedIntoAXCount = 0
        var standaloneBoxes: [MappedOCRBox] = []

        for ocrBox in orderedBoxes {
            var bestAXIndex: Int?
            var bestIoU: Double = 0.0

            for idx in axIndices {
                let iou = enrichedCandidates[idx].screenRectPt.intersectionOverUnion(with: ocrBox.quartzRectPt)
                if iou > bestIoU {
                    bestIoU = iou
                    bestAXIndex = idx
                }
            }

            if let matchIdx = bestAXIndex, bestIoU >= axMergeIoUThreshold {
                mergedIntoAXCount += 1
                enrichAXCandidate(&enrichedCandidates[matchIdx], withOCRText: ocrBox.text)
            } else if let containedMatchIdx = findSmallestContainingMatchingAXIndex(
                for: ocrBox,
                preOCRAXSnapshots: preOCRAXSnapshots
            ) {
                mergedIntoAXCount += 1
                let normOCR = normalizeContainedLabelForMatch(ocrBox.text)
                let currentTitle = enrichedCandidates[containedMatchIdx].title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let currentDesc = enrichedCandidates[containedMatchIdx].descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let normCurrentTitle = normalizeContainedLabelForMatch(currentTitle)
                let normCurrentDesc = normalizeContainedLabelForMatch(currentDesc)
                let alreadyContained = !normOCR.isEmpty && (
                    (!normCurrentTitle.isEmpty && normCurrentTitle.contains(normOCR))
                    || (!normCurrentDesc.isEmpty && normCurrentDesc.contains(normOCR))
                )
                if !alreadyContained {
                    enrichAXCandidate(&enrichedCandidates[containedMatchIdx], withOCRText: ocrBox.text)
                }
            } else {
                standaloneBoxes.append(ocrBox)
            }
        }

        let mergedStandaloneBoxes = mergeSameLineStandaloneBoxes(
            standaloneBoxes,
            maxMidYDeltaPt: sameLineMergeMaxMidYDeltaPt,
            maxXGapPt: sameLineMergeMaxXGapPt
        )

        let pid = axSnapshot.frontmostPID ?? 0
        let bundleID = axSnapshot.frontmostBundleID
        let windowID = axSnapshot.windowID ?? 0

        for (zeroIndex, standalone) in mergedStandaloneBoxes.enumerated() {
            let ocrCandidate = CandidateElement(
                id: "#o\(zeroIndex + 1)",
                snapshotEpoch: axSnapshot.epoch,
                pid: pid,
                bundleID: bundleID,
                windowID: windowID,
                role: "OCRText",
                subrole: nil,
                title: standalone.text,
                descriptionText: nil,
                valuePreview: nil,
                enabled: true,
                focused: false,
                screenRectPt: standalone.quartzRectPt
            )
            enrichedCandidates.append(ocrCandidate)
        }

        return (
            candidates: enrichedCandidates,
            mergedIntoAXCount: mergedIntoAXCount,
            standaloneOCRCount: mergedStandaloneBoxes.count
        )
    }

    private static func findSmallestContainingMatchingAXIndex(
        for ocrBox: MappedOCRBox,
        preOCRAXSnapshots: [PreOCRAXLabelSnapshot]
    ) -> Int? {
        let ocrArea = rectAreaPt2(ocrBox.quartzRectPt)
        guard ocrArea > 0 else {
            return nil
        }
        let normOCR = normalizeContainedLabelForMatch(ocrBox.text)
        guard normOCR.count >= 2 else {
            return nil
        }

        var smallestArea: Double?
        var bestCandidateIndex: Int?

        for snap in preOCRAXSnapshots {
            guard snap.areaPt2 > 0,
                  !broadContainerAXRoles.contains(snap.role),
                  snap.hasOriginalLabel else {
                continue
            }

            let interArea = intersectionAreaPt2(snap.screenRectPt, ocrBox.quartzRectPt)
            let coverage = interArea / ocrArea
            guard interArea > 0, coverage.isFinite, coverage >= axContainedOCROverlapThreshold else {
                continue
            }

            let matchesOriginalTitle = !snap.normalizedTitle.isEmpty && snap.normalizedTitle.contains(normOCR)
            let matchesOriginalDesc = !snap.normalizedDescription.isEmpty && snap.normalizedDescription.contains(normOCR)
            let containsOriginalTitle = snap.normalizedTitle.count >= 2 && normOCR.contains(snap.normalizedTitle)
            guard matchesOriginalTitle || matchesOriginalDesc || containsOriginalTitle else {
                continue
            }

            if let currentSmallest = smallestArea {
                if snap.areaPt2 < currentSmallest {
                    smallestArea = snap.areaPt2
                    bestCandidateIndex = snap.candidateIndex
                }
            } else {
                smallestArea = snap.areaPt2
                bestCandidateIndex = snap.candidateIndex
            }
        }

        return bestCandidateIndex
    }

    private static func rectAreaPt2(_ rect: CGRect) -> Double {
        guard !rect.isNull, !rect.isInfinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.size.width > 0, rect.size.height > 0 else {
            return 0.0
        }
        let area = Double(rect.size.width) * Double(rect.size.height)
        return (area.isFinite && area > 0) ? area : 0.0
    }

    private static func intersectionAreaPt2(_ lhs: CGRect, _ rhs: CGRect) -> Double {
        guard rectAreaPt2(lhs) > 0, rectAreaPt2(rhs) > 0 else {
            return 0.0
        }
        return rectAreaPt2(lhs.intersection(rhs))
    }

    private static func normalizeContainedLabelForMatch(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ""
        }
        let nfkc = trimmed.precomposedStringWithCompatibilityMapping.lowercased()
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(nfkc.unicodeScalars.count)
        for scalar in nfkc.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter,
                 .lowercaseLetter,
                 .titlecaseLetter,
                 .modifierLetter,
                 .otherLetter,
                 .decimalNumber,
                 .letterNumber,
                 .otherNumber,
                 .nonspacingMark,
                 .spacingMark,
                 .enclosingMark:
                scalars.append(scalar)
            default:
                continue
            }
        }
        return String(scalars)
    }

    private static func mergeSameLineStandaloneBoxes(
        _ rawBoxes: [MappedOCRBox],
        maxMidYDeltaPt: CGFloat,
        maxXGapPt: CGFloat
    ) -> [MappedOCRBox] {
        guard rawBoxes.count > 1 else {
            return rawBoxes
        }

        let sortedByY = rawBoxes.sorted {
            if abs($0.quartzRectPt.midY - $1.quartzRectPt.midY) > 0.001 {
                return $0.quartzRectPt.midY < $1.quartzRectPt.midY
            }
            return $0.quartzRectPt.minX < $1.quartzRectPt.minX
        }

        var rows: [[MappedOCRBox]] = []
        for box in sortedByY {
            if let lastRowIdx = rows.indices.last,
               let anchor = rows[lastRowIdx].first,
               abs(box.quartzRectPt.midY - anchor.quartzRectPt.midY) <= maxMidYDeltaPt {
                rows[lastRowIdx].append(box)
            } else {
                rows.append([box])
            }
        }

        var mergedAll: [MappedOCRBox] = []
        mergedAll.reserveCapacity(rawBoxes.count)

        for row in rows {
            let sortedRow = row.sorted {
                if abs($0.quartzRectPt.minX - $1.quartzRectPt.minX) > 0.001 {
                    return $0.quartzRectPt.minX < $1.quartzRectPt.minX
                }
                return $0.quartzRectPt.maxX < $1.quartzRectPt.maxX
            }

            var mergedRow: [MappedOCRBox] = []
            mergedRow.reserveCapacity(sortedRow.count)

            for box in sortedRow {
                if let previous = mergedRow.last {
                    let horizontalGap = box.quartzRectPt.minX - previous.quartzRectPt.maxX
                    if abs(box.quartzRectPt.midY - previous.quartzRectPt.midY) <= maxMidYDeltaPt,
                       horizontalGap >= 0.0,
                       horizontalGap <= maxXGapPt {
                        mergedRow[mergedRow.count - 1] = MappedOCRBox(
                            text: "\(previous.text) \(box.text)",
                            confidence: min(previous.confidence, box.confidence),
                            quartzRectPt: previous.quartzRectPt.union(box.quartzRectPt)
                        )
                        continue
                    }
                }
                mergedRow.append(box)
            }

            mergedAll.append(contentsOf: mergedRow)
        }

        return sortInQuartzReadingOrder(mergedAll)
    }

    /// Tightens Vision line-detector boxes around rendered glyph ink in `cgImage` while preserving
    /// proportional baseline/descender allowance so small-font (`12 pt`) WindowServer captures
    /// track true typographic row bounds without vertical halo inflation.
    public static func refineRecognizedBoxesToGlyphInk(
        _ rawBoxes: [RecognizedTextBox],
        in cgImage: CGImage
    ) -> [RecognizedTextBox] {
        let imgW = cgImage.width
        let imgH = cgImage.height
        guard !rawBoxes.isEmpty, imgW >= 8, imgH >= 8,
              let rgba = rasterizeSRGBBytes(cgImage, width: imgW, height: imgH) else {
            return rawBoxes
        }

        var refined: [RecognizedTextBox] = []
        refined.reserveCapacity(rawBoxes.count)

        for box in rawBoxes {
            let vRect = box.visionBottomLeftNormalizedRect
            guard vRect.origin.x.isFinite, vRect.origin.y.isFinite,
                  vRect.size.width.isFinite, vRect.size.height.isFinite,
                  vRect.size.width > 0, vRect.size.height > 0 else {
                refined.append(box)
                continue
            }

            let origMinX = max(0.0, min(Double(imgW), Double(vRect.minX) * Double(imgW)))
            let origMaxX = max(origMinX, min(Double(imgW), Double(vRect.maxX) * Double(imgW)))
            let origMinY = max(0.0, min(Double(imgH), (1.0 - Double(vRect.maxY)) * Double(imgH)))
            let origMaxY = max(origMinY, min(Double(imgH), (1.0 - Double(vRect.minY)) * Double(imgH)))
            let origW = origMaxX - origMinX
            let origH = origMaxY - origMinY

            // Restrict refinement to single-line UI text boxes (6..96 px tall).
            guard origW >= 6.0, origH >= 6.0, origH <= 96.0 else {
                refined.append(box)
                continue
            }

            let scanMinX = max(0, Int(floor(origMinX)))
            let scanMaxX = min(imgW - 1, Int(ceil(origMaxX)) - 1)
            let scanMinY = max(0, Int(floor(origMinY)))
            let scanMaxY = min(imgH - 1, Int(ceil(origMaxY)) - 1)
            guard scanMaxX >= scanMinX + 3, scanMaxY >= scanMinY + 3 else {
                refined.append(box)
                continue
            }

            let ringMinX = max(0, scanMinX - 1)
            let ringMaxX = min(imgW - 1, scanMaxX + 1)
            let ringMinY = max(0, scanMinY - 1)
            let ringMaxY = min(imgH - 1, scanMaxY + 1)

            var rSamples: [UInt8] = []
            var gSamples: [UInt8] = []
            var bSamples: [UInt8] = []
            let approxPerimeter = 2 * ((ringMaxX - ringMinX + 1) + (ringMaxY - ringMinY + 1))
            rSamples.reserveCapacity(approxPerimeter)
            gSamples.reserveCapacity(approxPerimeter)
            bSamples.reserveCapacity(approxPerimeter)

            for x in ringMinX...ringMaxX {
                let topOff = (ringMinY * imgW + x) * 4
                rSamples.append(rgba[topOff])
                gSamples.append(rgba[topOff + 1])
                bSamples.append(rgba[topOff + 2])

                if ringMaxY != ringMinY {
                    let botOff = (ringMaxY * imgW + x) * 4
                    rSamples.append(rgba[botOff])
                    gSamples.append(rgba[botOff + 1])
                    bSamples.append(rgba[botOff + 2])
                }
            }
            if ringMaxY - ringMinY >= 2 {
                for y in (ringMinY + 1)..<ringMaxY {
                    let leftOff = (y * imgW + ringMinX) * 4
                    rSamples.append(rgba[leftOff])
                    gSamples.append(rgba[leftOff + 1])
                    bSamples.append(rgba[leftOff + 2])

                    if ringMaxX != ringMinX {
                        let rightOff = (y * imgW + ringMaxX) * 4
                        rSamples.append(rgba[rightOff])
                        gSamples.append(rgba[rightOff + 1])
                        bSamples.append(rgba[rightOff + 2])
                    }
                }
            }

            guard !rSamples.isEmpty else {
                refined.append(box)
                continue
            }

            rSamples.sort()
            gSamples.sort()
            bSamples.sort()
            let midIdx = rSamples.count / 2
            let bgR = Int(rSamples[midIdx])
            let bgG = Int(gSamples[midIdx])
            let bgB = Int(bSamples[midIdx])

            var noisyPerimeterCount = 0
            for x in ringMinX...ringMaxX {
                let topOff = (ringMinY * imgW + x) * 4
                let topDiff = max(
                    abs(Int(rgba[topOff]) - bgR),
                    max(abs(Int(rgba[topOff + 1]) - bgG), abs(Int(rgba[topOff + 2]) - bgB))
                )
                if topDiff > 40 { noisyPerimeterCount += 1 }
                if ringMaxY != ringMinY {
                    let botOff = (ringMaxY * imgW + x) * 4
                    let botDiff = max(
                        abs(Int(rgba[botOff]) - bgR),
                        max(abs(Int(rgba[botOff + 1]) - bgG), abs(Int(rgba[botOff + 2]) - bgB))
                    )
                    if botDiff > 40 { noisyPerimeterCount += 1 }
                }
            }
            let topBottomPerimeterCount = (ringMaxX - ringMinX + 1) * (ringMaxY != ringMinY ? 2 : 1)
            if topBottomPerimeterCount > 0 && Double(noisyPerimeterCount) / Double(topBottomPerimeterCount) > 0.30 {
                refined.append(box)
                continue
            }

            var maxContrast = 0
            for y in scanMinY...scanMaxY {
                let rowBase = y * imgW
                for x in scanMinX...scanMaxX {
                    let off = (rowBase + x) * 4
                    let c = max(
                        abs(Int(rgba[off]) - bgR),
                        max(abs(Int(rgba[off + 1]) - bgG), abs(Int(rgba[off + 2]) - bgB))
                    )
                    if c > maxContrast {
                        maxContrast = c
                    }
                }
            }

            guard maxContrast >= 64 else {
                refined.append(box)
                continue
            }

            let inkThreshold = max(36, Int((Double(maxContrast) * 0.22).rounded()))
            var inkMinX = Int.max
            var inkMaxX = Int.min
            var inkMinY = Int.max
            var inkMaxY = Int.min

            for y in scanMinY...scanMaxY {
                let rowBase = y * imgW
                for x in scanMinX...scanMaxX {
                    let off = (rowBase + x) * 4
                    let c = max(
                        abs(Int(rgba[off]) - bgR),
                        max(abs(Int(rgba[off + 1]) - bgG), abs(Int(rgba[off + 2]) - bgB))
                    )
                    if c >= inkThreshold {
                        if x < inkMinX { inkMinX = x }
                        if x > inkMaxX { inkMaxX = x }
                        if y < inkMinY { inkMinY = y }
                        if y > inkMaxY { inkMaxY = y }
                    }
                }
            }

            guard inkMinX <= inkMaxX, inkMinY <= inkMaxY else {
                refined.append(box)
                continue
            }

            let tightW = Double(inkMaxX - inkMinX + 1)
            let tightH = Double(inkMaxY - inkMinY + 1)

            guard tightH >= 4.0, tightH >= origH * 0.38,
                  tightW >= 3.0, tightW >= origW * 0.72 else {
                refined.append(box)
                continue
            }

            let topPadPx = tightH * 0.02
            let bottomPadPx = tightH * 0.12
            let horizPadPx = tightH * 0.04

            let refMinX = max(origMinX, Double(inkMinX) - horizPadPx)
            let refMaxX = min(origMaxX, Double(inkMaxX + 1) + horizPadPx)
            let refMinY = max(0.0, max(origMinY, Double(inkMinY) - topPadPx))
            let refMaxY = min(Double(imgH), Double(inkMaxY + 1) + bottomPadPx)

            guard refMaxX > refMinX, refMaxY > refMinY else {
                refined.append(box)
                continue
            }

            let normX = refMinX / Double(imgW)
            let normW = (refMaxX - refMinX) / Double(imgW)
            let normH = (refMaxY - refMinY) / Double(imgH)
            let normY = 1.0 - (refMaxY / Double(imgH))

            refined.append(
                RecognizedTextBox(
                    text: box.text,
                    confidence: box.confidence,
                    visionBottomLeftNormalizedRect: CGRect(
                        x: normX,
                        y: normY,
                        width: normW,
                        height: normH
                    )
                )
            )
        }

        return refined
    }

    private static func rasterizeSRGBBytes(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        let ok = buffer.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? buffer : nil
    }

    private static func sortInQuartzReadingOrder(_ boxes: [MappedOCRBox]) -> [MappedOCRBox] {
        guard boxes.count > 1 else {
            return boxes
        }
        let sortedByY = boxes.sorted { $0.quartzRectPt.midY < $1.quartzRectPt.midY }
        var rows: [[MappedOCRBox]] = []

        for box in sortedByY {
            if let lastRowIdx = rows.indices.last, let anchor = rows[lastRowIdx].first {
                let tolerance = max(4.0, max(box.quartzRectPt.height, anchor.quartzRectPt.height) * 0.55)
                if abs(box.quartzRectPt.midY - anchor.quartzRectPt.midY) <= tolerance {
                    rows[lastRowIdx].append(box)
                    continue
                }
            }
            rows.append([box])
        }

        var flattened: [MappedOCRBox] = []
        flattened.reserveCapacity(boxes.count)
        for row in rows {
            flattened.append(contentsOf: row.sorted { $0.quartzRectPt.minX < $1.quartzRectPt.minX })
        }
        return flattened
    }

    private static func enrichAXCandidate(_ candidate: inout CandidateElement, withOCRText ocrText: String) {
        let normalizedNew = normalizeForMatch(ocrText)
        guard !normalizedNew.isEmpty else {
            return
        }

        let existingTitle = candidate.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if existingTitle.isEmpty {
            candidate.title = ocrText
            return
        }

        let combinedExisting = [
            existingTitle,
            candidate.descriptionText ?? "",
            candidate.valuePreview ?? ""
        ]
        .map(normalizeForMatch)
        .joined(separator: " ")

        if combinedExisting.contains(normalizedNew) {
            return
        }

        if let existingDesc = candidate.descriptionText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !existingDesc.isEmpty {
            candidate.descriptionText = "\(existingDesc) | \(ocrText)"
        } else {
            candidate.descriptionText = ocrText
        }
    }

    // MARK: - Bilingual EN + JA Utterance Content-Term Extraction

    public static func extractUtteranceContentTerms(from utterance: String) -> [String] {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return []
        }

        let nfkc = stripTypedValuePayloads(
            from: trimmed.precomposedStringWithCompatibilityMapping.lowercased()
        )
        var terms: [String] = []

        // 1. Extract explicit quoted labels（「...」, 『...』, "...", '...').
        let quotePairs: [(Character, Character)] = [
            ("「", "」"),
            ("『", "』"),
            ("\"", "\""),
            ("“", "”")
        ]
        for (openQ, closeQ) in quotePairs {
            var cursor = nfkc.startIndex
            while cursor < nfkc.endIndex,
                  let openIdx = nfkc[cursor...].firstIndex(of: openQ) {
                let afterOpen = nfkc.index(after: openIdx)
                guard afterOpen < nfkc.endIndex,
                      let closeIdx = nfkc[afterOpen...].firstIndex(of: closeQ) else {
                    break
                }
                let inner = String(nfkc[afterOpen..<closeIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty {
                    terms.append(inner)
                }
                cursor = nfkc.index(after: closeIdx)
            }
        }

        var unquotedWorking = nfkc
        for phrase in japaneseGenericVerbPhrases {
            unquotedWorking = unquotedWorking.replacingOccurrences(of: phrase, with: " ")
        }

        // 2. Extract Latin alphanumeric tokens and Japanese Kanji / Katakana runs.
        let scalars = Array(unquotedWorking.unicodeScalars)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]

            if isASCIIAlphaNumeric(scalar) {
                let start = index
                index += 1
                while index < scalars.count, isASCIIAlphaNumeric(scalars[index]) || scalars[index] == "_" || scalars[index] == "-" {
                    index += 1
                }
                let token = String(String.UnicodeScalarView(scalars[start..<index]))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
                let hasDigit = token.unicodeScalars.contains(where: { $0.value >= 0x30 && $0.value <= 0x39 })
                if (token.count >= 2 || hasDigit), !englishStopWords.contains(token) {
                    terms.append(token)
                }
                continue
            }

            if isKatakana(scalar) {
                let start = index
                index += 1
                while index < scalars.count, isKatakana(scalars[index]) {
                    index += 1
                }
                let rawToken = String(String.UnicodeScalarView(scalars[start..<index]))
                let token = stripTrailingJapaneseGenericSuffix(from: rawToken)
                if token.count >= 2, !japaneseGenericTokens.contains(token) {
                    terms.append(token)
                }
                continue
            }

            if isKanji(scalar) {
                let start = index
                index += 1
                while index < scalars.count {
                    let next = scalars[index]
                    if isKanji(next) || isKatakana(next) {
                        index += 1
                    } else if next == "れ", index + 1 < scalars.count, isKanji(scalars[index + 1]) {
                        // Preserve compound nouns such as "折れ線" / "折れ線グラフ".
                        index += 1
                    } else {
                        break
                    }
                }
                let rawToken = String(String.UnicodeScalarView(scalars[start..<index]))
                let token = stripTrailingJapaneseGenericSuffix(from: rawToken)
                if !token.isEmpty, !japaneseGenericTokens.contains(token) {
                    terms.append(token)
                }
                continue
            }

            index += 1
        }

        // Deduplicate preserving discovery order.
        var seen: Set<String> = []
        return terms.filter { seen.insert($0).inserted }
    }

    private static func stripTypedValuePayloads(from text: String) -> String {
        var working = text
        if let quotedRegex = quotedTypedValuePayloadRegex {
            let fullRange = NSRange(working.startIndex..<working.endIndex, in: working)
            working = quotedRegex.stringByReplacingMatches(
                in: working,
                options: [],
                range: fullRange,
                withTemplate: " "
            )
        }
        if let unquotedRegex = unquotedFieldTypedValuePayloadRegex {
            let fullRange = NSRange(working.startIndex..<working.endIndex, in: working)
            working = unquotedRegex.stringByReplacingMatches(
                in: working,
                options: [],
                range: fullRange,
                withTemplate: "$1 "
            )
        }
        return working
    }

    private static func stripTrailingJapaneseGenericSuffix(from token: String) -> String {
        guard !japaneseGenericTokens.contains(token) else {
            return token
        }
        for suffix in japaneseAttachableGenericSuffixes where token.hasSuffix(suffix) && token.count > suffix.count {
            let stripped = String(token.dropLast(suffix.count))
            if !stripped.isEmpty {
                return stripped
            }
        }
        return token
    }

    private static func allTermsMatch(
        terms: [String],
        against candidates: [CandidateElement]
    ) -> Bool {
        guard !candidates.isEmpty else {
            return false
        }

        var rawParts: [String] = []
        rawParts.reserveCapacity(candidates.count * 3)
        for candidate in candidates {
            if let title = candidate.title, !title.isEmpty {
                rawParts.append(title)
            }
            if let desc = candidate.descriptionText, !desc.isEmpty {
                rawParts.append(desc)
            }
            if let val = candidate.valuePreview, !val.isEmpty {
                rawParts.append(val)
            }
        }
        guard !rawParts.isEmpty else {
            return false
        }

        let spacedHaystack = rawParts
            .map { $0.precomposedStringWithCompatibilityMapping.lowercased() }
            .joined(separator: " ")
        let compactHaystack = normalizeForMatch(spacedHaystack)

        for term in terms {
            let normalizedTerm = normalizeForMatch(term)
            guard !normalizedTerm.isEmpty else {
                continue
            }
            var candidateForms: [String] = [term]
            if let aliases = bilingualUITermAliases[term] {
                candidateForms.append(contentsOf: aliases)
            } else if let aliases = bilingualUITermAliases[normalizedTerm] {
                candidateForms.append(contentsOf: aliases)
            }
            let matched = candidateForms.contains { form in
                let normalizedForm = normalizeForMatch(form)
                guard !normalizedForm.isEmpty else {
                    return false
                }
                return spacedHaystack.contains(form) || compactHaystack.contains(normalizedForm)
            }
            if !matched {
                return false
            }
        }
        return true
    }

    private static func normalizeForMatch(_ text: String) -> String {
        let nfkc = text.precomposedStringWithCompatibilityMapping.lowercased()
        return String(nfkc.filter { !$0.isWhitespace })
    }

    private static func isASCIIAlphaNumeric(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39)
    }

    private static func isKatakana(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x30A1 && v <= 0x30FA) || v == 0x30FC
    }

    private static func isKanji(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF)
    }

    private static func describeRecognitionError(_ error: any Error) -> String {
        let nsError = error as NSError
        let localized = nsError.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if !localized.isEmpty {
            return "\(nsError.domain)(\(nsError.code)): \(localized)"
        }
        return String(describing: error)
    }
}
