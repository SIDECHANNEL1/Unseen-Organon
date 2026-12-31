import CoreGraphics
import CoreText
import Foundation
import FoundationModels
import ImageIO

enum FoundationModelsProbe {
    static let imageProbeDimensionsPx: [Int] = [64, 128, 256, 372, 512, 1024]

    private static let imageBaseQuestion =
        "Identify the primary UI control label and current selection shown in this cropped desktop region."

    static func collect(enableModelProbe: Bool) async -> FoundationModelsReport {
        let model = SystemLanguageModel.default
        let (availabilityText, isAvailable, unavailableReason) = describeAvailability(model.availability)

        let rawContextSize = model.contextSize
        let normalizedContextSize: Int? = (isAvailable && rawContextSize > 0) ? rawContextSize : nil
        let variantName = model.variant.displayName

        let caps = model.capabilities
        let capabilitiesReport = FoundationModelsCapabilitiesReport(
            vision: caps.contains(.vision),
            guidedGeneration: caps.contains(.guidedGeneration),
            reasoning: caps.contains(.reasoning),
            toolCalling: caps.contains(.toolCalling)
        )

        let supportsJaJP = model.supportsLocale(Locale(identifier: "ja_JP"))
        let supportsEnUS = model.supportsLocale(Locale(identifier: "en_US"))
        let supportsCurrentLocale = model.supportsLocale(Locale.current)
        let supportedLanguages = model.supportedLanguages.map(\.minimalIdentifier).sorted()

        async let licenseCapture = ProcessRunner.run(
            executablePath: "/usr/bin/fm",
            arguments: ["license", "--status"],
            timeoutSeconds: 10.0
        )
        async let modelsCapture = ProcessRunner.run(
            executablePath: "/usr/bin/fm",
            arguments: ["models"],
            timeoutSeconds: 10.0
        )

        let licenseResult = await licenseCapture
        let modelsResult = await modelsCapture

        let representativePrompts = buildRepresentativeTextPrompts()
        let modelProbe: FMModelProbeReport

        if !enableModelProbe {
            let skipReason = "Disabled via --no-model-probe"
            modelProbe = makeSkippedProbeReport(
                reason: skipReason,
                contextSize: normalizedContextSize,
                representativePrompts: representativePrompts
            )
        } else if !isAvailable {
            modelProbe = makeSkippedProbeReport(
                reason: availabilityText,
                contextSize: nil,
                representativePrompts: representativePrompts
            )
        } else {
            modelProbe = await runActiveModelProbe(
                model: model,
                contextSize: rawContextSize,
                supportsVision: capabilitiesReport.vision,
                representativePrompts: representativePrompts
            )
        }

        return FoundationModelsReport(
            availability: availabilityText,
            isAvailable: isAvailable,
            unavailableReason: unavailableReason,
            contextSize: rawContextSize,
            normalizedContextSize: normalizedContextSize,
            variant: variantName,
            capabilities: capabilitiesReport,
            supportsJaJP: supportsJaJP,
            supportsEnUS: supportsEnUS,
            supportsCurrentLocale: supportsCurrentLocale,
            supportedLanguages: supportedLanguages,
            fmLicenseStatus: licenseResult.combinedTrimmedOutput,
            fmLicenseExitCode: licenseResult.exitCode,
            fmModelsOutput: modelsResult.combinedTrimmedOutput,
            fmModelsExitCode: modelsResult.exitCode,
            modelProbe: modelProbe
        )
    }

    private static func describeAvailability(
        _ availability: SystemLanguageModel.Availability
    ) -> (description: String, isAvailable: Bool, reason: String?) {
        switch availability {
        case .available:
            return ("available", true, nil)
        case .unavailable(let reason):
            let reasonString: String
            switch reason {
            case .deviceNotEligible:
                reasonString = "deviceNotEligible"
            case .appleIntelligenceNotEnabled:
                reasonString = "appleIntelligenceNotEnabled"
            case .modelNotReady:
                reasonString = "modelNotReady"
            @unknown default:
                reasonString = "\(reason)"
            }
            return ("unavailable(\(reasonString))", false, reasonString)
        }
    }

