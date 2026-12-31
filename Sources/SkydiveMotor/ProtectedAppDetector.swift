import ApplicationServices
import Foundation
import SkydiveCore

public struct MacOSVersion: Sendable, Equatable, Comparable, Codable {
    public var major: Int
    public var minor: Int
    public var patch: Int

    public static let macOS27_3 = MacOSVersion(major: 27, minor: 3, patch: 0)

    public init(major: Int, minor: Int, patch: Int = 0) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    public static var current: MacOSVersion {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return MacOSVersion(
            major: version.majorVersion,
            minor: version.minorVersion,
            patch: version.patchVersion
        )
    }

    public static func < (lhs: MacOSVersion, rhs: MacOSVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

public enum ProtectedAppBlockClassification: String, Sendable, Equatable, Codable {
    case none
    case globalAccessibilityRevoked
    case explicitPerAppDenial
    case inferredProtectionBlock
}

public struct ProtectedAppProbeResult: Sendable, Equatable, Codable {
    public var isGlobalAccessibilityGranted: Bool
    public var axErrorRawValue: Int32
    public var isExplicitlyDeniedByAppProtection: Bool

    public var axError: AXError {
        AXError(rawValue: axErrorRawValue) ?? .failure
    }

    public init(
        isGlobalAccessibilityGranted: Bool,
        axErrorRawValue: Int32,
        isExplicitlyDeniedByAppProtection: Bool = false
    ) {
        self.isGlobalAccessibilityGranted = isGlobalAccessibilityGranted
        self.axErrorRawValue = axErrorRawValue
        self.isExplicitlyDeniedByAppProtection = isExplicitlyDeniedByAppProtection
    }

    public init(
        isGlobalAccessibilityGranted: Bool,
        axError: AXError,
        isExplicitlyDeniedByAppProtection: Bool = false
    ) {
        self.init(
            isGlobalAccessibilityGranted: isGlobalAccessibilityGranted,
            axErrorRawValue: axError.rawValue,
            isExplicitlyDeniedByAppProtection: isExplicitlyDeniedByAppProtection
        )
    }
}

public struct ProtectedAppEvaluationContext: Sendable, Equatable, Codable {
    public var targetPID: Int32
    public var targetBundleID: String?
    public var targetAppName: String
    public var lastSucceededPID: Int32?
    public var lastSucceededBundleID: String?
    public var observedAXErrorRawValue: Int32?
    public var consecutiveZeroDeltaCount: Int

    public var observedAXError: AXError? {
        observedAXErrorRawValue.flatMap(AXError.init(rawValue:))
    }

    public init(
        targetPID: Int32,
        targetBundleID: String? = nil,
        targetAppName: String,
        lastSucceededPID: Int32? = nil,
        lastSucceededBundleID: String? = nil,
        observedAXErrorRawValue: Int32?,
        consecutiveZeroDeltaCount: Int = 0
    ) {
        self.targetPID = targetPID
        self.targetBundleID = targetBundleID
        self.targetAppName = targetAppName
        self.lastSucceededPID = lastSucceededPID
        self.lastSucceededBundleID = lastSucceededBundleID
        self.observedAXErrorRawValue = observedAXErrorRawValue
        self.consecutiveZeroDeltaCount = max(0, consecutiveZeroDeltaCount)
    }

    public init(
        targetPID: Int32,
        targetBundleID: String? = nil,
        targetAppName: String,
        lastSucceededPID: Int32? = nil,
        lastSucceededBundleID: String? = nil,
        observedAXError: AXError? = nil,
        consecutiveZeroDeltaCount: Int = 0
    ) {
        self.init(
            targetPID: targetPID,
            targetBundleID: targetBundleID,
            targetAppName: targetAppName,
            lastSucceededPID: lastSucceededPID,
            lastSucceededBundleID: lastSucceededBundleID,
            observedAXErrorRawValue: observedAXError?.rawValue,
            consecutiveZeroDeltaCount: consecutiveZeroDeltaCount
        )
    }
}

public protocol ProtectedAppProbing: Sendable {
    func probe(pid: Int32, bundleID: String?) -> ProtectedAppProbeResult
}

public struct LiveProtectedAppProber: ProtectedAppProbing, Sendable {
    public init() {}

    public func probe(pid: Int32, bundleID: String?) -> ProtectedAppProbeResult {
        guard AXIsProcessTrusted() else {
            return ProtectedAppProbeResult(
                isGlobalAccessibilityGranted: false,
                axError: .apiDisabled,
                isExplicitlyDeniedByAppProtection: false
            )
        }
        let appElement = AXUIElementCreateApplication(pid)
        var roleValue: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(appElement, kAXRoleAttribute as CFString, &roleValue)
        return ProtectedAppProbeResult(
            isGlobalAccessibilityGranted: true,
            axError: status,
            isExplicitlyDeniedByAppProtection: false
        )
    }
}

public struct ProtectedAppDetectionResult: Sendable, Equatable, Codable {
    public var pauseReason: PauseReason?
    public var classification: ProtectedAppBlockClassification
    public var matchedSignal: String?
    public var isCrossAppTransition: Bool
    public var evaluatedOSVersion: MacOSVersion
    public var probeResult: ProtectedAppProbeResult

    public init(
        pauseReason: PauseReason?,
        classification: ProtectedAppBlockClassification,
        matchedSignal: String? = nil,
        isCrossAppTransition: Bool,
        evaluatedOSVersion: MacOSVersion,
        probeResult: ProtectedAppProbeResult
    ) {
        self.pauseReason = pauseReason
        self.classification = classification
        self.matchedSignal = matchedSignal
        self.isCrossAppTransition = isCrossAppTransition
        self.evaluatedOSVersion = evaluatedOSVersion
        self.probeResult = probeResult
    }
}

public struct ProtectedAppDetector: Sendable {
    public static let defaultZeroDeltaCrossAppThreshold = 2
    public static let minimumInferredProtectionOSVersion = MacOSVersion.macOS27_3

    public let prober: any ProtectedAppProbing
    public let zeroDeltaCrossAppThreshold: Int
    public let osVersionProvider: @Sendable () -> MacOSVersion

    public init(
        prober: any ProtectedAppProbing = LiveProtectedAppProber(),
        zeroDeltaCrossAppThreshold: Int = defaultZeroDeltaCrossAppThreshold,
        osVersionProvider: @escaping @Sendable () -> MacOSVersion = { .current }
    ) {
        self.prober = prober
        self.zeroDeltaCrossAppThreshold = max(1, zeroDeltaCrossAppThreshold)
        self.osVersionProvider = osVersionProvider
    }

    public static func isInferredBlockingAXError(_ error: AXError) -> Bool {
        switch error {
        case .cannotComplete, .apiDisabled:
            return true
        default:
            return false
        }
    }

    public static func isPerAppBlockingAXError(_ error: AXError) -> Bool {
        isInferredBlockingAXError(error)
    }

    public func evaluate(context: ProtectedAppEvaluationContext) -> ProtectedAppDetectionResult {
        let probeResult = prober.probe(pid: context.targetPID, bundleID: context.targetBundleID)
        let isCrossApp = Self.isCrossAppTransition(context: context)
        let osVersion = osVersionProvider()

        if !probeResult.isGlobalAccessibilityGranted {
            return ProtectedAppDetectionResult(
                pauseReason: .permissionRevoked(.accessibility),
                classification: .globalAccessibilityRevoked,
                matchedSignal: "global_accessibility_revoked",
                isCrossAppTransition: isCrossApp,
                evaluatedOSVersion: osVersion,
                probeResult: probeResult
            )
        }

        let appName = Self.resolvedAppName(from: context)

        if probeResult.isExplicitlyDeniedByAppProtection {
            return ProtectedAppDetectionResult(
                pauseReason: .protectedAppBlocked(appName: appName),
                classification: .explicitPerAppDenial,
                matchedSignal: "explicit_app_protection_denial",
                isCrossAppTransition: isCrossApp,
                evaluatedOSVersion: osVersion,
                probeResult: probeResult
            )
        }

        // Inferred protection blocking applies only on macOS 27.3+ during cross-app transitions.
        if osVersion >= Self.minimumInferredProtectionOSVersion && isCrossApp {
            if Self.isInferredBlockingAXError(probeResult.axError) {
                return ProtectedAppDetectionResult(
                    pauseReason: .protectedAppBlocked(appName: appName),
                    classification: .inferredProtectionBlock,
                    matchedSignal: "inferred_probe_ax_error_\(probeResult.axErrorRawValue)",
                    isCrossAppTransition: isCrossApp,
                    evaluatedOSVersion: osVersion,
                    probeResult: probeResult
                )
            }

            if let observedError = context.observedAXError, Self.isInferredBlockingAXError(observedError) {
                return ProtectedAppDetectionResult(
                    pauseReason: .protectedAppBlocked(appName: appName),
                    classification: .inferredProtectionBlock,
                    matchedSignal: "inferred_observed_ax_error_\(observedError.rawValue)",
                    isCrossAppTransition: isCrossApp,
                    evaluatedOSVersion: osVersion,
                    probeResult: probeResult
                )
            }

            if context.consecutiveZeroDeltaCount >= zeroDeltaCrossAppThreshold {
                return ProtectedAppDetectionResult(
                    pauseReason: .protectedAppBlocked(appName: appName),
                    classification: .inferredProtectionBlock,
                    matchedSignal: "inferred_cross_app_zero_delta",
                    isCrossAppTransition: isCrossApp,
                    evaluatedOSVersion: osVersion,
                    probeResult: probeResult
                )
            }
        }

        return ProtectedAppDetectionResult(
            pauseReason: nil,
            classification: .none,
            matchedSignal: nil,
            isCrossAppTransition: isCrossApp,
            evaluatedOSVersion: osVersion,
            probeResult: probeResult
        )
    }

    private static func isCrossAppTransition(context: ProtectedAppEvaluationContext) -> Bool {
        let previousBundle = context.lastSucceededBundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetBundle = context.targetBundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !previousBundle.isEmpty && !targetBundle.isEmpty {
            return previousBundle.lowercased() != targetBundle.lowercased()
        }
        if let previousPID = context.lastSucceededPID {
            return previousPID != context.targetPID
        }
        return false
    }

    private static func resolvedAppName(from context: ProtectedAppEvaluationContext) -> String {
        let trimmedName = context.targetAppName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty {
            return trimmedName
        }
        let trimmedBundle = context.targetBundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedBundle.isEmpty {
            return trimmedBundle
        }
        return "Unknown App"
    }
}
