import Foundation

enum MarkdownSummary {
    static func collectSkippedItems(
        fm: FoundationModelsReport,
        speech: SpeechReport,
        vision: VisionReport
    ) -> [SkippedItem] {
        var items: [SkippedItem] = []

        if fm.modelProbe.status != "completed" {
            items.append(
                SkippedItem(
                    section: "foundationModels",
                    item: "modelProbe",
                    status: fm.modelProbe.status,
                    reason: fm.modelProbe.reason ?? fm.availability
                )
            )
        }

        let unmeasuredTextLabels = fm.modelProbe.textTokenCounts
            .filter { $0.status != "measured" }
            .map(\.label)
        if !unmeasuredTextLabels.isEmpty {
            let reason = fm.modelProbe.textTokenCounts.first(where: { $0.status != "measured" })?.reason
                ?? fm.modelProbe.reason
                ?? fm.availability
            items.append(
                SkippedItem(
                    section: "foundationModels",
                    item: "textTokenCounts[\(unmeasuredTextLabels.joined(separator: ", "))]",
                    status: "unmeasured",
                    reason: reason
                )
            )
        }

        let unmeasuredImageDims = fm.modelProbe.imageTokenCounts
            .filter { $0.status != "measured" }
            .map { "\($0.dimensionPx)px" }
        if !unmeasuredImageDims.isEmpty {
            let reason = fm.modelProbe.imageTokenCounts.first(where: { $0.status != "measured" })?.reason
                ?? fm.modelProbe.reason
                ?? fm.availability
            items.append(
                SkippedItem(
                    section: "foundationModels",
                    item: "imageTokenCounts[\(unmeasuredImageDims.joined(separator: ", "))]",
                    status: "unmeasured",
                    reason: reason
                )
            )
        }

        if fm.modelProbe.generation.status != "completed" {
            items.append(
                SkippedItem(
                    section: "foundationModels",
                    item: "LanguageModelSession.generation",
                    status: fm.modelProbe.generation.status,
                    reason: fm.modelProbe.generation.reason ?? fm.modelProbe.reason ?? fm.availability
                )
            )
        }

        if let assetInstall = speech.assetInstall {
            for entry in assetInstall.locales where entry.error != nil || entry.outcome == "unsupported" {
                items.append(
                    SkippedItem(
                        section: "speech",
                        item: "assetInstall[\(entry.locale)]",
                        status: entry.outcome,
                        reason: entry.error ?? "Locale reported unsupported by AssetInventory"
                    )
                )
            }
        }

        if speech.benchmark.status != "completed" {
            items.append(
                SkippedItem(
                    section: "speech",
                    item: "progressiveBenchmark(ja_JP)",
                    status: speech.benchmark.status,
                    reason: speech.benchmark.reason ?? speech.benchmark.error ?? "Unavailable"
                )
            )
        } else if speech.benchmark.firstPartialMs == nil {
            items.append(
                SkippedItem(
                    section: "speech",
                    item: "progressiveBenchmark.firstPartialMs",
                    status: "unmeasured",
                    reason: speech.benchmark.reason ?? "No non-final volatile result observed prior to finalization"
                )
            )
        }

        if vision.ocrPilot.status != "completed" {
            items.append(
                SkippedItem(
                    section: "vision",
                    item: "ocrPilot",
                    status: vision.ocrPilot.status,
                    reason: vision.ocrPilot.reason ?? "Vision OCR pilot did not complete"
                )
            )
        } else {
            for ocrCase in vision.ocrPilot.cases where ocrCase.error != nil {
                items.append(
                    SkippedItem(
                        section: "vision",
                        item: "ocrPilot[\(ocrCase.id)]",
                        status: "failed",
                        reason: ocrCase.error ?? "Unknown OCR error"
                    )
                )
            }
        }

        return items
    }

