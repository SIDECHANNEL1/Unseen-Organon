import Foundation
import SkydiveCore
import Speech
import os

// MARK: - On-Device Speech Asset Inventory Driver Seam

public protocol SpeechAssetInventoryDriving: Sendable {
    func isTranscriberAvailable() -> Bool
    func supportedLocales() async -> [Locale]
    func installedLocales() async -> [Locale]
    func resolveSupportedLocale(equivalentTo locale: Locale) async -> Locale?
    func assetStatus(for locale: Locale) async -> String // "installed" | "supported" | "downloading" | "unsupported"
    func downloadAndInstall(
        locale: Locale,
        canonicalIdentifier: String,
        onProgress: @escaping @Sendable (SpeechLocaleInstallProgress) -> Void
    ) async throws
}

// MARK: - Production macOS 27 AssetInventory Driver

public struct SystemSpeechAssetInventoryDriver: SpeechAssetInventoryDriving, Sendable {
    public init() {}

    public func isTranscriberAvailable() -> Bool { SpeechTranscriber.isAvailable }
    public func supportedLocales() async -> [Locale] { await SpeechTranscriber.supportedLocales }
    public func installedLocales() async -> [Locale] { await SpeechTranscriber.installedLocales }

    public func resolveSupportedLocale(equivalentTo locale: Locale) async -> Locale? {
        await SpeechTranscriber.supportedLocale(equivalentTo: locale)
    }

    public func assetStatus(for locale: Locale) async -> String {
        let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        return Self.describeStatus(await AssetInventory.status(forModules: [module]))
    }

    public func downloadAndInstall(
        locale: Locale,
        canonicalIdentifier: String,
        onProgress: @escaping @Sendable (SpeechLocaleInstallProgress) -> Void
    ) async throws {
        let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        await Self.reserveLocaleWithCapacityManagement(locale)

        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else {
            let postStatus = await AssetInventory.status(forModules: [module])
            guard postStatus == .installed else {
                throw SpeechInputFailure.speechPackMissing(localeIdentifier: canonicalIdentifier)
            }
            onProgress(SpeechLocaleInstallProgress(localeIdentifier: canonicalIdentifier, phase: .installed, fractionCompleted: 1.0))
            return
        }

        onProgress(Self.snapshotProgress(from: request.progress, localeIdentifier: canonicalIdentifier, phase: .downloading))

        let monitorTask = Task { [request] in
            while !Task.isCancelled {
                onProgress(Self.snapshotProgress(from: request.progress, localeIdentifier: canonicalIdentifier, phase: .downloading))
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
        }
        defer { monitorTask.cancel() }

        try await request.downloadAndInstall()
        monitorTask.cancel()

        let afterStatus = await AssetInventory.status(forModules: [module])
        guard afterStatus == .installed else {
            throw SpeechInputFailure.speechPackMissing(localeIdentifier: canonicalIdentifier)
        }

        let finalTotalBytes = Self.extractBytePair(from: request.progress).totalBytes
        onProgress(
            SpeechLocaleInstallProgress(
                localeIdentifier: canonicalIdentifier,
                phase: .installed,
                completedBytes: finalTotalBytes,
                totalBytes: finalTotalBytes,
                fractionCompleted: 1.0
            )
        )
    }

    private static func reserveLocaleWithCapacityManagement(_ locale: Locale) async {
        if (try? await AssetInventory.reserve(locale: locale)) != nil {
            return
        }
        let targetCanonical = LiveSpeechAssetManager.canonicalLocaleIdentifier(locale.identifier).lowercased()
        let reserved = await AssetInventory.reservedLocales
        if reserved.count >= max(1, AssetInventory.maximumReservedLocales),
           let candidateToRelease = reserved.first(where: {
               LiveSpeechAssetManager.canonicalLocaleIdentifier($0.identifier).lowercased() != targetCanonical
           }) {
            _ = await AssetInventory.release(reservedLocale: candidateToRelease)
        }
        _ = try? await AssetInventory.reserve(locale: locale)
    }

    private static func describeStatus(_ status: AssetInventory.Status) -> String {
        switch status {
        case .installed: return "installed"
        case .supported: return "supported"
        case .downloading: return "downloading"
        case .unsupported: return "unsupported"
        @unknown default: return "unsupported"
        }
    }

    private static func snapshotProgress(
        from progress: Progress,
        localeIdentifier: String,
        phase: SpeechInstallPhase
    ) -> SpeechLocaleInstallProgress {
        let bytes = extractBytePair(from: progress)
        let rawFraction = progress.fractionCompleted.isFinite ? progress.fractionCompleted : 0.0
        return SpeechLocaleInstallProgress(
            localeIdentifier: localeIdentifier,
            phase: phase,
            completedBytes: bytes.completedBytes,
            totalBytes: bytes.totalBytes,
            fractionCompleted: rawFraction
        )
    }

    private static func extractBytePair(from progress: Progress) -> (completedBytes: Int64?, totalBytes: Int64?) {
        let byteTotalKey = ProgressUserInfoKey("NSProgressByteTotalCountKey")
        let byteCompletedKey = ProgressUserInfoKey("NSProgressByteCompletedCountKey")
        if let userTotal = (progress.userInfo[byteTotalKey] as? NSNumber)?.int64Value, userTotal > 0 {
            let userCompleted = (progress.userInfo[byteCompletedKey] as? NSNumber)?.int64Value ?? 0
            return (max(0, min(userCompleted, userTotal)), userTotal)
        }
        let total = progress.totalUnitCount
        if progress.kind == .file || total > 1_000 {
            return (max(0, min(progress.completedUnitCount, total)), total)
        }
        return (nil, nil)
    }
}

// MARK: - LiveSpeechAssetManager

private struct MonotonicInstallProgressTracker: Sendable {
    var highestCompletedBytes: Int64?
    var knownTotalBytes: Int64?
    var highestFractionCompleted: Double = 0.0
    var didEmitTerminalInstalled: Bool = false
    var didEmitTerminalFailed: Bool = false
}

public struct LiveSpeechAssetManager: SpeechAssetManaging, Sendable {
    private let driver: any SpeechAssetInventoryDriving

