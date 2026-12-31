import AppKit
import Foundation
import Observation
import SkydiveCore
import SwiftUI

public enum OnboardingAccessibilityID {
    public static let window = "onboarding.window"
    public static let root = "onboarding.root"
    public static let header = "onboarding.header"
    public static let headerTitle = "onboarding.header.title"
    public static let headerSubtitle = "onboarding.header.subtitle"
    public static let headerReadinessBadge = "onboarding.header.readinessBadge"
    public static let recheckReadinessButton = "onboarding.header.recheckReadinessButton"
    public static let checklist = "onboarding.checklist"

    public static let screenRecordingCard = "onboarding.item.screenRecording"
    public static let screenRecordingTitle = "onboarding.item.screenRecording.title"
    public static let screenRecordingBadge = "onboarding.item.screenRecording.badge"
    public static let screenRecordingGuidance = "onboarding.item.screenRecording.guidance"
    public static let screenRecordingDetailNote = "onboarding.item.screenRecording.detailNote"
    public static let screenRecordingDetailsButton = "onboarding.item.screenRecording.detailsButton"
    public static let screenRecordingOpenSettingsButton = "onboarding.item.screenRecording.openPrivacySettingsButton"

    public static let accessibilityCard = "onboarding.item.accessibility"
    public static let accessibilityTitle = "onboarding.item.accessibility.title"
    public static let accessibilityBadge = "onboarding.item.accessibility.badge"
    public static let accessibilityGuidance = "onboarding.item.accessibility.guidance"
    public static let accessibilityDetailNote = "onboarding.item.accessibility.detailNote"
    public static let accessibilityDetailsButton = "onboarding.item.accessibility.detailsButton"
    public static let accessibilityOpenSettingsButton = "onboarding.item.accessibility.openPrivacySettingsButton"

    public static let inputMonitoringCard = "onboarding.item.inputMonitoring"
    public static let inputMonitoringTitle = "onboarding.item.inputMonitoring.title"
    public static let inputMonitoringBadge = "onboarding.item.inputMonitoring.badge"
    public static let inputMonitoringGuidance = "onboarding.item.inputMonitoring.guidance"
    public static let inputMonitoringDetailNote = "onboarding.item.inputMonitoring.detailNote"
    public static let inputMonitoringDetailsButton = "onboarding.item.inputMonitoring.detailsButton"
    public static let inputMonitoringOpenSettingsButton = "onboarding.item.inputMonitoring.openPrivacySettingsButton"

    public static let voiceAndSpeechPacksCard = "onboarding.item.voiceAndSpeechPacks"
    public static let voiceAndSpeechPacksTitle = "onboarding.item.voiceAndSpeechPacks.title"
    public static let voiceAndSpeechPacksBadge = "onboarding.item.voiceAndSpeechPacks.badge"
    public static let voiceAndSpeechPacksGuidance = "onboarding.item.voiceAndSpeechPacks.guidance"
    public static let voiceAndSpeechPacksDetailNote = "onboarding.item.voiceAndSpeechPacks.detailNote"
    public static let voiceAndSpeechPacksDetailsButton = "onboarding.item.voiceAndSpeechPacks.detailsButton"
    public static let voiceAndSpeechPacksOpenSettingsButton = "onboarding.item.voiceAndSpeechPacks.openPrivacySettingsButton"
    public static let installSpeechPackButton = "onboarding.item.voiceAndSpeechPacks.installSpeechPackButton"
    public static let grantMicrophoneAccessButton = "onboarding.item.microphone.grantButton"

    public static let footer = "onboarding.footer"
    public static let footerDefaultModelNote = "onboarding.footer.defaultModelNote"
    public static let startWithTextOnlyButton = "onboarding.action.startWithTextOnly"

    public static func detailsButton(for id: OnboardingChecklistItemID) -> String {
        switch id {
        case .screenRecording:
            return screenRecordingDetailsButton
        case .accessibilityAndAppControl:
            return accessibilityDetailsButton
        case .inputMonitoring:
            return inputMonitoringDetailsButton
        case .voiceAndSpeechPacks:
            return voiceAndSpeechPacksDetailsButton
        }
    }

    public static func detailNote(for id: OnboardingChecklistItemID) -> String {
        switch id {
        case .screenRecording:
            return screenRecordingDetailNote
        case .accessibilityAndAppControl:
            return accessibilityDetailNote
        case .inputMonitoring:
            return inputMonitoringDetailNote
        case .voiceAndSpeechPacks:
            return voiceAndSpeechPacksDetailNote
        }
    }

    public static func speechLocaleChip(_ localeIdentifier: String) -> String {
        let canonical = SystemReadinessChecklistDescriptor.canonicalLocaleIdentifier(localeIdentifier)
        return "onboarding.item.voiceAndSpeechPacks.locale.\(canonical)"
    }

    public static func speechLocaleInstallButton(_ localeIdentifier: String) -> String {
        let canonical = SystemReadinessChecklistDescriptor.canonicalLocaleIdentifier(localeIdentifier)
        return "onboarding.item.voiceAndSpeechPacks.installButton.\(canonical)"
    }

    public static func speechLocaleInstallProgress(_ localeIdentifier: String) -> String {
        let canonical = SystemReadinessChecklistDescriptor.canonicalLocaleIdentifier(localeIdentifier)
        return "onboarding.item.voiceAndSpeechPacks.installProgress.\(canonical)"
    }
}

public enum OnboardingChecklistItemID: String, Sendable, Equatable, Hashable, CaseIterable {
    case screenRecording
    case accessibilityAndAppControl
    case inputMonitoring
    case voiceAndSpeechPacks
}

public enum OnboardingBadgeKind: String, Sendable, Equatable, Hashable {
    case granted
    case launchTCCDenied
    case optionalNotGranted
    case optionalNoMicrophone
    case speechPackNeeded
}

public struct OnboardingReadinessBadge: Sendable, Equatable {
    public let kind: OnboardingBadgeKind
    public let label: String
    public let tone: SkydiveButtonTone

    public init(
        kind: OnboardingBadgeKind,
        label: String,
        tone: SkydiveButtonTone
    ) {
        self.kind = kind
        self.label = label
        self.tone = tone
    }

    public var isLaunchTCCDenial: Bool {
        kind == .launchTCCDenied
    }
}

public struct OnboardingSpeechLocaleStatus: Sendable, Equatable, Hashable, Identifiable {
    public let localeIdentifier: String
    public let isSupported: Bool
    public let isInstalled: Bool
    public let isSelected: Bool
    public let installProgress: SpeechLocaleInstallProgress?

    public init(
        localeIdentifier: String,
        isSupported: Bool,
        isInstalled: Bool,
        isSelected: Bool,
        installProgress: SpeechLocaleInstallProgress? = nil
    ) {
        self.localeIdentifier = localeIdentifier
        self.isSupported = isSupported
        self.isInstalled = isInstalled
        self.isSelected = isSelected
        self.installProgress = installProgress
    }

    public var id: String {
        localeIdentifier
    }

    public var displayName: String {
        SystemReadinessChecklistDescriptor.displayName(forSpeechLocale: localeIdentifier)
    }