    static func render(report: ProbeReport, jsonOutputPath: String?) -> String {
        var lines: [String] = []

        lines.append("# SkydiveProbe Milestone 0 Baseline")
        lines.append("")
        lines.append("- **Generated:** `\(report.generatedAt)` (schema `\(report.schemaVersion)`)")
        if let jsonOutputPath {
            lines.append("- **JSON Baseline:** `\(jsonOutputPath)`")
        }

        let memGiB = String(format: "%.1f", Double(report.host.memoryBytes) / 1_073_741_824.0)
        let diskGiB = report.host.freeDiskBytes >= 0
            ? String(format: "%.1f", Double(report.host.freeDiskBytes) / 1_073_741_824.0)
            : "unknown"
        let langs = report.host.preferredLanguages.joined(separator: ", ")
        lines.append(
            "- **Host:** \(report.host.productName) \(report.host.osVersion) (`\(report.host.osBuild)`) | " +
            "`\(report.host.hwModel)` | \(report.host.chip) (`\(report.host.architecture)`, \(report.host.logicalCores) cores) | " +
            "\(memGiB) GiB RAM | \(diskGiB) GiB free disk | locale `\(report.host.currentLocale)` (preferred: `[\(langs)]`)"
        )
        lines.append("")

        // Foundation Models
        lines.append("## Foundation Models (`SystemLanguageModel.default`)")
        let fm = report.foundationModels
        let normCtx = fm.normalizedContextSize.map(String.init) ?? "nil"
        lines.append(
            "- **Availability:** `\(fm.availability)` | **contextSize:** `\(fm.contextSize)` (effective: `\(normCtx)`) | " +
            "**Variant:** `\(fm.variant)`"
        )
        lines.append(
            "- **Locales & Capabilities:** `ja_JP=\(fm.supportsJaJP)`, `en_US=\(fm.supportsEnUS)`, " +
            "`vision=\(fm.capabilities.vision)`, `guidedGeneration=\(fm.capabilities.guidedGeneration)`, " +
            "`toolCalling=\(fm.capabilities.toolCalling)`"
        )
        lines.append("- **`/usr/bin/fm license --status`:** `\(singleLine(fm.fmLicenseStatus))` (exit `\(fm.fmLicenseExitCode)`)")
        lines.append("- **`/usr/bin/fm models`:** `\(singleLine(fm.fmModelsOutput))` (exit `\(fm.fmModelsExitCode)`)")

        if fm.modelProbe.status == "completed" {
            let textSummary = fm.modelProbe.textTokenCounts.map { entry in
                if let tok = entry.tokenCount {
                    return "\(entry.label)=\(tok) tok"
                }
                return "\(entry.label)=unmeasured"
            }.joined(separator: ", ")
            lines.append("- **Text Token Counts:** \(textSummary)")

            let imageSummary = fm.modelProbe.imageTokenCounts.map { entry in
                if let delta = entry.imageTokenDelta {
                    return "\(entry.dimensionPx)px=+\(delta) tok"
                }
                return "\(entry.dimensionPx)px=unmeasured"
            }.joined(separator: ", ")
            lines.append("- **Image Attachment Token Deltas:** \(imageSummary)")

            if fm.modelProbe.generation.status == "completed" {
                let ttft = fm.modelProbe.generation.ttftMs.map { String(format: "%.1f ms", $0) } ?? "n/a"
                let wall = fm.modelProbe.generation.wallTimeMs.map { String(format: "%.1f ms", $0) } ?? "n/a"
                let out = singleLine(fm.modelProbe.generation.outputText ?? "")
                lines.append("- **Generation Probe:** TTFT `\(ttft)`, wall `\(wall)`, output: `\(out)`")
            } else {
                lines.append("- **Generation Probe:** `\(fm.modelProbe.generation.status)` — \(fm.modelProbe.generation.reason ?? "n/a")")
            }
        } else {
            lines.append("- **Model Probe:** `\(fm.modelProbe.status)` — `\(fm.modelProbe.reason ?? fm.availability)`")
        }
        lines.append("")

        // Speech
        lines.append("## Speech (`SpeechTranscriber` / `SpeechAnalyzer`)")
        let sp = report.speech
        let installedList = sp.installedLocales.isEmpty ? "none" : sp.installedLocales.joined(separator: ", ")
        lines.append(
            "- **Availability:** `isAvailable=\(sp.isAvailable)` | `ja_JP=\(sp.jaJPStatus)` | `en_US=\(sp.enUSStatus)` | " +
            "supported `\(sp.supportedLocales.count)` locales | installed `[\(installedList)]`"
        )
        if let install = sp.assetInstall {
            let installSummary = install.locales.map { entry in
                let errSuffix = entry.error.map { " (error: \(singleLine($0)))" } ?? ""
                return "\(entry.locale): \(entry.statusBefore)->\(entry.statusAfter) [\(entry.outcome), \(String(format: "%.1f", entry.durationMs)) ms]\(errSuffix)"
            }.joined(separator: "; ")
            lines.append("- **Asset Installation (`--install-speech-assets`):** `\(install.status)` — \(installSummary)")
        }
        if sp.benchmark.status == "completed" {
            let firstPartial = sp.benchmark.firstPartialMs.map { String(format: "%.1f ms", $0) } ?? "unmeasured"
            let finalMs = sp.benchmark.finalMs.map { String(format: "%.1f ms", $0) } ?? "n/a"
            let postFeed = sp.benchmark.postAudioEndFinalMs.map { String(format: "%.1f ms", $0) } ?? "n/a"
            let voice = sp.benchmark.voiceUsed ?? "unknown"
            let transcript = singleLine(sp.benchmark.transcript ?? "")
            lines.append(
                "- **Progressive Benchmark (`ja_JP`):** `completed` (voice `\(voice)`) | " +
                "first volatile `\(firstPartial)` | final `\(finalMs)` (post-audio flush `\(postFeed)`) | " +
                "transcript: `\(transcript)`"
            )
        } else {
            let reason = sp.benchmark.reason ?? sp.benchmark.error ?? "unknown"
            lines.append("- **Progressive Benchmark (`ja_JP`):** `\(sp.benchmark.status)` — \(singleLine(reason))")
        }
        lines.append("")

        // Vision OCR
        lines.append("## Vision OCR Pilot (`VNRecognizeTextRequest`, `.accurate`, `ja-JP` + `en-US`)")
        let ocr = report.vision.ocrPilot
        if ocr.status == "completed", !ocr.cases.isEmpty {
            lines.append("| Case | Size | Scale | Background | Image (px) | Normalized Recall | Latency (ms) | Status |")
            lines.append("|---|---:|---:|---|---|---:|---:|---|")
            for c in ocr.cases {
                let recallPct = String(format: "%.1f%%", c.normalizedRecall * 100.0)
                let latStr = String(format: "%.1f", c.latencyMs)
                let statusStr = c.error == nil ? "ok" : "error"
                lines.append(
                    "| `\(c.id)` | \(c.fontSizePt) pt | \(c.scale)x | \(c.background) | " +
                    "\(c.imageWidthPx)x\(c.imageHeightPx) | \(recallPct) | \(latStr) | \(statusStr) |"
                )
            }
            if let s = ocr.summary {
                lines.append("")
                let meanPct = String(format: "%.1f%%", s.meanRecall * 100.0)
                let minPct = String(format: "%.1f%%", s.minRecall * 100.0)
                let r12_1x = String(format: "%.1f%%", s.meanRecall1x12pt * 100.0)
                let r16_1x = String(format: "%.1f%%", s.meanRecall1x16pt * 100.0)
                let r2x = String(format: "%.1f%%", s.meanRecall2x * 100.0)
                let warmup = s.warmupLatencyMs.map { String(format: "%.1f ms", $0) } ?? "n/a"
                lines.append(
                    "- **Summary:** mean recall `\(meanPct)` (min `\(minPct)`, `12pt@1x=\(r12_1x)`, `16pt@1x=\(r16_1x)`, `2x=\(r2x)`) | " +
                    "latency p50 `\(String(format: "%.1f", s.p50LatencyMs)) ms`, p95 `\(String(format: "%.1f", s.p95LatencyMs)) ms` (cold warmup `\(warmup)`) | " +
                    "`M8b>=95% all cases`: `\(s.passesM8bRecallGateAllCases)` | `T7 12pt@1x fallback recommended`: `\(s.t7FallbackRecommended)`"
                )
            }
        } else {
            lines.append("- **Status:** `\(ocr.status)` — \(ocr.reason ?? "n/a")")
        }
        lines.append("")

        // Skipped / Unmeasured
        lines.append("## Skipped / Unmeasured Items")
        if report.skippedItems.isEmpty {
            lines.append("- None (all probe measurements completed).")
        } else {
            for item in report.skippedItems {
                lines.append("- **`\(item.section).\(item.item)`** (`\(item.status)`): \(singleLine(item.reason))")
            }
        }

        return lines.joined(separator: "\n")
    }

    private static func singleLine(_ text: String) -> String {
        let collapsed = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        return collapsed.isEmpty ? "(empty)" : collapsed
    }
}
