import CoreFoundation
import Foundation
import Security
import SkydiveCore
@testable import SkydiveProviders
import XCTest
import os

final class KeychainSecretStoreTests: XCTestCase {
    func testExactSecItemCFDictionaryAttributesAcrossAddUpdateCopyAndDelete() async throws {
        let mock = MockKeychainClient()
        let store = KeychainSecretStore(client: mock)
        let originURL = try XCTUnwrap(URL(string: "https://api.openai.com/v1/responses"))

        let mode = try await store.storeAPIKey("sk-initial-key-1", for: originURL)
        XCTAssertEqual(mode, .systemDataProtectionKeychain)
        let modeCheck = await store.currentKeychainMode()
        XCTAssertEqual(modeCheck, .systemDataProtectionKeychain)

        // Verify exact SecItemAdd attributes.
        let added = try XCTUnwrap(mock.lastAddAttributes)
        XCTAssertEqual(added.string(for: kSecClass), kSecClassGenericPassword as String)
        XCTAssertEqual(added.string(for: kSecAttrService), "app.skydive.provider-keys")
        XCTAssertEqual(added.string(for: kSecAttrAccount), "https://api.openai.com:443")
        XCTAssertEqual(
            added.string(for: kSecAttrAccessible),
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        )
        XCTAssertEqual(added.bool(for: kSecAttrSynchronizable), false)
        XCTAssertEqual(added.bool(for: kSecUseDataProtectionKeychain), true)
        XCTAssertEqual(added.data(for: kSecValueData), Data("sk-initial-key-1".utf8))

        // Verify duplicate item triggers SecItemUpdate with exact query & update attributes.
        _ = try await store.storeAPIKey("sk-rotated-key-2", for: originURL)
        let updateCall = try XCTUnwrap(mock.lastUpdateCall)
        XCTAssertEqual(updateCall.query.string(for: kSecClass), kSecClassGenericPassword as String)
        XCTAssertEqual(updateCall.query.string(for: kSecAttrService), "app.skydive.provider-keys")
        XCTAssertEqual(updateCall.query.string(for: kSecAttrAccount), "https://api.openai.com:443")
        XCTAssertEqual(updateCall.query.bool(for: kSecAttrSynchronizable), false)
        XCTAssertEqual(updateCall.query.bool(for: kSecUseDataProtectionKeychain), true)
        XCTAssertEqual(
            updateCall.attributes.string(for: kSecAttrAccessible),
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        )
        XCTAssertEqual(updateCall.attributes.data(for: kSecValueData), Data("sk-rotated-key-2".utf8))

        // Verify exact SecItemCopyMatching query attributes.
        let loaded = try await store.loadAPIKey(for: originURL)
        XCTAssertEqual(loaded, "sk-rotated-key-2")
        let copyQuery = try XCTUnwrap(mock.lastCopyQuery)
        XCTAssertEqual(copyQuery.string(for: kSecClass), kSecClassGenericPassword as String)
        XCTAssertEqual(copyQuery.string(for: kSecAttrService), "app.skydive.provider-keys")
        XCTAssertEqual(copyQuery.string(for: kSecAttrAccount), "https://api.openai.com:443")
        XCTAssertEqual(copyQuery.bool(for: kSecAttrSynchronizable), false)
        XCTAssertEqual(copyQuery.bool(for: kSecUseDataProtectionKeychain), true)
        XCTAssertEqual(copyQuery.bool(for: kSecReturnData), true)
        XCTAssertEqual(copyQuery.string(for: kSecMatchLimit), kSecMatchLimitOne as String)

        // Verify exact SecItemDelete query attributes.
        try await store.clearAPIKey(for: originURL)
        let deleteQuery = try XCTUnwrap(mock.lastDeleteQuery)
        XCTAssertEqual(deleteQuery.string(for: kSecClass), kSecClassGenericPassword as String)
        XCTAssertEqual(deleteQuery.string(for: kSecAttrService), "app.skydive.provider-keys")
        XCTAssertEqual(deleteQuery.string(for: kSecAttrAccount), "https://api.openai.com:443")
        XCTAssertEqual(deleteQuery.bool(for: kSecAttrSynchronizable), false)
        XCTAssertEqual(deleteQuery.bool(for: kSecUseDataProtectionKeychain), true)
        let afterDelete = try await store.loadAPIKey(for: originURL)
        XCTAssertNil(afterDelete)
    }

