import Foundation
import SkydiveAudio
import SkydiveCore
import XCTest
import os

// MARK: - Deterministic Offline SpeechAssetInventoryDriving Test Double

private struct MockAssetInventoryState: Sendable {
    var available: Bool
    var supported: [Locale]
    var installed: [Locale]
    var statusByCanonicalLocale: [String: String]
    var downloadSteps: [SpeechLocaleInstallProgress]
    var downloadErrorDescription: String?
    var transitionToInstalledAfterDownload: Bool
    var downloadCallCount: Int = 0
}

private struct SimulatedOfflineDownloadError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

private final class MockSpeechAssetInventoryDriver: SpeechAssetInventoryDriving, Sendable {
    private let lock: OSAllocatedUnfairLock<MockAssetInventoryState>

    init(
        available: Bool = true,
        supported: [Locale] = [Locale(identifier: "ja-JP"), Locale(identifier: "en_US")],
        installed: [Locale] = [Locale(identifier: "en-US")],
        statusByCanonicalLocale: [String: String] = [
            "ja_JP": "supported",
            "en_US": "installed"
        ],
        downloadSteps: [SpeechLocaleInstallProgress] = [],
        downloadErrorDescription: String? = nil,
        transitionToInstalledAfterDownload: Bool = true
    ) {
        self.lock = OSAllocatedUnfairLock(
            initialState: MockAssetInventoryState(
                available: available,
                supported: supported,
                installed: installed,
                statusByCanonicalLocale: statusByCanonicalLocale,
                downloadSteps: downloadSteps,
                downloadErrorDescription: downloadErrorDescription,
                transitionToInstalledAfterDownload: transitionToInstalledAfterDownload
            )
        )
    }

    func downloadCallCount() -> Int {
        lock.withLock { $0.downloadCallCount }
    }

    func isTranscriberAvailable() -> Bool {
        lock.withLock { $0.available }
    }

    func supportedLocales() async -> [Locale] {
        lock.withLock { $0.supported }
    }

    func installedLocales() async -> [Locale] {
        lock.withLock { $0.installed }
    }

    func resolveSupportedLocale(equivalentTo locale: Locale) async -> Locale? {
        let requestedCanonical = LiveSpeechAssetManager.canonicalLocaleIdentifier(locale.identifier)
        return lock.withLock { state in
            state.supported.first { candidate in
                LiveSpeechAssetManager.canonicalLocaleIdentifier(candidate.identifier)
                    .caseInsensitiveCompare(requestedCanonical) == .orderedSame
            }
        }
    }

    func assetStatus(for locale: Locale) async -> String {
        let canonical = LiveSpeechAssetManager.canonicalLocaleIdentifier(locale.identifier)
        return lock.withLock { state in
            state.statusByCanonicalLocale[canonical] ?? "unsupported"
        }
    }

    func downloadAndInstall(
        locale: Locale,
        canonicalIdentifier: String,
        onProgress: @escaping @Sendable (SpeechLocaleInstallProgress) -> Void
    ) async throws {
        let (steps, errorMessage, shouldInstall): (
            [SpeechLocaleInstallProgress],
            String?,
            Bool
        ) = lock.withLock { state in
            state.downloadCallCount += 1
            return (
                state.downloadSteps,
                state.downloadErrorDescription,
                state.transitionToInstalledAfterDownload
            )
        }

        for step in steps {
            onProgress(step)
        }

        if let errorMessage {
            throw SimulatedOfflineDownloadError(message: errorMessage)
        }

        if shouldInstall {
            let resolvedCanonical = LiveSpeechAssetManager.canonicalLocaleIdentifier(canonicalIdentifier)
            lock.withLock { state in
                state.statusByCanonicalLocale[resolvedCanonical] = "installed"
                let alreadyPresent = state.installed.contains {
                    LiveSpeechAssetManager.canonicalLocaleIdentifier($0.identifier) == resolvedCanonical
                }
                if !alreadyPresent {
                    state.installed.append(Locale(identifier: resolvedCanonical))
                }
            }
        }
    }
}