    public init(driver: (any SpeechAssetInventoryDriving)? = nil) {
        self.driver = driver ?? SystemSpeechAssetInventoryDriver()
    }

    public func supportedLocales() async -> Set<String> {
        guard driver.isTranscriberAvailable() else { return [] }
        let rawLocales = await driver.supportedLocales()
        return Set(rawLocales.map { Self.canonicalLocaleIdentifier($0.identifier) }.filter { !$0.isEmpty })
    }

    public func installedLocales() async -> Set<String> {
        guard driver.isTranscriberAvailable() else { return [] }
        let rawLocales = await driver.installedLocales()
        return Set(rawLocales.map { Self.canonicalLocaleIdentifier($0.identifier) }.filter { !$0.isEmpty })
    }

    public func requestInstall(locale: String) async throws {
        try await requestInstallWithProgress(locale: locale) { _ in }
    }

    public func requestInstallWithProgress(
        locale: String,
        onProgress: @escaping @Sendable (SpeechLocaleInstallProgress) -> Void
    ) async throws {
        let canonical = Self.canonicalLocaleIdentifier(locale)
        guard !canonical.isEmpty else {
            let failure = SpeechInputFailure.speechPackMissing(localeIdentifier: locale)
            onProgress(SpeechLocaleInstallProgress(localeIdentifier: locale, phase: .failed, errorDescription: failure.localizedDescription))
            throw failure
        }

        guard driver.isTranscriberAvailable() else {
            let failure = SpeechInputFailure.transcriberUnavailable("On-device SpeechTranscriber is unavailable on this Mac.")
            onProgress(SpeechLocaleInstallProgress(localeIdentifier: canonical, phase: .failed, errorDescription: failure.localizedDescription))
            throw failure
        }

        let requestedLocale = Locale(identifier: canonical)
        guard let resolvedLocale = await driver.resolveSupportedLocale(equivalentTo: requestedLocale) else {
            let failure = SpeechInputFailure.speechPackMissing(localeIdentifier: canonical)
            onProgress(SpeechLocaleInstallProgress(localeIdentifier: canonical, phase: .failed, errorDescription: "Speech locale \(canonical) is not supported."))
            throw failure
        }

        let initialStatus = await driver.assetStatus(for: resolvedLocale)
        if initialStatus == "unsupported" {
            let failure = SpeechInputFailure.speechPackMissing(localeIdentifier: canonical)
            onProgress(SpeechLocaleInstallProgress(localeIdentifier: canonical, phase: .failed, errorDescription: "Speech locale \(canonical) is unsupported."))
            throw failure
        }

        if initialStatus == "installed" {
            let currentlyInstalled = await installedLocales()
            if Self.containsLocale(canonical, in: currentlyInstalled) {
                onProgress(SpeechLocaleInstallProgress(localeIdentifier: canonical, phase: .installed, fractionCompleted: 1.0))
                return
            }
        }

        let trackerLock = OSAllocatedUnfairLock(initialState: MonotonicInstallProgressTracker())
        let forwardMonotonicProgress: @Sendable (SpeechLocaleInstallProgress) -> Void = { update in
            let normalizedToEmit: SpeechLocaleInstallProgress? = trackerLock.withLock { state in
                switch update.phase {
                case .idle:
                    return SpeechLocaleInstallProgress(localeIdentifier: canonical, phase: .idle, fractionCompleted: 0.0)
                case .downloading:
                    guard !state.didEmitTerminalInstalled, !state.didEmitTerminalFailed else { return nil }
                    if let total = update.totalBytes, total > 0 {
                        state.knownTotalBytes = max(state.knownTotalBytes ?? 0, total)
                    }
                    if let completed = update.completedBytes {
                        let clampedCompleted = max(Int64(0), completed)
                        let bounded = state.knownTotalBytes.map { min(clampedCompleted, $0) } ?? clampedCompleted
                        state.highestCompletedBytes = max(state.highestCompletedBytes ?? 0, bounded)
                    }
                    let derivedFraction: Double
                    if update.fractionCompleted > 0.0 {
                        derivedFraction = update.fractionCompleted
                    } else if let completed = state.highestCompletedBytes, let total = state.knownTotalBytes, total > 0 {
                        derivedFraction = min(1.0, max(0.0, Double(completed) / Double(total)))
                    } else {
                        derivedFraction = 0.0
                    }
                    state.highestFractionCompleted = max(state.highestFractionCompleted, derivedFraction)
                    return SpeechLocaleInstallProgress(
                        localeIdentifier: canonical,
                        phase: .downloading,
                        completedBytes: state.highestCompletedBytes,
                        totalBytes: state.knownTotalBytes,
                        fractionCompleted: state.highestFractionCompleted
                    )
                case .installed:
                    guard !state.didEmitTerminalInstalled else { return nil }
                    state.didEmitTerminalInstalled = true
                    if let total = update.totalBytes, total > 0 {
                        state.knownTotalBytes = max(state.knownTotalBytes ?? 0, total)
                    }
                    let completed = state.knownTotalBytes ?? update.completedBytes ?? state.highestCompletedBytes
                    state.highestCompletedBytes = completed
                    state.highestFractionCompleted = 1.0
                    return SpeechLocaleInstallProgress(
                        localeIdentifier: canonical,
                        phase: .installed,
                        completedBytes: completed,
                        totalBytes: state.knownTotalBytes,
                        fractionCompleted: 1.0
                    )
                case .failed:
                    guard !state.didEmitTerminalFailed else { return nil }
                    state.didEmitTerminalFailed = true
                    return SpeechLocaleInstallProgress(
                        localeIdentifier: canonical,
                        phase: .failed,
                        completedBytes: update.completedBytes ?? state.highestCompletedBytes,
                        totalBytes: update.totalBytes ?? state.knownTotalBytes,
                        fractionCompleted: max(state.highestFractionCompleted, update.fractionCompleted),
                        errorDescription: update.errorDescription
                    )
                }
            }
            if let normalizedToEmit {
                onProgress(normalizedToEmit)
            }
        }

        do {
            try await driver.downloadAndInstall(
                locale: resolvedLocale,
                canonicalIdentifier: canonical,
                onProgress: forwardMonotonicProgress
            )
        } catch {
            let failureDetail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            let failedSnapshot: SpeechLocaleInstallProgress? = trackerLock.withLock { state in
                guard !state.didEmitTerminalFailed else { return nil }
                state.didEmitTerminalFailed = true
                return SpeechLocaleInstallProgress(
                    localeIdentifier: canonical,
                    phase: .failed,
                    completedBytes: state.highestCompletedBytes,
                    totalBytes: state.knownTotalBytes,
                    fractionCompleted: state.highestFractionCompleted,
                    errorDescription: failureDetail.isEmpty ? "Asset download failed." : failureDetail
                )
            }
            if let failedSnapshot { onProgress(failedSnapshot) }
            if let typed = error as? SpeechInputFailure { throw typed }
            throw SpeechInputFailure.speechPackMissing(localeIdentifier: canonical)
        }

        let postStatus = await driver.assetStatus(for: resolvedLocale)
        let refreshedInstalled = await installedLocales()
        guard (postStatus == "installed") || Self.containsLocale(canonical, in: refreshedInstalled) else {
            let failedSnapshot: SpeechLocaleInstallProgress = trackerLock.withLock { state in
                state.didEmitTerminalFailed = true
                return SpeechLocaleInstallProgress(
                    localeIdentifier: canonical,
                    phase: .failed,
                    completedBytes: state.highestCompletedBytes,
                    totalBytes: state.knownTotalBytes,
                    fractionCompleted: state.highestFractionCompleted,
                    errorDescription: "Speech pack '\(canonical)' remained uninstalled after download."
                )
            }
            onProgress(failedSnapshot)
            throw SpeechInputFailure.speechPackMissing(localeIdentifier: canonical)
        }

        let finalInstalledSnapshot: SpeechLocaleInstallProgress? = trackerLock.withLock { state in
            guard !state.didEmitTerminalInstalled else { return nil }
            state.didEmitTerminalInstalled = true
            state.highestFractionCompleted = 1.0
            let finalBytes = state.knownTotalBytes ?? state.highestCompletedBytes
            return SpeechLocaleInstallProgress(
                localeIdentifier: canonical,
                phase: .installed,
                completedBytes: finalBytes,
                totalBytes: state.knownTotalBytes,
                fractionCompleted: 1.0
            )
        }
        if let finalInstalledSnapshot { onProgress(finalInstalledSnapshot) }
    }