    func testMissingEntitlementMinus34018FallsBackToVolatileSessionMemory() async throws {
        let mock = MockKeychainClient(forcedErrorStatus: -34018)
        let store = KeychainSecretStore(client: mock)
        let url = try XCTUnwrap(URL(string: "https://api.example.com/v1"))

        let returnedMode = try await store.storeAPIKey("ephemeral-secret-key", for: url)
        XCTAssertEqual(
            returnedMode,
            .sessionEphemeralFallback(reason: "errSecMissingEntitlement (-34018)")
        )
        let currentMode = await store.currentKeychainMode()
        XCTAssertEqual(
            currentMode,
            .sessionEphemeralFallback(reason: "errSecMissingEntitlement (-34018)")
        )

        // Secret is readable in session memory and does not keep hitting failing SecItem calls.
        let callsAfterInitialFallback = mock.totalCallCount
        XCTAssertEqual(callsAfterInitialFallback, 1)

        let readBack = try await store.loadAPIKey(for: url)
        XCTAssertEqual(readBack, "ephemeral-secret-key")
        XCTAssertEqual(mock.totalCallCount, 1)

        // Overwriting and clearing in ephemeral mode works cleanly.
        _ = try await store.storeAPIKey("updated-ephemeral-secret", for: url)
        let updatedReadBack = try await store.loadAPIKey(for: url)
        XCTAssertEqual(updatedReadBack, "updated-ephemeral-secret")

        try await store.clearAPIKey(for: url)
        let clearedReadBack = try await store.loadAPIKey(for: url)
        XCTAssertNil(clearedReadBack)
        XCTAssertEqual(mock.totalCallCount, 1)
    }

    func testLocalhostAndLoopbackIPAreDistinctOriginsAndOriginEditClearsKeyBinding() async throws {
        let mock = MockKeychainClient()
        let store = KeychainSecretStore(client: mock)

        let loopbackURL = try XCTUnwrap(URL(string: "http://127.0.0.1:1234/v1"))
        let localhostURL = try XCTUnwrap(URL(string: "http://localhost:1234/v1"))
        let altPortURL = try XCTUnwrap(URL(string: "http://127.0.0.1:8080/v1"))

        _ = try await store.storeAPIKey("key-for-127", for: loopbackURL)

        let loopbackLoaded = try await store.loadAPIKey(for: loopbackURL)
        let localhostLoaded = try await store.loadAPIKey(for: localhostURL)
        let altPortLoaded = try await store.loadAPIKey(for: altPortURL)
        XCTAssertEqual(loopbackLoaded, "key-for-127")
        XCTAssertNil(localhostLoaded)
        XCTAssertNil(altPortLoaded)

        // Editing an endpoint's origin from 127.0.0.1:1234 -> localhost:1234 clears the old key binding
        // and never migrates credentials to the new origin.
        let endpointID = UUID()
        let originalConfig = EndpointConfiguration(
            id: endpointID,
            preset: .lmStudio,
            baseURLString: "http://127.0.0.1:1234/v1",
            modelIdentifier: "local-model"
        )
        var editedPathOnly = originalConfig
        editedPathOnly.baseURLString = "http://127.0.0.1:1234/v1/custom"

        let pathChangedOrigin = try await store.reconcileEndpointEdit(
            previous: originalConfig,
            updated: editedPathOnly
        )
        XCTAssertFalse(pathChangedOrigin)
        let stillPresentOnSameOrigin = try await store.loadAPIKey(for: loopbackURL)
        XCTAssertEqual(stillPresentOnSameOrigin, "key-for-127")

        var editedHostConfig = originalConfig
        editedHostConfig.baseURLString = "http://localhost:1234/v1"
        let hostChangedOrigin = try await store.reconcileEndpointEdit(
            previous: originalConfig,
            updated: editedHostConfig
        )
        XCTAssertTrue(hostChangedOrigin)
        let oldOriginAfterEdit = try await store.loadAPIKey(for: loopbackURL)
        let newOriginAfterEdit = try await store.loadAPIKey(for: localhostURL)
        XCTAssertNil(oldOriginAfterEdit)
        XCTAssertNil(newOriginAfterEdit)
    }
}

// MARK: - Offline KeychainClient Test Double

private struct CapturedAttributes: Sendable {
    let values: [String: SendableAttributeValue]

    enum SendableAttributeValue: Sendable, Equatable {
        case string(String)
        case bool(Bool)
        case data(Data)
        case other(String)
    }

    init(_ cfDictionary: CFDictionary) {
        let nsDict = cfDictionary as NSDictionary
        var mapped: [String: SendableAttributeValue] = [:]
        for (rawKey, rawVal) in nsDict {
            let key = String(describing: rawKey)
            if let data = rawVal as? Data {
                mapped[key] = .data(data)
            } else if let number = rawVal as? NSNumber,
                      CFGetTypeID(number) == CFBooleanGetTypeID() {
                mapped[key] = .bool(number.boolValue)
            } else if let str = rawVal as? String {
                mapped[key] = .string(str)
            } else {
                mapped[key] = .other(String(describing: rawVal))
            }
        }
        self.values = mapped
    }

