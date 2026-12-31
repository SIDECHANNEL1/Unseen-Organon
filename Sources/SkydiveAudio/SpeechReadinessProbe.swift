import AVFAudio
import Foundation
import SkydiveCore
import Speech

public enum SpeechAssetInstallError: Error, Sendable, Equatable, LocalizedError {
    case installerUnavailableInM1(localeIdentifier: String)

    public var errorDescription: String? {
        switch self {
        case .installerUnavailableInM1(let localeIdentifier):
            return "On-device speech pack installer for \(localeIdentifier) is not active in Milestone 1."
        }
    }
}

/// Milestone 1 seam for local microphone capture and spoken feedback lifecycle.
/// Milestone 3 replaces `NoOpAudioSessionController` with live `SpeechInputService` and `SpeechOutputService`.
public protocol AudioSessionControlling: Sendable {
    func startListening(localeIdentifier: String) async
    func stopListening() async
    func setMicrophoneMuted(_ isMuted: Bool) async
    func stopSpeakingImmediately() async
}

public struct NoOpAudioSessionController: AudioSessionControlling, Sendable {
    public init() {}

    public func startListening(localeIdentifier: String) async {}

    public func stopListening() async {}

    public func setMicrophoneMuted(_ isMuted: Bool) async {}

    public func stopSpeakingImmediately() async {}
}

public struct SpeechReadinessProbe: SpeechAssetManaging, Sendable {
    private let supportedLocalesReader: @Sendable () async -> Set<String>
    private let installedLocalesReader: @Sendable () async -> Set<String>

    public init() {
        self.supportedLocalesReader = {
            let locales = await SpeechTranscriber.supportedLocales
            return Set(locales.map { Self.canonicalLocaleIdentifier($0.identifier) })
        }
        self.installedLocalesReader = {
            let locales = await SpeechTranscriber.installedLocales
            return Set(locales.map { Self.canonicalLocaleIdentifier($0.identifier) })
        }
    }

    public init(
        supportedLocalesReader: @escaping @Sendable () async -> Set<String>,
        installedLocalesReader: @escaping @Sendable () async -> Set<String>
    ) {
        self.supportedLocalesReader = supportedLocalesReader
        self.installedLocalesReader = installedLocalesReader
    }

    public func supportedLocales() async -> Set<String> {
        await supportedLocalesReader()
    }

    public func installedLocales() async -> Set<String> {
        await installedLocalesReader()
    }

    /// Honest Milestone 1 fail-closed asset installation stub.
    /// Live `AssetInventory` downloading is deferred to Milestone 3.
    public func requestInstall(locale: String) async throws {
        let trimmed = locale.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? locale : trimmed
        throw SpeechAssetInstallError.installerUnavailableInM1(localeIdentifier: resolved)
    }

    public static func canonicalLocaleIdentifier(_ identifier: String) -> String {
        identifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "_")
    }

    public static func containsLocale(_ requested: String, in locales: Set<String>) -> Bool {
        if locales.contains(requested) {
            return true
        }
        let target = canonicalLocaleIdentifier(requested).lowercased()
        guard !target.isEmpty else {
            return false
        }
        return locales.contains { candidate in
            canonicalLocaleIdentifier(candidate).lowercased() == target
        }
    }
}