    // MARK: - Locale Canonicalization Helpers ("ja-JP" <-> "ja_JP", "en-US" <-> "en_US")

    public static func canonicalLocaleIdentifier(_ identifier: String) -> String {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let withoutModifiers = trimmed.split(separator: "@", maxSplits: 1).first.map(String.init) ?? trimmed
        let underscored = withoutModifiers.replacingOccurrences(of: "-", with: "_")
        let parts = underscored.split(separator: "_", omittingEmptySubsequences: true).map(String.init)
        if parts.count == 2,
           (2...3).contains(parts[0].count), parts[0].allSatisfy(\.isASCII),
           parts[1].count == 2, parts[1].allSatisfy(\.isASCII) {
            return "\(parts[0].lowercased())_\(parts[1].uppercased())"
        }
        return underscored
    }

    public static func bcp47LocaleIdentifier(_ identifier: String) -> String {
        canonicalLocaleIdentifier(identifier).replacingOccurrences(of: "_", with: "-")
    }

    public static func containsLocale(_ requested: String, in locales: Set<String>) -> Bool {
        let targetCanonical = canonicalLocaleIdentifier(requested)
        guard !targetCanonical.isEmpty else { return false }
        if locales.contains(targetCanonical) || locales.contains(requested) { return true }
        let targetLower = targetCanonical.lowercased()
        let targetPrimaryLanguage = targetLower.split(separator: "_").first.map(String.init) ?? targetLower
        return locales.contains { candidate in
            let candidateLower = canonicalLocaleIdentifier(candidate).lowercased()
            if candidateLower == targetLower { return true }
            return !candidateLower.contains("_") && candidateLower == targetPrimaryLanguage
        }
    }
}
