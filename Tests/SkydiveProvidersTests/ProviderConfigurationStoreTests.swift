import Darwin
import Foundation
import SkydiveCore
@testable import SkydiveProviders
import XCTest

final class ProviderConfigurationStoreTests: XCTestCase {
    private var scratchDirectoryURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-provider-store-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: base,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        scratchDirectoryURL = base
    }

    override func tearDownWithError() throws {
        if let scratchDirectoryURL {
            try? FileManager.default.removeItem(at: scratchDirectoryURL)
        }
        scratchDirectoryURL = nil
        try super.tearDownWithError()
    }

    func testFirstLaunchDefaultsToNilSelectionAppleFMAndEmptyEndpoints() async {
        let configURL = scratchDirectoryURL
            .appendingPathComponent("Skydive", isDirectory: true)
            .appendingPathComponent("provider-configuration.json", isDirectory: false)
        let store = ProviderConfigurationStore(fileURL: configURL)

        let savedSelection = await store.loadSavedSelection()
        let effective = await store.effectiveSelection()
        let endpoints = await store.loadEndpoints()
        let loadError = await store.lastLoadError()

        XCTAssertNil(savedSelection, "First launch must return nil so Apple FM is the default")
        XCTAssertEqual(effective, .appleFoundationModels)
        XCTAssertEqual(endpoints, [], "Passive local presets must never pre-populate persisted endpoints")
        XCTAssertNil(loadError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configURL.path))
    }

    func testPersists0600JSONStickySelectionAcrossRelaunchAndExcludesCredentialBytes() async throws {
        let nestedDir = scratchDirectoryURL.appendingPathComponent("AppSupport/Skydive", isDirectory: true)
        let configURL = nestedDir.appendingPathComponent("provider-configuration.json", isDirectory: false)
        let firstLaunchStore = ProviderConfigurationStore(fileURL: configURL)

        let ollamaEndpoint = LocalRuntimePresets.ollama.makeEndpointConfiguration(
            modelIdentifier: "qwen2.5-vl:7b",
            externalRouteAcknowledged: false
        )
        let customEndpoint = EndpointConfiguration(
            displayName: "OpenCode Zen",
            preset: .openAICompatibleCustom,
            baseURLString: "https://api.example.com/v1",
            apiStyle: .responses,
            modelIdentifier: "low-cost-model",
            visionOverride: true,
            structuredJSONOverride: true
        )

        // Saving endpoints before any explicit model choice keeps savedSelection == nil (first-launch Apple FM policy).
        try await firstLaunchStore.saveEndpoints([ollamaEndpoint, customEndpoint])
        let selectionAfterEndpointsOnly = await firstLaunchStore.loadSavedSelection()
        XCTAssertNil(selectionAfterEndpointsOnly)

        // Verify strict 0700 parent directory and 0600 file POSIX permissions.
        var dirStat = Darwin.stat()
        XCTAssertEqual(Darwin.lstat(nestedDir.path, &dirStat), 0)
        XCTAssertEqual(UInt16(dirStat.st_mode & 0o777), 0o700)

        var fileStat = Darwin.stat()
        XCTAssertEqual(Darwin.lstat(configURL.path, &fileStat), 0)
        XCTAssertEqual(UInt16(fileStat.st_mode & 0o777), 0o600)

        // Explicit user selection sticks across simulated app relaunches (brand-new store instances).
        try await firstLaunchStore.saveSelection(.configuredEndpoint(endpointID: customEndpoint.id))

        let relaunchedStore = ProviderConfigurationStore(fileURL: configURL)
        let restoredSelection = await relaunchedStore.loadSavedSelection()
        let restoredEffective = await relaunchedStore.effectiveSelection()
        let restoredEndpoints = await relaunchedStore.loadEndpoints()
        XCTAssertEqual(restoredSelection, .configuredEndpoint(endpointID: customEndpoint.id))
        XCTAssertEqual(restoredEffective, .configuredEndpoint(endpointID: customEndpoint.id))
        XCTAssertEqual(restoredEndpoints, [ollamaEndpoint, customEndpoint])

        // Explicitly re-selecting Apple FM also persists stickily without erasing saved endpoint rows.
        try await relaunchedStore.saveSelection(.appleFoundationModels)
        let thirdLaunchStore = ProviderConfigurationStore(fileURL: configURL)
        let explicitFMSelection = await thirdLaunchStore.loadSavedSelection()
        let retainedEndpoints = await thirdLaunchStore.loadEndpoints()
        XCTAssertEqual(explicitFMSelection, .appleFoundationModels)
        XCTAssertEqual(retainedEndpoints, [ollamaEndpoint, customEndpoint])

        // Raw JSON inspection: zero credential keys or secret bytes on disk, and 0600 preserved after updates.
        XCTAssertEqual(Darwin.lstat(configURL.path, &fileStat), 0)
        XCTAssertEqual(UInt16(fileStat.st_mode & 0o777), 0o600)
        let rawText = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertFalse(rawText.lowercased().contains("apikey"))
        XCTAssertFalse(rawText.lowercased().contains("api_key"))
        XCTAssertFalse(rawText.lowercased().contains("secret"))
        XCTAssertFalse(rawText.lowercased().contains("password"))
        XCTAssertFalse(rawText.lowercased().contains("bearer"))
    }

    func testFailsClosedOnCorruptJSONUnknownSchemaAndCredentialContaminatedFiles() async throws {
        let configURL = scratchDirectoryURL.appendingPathComponent("corrupt.json", isDirectory: false)

        // 1. Truncated / malformed JSON
        try writeRawFile0600("{ \"schemaVersion\": 1, \"endpoints\": [", to: configURL)
        let store = ProviderConfigurationStore(fileURL: configURL)
        let corruptSelection = await store.loadSavedSelection()
        let corruptEndpoints = await store.loadEndpoints()
        XCTAssertNil(corruptSelection)
        XCTAssertEqual(corruptEndpoints, [])
        guard case .corruptConfigurationData = await store.lastLoadError() else {
            return XCTFail("Expected .corruptConfigurationData")
        }

        // 2. Unsupported schemaVersion
        let futureJSON = """
        {
          "schemaVersion": 99,
          "savedSelection": null,
          "endpoints": []
        }
        """
        try writeRawFile0600(futureJSON, to: configURL)
        let futureSelection = await store.loadSavedSelection()
        let futureLoadError = await store.lastLoadError()
        XCTAssertNil(futureSelection)
        XCTAssertEqual(futureLoadError, .unsupportedSchemaVersion(99))

        // 3. Injected credential field in on-disk JSON is rejected fail-closed
        let credentialInjectedJSON = """
        {
          "schemaVersion": 1,
          "endpoints": [
            {
              "id": "\(UUID().uuidString)",
              "displayName": "Tampered",
              "preset": "openAICompatibleCustom",
              "baseURLString": "https://api.example.com/v1",
              "apiStyle": "chatCompletions",
              "modelIdentifier": "gpt-test",
              "externalRouteAcknowledged": false,
              "apiKey": "sk-leaked-on-disk"
            }
          ]
        }
        """
        try writeRawFile0600(credentialInjectedJSON, to: configURL)
        let tamperedEndpoints = await store.loadEndpoints()
        XCTAssertEqual(tamperedEndpoints, [])
        guard case .credentialsProhibitedInConfiguration = await store.lastLoadError() else {
            return XCTFail("Expected .credentialsProhibitedInConfiguration for injected apiKey key")
        }

        // 4. Saving endpoints with URL userinfo credentials or secret query params throws before touching disk
        let cleanURL = scratchDirectoryURL.appendingPathComponent("clean.json", isDirectory: false)
        let cleanStore = ProviderConfigurationStore(fileURL: cleanURL)

        let userInfoEndpoint = EndpointConfiguration(
            preset: .openAICompatibleCustom,
            baseURLString: "https://user:secret@api.example.com/v1",
            modelIdentifier: "model-a"
        )
        do {
            try await cleanStore.saveEndpoints([userInfoEndpoint])
            XCTFail("Expected URL userinfo credentials to be rejected")
        } catch let error as ProviderConfigurationStoreError {
            guard case .credentialsProhibitedInConfiguration = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        let queryKeyEndpoint = EndpointConfiguration(
            preset: .openAICompatibleCustom,
            baseURLString: "https://api.example.com/v1?api_key=sk-12345",
            modelIdentifier: "model-a"
        )
        do {
            try await cleanStore.saveEndpoints([queryKeyEndpoint])
            XCTFail("Expected secret query parameter to be rejected")
        } catch let error as ProviderConfigurationStoreError {
            guard case .credentialsProhibitedInConfiguration = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: cleanURL.path))
    }

    func testFailsClosedOnUnsafePermissionsSymlinksNonRegularFilesAndInvalidPaths() async throws {
        // 1. Overly permissive POSIX permissions (0644) rejected fail-closed on load and partial save
        let worldReadableURL = scratchDirectoryURL.appendingPathComponent("unsafe-0644.json", isDirectory: false)
        let store0644 = ProviderConfigurationStore(fileURL: worldReadableURL)
        let validEndpoint = LocalRuntimePresets.lmStudio.makeEndpointConfiguration(modelIdentifier: "local-m")
        try await store0644.saveEndpoints([validEndpoint])
        try await store0644.saveSelection(.configuredEndpoint(endpointID: validEndpoint.id))

        XCTAssertEqual(Darwin.chmod(worldReadableURL.path, mode_t(0o644)), 0)

        let loadedSelection = await store0644.loadSavedSelection()
        let loadedEndpoints = await store0644.loadEndpoints()
        let unsafeLoadError = await store0644.lastLoadError()
        XCTAssertNil(loadedSelection, "World-readable configuration must fail closed to nil (Apple FM default)")
        XCTAssertEqual(loadedEndpoints, [])
        XCTAssertEqual(unsafeLoadError, .unsafeFilePermissions(posixMode: 0o644))

        do {
            _ = try await store0644.loadValidatedSnapshot()
            XCTFail("Expected loadValidatedSnapshot to throw .unsafeFilePermissions")
        } catch let error as ProviderConfigurationStoreError {
            XCTAssertEqual(error, .unsafeFilePermissions(posixMode: 0o644))
        }

        // Partial update (`saveSelection`) refuses to read/merge an unsafe 0644 file.
        do {
            try await store0644.saveSelection(.appleFoundationModels)
            XCTFail("Expected saveSelection on unsafe 0644 file to fail closed")
        } catch let error as ProviderConfigurationStoreError {
            XCTAssertEqual(error, .unsafeFilePermissions(posixMode: 0o644))
        }

        // 2. Symbolic link at configuration file path rejected on both load and save without touching target
        let targetFileURL = scratchDirectoryURL.appendingPathComponent("innocent-target.txt", isDirectory: false)
        try Data("DO_NOT_TOUCH".utf8).write(to: targetFileURL)
        let symlinkFileURL = scratchDirectoryURL.appendingPathComponent("symlink-config.json", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkFileURL, withDestinationURL: targetFileURL)

        let symlinkStore = ProviderConfigurationStore(fileURL: symlinkFileURL)
        let symlinkLoaded = await symlinkStore.loadSavedSelection()
        XCTAssertNil(symlinkLoaded)
        guard case .symbolicLinkRejected = await symlinkStore.lastLoadError() else {
            return XCTFail("Expected .symbolicLinkRejected on symlink load")
        }

        do {
            try await symlinkStore.saveEndpoints([validEndpoint])
            XCTFail("Expected saveEndpoints to refuse symbolic link destination")
        } catch let error as ProviderConfigurationStoreError {
            guard case .symbolicLinkRejected = error else {
                return XCTFail("Expected .symbolicLinkRejected, got \(error)")
            }
        }
        let targetContentsAfter = try String(contentsOf: targetFileURL, encoding: .utf8)
        XCTAssertEqual(targetContentsAfter, "DO_NOT_TOUCH")

        // 3. Symbolic link at parent directory rejected fail-closed
        let realSubdir = scratchDirectoryURL.appendingPathComponent("real-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: realSubdir, withIntermediateDirectories: true)
        let symlinkDir = scratchDirectoryURL.appendingPathComponent("linked-dir", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realSubdir)
        let storeUnderLinkedParent = ProviderConfigurationStore(
            fileURL: symlinkDir.appendingPathComponent("provider-configuration.json", isDirectory: false)
        )
        do {
            try await storeUnderLinkedParent.saveSelection(.appleFoundationModels)
            XCTFail("Expected symlinked parent directory to be rejected")
        } catch let error as ProviderConfigurationStoreError {
            guard case .symbolicLinkRejected = error else {
                return XCTFail("Expected .symbolicLinkRejected, got \(error)")
            }
        }

        // 4. Directory at configuration file path rejected as non-regular file
        let dirAsFileURL = scratchDirectoryURL.appendingPathComponent("dir-instead-of-file.json", isDirectory: true)
        try FileManager.default.createDirectory(at: dirAsFileURL, withIntermediateDirectories: true)
        let nonRegularFileURL = URL(fileURLWithPath: dirAsFileURL.path, isDirectory: false)
        let dirStore = ProviderConfigurationStore(fileURL: nonRegularFileURL)
        let dirLoadedSelection = await dirStore.loadSavedSelection()
        XCTAssertNil(dirLoadedSelection)
        guard case .nonRegularFileRejected = await dirStore.lastLoadError() else {
            return XCTFail("Expected .nonRegularFileRejected")
        }

        // 5. Non-file URL and path traversal ('..') rejected
        let httpsStore = ProviderConfigurationStore(fileURL: URL(string: "https://example.com/config.json")!)
        do {
            try await httpsStore.saveSelection(.appleFoundationModels)
            XCTFail("Expected non-file URL to be rejected")
        } catch let error as ProviderConfigurationStoreError {
            guard case .invalidFileURL = error else {
                return XCTFail("Expected .invalidFileURL, got \(error)")
            }
        }

        let traversalURL = try XCTUnwrap(URL(string: "file:///tmp/skydive-scope/../escaped-config.json"))
        let traversalStore = ProviderConfigurationStore(fileURL: traversalURL)
        do {
            try await traversalStore.saveSelection(.appleFoundationModels)
            XCTFail("Expected '..' path traversal URL to be rejected")
        } catch let error as ProviderConfigurationStoreError {
            guard case .invalidFileURL = error else {
                return XCTFail("Expected .invalidFileURL for '..' path traversal, got \(error)")
            }
        }
    }

    private func writeRawFile0600(_ contents: String, to url: URL) throws {
        try Data(contents.utf8).write(to: url, options: .atomic)
        XCTAssertEqual(Darwin.chmod(url.path, mode_t(0o600)), 0)
    }
}
