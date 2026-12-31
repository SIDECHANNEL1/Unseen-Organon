import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Vision

enum VisionOCRProbe {
    private static let recognitionLanguages = ["ja-JP", "en-US"]

    private static let uiTextLines: [String] = [
        "ファイル Export CSV",
        "グラフの種類: 棒グラフ",
        "凡例の配置: 右側",
        "検索 Filter Results",
        "保存して閉じる Save",
        "売上高 2026 Q4 Revenue"
    ]

    private struct PilotCaseSpec: Sendable {
        var fontSizePt: Int
        var scale: Int
        var isDark: Bool

        var backgroundLabel: String { isDark ? "dark" : "light" }
        var id: String { "\(fontSizePt)pt_\(scale)x_\(backgroundLabel)" }
    }

    static func collect(enableOCRPilot: Bool) -> VisionReport {
        guard enableOCRPilot else {
            return VisionReport(
                ocrPilot: VisionOCRPilotReport(
                    status: "skipped",
                    reason: "Disabled via --no-ocr-pilot",
                    recognitionLevel: "accurate",
                    recognitionLanguages: recognitionLanguages,
                    usesLanguageCorrection: true,
                    cases: [],
                    summary: nil
                )
            )
        }

        let specs: [PilotCaseSpec] = [
            PilotCaseSpec(fontSizePt: 12, scale: 1, isDark: false),
            PilotCaseSpec(fontSizePt: 12, scale: 1, isDark: true),
            PilotCaseSpec(fontSizePt: 12, scale: 2, isDark: false),
            PilotCaseSpec(fontSizePt: 12, scale: 2, isDark: true),
            PilotCaseSpec(fontSizePt: 16, scale: 1, isDark: false),
            PilotCaseSpec(fontSizePt: 16, scale: 1, isDark: true),
            PilotCaseSpec(fontSizePt: 16, scale: 2, isDark: false),
            PilotCaseSpec(fontSizePt: 16, scale: 2, isDark: true)
        ]

        var warmupLatencyMs: Double?
        if let warmupImage = renderUICanvas(
            lines: uiTextLines,
            fontSizePt: 16,
            scale: 2,
            isDark: false
        ) {
            let warmupStart = ContinuousClock.now
            _ = try? performOCR(on: warmupImage.image)
            warmupLatencyMs = ProbeTiming.elapsedMs(since: warmupStart)
        }

        let expectedJoined = uiTextLines.joined(separator: "\n")
        var results: [OCRPilotCaseResult] = []
        results.reserveCapacity(specs.count)

        for spec in specs {
            guard let rendered = renderUICanvas(
                lines: uiTextLines,
                fontSizePt: spec.fontSizePt,
                scale: spec.scale,
                isDark: spec.isDark
            ) else {
                results.append(
                    OCRPilotCaseResult(
                        id: spec.id,
                        fontSizePt: spec.fontSizePt,
                        scale: spec.scale,
                        background: spec.backgroundLabel,
                        imageWidthPx: 0,
                        imageHeightPx: 0,
                        latencyMs: 0.0,
                        expectedText: expectedJoined,
                        recognizedText: "",
                        normalizedRecall: 0.0,
                        observationCount: 0,
                        error: "CoreGraphics/CoreText bitmap render failed"
                    )
                )
                continue
            }

            let start = ContinuousClock.now
            do {
                let ocrOutput = try performOCR(on: rendered.image)
                let latencyMs = ProbeTiming.elapsedMs(since: start)
                let recall = computeNormalizedRecall(
                    expected: expectedJoined,
                    recognized: ocrOutput.orderedText
                )
                results.append(
                    OCRPilotCaseResult(
                        id: spec.id,
                        fontSizePt: spec.fontSizePt,
                        scale: spec.scale,
                        background: spec.backgroundLabel,
                        imageWidthPx: rendered.widthPx,
                        imageHeightPx: rendered.heightPx,
                        latencyMs: latencyMs,
                        expectedText: expectedJoined,
                        recognizedText: ocrOutput.orderedText,
                        normalizedRecall: recall,
                        observationCount: ocrOutput.observationCount,
                        error: nil
                    )
                )
            } catch {
                let latencyMs = ProbeTiming.elapsedMs(since: start)
                results.append(
                    OCRPilotCaseResult(
                        id: spec.id,
                        fontSizePt: spec.fontSizePt,
                        scale: spec.scale,
                        background: spec.backgroundLabel,
                        imageWidthPx: rendered.widthPx,
                        imageHeightPx: rendered.heightPx,
                        latencyMs: latencyMs,
                        expectedText: expectedJoined,
                        recognizedText: "",
                        normalizedRecall: 0.0,
                        observationCount: 0,
                        error: String(describing: error)
                    )
                )
            }
        }

        let completed = results.filter { $0.error == nil }
        let summary = buildSummary(
            allCases: results,
            completedCases: completed,
            warmupLatencyMs: warmupLatencyMs
        )
        let status = completed.isEmpty ? "failed" : "completed"
        let reason = completed.isEmpty ? "All Vision OCR pilot cases failed" : nil

        return VisionReport(
            ocrPilot: VisionOCRPilotReport(
                status: status,
                reason: reason,
                recognitionLevel: "accurate",
                recognitionLanguages: recognitionLanguages,
                usesLanguageCorrection: true,
                cases: results,
                summary: summary
            )
        )
    }

