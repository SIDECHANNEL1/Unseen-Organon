import AppKit
import CoreGraphics
import CoreText
import CryptoKit
import Darwin
import Foundation
import ImageIO
import ObjectiveC
import SkydiveCore
import SkydiveUI
import UniformTypeIdentifiers

@_silgen_name("flock")
private func skydiveCanvasFlock(_ fd: Int32, _ operation: Int32) -> Int32

// MARK: - Monotonic Clock, SHA-256 & Global Top-Left Quartz Geometry

private enum CanvasFixtureClock {
    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t(numer: 0, denom: 0)
        _ = mach_timebase_info(&info)
        return (UInt64(max(info.numer, 1)), UInt64(max(info.denom, 1)))
    }()

    static func nowTicks() -> UInt64 {
        Darwin.mach_continuous_time()
    }

    static func ticksToNanoseconds(_ ticks: UInt64) -> UInt64 {
        let (numer, denom) = timebase
        if numer == denom {
            return ticks
        }
        let product = ticks.multipliedFullWidth(by: numer)
        if product.high >= denom {
            return UInt64.max
        }
        return denom.dividingFullWidth(product).quotient
    }
}

private enum CanvasFixtureDigest {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Canonical Modes & Serializable Manifest / State DTOs

private enum CanvasFixtureMode: String, Codable {
    case ocrAndROI = "ocr-and-roi"
    case inertLockedControl = "inert-locked-control"
}

private struct CanvasPointDTO: Codable, Equatable {
    var x: Double
    var y: Double

    init(_ pt: CGPoint) {
        self.x = Double(pt.x)
        self.y = Double(pt.y)
    }
}

private struct CanvasRectDTO: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
    }

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

private struct CanvasTextRowDescriptorDTO: Codable, Equatable {
    var rowIndex: Int
    var targetID: String
    var text: String
    var labelInkRectQuartzPt: CanvasRectDTO
    var controlHitRectQuartzPt: CanvasRectDTO
}

private struct CanvasVisualTargetDescriptorDTO: Codable, Equatable {
    var targetID: String
    var kind: String
    var colorHex: String
    var hitRectQuartzPt: CanvasRectDTO
}

private struct CanvasCorpusCaseManifestDTO: Codable, Equatable {
    var id: String
    var fileName: String
    var fontSizePt: Int
    var backingScaleFactor: Int
    var theme: String
    var logicalWidthPt: Int
    var logicalHeightPt: Int
    var imageWidthPx: Int
    var imageHeightPx: Int
    var pngSHA256: String
    var expectedText: String
    var textRows: [CanvasTextRowDescriptorDTO]
    var visualTargets: [CanvasVisualTargetDescriptorDTO]
}

private struct CanvasCorpusManifestDTO: Codable, Equatable {
    var schemaVersion: String = "2.0.0"
    var allBundledFontsRegistered: Bool
    var bodyFontPostScriptName: String
    var monoFontPostScriptName: String
    var cases: [CanvasCorpusCaseManifestDTO]
}

private struct CanvasClickEventRecord: Codable, Equatable {
    var event: String = "canvas_click"
    var pid: Int32
    var mode: String
    var clickSequence: Int
    var hitTargetID: String?
    var hitCategory: String?
    var mutatedPixels: Bool
    var clickLocalQuartzPt: CanvasPointDTO
    var clickGlobalQuartzPt: CanvasPointDTO
    var clickedAtContinuousTicks: UInt64
    var clickedAtContinuousNs: UInt64
}

private struct CanvasFixtureStateSnapshot: Codable, Equatable {
    var status: String
    var pid: Int32
    var windowID: UInt32
    var flushSequence: Int
    var mode: String
    var fontSizePt: Int
    var backingScaleFactor: Int
    var theme: String
    var allBundledFontsRegistered: Bool
    var logicalWidthPt: Int
    var logicalHeightPt: Int
    var imageWidthPx: Int
    var imageHeightPx: Int
    var windowFrameQuartzPt: CanvasRectDTO
    var canvasFrameQuartzPt: CanvasRectDTO
    var textRows: [CanvasTextRowDescriptorDTO]
    var visualTargets: [CanvasVisualTargetDescriptorDTO]
    var inertLockedTargetRectQuartzPt: CanvasRectDTO?
    var selectedTargetID: String?
    var clickCount: Int
    var recordedAtContinuousTicks: UInt64
}

// MARK: - Single Bundled-Font Non-AX CoreGraphics / CoreText Canvas Renderer

private struct RenderedCanvasScene {
    var cgImage: CGImage
    var logicalWidthPt: Int
    var logicalHeightPt: Int
    var imageWidthPx: Int
    var imageHeightPx: Int
    var localTextRows: [CanvasTextRowDescriptorDTO]
    var localVisualTargets: [CanvasVisualTargetDescriptorDTO]
    var localInertTargetRectPt: CGRect?
}

private enum CanvasSceneRenderer {
    static let bilingualControls: [(targetID: String, text: String)] = [
        ("ctrl_export_csv", "ファイル Export CSV"),
        ("ctrl_chart_type", "グラフの種類: 棒グラフ"),
        ("ctrl_legend_right", "凡例の配置: 右側"),
        ("ctrl_filter_results", "検索 Filter Results"),
        ("ctrl_save_close", "保存して閉じる Save"),
        ("ctrl_q4_revenue", "売上高 2026 Q4 Revenue")
    ]

    static func registerFontsFromAvailableBundles() -> FontRegistrationReport {
        var extraBundles: [Bundle] = []
        if let arg0 = CommandLine.arguments.first {
            let execDir = URL(fileURLWithPath: arg0).standardizedFileURL.deletingLastPathComponent()
            let candidateDirs = [
                execDir,
                execDir.deletingLastPathComponent().appendingPathComponent("Resources", isDirectory: true)
            ]
            for dir in candidateDirs {
                let uiBundleURL = dir.appendingPathComponent("Skydive_SkydiveUI.bundle", isDirectory: true)
                if let bundle = Bundle(url: uiBundleURL),
                   !extraBundles.contains(where: { $0.bundleURL == bundle.bundleURL }) {
                    extraBundles.append(bundle)
                }
            }
        }
        return FontLoader.registerBundledFonts(additionalBundles: extraBundles)
    }