    public var installPhase: SpeechInstallPhase {
        if isInstalled {
            return .installed
        }
        return installProgress?.phase ?? .idle
    }

    public var isInstalling: Bool {
        !isInstalled && (installProgress?.phase == .downloading)
    }

    public var canInstall: Bool {
        !isInstalled && !isInstalling
    }

    public var installButtonLabel: String? {
        guard !isInstalled else {
            return nil
        }
        return SystemReadinessChecklistDescriptor.installSpeechPackLabel
    }

    public var installProgressLabel: String? {
        guard !isInstalled,
              let progress = installProgress,
              progress.phase == .downloading || progress.phase == .failed else {
            return nil
        }
        return progress.formattedStatusLabel
    }

    public var statusLabel: String {
        if isInstalled {
            return "Installed"
        }
        if let progress = installProgress {
            switch progress.phase {
            case .downloading:
                return "Downloading"
            case .failed:
                return "Install failed"
            case .installed:
                return "Installed"
            case .idle:
                break
            }
        }
        if isSupported {
            return "Not installed"
        }
        return "Unsupported"
    }

    public var chipLabel: String {
        "\(displayName) \u{00B7} \(statusLabel)"
    }

    public var accessibilityIdentifier: String {
        OnboardingAccessibilityID.speechLocaleChip(localeIdentifier)
    }

    public var installButtonAccessibilityIdentifier: String {
        OnboardingAccessibilityID.speechLocaleInstallButton(localeIdentifier)
    }

    public var installProgressAccessibilityIdentifier: String {
        OnboardingAccessibilityID.speechLocaleInstallProgress(localeIdentifier)
    }
}

public struct OnboardingChecklistItemDescriptor: Sendable, Equatable, Identifiable {
    public let id: OnboardingChecklistItemID
    public let stepNumber: Int
    public let permissionKind: PermissionKind
    public let title: String
    public let isOptional: Bool
    public let isPermissionGranted: Bool
    public let badge: OnboardingReadinessBadge
    public let summaryText: String
    public let detailNote: String
    public let openSettingsLabel: String
    public let settingsTarget: SettingsNavigationTarget
    public let speechLocaleStatuses: [OnboardingSpeechLocaleStatus]
    public let installSpeechPackLabel: String?
    public let isSelectedSpeechPackInstalling: Bool
    public let showsGrantMicrophoneAccessButton: Bool
    public let grantMicrophoneAccessLabel: String?
    public let cardAccessibilityIdentifier: String
    public let titleAccessibilityIdentifier: String
    public let badgeAccessibilityIdentifier: String
    public let guidanceAccessibilityIdentifier: String
    public let openSettingsAccessibilityIdentifier: String

    public init(
        id: OnboardingChecklistItemID,
        stepNumber: Int,
        permissionKind: PermissionKind,
        title: String,
        isOptional: Bool,
        isPermissionGranted: Bool,
        badge: OnboardingReadinessBadge,
        summaryText: String,
        detailNote: String,
        openSettingsLabel: String,
        settingsTarget: SettingsNavigationTarget,
        speechLocaleStatuses: [OnboardingSpeechLocaleStatus] = [],
        installSpeechPackLabel: String? = nil,
        isSelectedSpeechPackInstalling: Bool = false,
        showsGrantMicrophoneAccessButton: Bool = false,
        grantMicrophoneAccessLabel: String? = nil,
        cardAccessibilityIdentifier: String,
        titleAccessibilityIdentifier: String,
        badgeAccessibilityIdentifier: String,
        guidanceAccessibilityIdentifier: String,
        openSettingsAccessibilityIdentifier: String
    ) {
        self.id = id
        self.stepNumber = stepNumber
        self.permissionKind = permissionKind
        self.title = title
        self.isOptional = isOptional
        self.isPermissionGranted = isPermissionGranted
        self.badge = badge
        self.summaryText = summaryText
        self.detailNote = detailNote
        self.openSettingsLabel = openSettingsLabel
        self.settingsTarget = settingsTarget
        self.speechLocaleStatuses = speechLocaleStatuses
        self.installSpeechPackLabel = installSpeechPackLabel
        self.isSelectedSpeechPackInstalling = isSelectedSpeechPackInstalling
        self.showsGrantMicrophoneAccessButton = showsGrantMicrophoneAccessButton
        self.grantMicrophoneAccessLabel = grantMicrophoneAccessLabel
        self.cardAccessibilityIdentifier = cardAccessibilityIdentifier
        self.titleAccessibilityIdentifier = titleAccessibilityIdentifier
        self.badgeAccessibilityIdentifier = badgeAccessibilityIdentifier
        self.guidanceAccessibilityIdentifier = guidanceAccessibilityIdentifier
        self.openSettingsAccessibilityIdentifier = openSettingsAccessibilityIdentifier
    }

    public var requirementLabel: String {
        isOptional ? "Optional" : "Required"
    }

    public var numberedHeadingText: String {
        "\(stepNumber). \(title)"
    }

    public var combinedGuidanceText: String {
        "\(summaryText) \(detailNote)"
    }

    public var cardAccessibilityLabel: String {
        "\(numberedHeadingText), \(requirementLabel.lowercased()) \u{2014} \(badge.label)"
    }

    public var detailsButtonAccessibilityIdentifier: String {
        OnboardingAccessibilityID.detailsButton(for: id)
    }

    public var detailNoteAccessibilityIdentifier: String {
        OnboardingAccessibilityID.detailNote(for: id)
    }

    public var hasActiveSpeechPackProgress: Bool {
        speechLocaleStatuses.contains { $0.installProgressLabel != nil }
    }

    public func showsOpenSettingsButton(isExpanded: Bool) -> Bool {
        !isPermissionGranted
    }

    public func showsSpeechPackControls(isExpanded: Bool) -> Bool {
        !speechLocaleStatuses.isEmpty
    }

    public func visibleGuidanceText(isExpanded: Bool) -> String {
        isExpanded ? combinedGuidanceText : summaryText
    }

    public static func detailsToggleLabel(isExpanded: Bool) -> String {
        isExpanded
            ? SystemReadinessChecklistDescriptor.hideDetailsLabel
            : SystemReadinessChecklistDescriptor.showDetailsLabel
    }
}

@MainActor
@Observable
public final class OnboardingChecklistViewState {
    public var expandedItemIDs: Set<OnboardingChecklistItemID>

    public init(expandedItemIDs: Set<OnboardingChecklistItemID> = []) {
        self.expandedItemIDs = expandedItemIDs
    }

    public func isExpanded(_ id: OnboardingChecklistItemID) -> Bool {
        expandedItemIDs.contains(id)
    }

    public func setExpanded(_ expanded: Bool, for id: OnboardingChecklistItemID) {
        if expanded {
            expandedItemIDs.insert(id)
        } else {
            expandedItemIDs.remove(id)
        }
    }

    public func toggleDetails(for id: OnboardingChecklistItemID) {
        if expandedItemIDs.contains(id) {
            expandedItemIDs.remove(id)
        } else {
            expandedItemIDs.insert(id)
        }
    }
}