private final class LockedProgressRecorder: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [SpeechLocaleInstallProgress]())

    func record(_ item: SpeechLocaleInstallProgress) {
        lock.withLock { $0.append(item) }
    }

    func snapshots() -> [SpeechLocaleInstallProgress] {
        lock.withLock { $0 }
    }
}

// MARK: - SpeechAssetManagerTests

final class SpeechAssetManagerTests: XCTestCase {
    func testLocaleNormalizationHandlesHyphenAndUnderscoreJaJPAndEnUS() async {
        XCTAssertEqual(LiveSpeechAssetManager.canonicalLocaleIdentifier("ja-JP"), "ja_JP")
        XCTAssertEqual(LiveSpeechAssetManager.canonicalLocaleIdentifier("ja_JP"), "ja_JP")
        XCTAssertEqual(LiveSpeechAssetManager.canonicalLocaleIdentifier("ja-jp"), "ja_JP")
        XCTAssertEqual(LiveSpeechAssetManager.canonicalLocaleIdentifier("  JA_jp@calendar=japanese "), "ja_JP")

        XCTAssertEqual(LiveSpeechAssetManager.canonicalLocaleIdentifier("en-US"), "en_US")
        XCTAssertEqual(LiveSpeechAssetManager.canonicalLocaleIdentifier("en_US"), "en_US")
        XCTAssertEqual(LiveSpeechAssetManager.canonicalLocaleIdentifier("en-us"), "en_US")
        XCTAssertEqual(LiveSpeechAssetManager.canonicalLocaleIdentifier("  EN_us "), "en_US")
        XCTAssertEqual(LiveSpeechAssetManager.canonicalLocaleIdentifier("   "), "")

        XCTAssertEqual(LiveSpeechAssetManager.bcp47LocaleIdentifier("ja_JP"), "ja-JP")
        XCTAssertEqual(LiveSpeechAssetManager.bcp47LocaleIdentifier("ja-JP"), "ja-JP")
        XCTAssertEqual(LiveSpeechAssetManager.bcp47LocaleIdentifier("en_US"), "en-US")
        XCTAssertEqual(LiveSpeechAssetManager.bcp47LocaleIdentifier("en-US"), "en-US")

        let canonicalSet: Set<String> = ["ja_JP", "en_US"]
        XCTAssertTrue(LiveSpeechAssetManager.containsLocale("ja-JP", in: canonicalSet))
        XCTAssertTrue(LiveSpeechAssetManager.containsLocale("ja_JP", in: canonicalSet))
        XCTAssertTrue(LiveSpeechAssetManager.containsLocale("en-US", in: canonicalSet))
        XCTAssertTrue(LiveSpeechAssetManager.containsLocale("en_US", in: canonicalSet))
        XCTAssertTrue(LiveSpeechAssetManager.containsLocale("ja_JP", in: ["ja"]))
        XCTAssertFalse(LiveSpeechAssetManager.containsLocale("fr_FR", in: canonicalSet))
        XCTAssertFalse(LiveSpeechAssetManager.containsLocale("", in: canonicalSet))

        let driver = MockSpeechAssetInventoryDriver(
            supported: [Locale(identifier: "ja-JP"), Locale(identifier: "en-US")],
            installed: [Locale(identifier: "ja-JP")]
        )
        let manager = LiveSpeechAssetManager(driver: driver)
        let supported = await manager.supportedLocales()
        let installed = await manager.installedLocales()
        XCTAssertEqual(supported, ["ja_JP", "en_US"])
        XCTAssertEqual(installed, ["ja_JP"])
    }