    static func logicalDimensionsPt(mode: CanvasFixtureMode, fontSizePt: Int) -> (widthPt: Int, heightPt: Int) {
        switch mode {
        case .ocrAndROI:
            let logicalWidthPt = 520
            let rowStepPt = max(38, fontSizePt * 2 + 12) // 12pt -> 38 (height 276); 16pt -> 44 (height 312)
            let topBottomPaddingPt = 24
            let logicalHeightPt = topBottomPaddingPt * 2 + bilingualControls.count * rowStepPt
            return (logicalWidthPt, logicalHeightPt)
        case .inertLockedControl:
            return (520, 312)
        }
    }

    static func render(
        mode: CanvasFixtureMode,
        fontSizePt: Int,
        scale: Int,
        colorScheme: ResolvedColorScheme,
        selectedTargetID: String?
    ) -> RenderedCanvasScene? {
        _ = registerFontsFromAvailableBundles()
        let clampedScale = max(1, min(scale, 3))
        let dims = logicalDimensionsPt(mode: mode, fontSizePt: fontSizePt)
        let widthPx = dims.widthPt * clampedScale
        let heightPx = dims.heightPt * clampedScale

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
        ctx.scaleBy(x: CGFloat(clampedScale), y: CGFloat(clampedScale))

        let theme = SkydiveTheme.palette(for: colorScheme)
        let fullLogicalRect = CGRect(x: 0, y: 0, width: CGFloat(dims.widthPt), height: CGFloat(dims.heightPt))
        ctx.setFillColor(theme.surfacePrimary.cgColor)
        ctx.fill(fullLogicalRect)

        switch mode {
        case .ocrAndROI:
            return renderOCRAndROIScene(
                in: ctx,
                theme: theme,
                fontSizePt: fontSizePt,
                logicalWidthPt: dims.widthPt,
                logicalHeightPt: dims.heightPt,
                widthPx: widthPx,
                heightPx: heightPx,
                selectedTargetID: selectedTargetID
            )

        case .inertLockedControl:
            return renderInertLockedScene(
                in: ctx,
                theme: theme,
                logicalWidthPt: dims.widthPt,
                logicalHeightPt: dims.heightPt,
                widthPx: widthPx,
                heightPx: heightPx
            )
        }
    }

    private static func renderOCRAndROIScene(
        in ctx: CGContext,
        theme: SkydiveTheme,
        fontSizePt: Int,
        logicalWidthPt: Int,
        logicalHeightPt: Int,
        widthPx: Int,
        heightPx: Int,
        selectedTargetID: String?
    ) -> RenderedCanvasScene? {
        let rowStepPt = (fontSizePt >= 16) ? 48 : max(38, fontSizePt * 2 + 12)
        let topPaddingPt = (fontSizePt >= 16) ? 13 : 24
        let cardX: CGFloat = 18.0
        let cardWidth: CGFloat = 308.0
        let cardHeight: CGFloat = CGFloat(fontSizePt) + 14.0
        let textX: CGFloat = 34.0
        let emPt = CGFloat(fontSizePt)

        let nsFont = FontLoader.bodyNSFont(size: emPt, weight: .regular)
        let ctFont = nsFont as CTFont
        let capHeight = CTFontGetCapHeight(ctFont)
        let fontDescent = CTFontGetDescent(ctFont)
        let uniformBaselineOffsetFromCardMid = (capHeight - fontDescent) * 0.5

        // Measure ctFont's own Latin descender floor ("gpqy") via CoreText glyph bounds so mixed EN/JA
        // line rects reflect the bilingual line band Vision's ja-JP+en-US line detector predicts,
        // without per-row single-glyph descender skew or empty CJK ascent headroom above glyph tops.
        let descenderProbeAttrs: [CFString: Any] = [kCTFontAttributeName: ctFont]
        let fontLatinDescenderMinY: CGFloat = {
            guard let probeAttr = CFAttributedStringCreate(
                kCFAllocatorDefault,
                "gpqy" as CFString,
                descenderProbeAttrs as CFDictionary
            ) else {
                return -fontDescent
            }
            let probeLine = CTLineCreateWithAttributedString(probeAttr)
            return min(-fontDescent, CTLineGetImageBounds(probeLine, nil).minY)
        }()

        var textRows: [CanvasTextRowDescriptorDTO] = []
        textRows.reserveCapacity(bilingualControls.count)

        for (index, item) in bilingualControls.enumerated() {
            let rowTopCGY = CGFloat(logicalHeightPt - topPaddingPt - index * rowStepPt)
            let cardCGY = rowTopCGY - cardHeight
            let cardRectCG = CGRect(x: cardX, y: cardCGY, width: cardWidth, height: cardHeight)

            // Render unselected rows directly over uniform surfacePrimary so nearby 1 px card borders
            // do not pull Vision's 1x/2x line-detector box; draw the accentCyan card fill + border when
            // clicked so PostActionVerifier observes a clear ROI delta.
            let isSelected = (selectedTargetID == item.targetID)
            if isSelected {
                ctx.setFillColor(theme.accentCyan.nsColor.withAlphaComponent(0.24).cgColor)
                ctx.fill(cardRectCG)
                ctx.setStrokeColor(theme.accentCyan.cgColor)
                ctx.setLineWidth(2.5)
                ctx.stroke(cardRectCG)
            }

            let attributes: [CFString: Any] = [
                kCTFontAttributeName: ctFont,
                kCTForegroundColorAttributeName: theme.inkPrimary.cgColor
            ]
            guard let attrString = CFAttributedStringCreate(
                kCFAllocatorDefault,
                item.text as CFString,
                attributes as CFDictionary
            ) else {
                continue
            }

            let ctLine = CTLineCreateWithAttributedString(attrString)
            var lineAscent: CGFloat = 0
            var lineDescent: CGFloat = 0
            let rawTypoWidth = CGFloat(
                CTLineGetTypographicBounds(ctLine, &lineAscent, &lineDescent, nil)
                    - CTLineGetTrailingWhitespaceWidth(ctLine)
            )
            let relInk = CTLineGetImageBounds(ctLine, nil)

            // Ground-truth text label rect: actual rendered glyph ink top (relInk.maxY) down to ctFont's
            // measured bilingual descender floor (fontLatinDescenderMinY), and horizontally halfway between
            // tight glyph ink and typographic advance width.
            let minRelY = min(relInk.minY, min(-max(lineDescent, 0.0), fontLatinDescenderMinY))
            let maxRelY = max(relInk.maxY, capHeight)
            let minRelX = max(0.0, relInk.minX) * 0.5
            let typoRight = max(rawTypoWidth, relInk.maxX)
            let maxRelX = (relInk.maxX + typoRight) * 0.5

            // Position every row's baseline uniformly from font metrics on an integer pixel grid
            // (at 16 pt, rowStepPt = 48 = 6 * 8 px places all 6 rows on the identical 8-px CNN feature phase).
            let baselineCGY = (cardRectCG.midY - uniformBaselineOffsetFromCardMid).rounded()
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: textX, y: baselineCGY)
            CTLineDraw(ctLine, ctx)

            let inkRectCG = CGRect(
                x: textX + minRelX,
                y: baselineCGY + minRelY,
                width: max(1.0, maxRelX - minRelX),
                height: max(1.0, maxRelY - minRelY)
            )

            let inkRectLocalQuartzPt = CGRect(
                x: inkRectCG.origin.x,
                y: CGFloat(logicalHeightPt) - inkRectCG.maxY,
                width: inkRectCG.size.width,
                height: inkRectCG.size.height
            )
            let controlHitLocalQuartzPt = CGRect(
                x: cardRectCG.origin.x,
                y: CGFloat(logicalHeightPt) - cardRectCG.maxY,
                width: cardRectCG.size.width,
                height: cardRectCG.size.height
            )

            textRows.append(
                CanvasTextRowDescriptorDTO(
                    rowIndex: index,
                    targetID: item.targetID,
                    text: item.text,
                    labelInkRectQuartzPt: CanvasRectDTO(inkRectLocalQuartzPt),
                    controlHitRectQuartzPt: CanvasRectDTO(controlHitLocalQuartzPt)
                )
            )
        }

