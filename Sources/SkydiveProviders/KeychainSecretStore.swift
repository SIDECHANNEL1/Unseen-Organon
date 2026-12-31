import CoreFoundation
import Foundation
import Security
import SkydiveCore

public protocol KeychainClient: Sendable {
    func add(_ attributes: CFDictionary) -> OSStatus
    func copyMatching(_ query: CFDictionary, result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
    func update(_ query: CFDictionary, attributesToUpdate: CFDictionary) -> OSStatus
    func delete(_ query: CFDictionary) -> OSStatus
}

public struct SystemKeychainClient: KeychainClient, Sendable {
    public init() {}

    public func add(_ attributes: CFDictionary) -> OSStatus {
        SecItemAdd(attributes, nil)
    }

    public func copyMatching(
        _ query: CFDictionary,
        result: UnsafeMutablePointer<CFTypeRef?>?
    ) -> OSStatus {
        SecItemCopyMatching(query, result)
    }

    public func update(_ query: CFDictionary, attributesToUpdate: CFDictionary) -> OSStatus {
        SecItemUpdate(query, attributesToUpdate)
    }

    public func delete(_ query: CFDictionary) -> OSStatus {
        SecItemDelete(query)
    }
}

public enum KeychainSecretStoreError: Error, Sendable, Equatable {
    case invalidOrigin(String)
    case unhandledStatus(OSStatus)
}

public actor KeychainSecretStore {
    public static let serviceName = "app.skydive.provider-keys"
    public static let missingEntitlementStatus: OSStatus = -34018 // errSecMissingEntitlement
    public static let missingEntitlementFallbackReason = "errSecMissingEntitlement (-34018)"

    private let client: any KeychainClient
    private var persistenceMode: KeychainPersistenceMode = .systemDataProtectionKeychain
    private var ephemeralSecrets: [CanonicalOrigin: String] = [:]
    private var endpointOrigins: [UUID: CanonicalOrigin] = [:]

    public init(client: any KeychainClient = SystemKeychainClient()) {
        self.client = client
    }

    public func currentKeychainMode() -> KeychainPersistenceMode {
        persistenceMode
    }

    @discardableResult
    public func storeAPIKey(_ apiKey: String?, for originURL: URL) throws -> KeychainPersistenceMode {
        guard let origin = CanonicalOrigin(url: originURL) else {
            throw KeychainSecretStoreError.invalidOrigin(originURL.absoluteString)
        }
        return try storeAPIKey(apiKey, for: origin)
    }

    @discardableResult
    public func storeAPIKey(
        _ apiKey: String?,
        for origin: CanonicalOrigin
    ) throws -> KeychainPersistenceMode {
        let normalizedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalizedKey, !normalizedKey.isEmpty else {
            try clearAPIKey(for: origin)
            return persistenceMode
        }

        if case .sessionEphemeralFallback = persistenceMode {
            ephemeralSecrets[origin] = normalizedKey
            return persistenceMode
        }

        let secretData = Data(normalizedKey.utf8)
        let addAttributes = Self.makeAddAttributes(for: origin, secretData: secretData)
        let addStatus = client.add(addAttributes)

        switch addStatus {
        case errSecSuccess:
            return persistenceMode
        case errSecDuplicateItem:
            let query = Self.makeBaseQuery(for: origin)
            let updateAttributes = Self.makeUpdateAttributes(secretData: secretData)
            let updateStatus = client.update(query, attributesToUpdate: updateAttributes)
            switch updateStatus {
            case errSecSuccess:
                return persistenceMode
            case Self.missingEntitlementStatus:
                return activateEphemeralFallbackAndStore(normalizedKey, for: origin)
            default:
                throw KeychainSecretStoreError.unhandledStatus(updateStatus)
            }
        case Self.missingEntitlementStatus:
            return activateEphemeralFallbackAndStore(normalizedKey, for: origin)
        default:
            throw KeychainSecretStoreError.unhandledStatus(addStatus)
        }
    }

    public func loadAPIKey(for originURL: URL) throws -> String? {
        guard let origin = CanonicalOrigin(url: originURL) else {
            throw KeychainSecretStoreError.invalidOrigin(originURL.absoluteString)
        }
        return try loadAPIKey(for: origin)
    }

    public func loadAPIKey(for origin: CanonicalOrigin) throws -> String? {
        if case .sessionEphemeralFallback = persistenceMode {
            return ephemeralSecrets[origin]
        }

        let query = Self.makeCopyMatchingQuery(for: origin)
        var rawResult: CFTypeRef?
        let status = client.copyMatching(query, result: &rawResult)

        switch status {
        case errSecSuccess:
            guard let data = rawResult as? Data,
                  let decoded = String(data: data, encoding: .utf8) else {
                return nil
            }
            return decoded
        case errSecItemNotFound:
            return nil
        case Self.missingEntitlementStatus:
            persistenceMode = .sessionEphemeralFallback(reason: Self.missingEntitlementFallbackReason)
            return ephemeralSecrets[origin]
        default:
            throw KeychainSecretStoreError.unhandledStatus(status)
        }
    }

    public func clearAPIKey(for originURL: URL) throws {
        guard let origin = CanonicalOrigin(url: originURL) else {
            throw KeychainSecretStoreError.invalidOrigin(originURL.absoluteString)
        }
        try clearAPIKey(for: origin)
    }

    public func clearAPIKey(for origin: CanonicalOrigin) throws {
        ephemeralSecrets.removeValue(forKey: origin)

        if case .sessionEphemeralFallback = persistenceMode {
            return
        }

        let query = Self.makeBaseQuery(for: origin)
        let status = client.delete(query)
        switch status {
        case errSecSuccess, errSecItemNotFound:
            return
        case Self.missingEntitlementStatus:
            persistenceMode = .sessionEphemeralFallback(reason: Self.missingEntitlementFallbackReason)
            return
        default:
            throw KeychainSecretStoreError.unhandledStatus(status)
        }
    }

    /// Binds an endpoint ID to its current canonical origin. If the endpoint previously had a different
    /// canonical origin, clears the old origin's stored secret (unless another active endpoint still uses it)
    /// and never migrates credentials across origins. Returns `true` when an origin edit occurred.
    @discardableResult
    public func bindEndpoint(
        _ endpointID: UUID,
        to updatedOrigin: CanonicalOrigin?,
        otherActiveOrigins: Set<CanonicalOrigin> = []
    ) throws -> Bool {
        let previousOrigin = endpointOrigins[endpointID]
        endpointOrigins[endpointID] = updatedOrigin

        guard let previousOrigin, previousOrigin != updatedOrigin else {
            return false
        }

        let stillReferencedBySelf = endpointOrigins.contains { key, value in
            key != endpointID && value == previousOrigin
        }
        if !stillReferencedBySelf && !otherActiveOrigins.contains(previousOrigin) {
            try clearAPIKey(for: previousOrigin)
        }
        return true
    }

    /// Reconciles an endpoint edit (`previous` -> `updated`), clearing the previous origin's key binding
    /// whenever the canonical origin `(scheme, host, effectivePort)` changed.
    @discardableResult
    public func reconcileEndpointEdit(
        previous: EndpointConfiguration,
        updated: EndpointConfiguration,
        otherEndpoints: [EndpointConfiguration] = []
    ) throws -> Bool {
        let retainedOrigins = Set(
            otherEndpoints
                .filter { $0.id != updated.id }
                .compactMap(\.canonicalOrigin)
        )
        return try reconcileOriginEdit(
            from: previous.canonicalOrigin,
            to: updated.canonicalOrigin,
            retainedOrigins: retainedOrigins
        )
    }

    /// Reconciles a direct origin edit (`previousOrigin` -> `updatedOrigin`). When the canonical origin changes,
    /// clears `previousOrigin`'s key (unless listed in `retainedOrigins`) and never copies it to `updatedOrigin`.
    @discardableResult
    public func reconcileOriginEdit(
        from previousOrigin: CanonicalOrigin?,
        to updatedOrigin: CanonicalOrigin?,
        retainedOrigins: Set<CanonicalOrigin> = []
    ) throws -> Bool {
        guard let previousOrigin, previousOrigin != updatedOrigin else {
            return false
        }
        if !retainedOrigins.contains(previousOrigin) {
            try clearAPIKey(for: previousOrigin)
        }
        return true
    }

    // MARK: - CFDictionary Attribute Builders

    private func activateEphemeralFallbackAndStore(
        _ secret: String,
        for origin: CanonicalOrigin
    ) -> KeychainPersistenceMode {
        let fallback = KeychainPersistenceMode.sessionEphemeralFallback(
            reason: Self.missingEntitlementFallbackReason
        )
        persistenceMode = fallback
        ephemeralSecrets[origin] = secret
        return fallback
    }

    private static func makeBaseQuery(for origin: CanonicalOrigin) -> CFDictionary {
        let dict: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: origin.originString,
            kSecAttrSynchronizable: kCFBooleanFalse as Any,
            kSecUseDataProtectionKeychain: kCFBooleanTrue as Any
        ]
        return dict as CFDictionary
    }

    private static func makeAddAttributes(
        for origin: CanonicalOrigin,
        secretData: Data
    ) -> CFDictionary {
        let dict: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: origin.originString,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecAttrSynchronizable: kCFBooleanFalse as Any,
            kSecUseDataProtectionKeychain: kCFBooleanTrue as Any,
            kSecValueData: secretData
        ]
        return dict as CFDictionary
    }

    private static func makeUpdateAttributes(secretData: Data) -> CFDictionary {
        let dict: [CFString: Any] = [
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData: secretData
        ]
        return dict as CFDictionary
    }

    private static func makeCopyMatchingQuery(for origin: CanonicalOrigin) -> CFDictionary {
        let dict: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: origin.originString,
            kSecAttrSynchronizable: kCFBooleanFalse as Any,
            kSecUseDataProtectionKeychain: kCFBooleanTrue as Any,
            kSecReturnData: kCFBooleanTrue as Any,
            kSecMatchLimit: kSecMatchLimitOne
        ]
        return dict as CFDictionary
    }
}