public struct SystemReadinessChecklistDescriptor: Sendable, Equatable {
    public static let titleText = "Set Up Skydive"
    public static let subtitleText =
        "Allow screen and app access so Skydive can see and help on your Mac."
    public static let startWithTextOnlyLabel = ControlLabelText.canonical("Start with Text Only")
    public static let recheckReadinessLabel = InlineControlID.recheckReadiness.label
    public static let openPrivacySettingsLabel = InlineControlID.openPrivacySettings.label
    public static let installSpeechPackLabel = InlineControlID.installSpeechPack.label
    public static let grantMicrophoneAccessLabel = ControlLabelText.canonical("Grant Microphone Access")
    public static let showDetailsLabel = ControlLabelText.canonical("Details")
    public static let hideDetailsLabel = ControlLabelText.canonical("Hide Details")
    public static let defaultSpeechLocales: [String] = ["ja_JP", "en_US"]

    public static let screenRecordingDragGuidance =
        "Screen capture stays on this Mac. If Skydive does not appear in Privacy & Security, drag Skydive.app from Finder into the Screen Recording list."
    public static let macOS273ProtectionNote =
        "On macOS 27.3 and later, System & App Protection Override may ask once the first time Skydive controls a new app."
    public static let inputMonitoringEscDisclosure =
        "Pressing Esc\u{00D7}2 while another app is focused requires Input Monitoring. Moving the mouse for manual mouse takeover or clicking HUD Stop always works without it."
    public static let staleGrantGuidance =
        "Already switched on but still reported missing? Turn the switch off and back on (or remove and re-add Skydive) after the prompt appears: rebuilding an ad-hoc app changes its signature, so the old switch no longer covers this build."
    public static let defaultModelOutOfBoxNote =
        "Starts with Apple Foundation Models on this Mac and never switches to the cloud automatically."

    public let headerTitle: String
    public let headerSubtitle: String
    public let headerReadinessBadgeLabel: String
    public let headerReadinessTone: SkydiveButtonTone
    public let recheckReadinessLabel: String
    public let inlineBanner: SessionStateBannerDescriptor?
    public let items: [OnboardingChecklistItemDescriptor]
    public let hasAudioInputDevice: Bool
    public let selectedSpeechLocale: String
    public let isSelectedSpeechLocaleInstalled: Bool
    public let areCoreRequiredPermissionsGranted: Bool
    public let deniedLaunchRequiredPermissions: [PermissionKind]
    public let footerDefaultModelNote: String
    public let startWithTextOnlyLabel: String
    public let isStartWithTextOnlyEnabled: Bool
    public let microphoneAuthorizationState: MicrophoneAuthorizationState
    public let showsGrantMicrophoneAccessButton: Bool

    public func item(_ id: OnboardingChecklistItemID) -> OnboardingChecklistItemDescriptor? {
        items.first { $0.id == id }
    }