        // Zero-text colour-coded chart targets on the right (`x = 352..494 pt`, 0 glyph strokes anywhere inside).
        // Uses high-saturation opaque sRGB fills so cyan/amber/pink remain distinct across Light & Dark themes
        // without thin glyph-like outlines that could trigger spurious OCR detections.
        let cyanToken = SkydiveColorToken(redByte: 0x38, greenByte: 0xD9, blueByte: 0xF5)
        let amberToken = SkydiveColorToken(redByte: 0xF5, greenByte: 0xB9, blueByte: 0x42)
        let pinkToken = SkydiveColorToken(redByte: 0xFF, greenByte: 0x5C, blueByte: 0x8A)

        let cyanLocalQuartz = CGRect(x: 356.0, y: 36.0, width: 58.0, height: 94.0)
        let amberLocalQuartz = CGRect(x: 430.0, y: 60.0, width: 58.0, height: 70.0)
        let pinkLocalQuartz = CGRect(x: 392.0, y: 158.0, width: 64.0, height: 64.0)

        let visualSpecs: [(id: String, kind: String, token: SkydiveColorToken, localQuartz: CGRect)] = [
            ("bar_cyan_q4", "bar", cyanToken, cyanLocalQuartz),
            ("bar_amber_q3", "bar", amberToken, amberLocalQuartz),
            ("wedge_pink_alert", "wedge", pinkToken, pinkLocalQuartz)
        ]

        var visualTargets: [CanvasVisualTargetDescriptorDTO] = []
        visualTargets.reserveCapacity(visualSpecs.count)

        for spec in visualSpecs {
            let cgRect = CGRect(
                x: spec.localQuartz.origin.x,
                y: CGFloat(logicalHeightPt) - spec.localQuartz.maxY,
                width: spec.localQuartz.width,
                height: spec.localQuartz.height
            )

            if spec.kind == "wedge" {
                let center = CGPoint(x: cgRect.midX, y: cgRect.midY)
                let radius = min(cgRect.width, cgRect.height) * 0.48
                ctx.saveGState()
                ctx.move(to: center)
                ctx.addArc(
                    center: center,
                    radius: radius,
                    startAngle: .pi * 0.18,
                    endAngle: .pi * 1.92,
                    clockwise: false
                )
                ctx.closePath()
                ctx.setFillColor(spec.token.cgColor)
                ctx.fillPath()
                ctx.restoreGState()
            } else {
                let path = CGPath(
                    roundedRect: cgRect,
                    cornerWidth: 8.0,
                    cornerHeight: 8.0,
                    transform: nil
                )
                ctx.addPath(path)
                ctx.setFillColor(spec.token.cgColor)
                ctx.fillPath()
            }

            if selectedTargetID == spec.id {
                // Distinct post-click visual fill flip inside the hit box so PostActionVerifier detects ROI delta.
                let innerMarker = cgRect.insetBy(dx: 12.0, dy: 12.0)
                ctx.setFillColor(theme.surfacePrimary.cgColor)
                ctx.fillEllipse(in: innerMarker)
            }

            visualTargets.append(
                CanvasVisualTargetDescriptorDTO(
                    targetID: spec.id,
                    kind: spec.kind,
                    colorHex: spec.token.hex,
                    hitRectQuartzPt: CanvasRectDTO(spec.localQuartz)
                )
            )
        }

        guard let cgImage = ctx.makeImage() else {
            return nil
        }

