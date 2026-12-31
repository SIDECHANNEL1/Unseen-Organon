import Foundation
import SkydiveCore
import SkydiveOrchestrator

public enum ModelPickerAvailabilityTone: String, Sendable, Equatable, Hashable {
    case ready
    case caution
    case neutral
    case unavailable
}

/// Calm, non-modal availability summary for a single Model Picker row.
///
/// Blocking states reuse canonical labels from `SessionStatePresentation` so
/// Model Picker rows and the HUD banner never diverge or imply silent fallbacks.
public struct ModelPickerAvailabilityDescriptor: Sendable, Equatable {
    public let badgeLabel: String
    public let detailMessage: String?
    public let tone: ModelPickerAvailabilityTone
    public let showsNoFallbackNote: Bool

    public init(
        badgeLabel: String,
        detailMessage: String? = nil,
        tone: ModelPickerAvailabilityTone,
        showsNoFallbackNote: Bool = false
    ) {
        self.badgeLabel = badgeLabel
        self.detailMessage = detailMessage
        self.tone = tone
        self.showsNoFallbackNote = showsNoFallbackNote
    }

    public static let unchecked = ModelPickerAvailabilityDescriptor(
        badgeLabel: "Not Checked",
        detailMessage: nil,
        tone: .neutral,
        showsNoFallbackNote: false
    )

    public var isAvailable: Bool {
        tone == .ready
    }

    public var isBlockingUnavailable: Bool {
        tone == .unavailable
    }

    public static func resolveForAppleFM(
        isSelected: Bool,
        sessionState: SessionState
    ) -> ModelPickerAvailabilityDescriptor {
        guard isSelected else {
            return ModelPickerAvailabilityDescriptor(
                badgeLabel: "On-Device",
                detailMessage: nil,
                tone: .neutral,
                showsNoFallbackNote: false
            )
        }

        if let pausedDescriptor = resolveBlockingPausedState(sessionState) {
            return pausedDescriptor
        }

        return ModelPickerAvailabilityDescriptor(
            badgeLabel: "Active",
            detailMessage: nil,
            tone: .ready,
            showsNoFallbackNote: false
        )
    }

    public static func resolveForEndpoint(
        configuration: EndpointConfiguration,
        isSelected: Bool,
        sessionState: SessionState,
        ollamaLocality: OllamaLocalityStatus?,
        requiresExternalRouteAcknowledgement: Bool,
        probeResult: ConnectionProbeResult?
    ) -> ModelPickerAvailabilityDescriptor {
        if isSelected, let pausedDescriptor = resolveBlockingPausedState(sessionState) {
            return pausedDescriptor
        }

        if requiresExternalRouteAcknowledgement {
            return ModelPickerAvailabilityDescriptor(
                badgeLabel: "Ack Required",
                detailMessage: ollamaLocality?.badgeLabel,
                tone: .caution,
                showsNoFallbackNote: false
            )
        }

        if let probeResult {
            if probeResult.reachable {
                return ModelPickerAvailabilityDescriptor(
                    badgeLabel: "Available",
                    detailMessage: nil,
                    tone: .ready,
                    showsNoFallbackNote: false
                )
            }
            let trimmedError = probeResult.errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ModelPickerAvailabilityDescriptor(
                badgeLabel: "Unavailable",
                detailMessage: (trimmedError?.isEmpty == false) ? trimmedError : "Connection probe failed.",
                tone: .unavailable,
                showsNoFallbackNote: true
            )
        }

        if let setupNotice = configurationSetupNotice(for: configuration) {
            return ModelPickerAvailabilityDescriptor(
                badgeLabel: "Setup Required",
                detailMessage: setupNotice,
                tone: .caution,
                showsNoFallbackNote: false
            )
        }

        return .unchecked
    }

    private static func resolveBlockingPausedState(
        _ sessionState: SessionState
    ) -> ModelPickerAvailabilityDescriptor? {
        guard case .paused(let reason) = sessionState else {
            return nil
        }

        switch reason {
        case .modelUnavailable,
             .authRequired,
             .quotaOrRateLimited,
             .networkError,
             .visionUnsupported:
            let presentation = SessionStatePresentation.resolve(for: sessionState, modality: .text)
            return ModelPickerAvailabilityDescriptor(
                badgeLabel: presentation.hudPill,
                detailMessage: presentation.inlineBannerTitle,
                tone: .unavailable,
                showsNoFallbackNote: true
            )

        case .modelChanged:
            let presentation = SessionStatePresentation.resolve(for: sessionState, modality: .text)
            return ModelPickerAvailabilityDescriptor(
                badgeLabel: presentation.hudPill,
                detailMessage: presentation.inlineBannerTitle,
                tone: .caution,
                showsNoFallbackNote: false
            )

        case .manualTakeover,
             .protectedAppBlocked,
             .permissionRevoked,
             .speechAssetMissing,
             .targetAmbiguousOrStalled:
            return nil
        }
    }

    private static func configurationSetupNotice(
        for configuration: EndpointConfiguration
    ) -> String? {
        if configuration.preset == .geminiVertexADC {
            let projectID = (configuration.vertexProjectID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let location = (configuration.vertexLocation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if projectID.isEmpty || location.isEmpty {
                return "Enter Vertex Project ID and Location before activating."
            }
        } else if !configuration.preset.requiresEmptyBaseURL && configuration.canonicalOrigin == nil {
            return "Enter a valid http:// or https:// base URL before activating."
        } else if !configuration.preset.requiresEmptyBaseURL
            && configuration.preset != .openCodeCLI
            && configuration.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter a model identifier before activating."
        }

        return ModelSwitchController.validateEndpointConfigurationErrorDescription(configuration)
    }
}
