import Foundation

public enum ControlLabelText {
    /// Trims surrounding whitespace and strips one matching outer `[` `]` decoration pair
    /// plus inner padding spaces, leaving plain labels unchanged.
    public static func canonical(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2,
              trimmed.first == "[",
              trimmed.last == "]" else {
            return trimmed
        }

        var depth = 0
        let lastIndex = trimmed.index(before: trimmed.endIndex)
        var cursor = trimmed.startIndex
        while cursor < trimmed.endIndex {
            let ch = trimmed[cursor]
            if ch == "[" {
                depth += 1
            } else if ch == "]" {
                depth -= 1
                if depth == 0 && cursor < lastIndex {
                    return trimmed
                }
                if depth < 0 {
                    return trimmed
                }
            }
            cursor = trimmed.index(after: cursor)
        }

        guard depth == 0 else {
            return trimmed
        }

        let innerStart = trimmed.index(after: trimmed.startIndex)
        let inner = trimmed[innerStart..<lastIndex]
        return inner.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum InlineControlID: Sendable, Equatable, Hashable, Codable {
    case composer
    case modalityToggle(target: InputModality)
    case muteMic
    case unmuteMic
    case modelSelector
    case stopPink
    case stopInline
    case approveOnce
    case cancelReview
    case resume
    case resumeTaskOnlyMuted
    case selectModel
    case recheckReadiness
    case openSystemSettings
    case openPrivacySettings
    case signInOrUpdateKey
    case installSpeechPack
    case switchToTextCmdD

    public var label: String {
        let raw: String
        switch self {
        case .composer:
            raw = "Composer"
        case .modalityToggle(let target):
            switch target {
            case .voice:
                raw = "Voice Mode (\u{2318}D)"
            case .text:
                raw = "Text Mode (\u{2318}D)"
            }
        case .muteMic:
            raw = "Mute Mic"
        case .unmuteMic:
            raw = "Unmute Mic"
        case .modelSelector:
            raw = "Model"
        case .stopPink, .stopInline:
            raw = "Stop"
        case .approveOnce:
            raw = "Approve Once"
        case .cancelReview:
            raw = "Cancel"
        case .resume:
            raw = "Resume"
        case .resumeTaskOnlyMuted:
            raw = "Resume Task Only (Muted)"
        case .selectModel:
            raw = "Select Model\u{2026}"
        case .recheckReadiness:
            raw = "Re-check Readiness"
        case .openSystemSettings:
            raw = "Open System Settings"
        case .openPrivacySettings:
            raw = "Open Privacy Settings"
        case .signInOrUpdateKey:
            raw = "Sign In / Update Key\u{2026}"
        case .installSpeechPack:
            raw = "Install Speech Pack"
        case .switchToTextCmdD:
            raw = "Switch to Text (\u{2318}D)"
        }
        return ControlLabelText.canonical(raw)
    }

    public var usesPinkBorder: Bool {
        self == .stopPink
    }
}

public struct SessionStatePresentation: Sendable, Equatable, Hashable, Codable {
    public var hudPill: String
    public var inlineBannerTitle: String?
    public var controls: [InlineControlID]
    public var isMotorHeld: Bool

    public init(
        hudPill: String,
        inlineBannerTitle: String?,
        controls: [InlineControlID],
        isMotorHeld: Bool = false
    ) {
        self.hudPill = hudPill
        self.inlineBannerTitle = inlineBannerTitle
        self.controls = controls
        self.isMotorHeld = isMotorHeld
    }

    public var controlLabels: [String] {
        controls.map(\.label)
    }

    public static func resolve(
        for state: SessionState,
        modality: InputModality
    ) -> SessionStatePresentation {
        resolve(for: state, modality: modality, composerTyping: .inactive)
    }

    public static func resolve(
        for state: SessionState,
        modality: InputModality,
        composerTyping: ComposerTypingState
    ) -> SessionStatePresentation {
        let holdsMotor = (state == .acting) && composerTyping.holdsMotor

        switch state {
        case .idle:
            let toggleTarget: InputModality = (modality == .text) ? .voice : .text
            return SessionStatePresentation(
                hudPill: "Idle",
                inlineBannerTitle: nil,
                controls: [.composer, .modalityToggle(target: toggleTarget), .modelSelector],
                isMotorHeld: false
            )

        case .listening:
            return SessionStatePresentation(
                hudPill: "Listening",
                inlineBannerTitle: nil,
                controls: [.composer, .muteMic, .modalityToggle(target: .text), .modelSelector],
                isMotorHeld: false
            )

        case .muted:
            return SessionStatePresentation(
                hudPill: "Muted",
                inlineBannerTitle: nil,
                controls: [.composer, .unmuteMic, .modalityToggle(target: .text), .modelSelector],
                isMotorHeld: false
            )

        case .thinking:
            let controls: [InlineControlID] = (modality == .voice) ? [.stopPink, .muteMic] : [.stopPink]
            return SessionStatePresentation(
                hudPill: "Thinking",
                inlineBannerTitle: nil,
                controls: controls,
                isMotorHeld: false
            )

        case .acting:
            let controls: [InlineControlID] = (modality == .voice) ? [.stopPink, .muteMic] : [.stopPink]
            return SessionStatePresentation(
                hudPill: "Acting",
                inlineBannerTitle: nil,
                controls: controls,
                isMotorHeld: holdsMotor
            )

        case .awaitingApproval:
            return SessionStatePresentation(
                hudPill: "Review Required",
                inlineBannerTitle: "Confirm High-Consequence Action",
                controls: [.approveOnce, .cancelReview],
                isMotorHeld: false
            )

        case .paused(let reason):
            return resolvePaused(reason)

        case .stopped:
            let audioControl: InlineControlID = (modality == .voice)
                ? .unmuteMic
                : .modalityToggle(target: .voice)
            return SessionStatePresentation(
                hudPill: "Stopped",
                inlineBannerTitle: nil,
                controls: [.composer, audioControl, .modelSelector],
                isMotorHeld: false
            )
        }
    }

    private static func resolvePaused(_ reason: PauseReason) -> SessionStatePresentation {
        switch reason {
        case .manualTakeover:
            return SessionStatePresentation(
                hudPill: "Paused: Takeover",
                inlineBannerTitle: "Manual input detected \u{2014} task paused.",
                controls: [.resume, .stopInline]
            )

        case .modelChanged:
            return SessionStatePresentation(
                hudPill: "Paused: Model Changed",
                inlineBannerTitle: "Model changed \u{2014} review destination, then resume.",
                controls: [.resume, .stopInline]
            )

        case .visionUnsupported:
            return SessionStatePresentation(
                hudPill: "Paused: Vision Unsupported",
                inlineBannerTitle: "Selected Model Has No Image Input (Visual Step Blocked)",
                controls: [.selectModel, .stopInline]
            )

        case .modelUnavailable(let unavailableReason):
            switch unavailableReason {
            case .modelNotReady:
                return SessionStatePresentation(
                    hudPill: "Paused: Model Unavailable",
                    inlineBannerTitle: "Apple Foundation Model Not Ready (modelNotReady)",
                    controls: [.recheckReadiness, .selectModel]
                )
            case .appleIntelligenceNotEnabled:
                return SessionStatePresentation(
                    hudPill: "Paused: Model Unavailable",
                    inlineBannerTitle: "Apple Intelligence Disabled (appleIntelligenceNotEnabled)",
                    controls: [.openSystemSettings, .selectModel]
                )
            case .deviceNotEligible:
                return SessionStatePresentation(
                    hudPill: "Paused: Model Unavailable",
                    inlineBannerTitle: "Mac Not Eligible for On-Device Model (deviceNotEligible)",
                    controls: [.selectModel]
                )
            case .runtimeMissingOrInvalid:
                return SessionStatePresentation(
                    hudPill: "Paused: Model Unavailable",
                    inlineBannerTitle: "Selected Runtime Unavailable, Unsigned, or Uncontainable",
                    controls: [.recheckReadiness, .selectModel]
                )
            }

        case .authRequired:
            return SessionStatePresentation(
                hudPill: "Paused: Sign-In Required",
                inlineBannerTitle: "Authentication Required or Expired",
                controls: [.signInOrUpdateKey, .selectModel]
            )

        case .quotaOrRateLimited:
            return SessionStatePresentation(
                hudPill: "Paused: Limit Reached",
                inlineBannerTitle: "Rate or Plan Quota Limit Reached (Mic & Task Paused)",
                controls: [.resume, .resumeTaskOnlyMuted, .selectModel]
            )

        case .protectedAppBlocked(let appName):
            return SessionStatePresentation(
                hudPill: "Paused: App Protected",
                inlineBannerTitle: "Control Blocked for \(appName) (System & App Protection Override)",
                controls: [.openPrivacySettings, .resume, .stopInline]
            )

        case .permissionRevoked(let permission):
            return SessionStatePresentation(
                hudPill: "Paused: Permission Needed",
                inlineBannerTitle: "\(permission.displayName) Access Required",
                controls: [.openPrivacySettings, .resume]
            )

        case .networkError:
            return SessionStatePresentation(
                hudPill: "Paused: Network Error",
                inlineBannerTitle: "Connection Failed (No Fallback Performed)",
                controls: [.resume, .selectModel]
            )

        case .speechAssetMissing(let localeIdentifier):
            return SessionStatePresentation(
                hudPill: "Paused: Speech Pack Needed",
                inlineBannerTitle: "On-Device Speech Pack Required (\(localeIdentifier))",
                controls: [.installSpeechPack, .switchToTextCmdD]
            )

        case .targetAmbiguousOrStalled:
            return SessionStatePresentation(
                hudPill: "Paused: Needs Guidance",
                inlineBannerTitle: "Target Ambiguous or Unchanged After Retry",
                controls: [.resume, .selectModel, .stopInline]
            )
        }
    }
}