        return RenderedCanvasScene(
            cgImage: cgImage,
            logicalWidthPt: logicalWidthPt,
            logicalHeightPt: logicalHeightPt,
            imageWidthPx: widthPx,
            imageHeightPx: heightPx,
            localTextRows: textRows,
            localVisualTargets: visualTargets,
            localInertTargetRectPt: nil
        )
    }

    /// T7 Part 4a: Visually static locked control that mutates 0 pixels and 0 AX attributes when clicked.
    private static func renderInertLockedScene(
        in ctx: CGContext,
        theme: SkydiveTheme,
        logicalWidthPt: Int,
        logicalHeightPt: Int,
        widthPx: Int,
        heightPx: Int
    ) -> RenderedCanvasScene? {
        let localQuartzRect = CGRect(x: 140.0, y: 112.0, width: 240.0, height: 88.0)
        let cgRect = CGRect(
            x: localQuartzRect.origin.x,
            y: CGFloat(logicalHeightPt) - localQuartzRect.maxY,
            width: localQuartzRect.width,
            height: localQuartzRect.height
        )

        let path = CGPath(roundedRect: cgRect, cornerWidth: 10.0, cornerHeight: 10.0, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(theme.surfaceElevated.cgColor)
        ctx.fillPath()

        ctx.addPath(path)
        ctx.setStrokeColor(theme.accentAmber.cgColor)
        ctx.setLineWidth(2.0)
        ctx.strokePath()

        let indicatorRect = CGRect(x: cgRect.midX - 22.0, y: cgRect.midY - 22.0, width: 44.0, height: 44.0)
        ctx.setFillColor(theme.accentAmber.cgColor)
        ctx.fillEllipse(in: indicatorRect)

        guard let cgImage = ctx.makeImage() else {
            return nil
        }

        return RenderedCanvasScene(
            cgImage: cgImage,
            logicalWidthPt: logicalWidthPt,
            logicalHeightPt: logicalHeightPt,
            imageWidthPx: widthPx,
            imageHeightPx: heightPx,
            localTextRows: [],
            localVisualTargets: [
                CanvasVisualTargetDescriptorDTO(
                    targetID: "inert_locked_target",
                    kind: "inert_locked",
                    colorHex: theme.accentAmber.hex,
                    hitRectQuartzPt: CanvasRectDTO(localQuartzRect)
                )
            ],
            localInertTargetRectPt: localQuartzRect
        )
    }

    static func encodePNG(_ cgImage: CGImage) throws -> Data {
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw NSError(
                domain: "SkydiveCanvasFixture",
                code: 20,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG CGImageDestination"]
            )
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(
                domain: "SkydiveCanvasFixture",
                code: 21,
                userInfo: [NSLocalizedDescriptionKey: "CGImageDestinationFinalize failed"]
            )
        }
        return mutableData as Data
    }

    static func exportEightConfigCorpus(to directoryURL: URL) throws -> CanvasCorpusManifestDTO {
        let fontReport = registerFontsFromAvailableBundles()
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )

        let configs: [(fontSizePt: Int, scale: Int, scheme: ResolvedColorScheme)] = [
            (12, 1, .light),
            (12, 1, .dark),
            (12, 2, .light),
            (12, 2, .dark),
            (16, 1, .light),
            (16, 1, .dark),
            (16, 2, .light),
            (16, 2, .dark)
        ]

        let expectedJoined = bilingualControls.map(\.text).joined(separator: "\n")
        var cases: [CanvasCorpusCaseManifestDTO] = []
        cases.reserveCapacity(configs.count)

        for cfg in configs {
            let themeLabel = cfg.scheme.rawValue
            let caseID = "\(cfg.fontSizePt)pt_\(cfg.scale)x_\(themeLabel)"
            let fileName = "t7-ocr-\(cfg.fontSizePt)pt-\(cfg.scale)x-\(themeLabel).png"

            guard let rendered = render(
                mode: .ocrAndROI,
                fontSizePt: cfg.fontSizePt,
                scale: cfg.scale,
                colorScheme: cfg.scheme,
                selectedTargetID: nil
            ) else {
                throw NSError(
                    domain: "SkydiveCanvasFixture",
                    code: 22,
                    userInfo: [NSLocalizedDescriptionKey: "CanvasSceneRenderer failed for \(caseID)"]
                )
            }

            let pngBytes = try encodePNG(rendered.cgImage)
            let pngURL = directoryURL.appendingPathComponent(fileName, isDirectory: false)
            try pngBytes.write(to: pngURL, options: .atomic)

            cases.append(
                CanvasCorpusCaseManifestDTO(
                    id: caseID,
                    fileName: fileName,
                    fontSizePt: cfg.fontSizePt,
                    backingScaleFactor: cfg.scale,
                    theme: themeLabel,
                    logicalWidthPt: rendered.logicalWidthPt,
                    logicalHeightPt: rendered.logicalHeightPt,
                    imageWidthPx: rendered.imageWidthPx,
                    imageHeightPx: rendered.imageHeightPx,
                    pngSHA256: CanvasFixtureDigest.sha256Hex(pngBytes),
                    expectedText: expectedJoined,
                    textRows: rendered.localTextRows,
                    visualTargets: rendered.localVisualTargets
                )
            )
        }

        let manifest = CanvasCorpusManifestDTO(
            allBundledFontsRegistered: fontReport.allBundledFontsRegistered,
            bodyFontPostScriptName: fontReport.postScriptName(for: .ibmPlexSansJPRegular),
            monoFontPostScriptName: fontReport.postScriptName(for: .shareTechMonoRegular),
            cases: cases
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var manifestData = try encoder.encode(manifest)
        manifestData.append(0x0A)
        let manifestURL = directoryURL.appendingPathComponent("corpus-manifest.json", isDirectory: false)
        try manifestData.write(to: manifestURL, options: .atomic)
        return manifest
    }
}

// MARK: - Non-AX Bitmap-Backed Window & CALayer View

@MainActor
private final class BorderlessCanvasWindow: NSWindow {
    init(contentRect: NSRect, keepFrontmost: Bool) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        self.isOpaque = true
        self.hasShadow = false
        self.isReleasedWhenClosed = false
        self.hidesOnDeactivate = false
        if keepFrontmost {
            // Strictly below SkydiveOverlayWindow (.statusBar == 25) and SkydiveHUDPanel (.statusBar + 1 == 26).
            self.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 2)
            self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        } else {
            self.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
            self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        }
        self.setAccessibilityRole(.window)
        self.setAccessibilitySubrole(.standardWindow)
        self.setAccessibilityTitle("SkydiveCanvasFixture")
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
private final class NonAXBitmapCanvasView: NSView {
    var onCanvasMouseDown: ((_ localTopLeftPt: CGPoint, _ globalQuartzPt: CGPoint) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unused")
    }

    override func isAccessibilityElement() -> Bool {
        false
    }