    public static func canonicalLocaleIdentifier(_ identifier: String) -> String {
        identifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "_")
    }

    public static func displayName(forSpeechLocale identifier: String) -> String {
        let canonical = canonicalLocaleIdentifier(identifier)
        let normalized = canonical.lowercased()
        if normalized == "ja_jp" || normalized == "ja" || normalized.hasPrefix("ja_") {
            return "Japanese"
        }
        if normalized == "en_us" || normalized == "en" || normalized.hasPrefix("en_") {
            return "English"
        }
        let languageCode = String(canonical.split(separator: "_").first ?? Substring(canonical))
        if let localized = Locale(identifier: "en").localizedString(forLanguageCode: languageCode),
           !localized.isEmpty {
            return localized
        }
        return canonical
    }

    public static func containsLocale(_ requested: String, in locales: Set<String>) -> Bool {
        if locales.contains(requested) {
            return true
        }
        let normalizedTarget = canonicalLocaleIdentifier(requested).lowercased()
        guard !normalizedTarget.isEmpty else {
            return false
        }
        return locales.contains { candidate in
            canonicalLocaleIdentifier(candidate).lowercased() == normalizedTarget
        }
    }

    public static func resolve(
        permissionStatuses: [PermissionKind: Bool],
        hasAudioInputDevice: Bool,
        supportedSpeechLocales: Set<String>,
        installedSpeechLocales: Set<String>,
        selectedSpeechLocale: String,
        sessionState: SessionState = .idle,
        inputModality: InputModality = .text,
        quotaOrLimitNotice: String? = nil,
        microphoneAuthorizationState: MicrophoneAuthorizationState? = nil,
        speechPackInstallProgressByLocale: [String: SpeechLocaleInstallProgress] = [:]
    ) -> SystemReadinessChecklistDescriptor {
        let isScreenRecordingGranted = permissionStatuses[.screenRecording] ?? false
        let isAccessibilityGranted = permissionStatuses[.accessibility] ?? false
        let isInputMonitoringGranted = permissionStatuses[.inputMonitoring] ?? false
        let isMicrophoneGranted = permissionStatuses[.microphone] ?? false
        let resolvedMicAuthState: MicrophoneAuthorizationState =
            microphoneAuthorizationState ?? (isMicrophoneGranted ? .authorized : .denied)
        let showsGrantButton = (resolvedMicAuthState == .notDetermined)

        var deniedRequired: [PermissionKind] = []
        if !isScreenRecordingGranted {
            deniedRequired.append(.screenRecording)
        }
        if !isAccessibilityGranted {
            deniedRequired.append(.accessibility)
        }
        let coreReady = deniedRequired.isEmpty

        let headerBadgeLabel: String
        let headerTone: SkydiveButtonTone
        if coreReady {
            headerBadgeLabel = "All set"
            headerTone = .activeCyan
        } else if deniedRequired.count == 2 {
            headerBadgeLabel = "2 permissions needed"
            headerTone = .amber
        } else {
            headerBadgeLabel = "1 permission needed"
            headerTone = .amber
        }

        // 1. Screen Recording (Required)
        let screenRecordingBadge = isScreenRecordingGranted
            ? OnboardingReadinessBadge(
                kind: .granted,
                label: "Ready",
                tone: .activeCyan
            )
            : OnboardingReadinessBadge(
                kind: .launchTCCDenied,
                label: "Needs permission",
                tone: .amber
            )

        let screenRecordingItem = OnboardingChecklistItemDescriptor(
            id: .screenRecording,
            stepNumber: 1,
            permissionKind: .screenRecording,
            title: "Screen Recording",
            isOptional: false,
            isPermissionGranted: isScreenRecordingGranted,
            badge: screenRecordingBadge,
            summaryText: "Lets Skydive see the active window when you ask for help.",
            detailNote: "\(screenRecordingDragGuidance) \(staleGrantGuidance)",
            openSettingsLabel: openPrivacySettingsLabel,
            settingsTarget: .permission(.screenRecording),
            cardAccessibilityIdentifier: OnboardingAccessibilityID.screenRecordingCard,
            titleAccessibilityIdentifier: OnboardingAccessibilityID.screenRecordingTitle,
            badgeAccessibilityIdentifier: OnboardingAccessibilityID.screenRecordingBadge,
            guidanceAccessibilityIdentifier: OnboardingAccessibilityID.screenRecordingGuidance,
            openSettingsAccessibilityIdentifier: OnboardingAccessibilityID.screenRecordingOpenSettingsButton
        )

        // 2. Accessibility & App Control (Required)
        let accessibilityBadge = isAccessibilityGranted
            ? OnboardingReadinessBadge(
                kind: .granted,
                label: "Ready",
                tone: .activeCyan
            )
            : OnboardingReadinessBadge(
                kind: .launchTCCDenied,
                label: "Needs permission",
                tone: .amber
            )

        let accessibilityItem = OnboardingChecklistItemDescriptor(
            id: .accessibilityAndAppControl,
            stepNumber: 2,
            permissionKind: .accessibility,
            title: "Accessibility & App Control",
            isOptional: false,
            isPermissionGranted: isAccessibilityGranted,
            badge: accessibilityBadge,
            summaryText: "Lets Skydive read controls and click or type on your behalf.",
            detailNote: "\(macOS273ProtectionNote) \(staleGrantGuidance)",
            openSettingsLabel: openPrivacySettingsLabel,
            settingsTarget: .permission(.accessibility),
            cardAccessibilityIdentifier: OnboardingAccessibilityID.accessibilityCard,
            titleAccessibilityIdentifier: OnboardingAccessibilityID.accessibilityTitle,
            badgeAccessibilityIdentifier: OnboardingAccessibilityID.accessibilityBadge,
            guidanceAccessibilityIdentifier: OnboardingAccessibilityID.accessibilityGuidance,
            openSettingsAccessibilityIdentifier: OnboardingAccessibilityID.accessibilityOpenSettingsButton
        )

        // 3. Input Monitoring (Optional)
        let inputMonitoringBadge = isInputMonitoringGranted
            ? OnboardingReadinessBadge(
                kind: .granted,
                label: "Ready",
                tone: .activeCyan
            )
            : OnboardingReadinessBadge(
                kind: .optionalNotGranted,
                label: "Not granted",
                tone: .neutral
            )

        let inputMonitoringItem = OnboardingChecklistItemDescriptor(
            id: .inputMonitoring,
            stepNumber: 3,
            permissionKind: .inputMonitoring,
            title: "Input Monitoring",
            isOptional: true,
            isPermissionGranted: isInputMonitoringGranted,
            badge: inputMonitoringBadge,
            summaryText: "Optional shortcut support for stopping tasks from the keyboard in any app.",
            detailNote: "\(inputMonitoringEscDisclosure) \(staleGrantGuidance)",
            openSettingsLabel: openPrivacySettingsLabel,
            settingsTarget: .permission(.inputMonitoring),
            cardAccessibilityIdentifier: OnboardingAccessibilityID.inputMonitoringCard,
            titleAccessibilityIdentifier: OnboardingAccessibilityID.inputMonitoringTitle,
            badgeAccessibilityIdentifier: OnboardingAccessibilityID.inputMonitoringBadge,
            guidanceAccessibilityIdentifier: OnboardingAccessibilityID.inputMonitoringGuidance,
            openSettingsAccessibilityIdentifier: OnboardingAccessibilityID.inputMonitoringOpenSettingsButton
        )

        // 4. Voice & On-Device Speech Packs (Optional)
        let normalizedSelected = canonicalLocaleIdentifier(selectedSpeechLocale)
        let resolvedSelectedLocale = normalizedSelected.isEmpty ? "ja_JP" : normalizedSelected
        let selectedInstalled = containsLocale(resolvedSelectedLocale, in: installedSpeechLocales)
        let selectedLocaleName = displayName(forSpeechLocale: resolvedSelectedLocale)

        var orderedLocales = defaultSpeechLocales
        if !orderedLocales.contains(where: { $0.caseInsensitiveCompare(resolvedSelectedLocale) == .orderedSame }) {
            orderedLocales.append(resolvedSelectedLocale)
        }

        let localeStatuses: [OnboardingSpeechLocaleStatus] = orderedLocales.map { locale in
            let canonicalLocale = canonicalLocaleIdentifier(locale)
            let installed = containsLocale(locale, in: installedSpeechLocales)
            let supported = installed
                || supportedSpeechLocales.isEmpty
                || containsLocale(locale, in: supportedSpeechLocales)
            let isCurrent = (canonicalLocale.caseInsensitiveCompare(resolvedSelectedLocale) == .orderedSame)
            let progress = findInstallProgress(for: locale, in: speechPackInstallProgressByLocale)
            return OnboardingSpeechLocaleStatus(
                localeIdentifier: canonicalLocale,
                isSupported: supported,
                isInstalled: installed,
                isSelected: isCurrent,
                installProgress: progress
            )
        }
        let isSelectedInstalling = localeStatuses.first(where: { $0.isSelected })?.isInstalling ?? false

        let voiceBadge: OnboardingReadinessBadge
        if !hasAudioInputDevice {
            voiceBadge = OnboardingReadinessBadge(
                kind: .optionalNoMicrophone,
                label: "No microphone",
                tone: .neutral
            )
        } else if !isMicrophoneGranted {
            voiceBadge = OnboardingReadinessBadge(
                kind: .optionalNotGranted,
                label: "Needs microphone",
                tone: .neutral
            )
        } else if !selectedInstalled {
            voiceBadge = OnboardingReadinessBadge(
                kind: .speechPackNeeded,
                label: "Speech pack needed",
                tone: .amber
            )
        } else {
            voiceBadge = OnboardingReadinessBadge(
                kind: .granted,
                label: "Ready",
                tone: .activeCyan
            )
        }

        let micHardwareDetail: String
        if !hasAudioInputDevice {
            micHardwareDetail =
                "No microphone detected. Use \(startWithTextOnlyLabel) to work from the keyboard without audio input."
        } else if !isMicrophoneGranted {
            micHardwareDetail =
                "Microphone detected, permission not granted. Voice input stays off while Text Mode works normally."
        } else if !selectedInstalled {
            micHardwareDetail =
                "Microphone is ready. Install the \(selectedLocaleName) speech pack for voice input, or continue in Text Mode."
        } else {
            micHardwareDetail =
                "Microphone and the \(selectedLocaleName) speech pack are ready for on-device voice input."
        }

        let voiceItem = OnboardingChecklistItemDescriptor(
            id: .voiceAndSpeechPacks,
            stepNumber: 4,
            permissionKind: .microphone,
            title: "Voice & On-Device Speech Packs",
            isOptional: true,
            isPermissionGranted: isMicrophoneGranted,
            badge: voiceBadge,
            summaryText: "Optional spoken commands recognized on this Mac.",
            detailNote: micHardwareDetail,
            openSettingsLabel: openPrivacySettingsLabel,
            settingsTarget: .permission(.microphone),
            speechLocaleStatuses: localeStatuses,
            installSpeechPackLabel: selectedInstalled ? nil : installSpeechPackLabel,
            isSelectedSpeechPackInstalling: isSelectedInstalling,
            showsGrantMicrophoneAccessButton: showsGrantButton,
            grantMicrophoneAccessLabel: showsGrantButton ? grantMicrophoneAccessLabel : nil,
            cardAccessibilityIdentifier: OnboardingAccessibilityID.voiceAndSpeechPacksCard,
            titleAccessibilityIdentifier: OnboardingAccessibilityID.voiceAndSpeechPacksTitle,
            badgeAccessibilityIdentifier: OnboardingAccessibilityID.voiceAndSpeechPacksBadge,
            guidanceAccessibilityIdentifier: OnboardingAccessibilityID.voiceAndSpeechPacksGuidance,
            openSettingsAccessibilityIdentifier: OnboardingAccessibilityID.voiceAndSpeechPacksOpenSettingsButton
        )

        let banner = SessionStateBannerDescriptor.resolve(
            for: sessionState,
            modality: inputModality,
            quotaOrLimitNotice: quotaOrLimitNotice
        )

        return SystemReadinessChecklistDescriptor(
            headerTitle: titleText,
            headerSubtitle: subtitleText,
            headerReadinessBadgeLabel: headerBadgeLabel,
            headerReadinessTone: headerTone,
            recheckReadinessLabel: recheckReadinessLabel,
            inlineBanner: banner,
            items: [
                screenRecordingItem,
                accessibilityItem,
                inputMonitoringItem,
                voiceItem
            ],
            hasAudioInputDevice: hasAudioInputDevice,
            selectedSpeechLocale: resolvedSelectedLocale,
            isSelectedSpeechLocaleInstalled: selectedInstalled,
            areCoreRequiredPermissionsGranted: coreReady,
            deniedLaunchRequiredPermissions: deniedRequired,
            footerDefaultModelNote: defaultModelOutOfBoxNote,
            startWithTextOnlyLabel: startWithTextOnlyLabel,
            isStartWithTextOnlyEnabled: true,
            microphoneAuthorizationState: resolvedMicAuthState,
            showsGrantMicrophoneAccessButton: showsGrantButton
        )
    }

    private static func findInstallProgress(
        for locale: String,
        in progressMap: [String: SpeechLocaleInstallProgress]
    ) -> SpeechLocaleInstallProgress? {
        if let direct = progressMap[locale] {
            return direct
        }
        let needle = canonicalLocaleIdentifier(locale).lowercased()
        return progressMap.first {
            canonicalLocaleIdentifier($0.key).lowercased() == needle
        }?.value
    }

    @MainActor
    public static func resolve(from coordinator: any SessionCoordinating) -> SystemReadinessChecklistDescriptor {
        resolve(
            permissionStatuses: coordinator.permissionStatuses,
            hasAudioInputDevice: coordinator.hasAudioInputDevice,
            supportedSpeechLocales: coordinator.supportedSpeechLocales,
            installedSpeechLocales: coordinator.installedSpeechLocales,
            selectedSpeechLocale: coordinator.selectedSpeechLocale,
            sessionState: coordinator.sessionState,
            inputModality: coordinator.inputModality,
            quotaOrLimitNotice: coordinator.lastQuotaOrLimitNotice,
            microphoneAuthorizationState: coordinator.microphoneAuthorizationState,
            speechPackInstallProgressByLocale: coordinator.speechPackInstallProgressByLocale
        )
    }
}

