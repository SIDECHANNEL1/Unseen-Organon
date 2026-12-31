import Foundation

public enum SessionState: Sendable, Equatable, Hashable, Codable {
    case idle
    case listening
    case muted
    case thinking
    case acting
    case awaitingApproval
    case paused(PauseReason)
    case stopped

    public var isPaused: Bool {
        if case .paused = self {
            return true
        }
        return false
    }

    public var pauseReason: PauseReason? {
        if case .paused(let reason) = self {
            return reason
        }
        return nil
    }
}

public enum PauseReason: Sendable, Equatable, Hashable, Codable {
    case manualTakeover
    case modelChanged
    case visionUnsupported
    case modelUnavailable(ModelUnavailableReason)
    case authRequired
    case quotaOrRateLimited
    case protectedAppBlocked(appName: String)
    case permissionRevoked(PermissionKind)
    case networkError
    case speechAssetMissing(localeIdentifier: String)
    case targetAmbiguousOrStalled
}

public enum ModelUnavailableReason: String, Error, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case modelNotReady
    case appleIntelligenceNotEnabled
    case deviceNotEligible
    case runtimeMissingOrInvalid
}

public enum PermissionKind: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case screenRecording
    case accessibility
    case inputMonitoring
    case microphone

    public var displayName: String {
        switch self {
        case .screenRecording:
            return "Screen Recording"
        case .accessibility:
            return "Accessibility"
        case .inputMonitoring:
            return "Input Monitoring"
        case .microphone:
            return "Microphone"
        }
    }
}