    override func accessibilityChildren() -> [Any]? {
        []
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        window
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    func applyRenderedBitmap(_ cgImage: CGImage, scale: Int) {
        guard let layer = self.layer else { return }
        let clampedScale = max(1, scale)
        layer.contentsScale = CGFloat(clampedScale)
        if clampedScale == 1 {
            // Authentic 1x pixel presentation on a 2x Retina host with zero bilinear supersampling blur.
            layer.magnificationFilter = .nearest
            layer.minificationFilter = .nearest
        } else {
            layer.magnificationFilter = .linear
            layer.minificationFilter = .linear
        }
        layer.contents = cgImage
    }

    override func mouseDown(with event: NSEvent) {
        let inView = convert(event.locationInWindow, from: nil)
        let localTopLeft = CGPoint(
            x: inView.x,
            y: bounds.height - inView.y
        )
        let globalQuartz: CGPoint
        if let win = window {
            let screenPt = win.convertPoint(toScreen: event.locationInWindow)
            globalQuartz = QuartzScreenGeometry.quartzPoint(fromAppKit: screenPt)
        } else {
            globalQuartz = localTopLeft
        }
        onCanvasMouseDown?(localTopLeft, globalQuartz)
    }
}

// MARK: - Live AppKit Controller

private struct CanvasFixtureConfiguration {
    var exportCorpusDirURL: URL?
    var mode: CanvasFixtureMode = .ocrAndROI
    var fontSizePt: Int = 16
    var backingScaleFactor: Int = 2
    var colorScheme: ResolvedColorScheme = .dark
    var scratchDirURL: URL?
    var readyFileURL: URL?
    var stateFileURL: URL
    var eventsLogURL: URL
    var initialQuartzOrigin: CGPoint?
    var keepFrontmost: Bool = false
    var autoQuitSeconds: Double?
    var dryRunConfig: Bool = false
}

private struct CanvasFixtureDryRunConfigDTO: Codable, Equatable {
    var mode: String
    var fontSizePt: Int
    var backingScaleFactor: Int
    var theme: String
    var allBundledFontsRegistered: Bool
}

private enum CanvasNonCooperativeActivator {
    static let nonCooperativeOptions: UInt = (1 << 0) | (1 << 1)

    @MainActor
    static func activateCurrentProcess(app: NSApplication) {
        let runApp = NSRunningApplication.current
        let sel = NSSelectorFromString("activateWithOptions:")
        if runApp.responds(to: sel), let imp = runApp.method(for: sel) {
            typealias Fn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt) -> Bool
            let fn = unsafeBitCast(imp, to: Fn.self)
            _ = fn(Unmanaged.passUnretained(runApp).toOpaque(), sel, nonCooperativeOptions)
        }
        let appSel = NSSelectorFromString("activateIgnoringOtherApps:")
        if app.responds(to: appSel), let appImp = app.method(for: appSel) {
            typealias AppFn = @convention(c) (UnsafeMutableRawPointer, Selector, Bool) -> Void
            let fn = unsafeBitCast(appImp, to: AppFn.self)
            fn(Unmanaged.passUnretained(app).toOpaque(), appSel, true)
        } else {
            app.activate()
        }
    }
}