    private static func renderUICanvas(
        lines: [String],
        fontSizePt: Int,
        scale: Int,
        isDark: Bool
    ) -> (image: CGImage, widthPx: Int, heightPx: Int)? {
        let logicalWidthPt = 520
        let rowStepPt = max(38, fontSizePt * 2 + 12)
        let topBottomPaddingPt = 24
        let logicalHeightPt = topBottomPaddingPt * 2 + lines.count * rowStepPt

        let widthPx = logicalWidthPt * scale
        let heightPx = logicalHeightPt * scale

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: widthPx,
            height: heightPx,
            bitsPerComponent: 8,
            bytesPerRow: widthPx * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)

        ctx.scaleBy(x: CGFloat(scale), y: CGFloat(scale))

        // SkydiveTheme opaque tokens (dark: #0d131a / #151f2b / #243447 / #eaf7ff) vs crisp light UI tokens.
        let bgComponents: [CGFloat] = isDark
            ? [13.0 / 255.0, 19.0 / 255.0, 26.0 / 255.0, 1.0]
            : [246.0 / 255.0, 248.0 / 255.0, 250.0 / 255.0, 1.0]
        let cardComponents: [CGFloat] = isDark
            ? [21.0 / 255.0, 31.0 / 255.0, 43.0 / 255.0, 1.0]
            : [1.0, 1.0, 1.0, 1.0]
        let borderComponents: [CGFloat] = isDark
            ? [36.0 / 255.0, 52.0 / 255.0, 71.0 / 255.0, 1.0]
            : [208.0 / 255.0, 215.0 / 255.0, 222.0 / 255.0, 1.0]
        let textComponents: [CGFloat] = isDark
            ? [234.0 / 255.0, 247.0 / 255.0, 255.0 / 255.0, 1.0]
            : [17.0 / 255.0, 24.0 / 255.0, 39.0 / 255.0, 1.0]

        guard let bgColor = CGColor(colorSpace: colorSpace, components: bgComponents),
              let cardColor = CGColor(colorSpace: colorSpace, components: cardComponents),
              let borderColor = CGColor(colorSpace: colorSpace, components: borderComponents),
              let textColor = CGColor(colorSpace: colorSpace, components: textComponents) else {
            return nil
        }