    func testAssetDownloadEmitsMonotonicByteProgressAndRefreshesInstalledSet() async throws {
        // Include an out-of-order byte regression step to verify LiveSpeechAssetManager enforces monotonic progress.
        let totalBytes: Int64 = 48_000_000
        let rawDriverSteps: [SpeechLocaleInstallProgress] = [
            SpeechLocaleInstallProgress(
                localeIdentifier: "ja-JP",
                phase: .downloading,
                completedBytes: 0,
                totalBytes: totalBytes,
                fractionCompleted: 0.0
            ),
            SpeechLocaleInstallProgress(
                localeIdentifier: "ja-JP",
                phase: .downloading,
                completedBytes: 14_200_000,
                totalBytes: totalBytes,
                fractionCompleted: 0.30
            ),
            SpeechLocaleInstallProgress(
                localeIdentifier: "ja-JP",
                phase: .downloading,
                completedBytes: 12_000_000,
                totalBytes: totalBytes,
                fractionCompleted: 0.25
            ),
            SpeechLocaleInstallProgress(
                localeIdentifier: "ja-JP",
                phase: .downloading,
                completedBytes: 33_600_000,
                totalBytes: totalBytes,
                fractionCompleted: 0.70
            ),
            SpeechLocaleInstallProgress(
                localeIdentifier: "ja-JP",
                phase: .installed,
                completedBytes: totalBytes,
                totalBytes: totalBytes,
                fractionCompleted: 1.0
            )
        ]

        let driver = MockSpeechAssetInventoryDriver(
            supported: [Locale(identifier: "ja-JP"), Locale(identifier: "en-US")],
            installed: [Locale(identifier: "en-US")],
            statusByCanonicalLocale: [
                "ja_JP": "supported",
                "en_US": "installed"
            ],
            downloadSteps: rawDriverSteps,
            transitionToInstalledAfterDownload: true
        )
        let manager = LiveSpeechAssetManager(driver: driver)

        let beforeInstalled = await manager.installedLocales()
        XCTAssertEqual(beforeInstalled, ["en_US"])

        let recorder = LockedProgressRecorder()
        try await manager.requestInstallWithProgress(locale: "ja-JP") { progress in
            recorder.record(progress)
        }

        let snapshots = recorder.snapshots()
        XCTAssertEqual(snapshots.count, 5)
        XCTAssertTrue(snapshots.allSatisfy { $0.localeIdentifier == "ja_JP" })

        var previousBytes: Int64 = 0
        var previousFraction: Double = 0.0
        for item in snapshots {
            if let bytes = item.completedBytes {
                XCTAssertGreaterThanOrEqual(bytes, previousBytes)
                previousBytes = bytes
            }
            XCTAssertGreaterThanOrEqual(item.fractionCompleted, previousFraction)
            previousFraction = item.fractionCompleted
        }

        XCTAssertEqual(snapshots[1].formattedStatusLabel, "Downloading (14.2 MB / 48.0 MB — 30%)")
        XCTAssertEqual(snapshots[2].completedBytes, 14_200_000)
        XCTAssertEqual(snapshots[2].fractionCompleted, 0.30, accuracy: 0.0001)
        XCTAssertEqual(snapshots.last?.phase, .installed)
        XCTAssertEqual(snapshots.last?.completedBytes, totalBytes)
        XCTAssertEqual(snapshots.last?.fractionCompleted, 1.0)
        XCTAssertEqual(snapshots.last?.formattedStatusLabel, "Installed (On-Device)")

        let afterInstalled = await manager.installedLocales()
        XCTAssertEqual(afterInstalled, ["ja_JP", "en_US"])
        XCTAssertEqual(driver.downloadCallCount(), 1)

        // Calling install again once already installed short-circuits with `.installed` and 0 extra downloads.
        let secondRecorder = LockedProgressRecorder()
        try await manager.requestInstallWithProgress(locale: "ja_JP") { progress in
            secondRecorder.record(progress)
        }
        XCTAssertEqual(driver.downloadCallCount(), 1)
        XCTAssertEqual(secondRecorder.snapshots().map(\.phase), [.installed])
    }