    private static func makeSkippedProbeReport(
        reason: String,
        contextSize: Int?,
        representativePrompts: [(label: String, text: String)]
    ) -> FMModelProbeReport {
        let textEntries = representativePrompts.map { item in
            TextTokenCountEntry(
                label: item.label,
                status: "unmeasured",
                characterCount: item.text.count,
                tokenCount: nil,
                latencyMs: nil,
                reason: reason
            )
        }
        let imageEntries = imageProbeDimensionsPx.map { dim in
            ImageTokenCountEntry(
                dimensionPx: dim,
                status: "unmeasured",
                baselineTextTokens: nil,
                totalPromptTokens: nil,
                imageTokenDelta: nil,
                latencyMs: nil,
                reason: reason
            )
        }
        let generationEntry = FMGenerationProbeEntry(
            status: "skipped",
            ttftMs: nil,
            wallTimeMs: nil,
            outputText: nil,
            inputTokenCount: nil,
            outputTokenCount: nil,
            reason: reason
        )
        return FMModelProbeReport(
            status: "skipped",
            reason: reason,
            contextSize: contextSize,
            textTokenCounts: textEntries,
            imageTokenCounts: imageEntries,
            generation: generationEntry
        )
    }

    private static func runActiveModelProbe(
        model: SystemLanguageModel,
        contextSize: Int,
        supportsVision: Bool,
        representativePrompts: [(label: String, text: String)]
    ) async -> FMModelProbeReport {
        var textEntries: [TextTokenCountEntry] = []
        textEntries.reserveCapacity(representativePrompts.count)

        for item in representativePrompts {
            let start = ContinuousClock.now
            do {
                let count = try await model.tokenCount(for: item.text)
                let ms = ProbeTiming.elapsedMs(since: start)
                textEntries.append(
                    TextTokenCountEntry(
                        label: item.label,
                        status: "measured",
                        characterCount: item.text.count,
                        tokenCount: count,
                        latencyMs: ms,
                        reason: nil
                    )
                )
            } catch {
                let ms = ProbeTiming.elapsedMs(since: start)
                textEntries.append(
                    TextTokenCountEntry(
                        label: item.label,
                        status: "failed",
                        characterCount: item.text.count,
                        tokenCount: nil,
                        latencyMs: ms,
                        reason: String(describing: error)
                    )
                )
            }
        }

        let imageEntries = await measureImageTokenCounts(model: model, supportsVision: supportsVision)
        let generationEntry = await runShortGeneration(model: model)

        let anySuccess = textEntries.contains(where: { $0.status == "measured" })
            || generationEntry.status == "completed"

        return FMModelProbeReport(
            status: anySuccess ? "completed" : "failed",
            reason: anySuccess ? nil : (generationEntry.reason ?? "All Foundation Models active probes failed"),
            contextSize: contextSize,
            textTokenCounts: textEntries,
            imageTokenCounts: imageEntries,
            generation: generationEntry
        )
    }