    func string(for key: CFString) -> String? {
        if case .string(let s) = values[key as String] {
            return s
        }
        return nil
    }

    func bool(for key: CFString) -> Bool? {
        if case .bool(let b) = values[key as String] {
            return b
        }
        return nil
    }

    func data(for key: CFString) -> Data? {
        if case .data(let d) = values[key as String] {
            return d
        }
        return nil
    }
}

private final class MockKeychainClient: KeychainClient, Sendable {
    struct State: Sendable {
        var forcedErrorStatus: OSStatus?
        var itemsByAccount: [String: Data] = [:]
        var totalCalls = 0
        var lastAdd: CapturedAttributes?
        var lastUpdate: (query: CapturedAttributes, attributes: CapturedAttributes)?
        var lastCopy: CapturedAttributes?
        var lastDelete: CapturedAttributes?
    }

    private let state: OSAllocatedUnfairLock<State>

    init(forcedErrorStatus: OSStatus? = nil) {
        self.state = OSAllocatedUnfairLock(initialState: State(forcedErrorStatus: forcedErrorStatus))
    }

    var totalCallCount: Int {
        state.withLock { $0.totalCalls }
    }

    var lastAddAttributes: CapturedAttributes? {
        state.withLock { $0.lastAdd }
    }

    var lastUpdateCall: (query: CapturedAttributes, attributes: CapturedAttributes)? {
        state.withLock { $0.lastUpdate }
    }

    var lastCopyQuery: CapturedAttributes? {
        state.withLock { $0.lastCopy }
    }

    var lastDeleteQuery: CapturedAttributes? {
        state.withLock { $0.lastDelete }
    }

    func add(_ attributes: CFDictionary) -> OSStatus {
        let captured = CapturedAttributes(attributes)
        return state.withLock { s in
            s.totalCalls += 1
            s.lastAdd = captured
            if let forced = s.forcedErrorStatus {
                return forced
            }
            guard let account = captured.string(for: kSecAttrAccount),
                  let data = captured.data(for: kSecValueData) else {
                return errSecParam
            }
            if s.itemsByAccount[account] != nil {
                return errSecDuplicateItem
            }
            s.itemsByAccount[account] = data
            return errSecSuccess
        }
    }

    private enum CopyMatchingOutcome: Sendable {
        case found(Data)
        case failed(OSStatus)
    }

    func copyMatching(
        _ query: CFDictionary,
        result: UnsafeMutablePointer<CFTypeRef?>?
    ) -> OSStatus {
        let captured = CapturedAttributes(query)
        let outcome: CopyMatchingOutcome = state.withLock { s in
            s.totalCalls += 1
            s.lastCopy = captured
            if let forced = s.forcedErrorStatus {
                return .failed(forced)
            }
            guard let account = captured.string(for: kSecAttrAccount) else {
                return .failed(errSecParam)
            }
            guard let found = s.itemsByAccount[account] else {
                return .failed(errSecItemNotFound)
            }
            return .found(found)
        }

        switch outcome {
        case .found(let data):
            result?.pointee = data as CFData
            return errSecSuccess
        case .failed(let status):
            return status
        }
    }

    func update(_ query: CFDictionary, attributesToUpdate: CFDictionary) -> OSStatus {
        let capturedQuery = CapturedAttributes(query)
        let capturedAttrs = CapturedAttributes(attributesToUpdate)
        return state.withLock { s in
            s.totalCalls += 1
            s.lastUpdate = (capturedQuery, capturedAttrs)
            if let forced = s.forcedErrorStatus {
                return forced
            }
            guard let account = capturedQuery.string(for: kSecAttrAccount),
                  let data = capturedAttrs.data(for: kSecValueData) else {
                return errSecParam
            }
            guard s.itemsByAccount[account] != nil else {
                return errSecItemNotFound
            }
            s.itemsByAccount[account] = data
            return errSecSuccess
        }
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        let captured = CapturedAttributes(query)
        return state.withLock { s in
            s.totalCalls += 1
            s.lastDelete = captured
            if let forced = s.forcedErrorStatus {
                return forced
            }
            guard let account = captured.string(for: kSecAttrAccount) else {
                return errSecParam
            }
            guard s.itemsByAccount.removeValue(forKey: account) != nil else {
                return errSecItemNotFound
            }
            return errSecSuccess
        }
    }
}