        ctx.setFillColor(bgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(logicalWidthPt), height: CGFloat(logicalHeightPt)))

        let font = CTFontCreateUIFontForLanguage(.system, CGFloat(fontSizePt), "ja" as CFString)
            ?? CTFontCreateWithName("HiraginoSans-W3" as CFString, CGFloat(fontSizePt), nil)
        let descent = CTFontGetDescent(font)
        let cardHeight = CGFloat(fontSizePt) + 14.0

        // Render rows top-to-bottom in CoreGraphics bottom-left coordinate space.
        for (index, lineText) in lines.enumerated() {
            let rowTopY = CGFloat(logicalHeightPt - topBottomPaddingPt - index * rowStepPt)
            let cardY = rowTopY - cardHeight
            let cardRect = CGRect(x: 20.0, y: cardY, width: CGFloat(logicalWidthPt) - 40.0, height: cardHeight)

            ctx.setFillColor(cardColor)
            ctx.fill(cardRect)
            ctx.setStrokeColor(borderColor)
            ctx.setLineWidth(1.0)
            ctx.stroke(cardRect)

            let attributes: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: textColor
            ]
            guard let attrString = CFAttributedStringCreate(
                kCFAllocatorDefault,
                lineText as CFString,
                attributes as CFDictionary
            ) else {
                continue
            }

            let ctLine = CTLineCreateWithAttributedString(attrString)
            let baselineY = cardY + 7.0 + descent
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: 34.0, y: baselineY)
            CTLineDraw(ctLine, ctx)
        }

        guard let cgImage = ctx.makeImage() else {
            return nil
        }
        return (cgImage, widthPx, heightPx)
    }

    private struct PositionedPiece {
        var text: String
        var minX: CGFloat
        var midY: CGFloat
        var height: CGFloat
    }

    private static func performOCR(on cgImage: CGImage) throws -> (orderedText: String, observationCount: Int) {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = recognitionLanguages
        request.usesLanguageCorrection = true

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
        try handler.perform([request])

        let observations = request.results ?? []
        var pieces: [PositionedPiece] = []
        pieces.reserveCapacity(observations.count)

        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let trimmed = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let box = obs.boundingBox
            pieces.append(
                PositionedPiece(
                    text: trimmed,
                    minX: box.minX,
                    midY: box.midY,
                    height: box.height
                )
            )
        }

        // Vision boundingBox origin is bottom-left; sort descending midY, bucket into reading rows, then sort minX ascending.
        pieces.sort { $0.midY > $1.midY }

        var rows: [[PositionedPiece]] = []
        for piece in pieces {
            if let lastIdx = rows.indices.last, let anchor = rows[lastIdx].first {
                let tolerance = max(piece.height, anchor.height) * 0.55
                if abs(piece.midY - anchor.midY) <= tolerance {
                    rows[lastIdx].append(piece)
                    continue
                }
            }
            rows.append([piece])
        }

        let orderedLines: [String] = rows.map { row in
            row.sorted { $0.minX < $1.minX }
                .map(\.text)
                .joined(separator: " ")
        }

        return (orderedLines.joined(separator: "\n"), observations.count)
    }

    static func computeNormalizedRecall(expected: String, recognized: String) -> Double {
        let expectedChars = normalizeForRecall(expected)
        guard !expectedChars.isEmpty else { return 1.0 }
        let recognizedChars = normalizeForRecall(recognized)
        guard !recognizedChars.isEmpty else { return 0.0 }

        let matched = lcsLength(expectedChars, recognizedChars)
        return ProbeTiming.roundTo4(Double(matched) / Double(expectedChars.count))
    }

    private static func normalizeForRecall(_ text: String) -> [Character] {
        let nfkc = text.precomposedStringWithCompatibilityMapping.lowercased()
        return nfkc.filter { !$0.isWhitespace }
    }

    private static func lcsLength(_ a: [Character], _ b: [Character]) -> Int {
        var prev = [Int](repeating: 0, count: b.count + 1)
        var curr = [Int](repeating: 0, count: b.count + 1)

        for i in 0..<a.count {
            curr[0] = 0
            for j in 0..<b.count {
                if a[i] == b[j] {
                    curr[j + 1] = prev[j] + 1
                } else {
                    curr[j + 1] = max(curr[j], prev[j + 1])
                }
            }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }

    private static func buildSummary(
        allCases: [OCRPilotCaseResult],
        completedCases: [OCRPilotCaseResult],
        warmupLatencyMs: Double?
    ) -> OCRPilotSummary {
        let recalls = allCases.map(\.normalizedRecall)
        let latencies = completedCases.map(\.latencyMs)

        let meanRecall = recalls.isEmpty
            ? 0.0
            : ProbeTiming.roundTo4(recalls.reduce(0.0, +) / Double(recalls.count))
        let minRecall = ProbeTiming.roundTo4(recalls.min() ?? 0.0)

        let recalls1x12 = allCases.filter { $0.scale == 1 && $0.fontSizePt == 12 }.map(\.normalizedRecall)
        let recalls1x16 = allCases.filter { $0.scale == 1 && $0.fontSizePt == 16 }.map(\.normalizedRecall)
        let recalls2x = allCases.filter { $0.scale == 2 }.map(\.normalizedRecall)

        let mean1x12 = recalls1x12.isEmpty
            ? 0.0
            : ProbeTiming.roundTo4(recalls1x12.reduce(0.0, +) / Double(recalls1x12.count))
        let mean1x16 = recalls1x16.isEmpty
            ? 0.0
            : ProbeTiming.roundTo4(recalls1x16.reduce(0.0, +) / Double(recalls1x16.count))
        let mean2x = recalls2x.isEmpty
            ? 0.0
            : ProbeTiming.roundTo4(recalls2x.reduce(0.0, +) / Double(recalls2x.count))

        let meanLatency = latencies.isEmpty
            ? 0.0
            : ProbeTiming.roundTo3(latencies.reduce(0.0, +) / Double(latencies.count))
        let p50Latency = ProbeTiming.percentile(latencies, p: 0.50)
        let p95Latency = ProbeTiming.percentile(latencies, p: 0.95)

        let casePassesGate: (OCRPilotCaseResult) -> Bool = { ocrCase in
            ocrCase.error == nil && ocrCase.normalizedRecall >= 0.95
        }
        let cases1x12 = allCases.filter { $0.scale == 1 && $0.fontSizePt == 12 }
        let non1x12Cases = allCases.filter { !($0.scale == 1 && $0.fontSizePt == 12) }

        let passesAll = !allCases.isEmpty && allCases.allSatisfy(casePassesGate)
        let any1x12Fails = !cases1x12.isEmpty && cases1x12.contains { !casePassesGate($0) }
        let allNon1x12Pass = !non1x12Cases.isEmpty && non1x12Cases.allSatisfy(casePassesGate)
        let t7FallbackRecommended = any1x12Fails && allNon1x12Pass

        return OCRPilotSummary(
            caseCount: allCases.count,
            completedCount: completedCases.count,
            warmupLatencyMs: warmupLatencyMs,
            meanRecall: meanRecall,
            minRecall: minRecall,
            meanRecall1x12pt: mean1x12,
            meanRecall1x16pt: mean1x16,
            meanRecall2x: mean2x,
            p50LatencyMs: p50Latency,
            p95LatencyMs: p95Latency,
            meanLatencyMs: meanLatency,
            passesM8bRecallGateAllCases: passesAll,
            t7FallbackRecommended: t7FallbackRecommended
        )
    }
}