    private static func measureImageTokenCounts(
        model: SystemLanguageModel,
        supportsVision: Bool
    ) async -> [ImageTokenCountEntry] {
        guard supportsVision else {
            return imageProbeDimensionsPx.map { dim in
                ImageTokenCountEntry(
                    dimensionPx: dim,
                    status: "unmeasured",
                    baselineTextTokens: nil,
                    totalPromptTokens: nil,
                    imageTokenDelta: nil,
                    latencyMs: nil,
                    reason: "SystemLanguageModel.capabilities does not contain .vision"
                )
            }
        }

        let baselineTokens: Int
        do {
            baselineTokens = try await model.tokenCount(for: Prompt(imageBaseQuestion))
        } catch {
            let reason = "Baseline text tokenCount failed: \(String(describing: error))"
            return imageProbeDimensionsPx.map { dim in
                ImageTokenCountEntry(
                    dimensionPx: dim,
                    status: "unmeasured",
                    baselineTextTokens: nil,
                    totalPromptTokens: nil,
                    imageTokenDelta: nil,
                    latencyMs: nil,
                    reason: reason
                )
            }
        }

        var entries: [ImageTokenCountEntry] = []
        entries.reserveCapacity(imageProbeDimensionsPx.count)

        for dim in imageProbeDimensionsPx {
            guard let cgImage = renderSyntheticROICGImage(dimensionPx: dim) else {
                entries.append(
                    ImageTokenCountEntry(
                        dimensionPx: dim,
                        status: "unmeasured",
                        baselineTextTokens: baselineTokens,
                        totalPromptTokens: nil,
                        imageTokenDelta: nil,
                        latencyMs: nil,
                        reason: "Failed to render \(dim)x\(dim) synthetic CGImage"
                    )
                )
                continue
            }

            let start = ContinuousClock.now
            do {
                let attachment = Attachment(cgImage, orientation: .up).label("roi_\(dim)px")
                let prompt = Prompt {
                    imageBaseQuestion
                    attachment
                }
                let totalTokens = try await model.tokenCount(for: prompt)
                let ms = ProbeTiming.elapsedMs(since: start)
                entries.append(
                    ImageTokenCountEntry(
                        dimensionPx: dim,
                        status: "measured",
                        baselineTextTokens: baselineTokens,
                        totalPromptTokens: totalTokens,
                        imageTokenDelta: totalTokens - baselineTokens,
                        latencyMs: ms,
                        reason: nil
                    )
                )
            } catch {
                let ms = ProbeTiming.elapsedMs(since: start)
                entries.append(
                    ImageTokenCountEntry(
                        dimensionPx: dim,
                        status: "unmeasured",
                        baselineTextTokens: baselineTokens,
                        totalPromptTokens: nil,
                        imageTokenDelta: nil,
                        latencyMs: ms,
                        reason: String(describing: error)
                    )
                )
            }
        }

        return entries
    }

    private static func runShortGeneration(model: SystemLanguageModel) async -> FMGenerationProbeEntry {
        let session = LanguageModelSession(
            model: model,
            tools: [],
            instructions: Instructions("You are SkydiveProbe. Reply in one short plain-text sentence.")
        )
        let options = GenerationOptions(
            samplingMode: .greedy,
            temperature: nil,
            maximumResponseTokens: 64,
            toolCallingMode: .disallowed
        )

        let start = ContinuousClock.now
        var ttftMs: Double?
        var finalContent = ""
        var inputTokens: Int?
        var outputTokens: Int?

        do {
            let stream = session.streamResponse(
                to: Prompt("Confirm readiness in one short sentence for SkydiveProbe."),
                options: options,
                contextOptions: ContextOptions()
            )
            for try await snapshot in stream {
                if ttftMs == nil && !snapshot.content.isEmpty {
                    ttftMs = ProbeTiming.elapsedMs(since: start)
                }
                finalContent = snapshot.content
                inputTokens = snapshot.usage.input.totalTokenCount
                outputTokens = snapshot.usage.output.totalTokenCount
            }
            let wallMs = ProbeTiming.elapsedMs(since: start)
            return FMGenerationProbeEntry(
                status: "completed",
                ttftMs: ttftMs ?? wallMs,
                wallTimeMs: wallMs,
                outputText: finalContent.trimmingCharacters(in: .whitespacesAndNewlines),
                inputTokenCount: inputTokens,
                outputTokenCount: outputTokens,
                reason: nil
            )
        } catch {
            let wallMs = ProbeTiming.elapsedMs(since: start)
            return FMGenerationProbeEntry(
                status: "failed",
                ttftMs: ttftMs,
                wallTimeMs: wallMs,
                outputText: finalContent.isEmpty ? nil : finalContent,
                inputTokenCount: inputTokens,
                outputTokenCount: outputTokens,
                reason: String(describing: error)
            )
        }
    }