@MainActor
private final class CanvasFixtureAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let config: CanvasFixtureConfiguration
    private let encoder: JSONEncoder
    private let fontReport: FontRegistrationReport

    private var window: BorderlessCanvasWindow!
    private var canvasView: NonAXBitmapCanvasView!
    private var currentScene: RenderedCanvasScene!

    private var selectedTargetID: String?
    private var clickCount: Int = 0
    private var flushSequence: Int = 0
    private var signalSources: [DispatchSourceSignal] = []
    private var keepFrontmostTimer: (any DispatchSourceTimer)?
    private var isShuttingDown: Bool = false

    init(config: CanvasFixtureConfiguration, fontReport: FontRegistrationReport) {
        self.config = config
        self.fontReport = fontReport
        let jsonEncoder = JSONEncoder()
        jsonEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = jsonEncoder
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installSignalHandlers()
        precreateEventsLogFileIfNeeded(at: config.eventsLogURL)

        guard let initialScene = CanvasSceneRenderer.render(
            mode: config.mode,
            fontSizePt: config.fontSizePt,
            scale: config.backingScaleFactor,
            colorScheme: config.colorScheme,
            selectedTargetID: nil
        ) else {
            FileHandle.standardError.write(Data("SkydiveCanvasFixture: initial bitmap render failed\n".utf8))
            Darwin.exit(70)
        }
        self.currentScene = initialScene

        let widthPt = CGFloat(initialScene.logicalWidthPt)
        let heightPt = CGFloat(initialScene.logicalHeightPt)
        let primaryBounds = CGDisplayBounds(CGMainDisplayID())

        let initialQuartzRect: CGRect
        if let customOrigin = config.initialQuartzOrigin {
            initialQuartzRect = CGRect(x: customOrigin.x, y: customOrigin.y, width: widthPt, height: heightPt)
        } else {
            let centeredX = floor(max(40.0, (primaryBounds.width - widthPt) * 0.5))
            let lowerHalfY = floor(max(240.0, primaryBounds.height * 0.42))
            initialQuartzRect = CGRect(x: centeredX, y: lowerHalfY, width: widthPt, height: heightPt)
        }

        let appKitFrame = QuartzScreenGeometry.appKitRect(fromQuartz: initialQuartzRect)
        let createdWindow = BorderlessCanvasWindow(contentRect: appKitFrame, keepFrontmost: config.keepFrontmost)
        createdWindow.backgroundColor = SkydiveTheme.palette(for: config.colorScheme).surfacePrimary.nsColor
        createdWindow.delegate = self

        let view = NonAXBitmapCanvasView(frame: NSRect(x: 0, y: 0, width: widthPt, height: heightPt))
        view.autoresizingMask = [.width, .height]
        view.applyRenderedBitmap(initialScene.cgImage, scale: config.backingScaleFactor)
        view.onCanvasMouseDown = { [weak self] localTopLeft, globalQuartz in
            self?.handleCanvasClick(localTopLeftPt: localTopLeft, globalQuartzPt: globalQuartz)
        }

        createdWindow.contentView = view
        self.window = createdWindow
        self.canvasView = view

        createdWindow.orderFrontRegardless()
        createdWindow.makeKeyAndOrderFront(nil)
        if config.keepFrontmost {
            CanvasNonCooperativeActivator.activateCurrentProcess(app: NSApp)
            installKeepFrontmostTimer()
        } else {
            NSApp.activate()
        }
        createdWindow.displayIfNeeded()

        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.publishReadinessWhenSurfaceCommitted(remainingChecks: 25)
            }
        }

        if let autoQuitSeconds = config.autoQuitSeconds, autoQuitSeconds > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + autoQuitSeconds) { [weak self] in
                MainActor.assumeIsolated {
                    self?.flushFinalStateAndTerminate()
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        isShuttingDown = true
        keepFrontmostTimer?.cancel()
        keepFrontmostTimer = nil
        if window != nil {
            writeSnapshotAtomically(captureStateSnapshot(status: "terminated"), to: config.stateFileURL)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    private func publishReadinessWhenSurfaceCommitted(remainingChecks: Int) {
        guard window != nil else { return }
        window.orderFrontRegardless()
        if config.keepFrontmost && !isShuttingDown {
            let selfPID = Darwin.getpid()
            if !NSApp.isActive || NSWorkspace.shared.frontmostApplication?.processIdentifier != selfPID {
                CanvasNonCooperativeActivator.activateCurrentProcess(app: NSApp)
            }
        }
        if !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
        }
        window.displayIfNeeded()

        let winID = UInt32(max(0, window.windowNumber))
        if !Self.isWindowCommittedOnScreen(windowID: winID) && remainingChecks > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
                MainActor.assumeIsolated {
                    self?.publishReadinessWhenSurfaceCommitted(remainingChecks: remainingChecks - 1)
                }
            }
            return
        }

        let snapshot = captureStateSnapshot(status: "ready")
        if let readyFileURL = config.readyFileURL {
            writeSnapshotAtomically(snapshot, to: readyFileURL)
        }
        writeSnapshotAtomically(snapshot, to: config.stateFileURL)
        if var encoded = try? encoder.encode(snapshot) {
            encoded.append(0x0A)
            FileHandle.standardOutput.write(encoded)
        }
    }

    private static func isWindowCommittedOnScreen(windowID: UInt32) -> Bool {
        guard windowID > 0,
              let infoList = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements],
                  kCGNullWindowID
              ) as? [[String: Any]] else {
            return false
        }
        let numKey = kCGWindowNumber as String
        return infoList.contains { ($0[numKey] as? NSNumber)?.uint32Value == windowID }
    }

    private func installKeepFrontmostTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(25), leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.config.keepFrontmost, !self.isShuttingDown, let win = self.window else {
                    return
                }
                let selfPID = Darwin.getpid()
                let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                win.orderFrontRegardless()
                if !NSApp.isActive || frontPID != selfPID {
                    CanvasNonCooperativeActivator.activateCurrentProcess(app: NSApp)
                }
            }
        }
        keepFrontmostTimer = timer
        timer.resume()
    }

    // MARK: - Click Hit-Testing & Zero-Mutation Inert Mode

    private func handleCanvasClick(localTopLeftPt: CGPoint, globalQuartzPt: CGPoint) {
        let ticks = CanvasFixtureClock.nowTicks()
        let ns = CanvasFixtureClock.ticksToNanoseconds(ticks)
        clickCount += 1

        var matchedID: String?
        var matchedCategory: String?
        var didMutatePixels = false

        switch config.mode {
        case .ocrAndROI:
            if let textHit = currentScene.localTextRows.first(where: {
                $0.controlHitRectQuartzPt.cgRect.contains(localTopLeftPt)
            }) {
                matchedID = textHit.targetID
                matchedCategory = "ocr_control"
            } else if let visualHit = currentScene.localVisualTargets.first(where: {
                $0.hitRectQuartzPt.cgRect.contains(localTopLeftPt)
            }) {
                matchedID = visualHit.targetID
                matchedCategory = "visual_roi_target"
            }

            if let matchedID {
                selectedTargetID = matchedID
                if let updated = CanvasSceneRenderer.render(
                    mode: .ocrAndROI,
                    fontSizePt: config.fontSizePt,
                    scale: config.backingScaleFactor,
                    colorScheme: config.colorScheme,
                    selectedTargetID: matchedID
                ) {
                    currentScene = updated
                    canvasView.applyRenderedBitmap(updated.cgImage, scale: config.backingScaleFactor)
                    window.displayIfNeeded()
                    didMutatePixels = true
                }
            }

        case .inertLockedControl:
            if let inertRect = currentScene.localInertTargetRectPt,
               inertRect.contains(localTopLeftPt) {
                matchedID = "inert_locked_target"
                matchedCategory = "inert_locked"
            }
            // Deliberately mutates 0 pixels and 0 AX attributes so PostActionVerifier observes 2 consecutive zero-delta strikes.
            didMutatePixels = false
        }

        let clickRecord = CanvasClickEventRecord(
            pid: Darwin.getpid(),
            mode: config.mode.rawValue,
            clickSequence: clickCount,
            hitTargetID: matchedID,
            hitCategory: matchedCategory,
            mutatedPixels: didMutatePixels,
            clickLocalQuartzPt: CanvasPointDTO(localTopLeftPt),
            clickGlobalQuartzPt: CanvasPointDTO(globalQuartzPt),
            clickedAtContinuousTicks: ticks,
            clickedAtContinuousNs: ns
        )
        appendClickEventAtomically(clickRecord, to: config.eventsLogURL)
        persistLiveState(status: "running")
    }

    // MARK: - Global Quartz Coordinate Snapshot & Persistence

    private func captureStateSnapshot(status: String) -> CanvasFixtureStateSnapshot {
        let winQuartz = QuartzScreenGeometry.quartzRect(fromAppKit: window.frame)
        let originX = winQuartz.origin.x
        let originY = winQuartz.origin.y

        let globalTextRows: [CanvasTextRowDescriptorDTO] = currentScene.localTextRows.map { row in
            let inkGlobal = row.labelInkRectQuartzPt.cgRect.offsetBy(dx: originX, dy: originY)
            let hitGlobal = row.controlHitRectQuartzPt.cgRect.offsetBy(dx: originX, dy: originY)
            return CanvasTextRowDescriptorDTO(
                rowIndex: row.rowIndex,
                targetID: row.targetID,
                text: row.text,
                labelInkRectQuartzPt: CanvasRectDTO(inkGlobal),
                controlHitRectQuartzPt: CanvasRectDTO(hitGlobal)
            )
        }

        let globalVisualTargets: [CanvasVisualTargetDescriptorDTO] = currentScene.localVisualTargets.map { target in
            let hitGlobal = target.hitRectQuartzPt.cgRect.offsetBy(dx: originX, dy: originY)
            return CanvasVisualTargetDescriptorDTO(
                targetID: target.targetID,
                kind: target.kind,
                colorHex: target.colorHex,
                hitRectQuartzPt: CanvasRectDTO(hitGlobal)
            )
        }

        let globalInertRect: CanvasRectDTO? = currentScene.localInertTargetRectPt.map {
            CanvasRectDTO($0.offsetBy(dx: originX, dy: originY))
        }

        return CanvasFixtureStateSnapshot(
            status: status,
            pid: Darwin.getpid(),
            windowID: UInt32(max(0, window.windowNumber)),
            flushSequence: flushSequence,
            mode: config.mode.rawValue,
            fontSizePt: config.fontSizePt,
            backingScaleFactor: config.backingScaleFactor,
            theme: config.colorScheme.rawValue,
            allBundledFontsRegistered: fontReport.allBundledFontsRegistered,
            logicalWidthPt: currentScene.logicalWidthPt,
            logicalHeightPt: currentScene.logicalHeightPt,
            imageWidthPx: currentScene.imageWidthPx,
            imageHeightPx: currentScene.imageHeightPx,
            windowFrameQuartzPt: CanvasRectDTO(winQuartz),
            canvasFrameQuartzPt: CanvasRectDTO(winQuartz),
            textRows: globalTextRows,
            visualTargets: globalVisualTargets,
            inertLockedTargetRectQuartzPt: globalInertRect,
            selectedTargetID: selectedTargetID,
            clickCount: clickCount,
            recordedAtContinuousTicks: CanvasFixtureClock.nowTicks()
        )
    }

    private func persistLiveState(status: String) {
        guard window != nil else { return }
        writeSnapshotAtomically(captureStateSnapshot(status: status), to: config.stateFileURL)
    }

    private func handleSIGUSR1Flush() {
        flushSequence += 1
        persistLiveState(status: "flushed")
    }

    private func flushFinalStateAndTerminate() {
        isShuttingDown = true
        keepFrontmostTimer?.cancel()
        keepFrontmostTimer = nil
        flushSequence += 1
        persistLiveState(status: "terminating")
        NSApp.terminate(nil)
    }

    private func precreateEventsLogFileIfNeeded(at fileURL: URL) {
        let parentURL = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: parentURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        let flags: Int32 = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW
        let fd = Darwin.open(fileURL.path, flags, mode_t(0o600))
        if fd >= 0 {
            _ = Darwin.close(fd)
        }
    }

    private func appendClickEventAtomically(_ record: CanvasClickEventRecord, to fileURL: URL) {
        guard var lineData = try? encoder.encode(record) else { return }
        lineData.append(0x0A)
        let flags: Int32 = O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW
        let fd = Darwin.open(fileURL.path, flags, mode_t(0o600))
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }

        while skydiveCanvasFlock(fd, LOCK_EX) != 0 && Darwin.errno == EINTR {}
        defer { _ = skydiveCanvasFlock(fd, LOCK_UN) }

        lineData.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var total = 0
            while total < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: total), rawBuffer.count - total)
                if n < 0 {
                    if Darwin.errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                total += n
            }
        }
    }

    private func writeSnapshotAtomically(_ snapshot: CanvasFixtureStateSnapshot, to fileURL: URL) {
        guard var data = try? encoder.encode(snapshot) else { return }
        data.append(0x0A)
        let parentURL = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: parentURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        try? data.write(to: fileURL, options: .atomic)
    }

    private func installSignalHandlers() {
        Darwin.signal(SIGUSR1, SIG_IGN)
        let usr1Source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        usr1Source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.handleSIGUSR1Flush()
            }
        }
        usr1Source.resume()
        signalSources.append(usr1Source)

        for sig in [SIGTERM, SIGINT] {
            Darwin.signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.flushFinalStateAndTerminate()
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }
}