    func testFailedOrOfflineDownloadFailsClosedWithoutSilentCloudFallback() async {
        // 1. Offline / network error during download -> emits `.failed`, throws `.speechPackMissing("ja_JP")`, leaves installed set untouched.
        let offlineDriver = MockSpeechAssetInventoryDriver(
            installed: [Locale(identifier: "en_US")],
            statusByCanonicalLocale: ["ja_JP": "supported", "en_US": "installed"],
            downloadSteps: [
                SpeechLocaleInstallProgress(
                    localeIdentifier: "ja_JP",
                    phase: .downloading,
                    completedBytes: 4_000_000,
                    totalBytes: 48_000_000,
                    fractionCompleted: 0.08
                )
            ],
            downloadErrorDescription: "Network connection offline",
            transitionToInstalledAfterDownload: false
        )
        let offlineManager = LiveSpeechAssetManager(driver: offlineDriver)
        let offlineRecorder = LockedProgressRecorder()

        do {
            try await offlineManager.requestInstallWithProgress(locale: "ja-JP") { progress in
                offlineRecorder.record(progress)
            }
            XCTFail("Expected offline download failure to throw fail-closed")
        } catch let error as SpeechInputFailure {
            XCTAssertEqual(error, .speechPackMissing(localeIdentifier: "ja_JP"))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        let offlineSnapshots = offlineRecorder.snapshots()
        XCTAssertEqual(offlineSnapshots.map(\.phase), [.downloading, .failed])
        XCTAssertTrue(offlineSnapshots.last?.formattedStatusLabel.contains("Network connection offline") == true)
        let postOfflineInstalled = await offlineManager.installedLocales()
        XCTAssertEqual(postOfflineInstalled, ["en_US"])

        // 2. Driver returns without throwing but asset remains uninstalled -> still fails closed!
        let unverifiedDriver = MockSpeechAssetInventoryDriver(
            installed: [Locale(identifier: "en_US")],
            statusByCanonicalLocale: ["ja_JP": "supported", "en_US": "installed"],
            downloadSteps: [],
            downloadErrorDescription: nil,
            transitionToInstalledAfterDownload: false
        )
        let unverifiedManager = LiveSpeechAssetManager(driver: unverifiedDriver)
        let unverifiedRecorder = LockedProgressRecorder()

        do {
            try await unverifiedManager.requestInstallWithProgress(locale: "ja_JP") { progress in
                unverifiedRecorder.record(progress)
            }
            XCTFail("Expected unverified post-download status to fail closed")
        } catch let error as SpeechInputFailure {
            XCTAssertEqual(error, .speechPackMissing(localeIdentifier: "ja_JP"))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
        XCTAssertEqual(unverifiedRecorder.snapshots().last?.phase, .failed)

        // 3. SpeechTranscriber.isAvailable == false -> empty locale sets & `.transcriberUnavailable` throw.
        let unavailableDriver = MockSpeechAssetInventoryDriver(available: false)
        let unavailableManager = LiveSpeechAssetManager(driver: unavailableDriver)
        let unavailableSupported = await unavailableManager.supportedLocales()
        let unavailableInstalled = await unavailableManager.installedLocales()
        XCTAssertTrue(unavailableSupported.isEmpty)
        XCTAssertTrue(unavailableInstalled.isEmpty)

        let unavailableRecorder = LockedProgressRecorder()
        do {
            try await unavailableManager.requestInstallWithProgress(locale: "ja_JP") { progress in
                unavailableRecorder.record(progress)
            }
            XCTFail("Expected unavailable SpeechTranscriber to fail closed")
        } catch let error as SpeechInputFailure {
            if case .transcriberUnavailable = error {
                // Expected fail-closed case.
            } else {
                XCTFail("Expected .transcriberUnavailable, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
        XCTAssertEqual(unavailableRecorder.snapshots().map(\.phase), [.failed])

        // 4. Unsupported locale -> fails closed with `.speechPackMissing`.
        let unsupportedRecorder = LockedProgressRecorder()
        do {
            try await offlineManager.requestInstallWithProgress(locale: "xx_YY") { progress in
                unsupportedRecorder.record(progress)
            }
            XCTFail("Expected unsupported locale to fail closed")
        } catch let error as SpeechInputFailure {
            XCTAssertEqual(error, .speechPackMissing(localeIdentifier: "xx_YY"))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
        XCTAssertEqual(unsupportedRecorder.snapshots().map(\.phase), [.failed])
    }
}