    private static func buildRepresentativeTextPrompts() -> [(label: String, text: String)] {
        let shortPrompt = """
        User intent (ja-JP): グラフの種類をどこで変える？
        Frontmost app: Numbers (ChartFixture.numbers)
        Choose mode=annotate or mode=act targeting one candidate ID.
        """

        let mediumPrompt = buildSyntheticTurnPrompt(candidateCount: 18, includeHistory: true)
        let ceilingPrompt = buildSyntheticTurnPrompt(candidateCount: 58, includeHistory: true)

        return [
            ("short", shortPrompt),
            ("approx_500_tokens", mediumPrompt),
            ("approx_1400_tokens", ceilingPrompt)
        ]
    }

    private static func buildSyntheticTurnPrompt(candidateCount: Int, includeHistory: Bool) -> String {
        var lines: [String] = [
            "SYSTEM CONTRACT: Select exactly one grounded desktop step (annotate | act | clarify | done).",
            "Never invent coordinates when an AX (#eN) or Vision OCR (#oM) candidate matches.",
            "CUSTOM INSTRUCTIONS (2 active): [Global] Prefer Numbers for chart spreadsheets. [Numbers] Place chart legends on the right unless overridden."
        ]
        if includeHistory {
            lines.append("SLIDING HISTORY: Goal='棒グラフにして凡例を右へ' | Step1: activated Numbers window (#e1, verified) | Step2: selected Chart tab (#e7, verified).")
        }
        lines.append("USER UTTERANCE (final, ja-JP): やっぱり凡例を右側に配置して保存して")
        lines.append("CANDIDATE TABLE (top \(candidateCount) visible elements):")

        let roles = ["AXButton", "AXPopUpButton", "AXMenuItem", "AXRadioButton", "AXTextField", "AXCheckBox"]
        let jaLabels = ["グラフの種類", "棒グラフ", "折れ線", "凡例の配置", "右側", "下側", "保存", "書き出す", "フィルター", "売上データ"]
        let enLabels = ["Chart Type", "Bar Chart", "Line", "Legend Position", "Right", "Bottom", "Save", "Export CSV", "Filter", "Q4 Revenue"]

        for idx in 1...candidateCount {
            let role = roles[(idx - 1) % roles.count]
            let ja = jaLabels[(idx - 1) % jaLabels.count]
            let en = enLabels[(idx - 1) % enLabels.count]
            let x = 40 + ((idx * 37) % 880)
            let y = 60 + ((idx * 29) % 620)
            lines.append("#e\(idx) role=\(role) title=\"\(ja) / \(en) \(idx)\" enabled=true focused=\(idx == 4) rect=(\(x),\(y),132,28)")
        }

        return lines.joined(separator: "\n")
    }

    private static func renderSyntheticROICGImage(dimensionPx: Int) -> CGImage? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: dimensionPx,
            height: dimensionPx,
            bitsPerComponent: 8,
            bytesPerRow: dimensionPx * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let size = CGFloat(dimensionPx)
        ctx.setFillColor(red: 0.08, green: 0.12, blue: 0.16, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))

        let inset = max(4.0, size * 0.08)
        let cardRect = CGRect(x: inset, y: inset, width: size - inset * 2.0, height: size - inset * 2.0)
        ctx.setFillColor(red: 0.14, green: 0.20, blue: 0.28, alpha: 1.0)
        ctx.fill(cardRect)
        ctx.setStrokeColor(red: 0.22, green: 0.85, blue: 0.96, alpha: 1.0)
        ctx.setLineWidth(max(1.0, size * 0.015))
        ctx.stroke(cardRect)

        let fontSize = max(10.0, min(24.0, size * 0.10))
        let font = CTFontCreateUIFontForLanguage(.system, fontSize, "ja" as CFString)
            ?? CTFontCreateWithName("HiraginoSans-W3" as CFString, fontSize, nil)
        if let textColor = CGColor(colorSpace: colorSpace, components: [0.92, 0.97, 1.0, 1.0]) {
            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: textColor
            ]
            if let attrStr = CFAttributedStringCreate(
                kCFAllocatorDefault,
                "棒グラフ Bar" as CFString,
                attrs as CFDictionary
            ) {
                let line = CTLineCreateWithAttributedString(attrStr)
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: inset + 6.0, y: size * 0.48)
                CTLineDraw(line, ctx)
            }
        }

        return ctx.makeImage()
    }
}