// MARK: - Entry Point

@main
enum CanvasFixtureMain {
    @MainActor
    static func main() {
        unblockInheritedSignals()
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("--help") || args.contains("-h") {
            FileHandle.standardOutput.write(Data((usageText + "\n").utf8))
            Darwin.exit(0)
        }

        let config: CanvasFixtureConfiguration
        do {
            config = try parseConfiguration(args)
        } catch {
            FileHandle.standardError.write(Data("SkydiveCanvasFixture error: \(error)\n".utf8))
            Darwin.exit(64)
        }

        let fontReport = CanvasSceneRenderer.registerFontsFromAvailableBundles()

        if config.dryRunConfig {
            let dto = CanvasFixtureDryRunConfigDTO(
                mode: config.mode.rawValue,
                fontSizePt: config.fontSizePt,
                backingScaleFactor: config.backingScaleFactor,
                theme: config.colorScheme.rawValue,
                allBundledFontsRegistered: fontReport.allBundledFontsRegistered
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            if var data = try? encoder.encode(dto) {
                data.append(0x0A)
                FileHandle.standardOutput.write(data)
                Darwin.exit(0)
            }
            Darwin.exit(1)
        }

        if let exportDir = config.exportCorpusDirURL {
            do {
                let manifest = try CanvasSceneRenderer.exportEightConfigCorpus(to: exportDir)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                var summaryData = try encoder.encode(manifest)
                summaryData.append(0x0A)
                FileHandle.standardOutput.write(summaryData)
                Darwin.exit(0)
            } catch {
                FileHandle.standardError.write(Data("SkydiveCanvasFixture --export-corpus error: \(error)\n".utf8))
                Darwin.exit(70)
            }
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = CanvasFixtureAppDelegate(config: config, fontReport: fontReport)
        app.delegate = delegate
        app.run()
    }

    private static func unblockInheritedSignals() {
        var mask = sigset_t()
        Darwin.sigemptyset(&mask)
        Darwin.sigaddset(&mask, SIGTERM)
        Darwin.sigaddset(&mask, SIGINT)
        Darwin.sigaddset(&mask, SIGHUP)
        Darwin.sigaddset(&mask, SIGQUIT)
        Darwin.sigaddset(&mask, SIGALRM)
        Darwin.sigaddset(&mask, SIGUSR1)
        _ = Darwin.pthread_sigmask(SIG_UNBLOCK, &mask, nil)
        Darwin.signal(SIGTERM, SIG_DFL)
        Darwin.signal(SIGINT, SIG_DFL)
        Darwin.signal(SIGPIPE, SIG_IGN)
    }

    private enum ConfigParseError: Error, CustomStringConvertible {
        case message(String)
        var description: String {
            switch self {
            case .message(let text):
                return text
            }
        }
    }

    private static func parseConfiguration(_ args: [String]) throws -> CanvasFixtureConfiguration {
        var exportCorpusDirURL: URL?
        var mode: CanvasFixtureMode = .ocrAndROI
        var fontSizePt = 16
        var scale = 2
        var scheme: ResolvedColorScheme = .dark
        var scratchDirURL: URL?
        var readyFileURL: URL?
        var stateFileURL: URL?
        var eventsLogURL: URL?
        var windowX: Double?
        var windowY: Double?
        var keepFrontmost = false
        var autoQuitSeconds: Double?
        var dryRunConfig = false

        var index = 0
        func nextValue(for flag: String) throws -> String {
            index += 1
            guard index < args.count else {
                throw ConfigParseError.message("Missing value after \(flag)")
            }
            return args[index]
        }

        while index < args.count {
            let arg = args[index]
            switch arg {
            case "--export-corpus":
                exportCorpusDirURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: true).standardizedFileURL
            case "--mode":
                let raw = try nextValue(for: arg)
                guard let parsed = CanvasFixtureMode(rawValue: raw) else {
                    throw ConfigParseError.message("Invalid --mode '\(raw)' (expected ocr-and-roi or inert-locked-control)")
                }
                mode = parsed
            case "--font-size", "--font-size-pt":
                let raw = try nextValue(for: arg)
                guard let parsed = Int(raw), parsed == 12 || parsed == 16 else {
                    throw ConfigParseError.message("Invalid --font-size '\(raw)' (expected 12 or 16)")
                }
                fontSizePt = parsed
            case "--scale", "--backing-scale":
                let raw = try nextValue(for: arg)
                guard let parsed = Int(raw), parsed == 1 || parsed == 2 else {
                    throw ConfigParseError.message("Invalid --scale '\(raw)' (expected 1 or 2)")
                }
                scale = parsed
            case "--theme":
                let raw = try nextValue(for: arg).lowercased()
                guard let parsed = ResolvedColorScheme(rawValue: raw) else {
                    throw ConfigParseError.message("Invalid --theme '\(raw)' (expected light or dark)")
                }
                scheme = parsed
            case "--scratch-dir", "--scratch":
                scratchDirURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: true).standardizedFileURL
            case "--ready-file":
                readyFileURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: false).standardizedFileURL
            case "--state-file":
                stateFileURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: false).standardizedFileURL
            case "--events-log", "--events-jsonl":
                eventsLogURL = URL(fileURLWithPath: try nextValue(for: arg), isDirectory: false).standardizedFileURL
            case "--window-x":
                let raw = try nextValue(for: arg)
                guard let val = Double(raw), val.isFinite else {
                    throw ConfigParseError.message("Invalid numeric --window-x '\(raw)'")
                }
                windowX = val
            case "--window-y":
                let raw = try nextValue(for: arg)
                guard let val = Double(raw), val.isFinite else {
                    throw ConfigParseError.message("Invalid numeric --window-y '\(raw)'")
                }
                windowY = val
            case "--keep-frontmost":
                keepFrontmost = true
            case "--auto-quit-seconds":
                let raw = try nextValue(for: arg)
                guard let val = Double(raw), val.isFinite, val > 0 else {
                    throw ConfigParseError.message("Invalid positive --auto-quit-seconds '\(raw)'")
                }
                autoQuitSeconds = val
            case "--dry-run-config":
                dryRunConfig = true
            default:
                if arg.hasPrefix("-psn_") {
                    break
                }
                if arg.hasPrefix("-NS") || arg.hasPrefix("-Apple") {
                    if index + 1 < args.count && !args[index + 1].hasPrefix("-") {
                        index += 1
                    }
                    break
                }
                throw ConfigParseError.message("Unrecognised argument '\(arg)'")
            }
            index += 1
        }

        let baseDir = scratchDirURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-canvas-fixture-\(Darwin.getpid())", isDirectory: true)
            .standardizedFileURL

        let resolvedReadyURL = readyFileURL ?? scratchDirURL?.appendingPathComponent("canvas-ready.json", isDirectory: false)
        let resolvedStateURL = stateFileURL ?? baseDir.appendingPathComponent("canvas-state.json", isDirectory: false)
        let resolvedEventsURL = eventsLogURL ?? baseDir.appendingPathComponent("canvas-events.jsonl", isDirectory: false)

        let originPt: CGPoint?
        if let windowX, let windowY {
            originPt = CGPoint(x: windowX, y: windowY)
        } else if windowX != nil || windowY != nil {
            throw ConfigParseError.message("Both --window-x and --window-y must be provided together")
        } else {
            originPt = nil
        }

        return CanvasFixtureConfiguration(
            exportCorpusDirURL: exportCorpusDirURL,
            mode: mode,
            fontSizePt: fontSizePt,
            backingScaleFactor: scale,
            colorScheme: scheme,
            scratchDirURL: scratchDirURL,
            readyFileURL: resolvedReadyURL,
            stateFileURL: resolvedStateURL,
            eventsLogURL: resolvedEventsURL,
            initialQuartzOrigin: originPt,
            keepFrontmost: keepFrontmost,
            autoQuitSeconds: autoQuitSeconds,
            dryRunConfig: dryRunConfig
        )
    }

    private static let usageText = """
    Usage:
      SkydiveCanvasFixture --export-corpus <dir>
      SkydiveCanvasFixture [--mode ocr-and-roi|inert-locked-control] [--font-size 12|16] [--scale 1|2] [--theme light|dark] [--scratch-dir <dir>] [--ready-file <path>] [--state-file <path>] [--events-log <path>] [--window-x <pt> --window-y <pt>] [--keep-frontmost] [--auto-quit-seconds <sec>]
    """
}