public struct OnboardingPrimaryButtonStyle: ButtonStyle {
    public let theme: SkydiveTheme
    public let isEnabled: Bool
    public let isFocused: Bool
    public let reduceMotionOverride: Bool?

    public init(
        theme: SkydiveTheme,
        isEnabled: Bool = true,
        isFocused: Bool = false,
        reduceMotionOverride: Bool? = nil
    ) {
        self.theme = theme
        self.isEnabled = isEnabled
        self.isFocused = isFocused
        self.reduceMotionOverride = reduceMotionOverride
    }

    public func makeBody(configuration: Configuration) -> some View {
        OnboardingPrimaryButtonBody(
            configuration: configuration,
            theme: theme,
            isEnabled: isEnabled,
            isFocused: isFocused,
            reduceMotionOverride: reduceMotionOverride
        )
    }
}

private struct OnboardingPrimaryButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let theme: SkydiveTheme
    let isEnabled: Bool
    let isFocused: Bool
    let reduceMotionOverride: Bool?

    private var reduceMotion: Bool {
        reduceMotionOverride ?? SkydiveTheme.isSystemReduceMotionEnabled
    }

    private var backgroundToken: SkydiveColorToken {
        guard isEnabled else {
            return theme.surfaceElevated
        }
        return configuration.isPressed ? theme.surfaceElevated : theme.accentCyan
    }

    private var foregroundToken: SkydiveColorToken {
        guard isEnabled else {
            return theme.inkSecondary
        }
        return configuration.isPressed ? theme.accentCyan : theme.surfacePrimary
    }

    private var borderToken: SkydiveColorToken {
        isEnabled ? theme.accentCyan : theme.border
    }

    var body: some View {
        configuration.label
            .foregroundStyle(foregroundToken.color)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(backgroundToken.color)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(borderToken.color, lineWidth: 1.5)
            )
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            theme.focusRing.color,
                            lineWidth: SkydiveTheme.focusRingWidthPt
                        )
                        .padding(-3)
                }
            }
            .tint(theme.focusRing.color)
            .animation(SkydiveTheme.transitionAnimation(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

private struct OnboardingDisclosureButtonStyle: ButtonStyle {
    let theme: SkydiveTheme
    let isExpanded: Bool
    let isFocused: Bool
    let reduceMotionOverride: Bool?

    private var reduceMotion: Bool {
        reduceMotionOverride ?? SkydiveTheme.isSystemReduceMotionEnabled
    }

    func makeBody(configuration: Configuration) -> some View {
        let foregroundToken = (isExpanded || configuration.isPressed) ? theme.inkPrimary : theme.inkSecondary
        let backgroundToken = configuration.isPressed ? theme.surfacePrimary : theme.surfaceElevated

        return configuration.label
            .foregroundStyle(foregroundToken.color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(backgroundToken.color)
            )
            .overlay {
                if isExpanded || configuration.isPressed {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(theme.border.color, lineWidth: 1)
                }
            }
            .overlay {
                if isFocused {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            theme.focusRing.color,
                            lineWidth: SkydiveTheme.focusRingWidthPt
                        )
                        .padding(-2)
                }
            }
            .tint(theme.focusRing.color)
            .animation(SkydiveTheme.transitionAnimation(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

@MainActor
public struct SystemReadinessChecklistView: View {
    private let coordinator: any SessionCoordinating
    private let viewState: OnboardingChecklistViewState
    private let effectiveAppearanceOverride: NSAppearance?
    private let onDidStartWithTextOnly: (() -> Void)?

    public init(
        coordinator: any SessionCoordinating,
        viewState: OnboardingChecklistViewState = OnboardingChecklistViewState(),
        effectiveAppearanceOverride: NSAppearance? = nil,
        onDidStartWithTextOnly: (() -> Void)? = nil
    ) {
        self.coordinator = coordinator
        self.viewState = viewState
        self.effectiveAppearanceOverride = effectiveAppearanceOverride
        self.onDidStartWithTextOnly = onDidStartWithTextOnly
    }

    public var body: some View {
        let theme = SkydiveTheme.resolveForAppAppearance(
            appearanceMode: coordinator.appearanceMode,
            effectiveAppearance: effectiveAppearanceOverride ?? NSApp?.effectiveAppearance
        )
        let descriptor = SystemReadinessChecklistDescriptor.resolve(from: coordinator)

        VStack(alignment: .leading, spacing: 14) {
            headerSection(descriptor: descriptor, theme: theme)

            if let banner = descriptor.inlineBanner {
                SessionStateBannerView(
                    descriptor: banner,
                    theme: theme,
                    onSelectControl: { control in
                        coordinator.handleInlineControl(control)
                    }
                )
            }

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(descriptor.items) { item in
                        checklistItemCard(item: item, descriptor: descriptor, theme: theme)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(OnboardingAccessibilityID.checklist)

            footerSection(descriptor: descriptor, theme: theme)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .frame(minWidth: 560, idealWidth: 660, minHeight: 500)
        .background(theme.surfacePrimary.color)
        .background(
            onboardingAXBridge
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
        .overlay(
            Rectangle()
                .strokeBorder(theme.border.color, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(OnboardingAccessibilityID.root)
    }

    private var onboardingAXBridge: SkydiveAXBridgeRepresentable {
        let activeCoordinator = coordinator
        let state = viewState
        let startCallback = onDidStartWithTextOnly
        return SkydiveAXBridgeRepresentable {
            let liveDescriptor = SystemReadinessChecklistDescriptor.resolve(from: activeCoordinator)
            let expandedSnapshot = state.expandedItemIDs

            let headerGroup = SkydiveAXGroupNode(
                identifier: OnboardingAccessibilityID.header,
                label: liveDescriptor.headerTitle,
                children: [
                    SkydiveAXTextNode(
                        identifier: OnboardingAccessibilityID.headerTitle,
                        text: liveDescriptor.headerTitle
                    ),
                    SkydiveAXTextNode(
                        identifier: OnboardingAccessibilityID.headerReadinessBadge,
                        text: liveDescriptor.headerReadinessBadgeLabel
                    ),
                    SkydiveAXButtonNode(
                        identifier: OnboardingAccessibilityID.recheckReadinessButton,
                        label: liveDescriptor.recheckReadinessLabel,
                        actionHandler: {
                            activeCoordinator.refreshSystemReadiness()
                        }
                    ),
                    SkydiveAXTextNode(
                        identifier: OnboardingAccessibilityID.headerSubtitle,
                        text: liveDescriptor.headerSubtitle
                    )
                ]
            )

            var rootChildren: [NSView] = [headerGroup]

            if let banner = liveDescriptor.inlineBanner {
                var bannerChildren: [NSView] = [
                    SkydiveAXTextNode(identifier: "banner.title", text: banner.title)
                ]
                if let detail = banner.detailNotice {
                    bannerChildren.append(
                        SkydiveAXTextNode(identifier: "banner.detailNotice", text: detail)
                    )
                }
                for (idx, control) in banner.controls.enumerated() {
                    bannerChildren.append(
                        SkydiveAXButtonNode(
                            identifier: "hud.stateBanner.control.\(idx)",
                            label: control.label,
                            actionHandler: {
                                activeCoordinator.handleInlineControl(control)
                            }
                        )
                    )
                }
                rootChildren.append(
                    SkydiveAXGroupNode(
                        identifier: "hud.stateBanner",
                        label: banner.title,
                        children: bannerChildren
                    )
                )
            }

            var itemCards: [NSView] = []
            for item in liveDescriptor.items {
                let itemID = item.id
                let isExpanded = expandedSnapshot.contains(itemID)
                var cardChildren: [NSView] = [
                    SkydiveAXTextNode(
                        identifier: item.titleAccessibilityIdentifier,
                        text: item.title
                    ),
                    SkydiveAXTextNode(
                        identifier: item.badgeAccessibilityIdentifier,
                        text: item.badge.label
                    ),
                    SkydiveAXTextNode(
                        identifier: item.guidanceAccessibilityIdentifier,
                        text: item.visibleGuidanceText(isExpanded: isExpanded)
                    ),
                    SkydiveAXButtonNode(
                        identifier: item.detailsButtonAccessibilityIdentifier,
                        label: OnboardingChecklistItemDescriptor.detailsToggleLabel(isExpanded: isExpanded),
                        actionHandler: {
                            state.toggleDetails(for: itemID)
                        }
                    )
                ]

                if isExpanded {
                    cardChildren.append(
                        SkydiveAXTextNode(
                            identifier: item.detailNoteAccessibilityIdentifier,
                            text: item.detailNote
                        )
                    )
                }

                if item.showsGrantMicrophoneAccessButton, let grantLabel = item.grantMicrophoneAccessLabel {
                    cardChildren.append(
                        SkydiveAXButtonNode(
                            identifier: OnboardingAccessibilityID.grantMicrophoneAccessButton,
                            label: grantLabel,
                            actionHandler: {
                                Task { @MainActor in
                                    _ = await activeCoordinator.requestMicrophonePermissionIfNotDetermined()
                                }
                            }
                        )
                    )
                }

                if item.showsSpeechPackControls(isExpanded: isExpanded) {
                    for localeStatus in item.speechLocaleStatuses {
                        let localeID = localeStatus.localeIdentifier
                        cardChildren.append(
                            SkydiveAXButtonNode(
                                identifier: localeStatus.accessibilityIdentifier,
                                label: localeStatus.chipLabel,
                                actionHandler: {
                                    activeCoordinator.setSelectedSpeechLocale(localeID)
                                }
                            )
                        )
                        if let progressLabel = localeStatus.installProgressLabel {
                            cardChildren.append(
                                SkydiveAXTextNode(
                                    identifier: localeStatus.installProgressAccessibilityIdentifier,
                                    text: progressLabel
                                )
                            )
                        }
                    }

                    if let installLabel = item.installSpeechPackLabel {
                        let isInstalling = item.isSelectedSpeechPackInstalling
                        let selectedLocale = liveDescriptor.selectedSpeechLocale
                        cardChildren.append(
                            SkydiveAXButtonNode(
                                identifier: OnboardingAccessibilityID.installSpeechPackButton,
                                label: installLabel,
                                isEnabledFlag: !isInstalling,
                                actionHandler: {
                                    guard !isInstalling else { return }
                                    activeCoordinator.requestSpeechPackInstall(locale: selectedLocale)
                                }
                            )
                        )
                    }
                }

                if item.showsOpenSettingsButton(isExpanded: isExpanded) {
                    let target = item.settingsTarget
                    cardChildren.append(
                        SkydiveAXButtonNode(
                            identifier: item.openSettingsAccessibilityIdentifier,
                            label: item.openSettingsLabel,
                            actionHandler: {
                                activeCoordinator.openPrivacyOrSystemSettings(for: target)
                            }
                        )
                    )
                }

                itemCards.append(
                    SkydiveAXGroupNode(
                        identifier: item.cardAccessibilityIdentifier,
                        label: item.cardAccessibilityLabel,
                        children: cardChildren
                    )
                )
            }

            rootChildren.append(
                SkydiveAXGroupNode(
                    identifier: OnboardingAccessibilityID.checklist,
                    role: .scrollArea,
                    label: "Checklist Items",
                    children: itemCards
                )
            )

            let startEnabled = liveDescriptor.isStartWithTextOnlyEnabled
            let footerGroup = SkydiveAXGroupNode(
                identifier: OnboardingAccessibilityID.footer,
                label: "Onboarding Footer",
                children: [
                    SkydiveAXTextNode(
                        identifier: OnboardingAccessibilityID.footerDefaultModelNote,
                        text: liveDescriptor.footerDefaultModelNote
                    ),
                    SkydiveAXButtonNode(
                        identifier: OnboardingAccessibilityID.startWithTextOnlyButton,
                        label: liveDescriptor.startWithTextOnlyLabel,
                        isEnabledFlag: startEnabled,
                        actionHandler: {
                            guard startEnabled else { return }
                            activeCoordinator.startWithTextOnly()
                            startCallback?()
                        }
                    )
                ]
            )
            rootChildren.append(footerGroup)

            let rootGroup = SkydiveAXGroupNode(
                identifier: OnboardingAccessibilityID.root,
                label: liveDescriptor.headerTitle,
                children: rootChildren
            )
            let expandedSig = expandedSnapshot.map(\.rawValue).sorted().joined(separator: ",")
            return ("onboarding|\(String(describing: liveDescriptor))|\(expandedSig)", [rootGroup])
        }
    }

    private func headerSection(
        descriptor: SystemReadinessChecklistDescriptor,
        theme: SkydiveTheme
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                Text(descriptor.headerTitle)
                    .font(FontLoader.bodyFont(size: 18, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)
                    .accessibilityLabel(descriptor.headerTitle)
                    .accessibilityIdentifier(OnboardingAccessibilityID.headerTitle)

                Spacer(minLength: 8)

                readinessBadgeChip(
                    label: descriptor.headerReadinessBadgeLabel,
                    tone: descriptor.headerReadinessTone,
                    theme: theme,
                    accessibilityIdentifier: OnboardingAccessibilityID.headerReadinessBadge
                )

                Button {
                    coordinator.refreshSystemReadiness()
                } label: {
                    Text(descriptor.recheckReadinessLabel)
                        .font(FontLoader.bodyFont(size: 12, weight: .medium))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: .neutral,
                        cornerRadius: 6,
                        horizontalPadding: 10,
                        verticalPadding: 5
                    )
                )
                .accessibilityLabel(descriptor.recheckReadinessLabel)
                .accessibilityIdentifier(OnboardingAccessibilityID.recheckReadinessButton)
            }

            Text(descriptor.headerSubtitle)
                .font(FontLoader.bodyFont(size: 13, weight: .regular))
                .foregroundStyle(theme.inkSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(descriptor.headerSubtitle)
                .accessibilityIdentifier(OnboardingAccessibilityID.headerSubtitle)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(OnboardingAccessibilityID.header)
    }

    private func checklistItemCard(
        item: OnboardingChecklistItemDescriptor,
        descriptor: SystemReadinessChecklistDescriptor,
        theme: SkydiveTheme
    ) -> some View {
        let isExpanded = viewState.isExpanded(item.id)
        let cardBorderToken = item.badge.isLaunchTCCDenial ? theme.accentAmber : theme.border
        let showsOpenSettings = item.showsOpenSettingsButton(isExpanded: isExpanded)
        let showsSpeechControls = item.showsSpeechPackControls(isExpanded: isExpanded)
        let visibleGuidance = item.visibleGuidanceText(isExpanded: isExpanded)
        let detailsLabel = OnboardingChecklistItemDescriptor.detailsToggleLabel(isExpanded: isExpanded)
        let reduceMotion = SkydiveTheme.isSystemReduceMotionEnabled

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text("\(item.stepNumber).")
                    .font(FontLoader.monoFont(size: 12))
                    .foregroundStyle(theme.inkSecondary.color)
                    .accessibilityHidden(true)

                Text(item.title)
                    .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)
                    .accessibilityLabel(item.title)
                    .accessibilityIdentifier(item.titleAccessibilityIdentifier)

                if item.isOptional {
                    Text(item.requirementLabel)
                        .font(FontLoader.bodyFont(size: 11, weight: .regular))
                        .foregroundStyle(theme.inkSecondary.color)
                        .accessibilityHidden(true)
                }

                Spacer(minLength: 8)

                readinessBadgeChip(
                    label: item.badge.label,
                    tone: item.badge.tone,
                    theme: theme,
                    accessibilityIdentifier: item.badgeAccessibilityIdentifier
                )
            }

            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(item.summaryText)
                    .font(FontLoader.bodyFont(size: 12, weight: .regular))
                    .foregroundStyle(theme.inkSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .ignore)
                    .accessibilityAddTraits(.isStaticText)
                    .accessibilityLabel(visibleGuidance)
                    .accessibilityValue(visibleGuidance)
                    .accessibilityIdentifier(item.guidanceAccessibilityIdentifier)

                Spacer(minLength: 6)

                Button {
                    if let anim = SkydiveTheme.transitionAnimation(reduceMotion: reduceMotion) {
                        withAnimation(anim) {
                            viewState.toggleDetails(for: item.id)
                        }
                    } else {
                        viewState.toggleDetails(for: item.id)
                    }
                } label: {
                    Text(detailsLabel)
                        .font(FontLoader.bodyFont(size: 11, weight: .medium))
                }
                .buttonStyle(
                    OnboardingDisclosureButtonStyle(
                        theme: theme,
                        isExpanded: isExpanded,
                        isFocused: false,
                        reduceMotionOverride: nil
                    )
                )
                .accessibilityLabel(detailsLabel)
                .accessibilityIdentifier(item.detailsButtonAccessibilityIdentifier)
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    Rectangle()
                        .fill(theme.border.color)
                        .frame(height: 1)
                        .accessibilityHidden(true)

                    Text(item.detailNote)
                        .font(FontLoader.bodyFont(size: 11, weight: .regular))
                        .foregroundStyle(theme.inkSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(item.detailNote)
                        .accessibilityValue(item.detailNote)
                        .accessibilityIdentifier(item.detailNoteAccessibilityIdentifier)
                }
            }

            if showsSpeechControls {
                speechLocaleRow(
                    item: item,
                    selectedSpeechLocale: descriptor.selectedSpeechLocale,
                    theme: theme
                )
            }

            if item.showsGrantMicrophoneAccessButton || showsOpenSettings {
                HStack(spacing: 8) {
                    if item.showsGrantMicrophoneAccessButton, let grantLabel = item.grantMicrophoneAccessLabel {
                        let targetCoordinator = coordinator
                        Button {
                            Task { @MainActor in
                                _ = await targetCoordinator.requestMicrophonePermissionIfNotDetermined()
                            }
                        } label: {
                            Text(grantLabel)
                                .font(FontLoader.bodyFont(size: 12, weight: .medium))
                        }
                        .buttonStyle(
                            SkydiveHUDButtonStyle(
                                theme: theme,
                                tone: .neutral,
                                cornerRadius: 6,
                                horizontalPadding: 10,
                                verticalPadding: 5
                            )
                        )
                        .accessibilityLabel(grantLabel)
                        .accessibilityIdentifier(OnboardingAccessibilityID.grantMicrophoneAccessButton)
                    }

                    if showsOpenSettings {
                        Button {
                            coordinator.openPrivacyOrSystemSettings(for: item.settingsTarget)
                        } label: {
                            Text(item.openSettingsLabel)
                                .font(FontLoader.bodyFont(size: 12, weight: .medium))
                        }
                        .buttonStyle(
                            SkydiveHUDButtonStyle(
                                theme: theme,
                                tone: item.badge.isLaunchTCCDenial ? .amber : .neutral,
                                cornerRadius: 6,
                                horizontalPadding: 10,
                                verticalPadding: 5
                            )
                        )
                        .accessibilityLabel(item.openSettingsLabel)
                        .accessibilityIdentifier(item.openSettingsAccessibilityIdentifier)
                    }

                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfaceElevated.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(cardBorderToken.color, lineWidth: item.badge.isLaunchTCCDenial ? 1.5 : 1.0)
        )
        .animation(SkydiveTheme.transitionAnimation(reduceMotion: reduceMotion), value: isExpanded)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(item.cardAccessibilityIdentifier)
    }

    private func speechLocaleRow(
        item: OnboardingChecklistItemDescriptor,
        selectedSpeechLocale: String,
        theme: SkydiveTheme
    ) -> some View {
        let selectedFailed = item.speechLocaleStatuses.first(where: { $0.isSelected })?.installPhase == .failed

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Language:")
                    .font(FontLoader.bodyFont(size: 11, weight: .medium))
                    .foregroundStyle(theme.inkSecondary.color)

                ForEach(item.speechLocaleStatuses) { localeStatus in
                    let chipTone: SkydiveButtonTone = localeStatus.isSelected
                        ? (localeStatus.isInstalled ? .activeCyan : (localeStatus.installPhase == .failed ? .pinkStop : .amber))
                        : .neutral

                    Button {
                        coordinator.setSelectedSpeechLocale(localeStatus.localeIdentifier)
                    } label: {
                        Text(localeStatus.chipLabel)
                            .font(FontLoader.bodyFont(size: 11, weight: localeStatus.isSelected ? .semiBold : .regular))
                    }
                    .buttonStyle(
                        SkydiveHUDButtonStyle(
                            theme: theme,
                            tone: chipTone,
                            cornerRadius: 5,
                            horizontalPadding: 8,
                            verticalPadding: 4
                        )
                    )
                    .accessibilityLabel(localeStatus.chipLabel)
                    .accessibilityIdentifier(localeStatus.accessibilityIdentifier)
                }

                if let installLabel = item.installSpeechPackLabel {
                    Button {
                        guard !item.isSelectedSpeechPackInstalling else {
                            return
                        }
                        coordinator.requestSpeechPackInstall(locale: selectedSpeechLocale)
                    } label: {
                        Text(installLabel)
                            .font(FontLoader.bodyFont(size: 11, weight: .medium))
                    }
                    .buttonStyle(
                        SkydiveHUDButtonStyle(
                            theme: theme,
                            tone: selectedFailed ? .pinkStop : .neutral,
                            isEnabled: !item.isSelectedSpeechPackInstalling,
                            cornerRadius: 5,
                            horizontalPadding: 8,
                            verticalPadding: 4
                        )
                    )
                    .disabled(item.isSelectedSpeechPackInstalling)
                    .accessibilityLabel(installLabel)
                    .accessibilityIdentifier(OnboardingAccessibilityID.installSpeechPackButton)
                }

                Spacer(minLength: 0)
            }

            ForEach(item.speechLocaleStatuses) { localeStatus in
                if let progressLabel = localeStatus.installProgressLabel {
                    VStack(alignment: .leading, spacing: 3) {
                        if localeStatus.installPhase == .downloading, let progress = localeStatus.installProgress {
                            GeometryReader { proxy in
                                ZStack(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                                        .fill(theme.surfacePrimary.color)
                                        .frame(height: 4)

                                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                                        .fill(theme.accentCyan.color)
                                        .frame(
                                            width: max(0, proxy.size.width * min(1.0, max(0.0, progress.fractionCompleted))),
                                            height: 4
                                        )
                                }
                            }
                            .frame(height: 4)
                        }

                        Text(progressLabel)
                            .font(FontLoader.monoFont(size: 10))
                            .foregroundStyle(
                                localeStatus.installPhase == .failed
                                    ? theme.accentPink.color
                                    : theme.accentCyan.color
                            )
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel(progressLabel)
                            .accessibilityValue(progressLabel)
                            .accessibilityIdentifier(localeStatus.installProgressAccessibilityIdentifier)
                    }
                }
            }
        }
    }

    private func footerSection(
        descriptor: SystemReadinessChecklistDescriptor,
        theme: SkydiveTheme
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Rectangle()
                .fill(theme.border.color)
                .frame(height: 1)
                .accessibilityHidden(true)

            HStack(alignment: .center, spacing: 16) {
                Text(descriptor.footerDefaultModelNote)
                    .font(FontLoader.bodyFont(size: 12, weight: .regular))
                    .foregroundStyle(theme.inkSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(descriptor.footerDefaultModelNote)
                    .accessibilityIdentifier(OnboardingAccessibilityID.footerDefaultModelNote)

                Spacer(minLength: 8)

                Button {
                    coordinator.startWithTextOnly()
                    onDidStartWithTextOnly?()
                } label: {
                    Text(descriptor.startWithTextOnlyLabel)
                        .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                }
                .buttonStyle(
                    OnboardingPrimaryButtonStyle(
                        theme: theme,
                        isEnabled: descriptor.isStartWithTextOnlyEnabled
                    )
                )
                .keyboardShortcut(.defaultAction)
                .disabled(!descriptor.isStartWithTextOnlyEnabled)
                .accessibilityLabel(descriptor.startWithTextOnlyLabel)
                .accessibilityIdentifier(OnboardingAccessibilityID.startWithTextOnlyButton)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(OnboardingAccessibilityID.footer)
    }

    private func readinessBadgeChip(
        label: String,
        tone: SkydiveButtonTone,
        theme: SkydiveTheme,
        accessibilityIdentifier: String
    ) -> some View {
        let accent = badgeForegroundToken(for: tone, theme: theme)
        let border = borderColorToken(for: tone, theme: theme)

        return HStack(spacing: 6) {
            Circle()
                .fill(accent.color)
                .frame(width: 6, height: 6)

            Text(label)
                .font(FontLoader.bodyFont(size: 11, weight: .medium))
                .foregroundStyle(accent.color)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(theme.surfacePrimary.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(border.color, lineWidth: 1)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(label)
        .accessibilityValue(label)
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    private func badgeForegroundToken(for tone: SkydiveButtonTone, theme: SkydiveTheme) -> SkydiveColorToken {
        switch tone {
        case .activeCyan:
            return theme.accentCyan
        case .amber:
            return theme.accentAmber
        case .pinkStop:
            return theme.accentPink
        case .neutral:
            return theme.inkSecondary
        }
    }

    private func borderColorToken(for tone: SkydiveButtonTone, theme: SkydiveTheme) -> SkydiveColorToken {
        switch tone {
        case .activeCyan:
            return theme.accentCyan
        case .amber:
            return theme.accentAmber
        case .pinkStop:
            return theme.accentPink
        case .neutral:
            return theme.border
        }
    }
}
