import Foundation
import SkydiveCore
import SwiftUI

public struct PermissionReadinessRowDescriptor: Sendable, Equatable, Identifiable {
    public let kind: PermissionKind
    public let title: String
    public let isGranted: Bool
    public let isOptional: Bool
    public let statusBadgeLabel: String
    public let guidanceNote: String
    public let openSettingsButtonLabel: String
    public let showsGrantMicrophoneAccessButton: Bool
    public let grantMicrophoneAccessButtonLabel: String?

    public var id: PermissionKind {
        kind
    }

    public init(
        kind: PermissionKind,
        title: String,
        isGranted: Bool,
        isOptional: Bool,
        statusBadgeLabel: String,
        guidanceNote: String,
        openSettingsButtonLabel: String,
        showsGrantMicrophoneAccessButton: Bool = false,
        grantMicrophoneAccessButtonLabel: String? = nil
    ) {
        self.kind = kind
        self.title = title
        self.isGranted = isGranted
        self.isOptional = isOptional
        self.statusBadgeLabel = statusBadgeLabel
        self.guidanceNote = guidanceNote
        self.openSettingsButtonLabel = openSettingsButtonLabel
        self.showsGrantMicrophoneAccessButton = showsGrantMicrophoneAccessButton
        self.grantMicrophoneAccessButtonLabel = grantMicrophoneAccessButtonLabel
    }
}

public struct SpeechLocalePackRowDescriptor: Sendable, Equatable, Identifiable {
    public let localeIdentifier: String
    public let isSupported: Bool
    public let isInstalled: Bool
    public let isSelected: Bool
    public let statusBadgeLabel: String
    public let installButtonLabel: String?
    public let installProgress: SpeechLocaleInstallProgress?
    public let installPhase: SpeechInstallPhase
    public let isInstalling: Bool
    public let isInstallButtonEnabled: Bool
    public let installProgressLabel: String?
    public let installErrorDetail: String?

    public var id: String {
        localeIdentifier
    }

    public init(
        localeIdentifier: String,
        isSupported: Bool,
        isInstalled: Bool,
        isSelected: Bool,
        statusBadgeLabel: String,
        installButtonLabel: String?,
        installProgress: SpeechLocaleInstallProgress? = nil,
        installPhase: SpeechInstallPhase = .idle,
        isInstalling: Bool = false,
        isInstallButtonEnabled: Bool = true,
        installProgressLabel: String? = nil,
        installErrorDetail: String? = nil
    ) {
        self.localeIdentifier = localeIdentifier
        self.isSupported = isSupported
        self.isInstalled = isInstalled
        self.isSelected = isSelected
        self.statusBadgeLabel = statusBadgeLabel
        self.installButtonLabel = installButtonLabel
        self.installProgress = installProgress
        self.installPhase = installPhase
        self.isInstalling = isInstalling
        self.isInstallButtonEnabled = isInstallButtonEnabled
        self.installProgressLabel = installProgressLabel
        self.installErrorDetail = installErrorDetail
    }
}

public struct PermissionsSettingsTabDescriptor: Sendable, Equatable {
    public static let tabTitle = SettingsTabID.permissionsAndReadiness.title
    public static let openPrivacySettingsLabel = InlineControlID.openPrivacySettings.label
    public static let recheckReadinessLabel = InlineControlID.recheckReadiness.label
    public static let installSpeechPackLabel = InlineControlID.installSpeechPack.label
    public static let grantMicrophoneAccessLabel = ControlLabelText.canonical("Grant Microphone Access")
    public static let useLocaleButtonLabel = ControlLabelText.canonical("Use Locale")

    public let permissionRows: [PermissionReadinessRowDescriptor]
    public let hasAudioInputDevice: Bool
    public let audioInputHardwareLabel: String
    public let speechLocaleRows: [SpeechLocalePackRowDescriptor]
    public let recheckButtonLabel: String
    public let microphoneAuthorizationState: MicrophoneAuthorizationState
    public let showsGrantMicrophoneAccessButton: Bool
    public let grantMicrophoneAccessButtonLabel: String?

    public init(
        permissionRows: [PermissionReadinessRowDescriptor],
        hasAudioInputDevice: Bool,
        audioInputHardwareLabel: String,
        speechLocaleRows: [SpeechLocalePackRowDescriptor],
        recheckButtonLabel: String,
        microphoneAuthorizationState: MicrophoneAuthorizationState = .authorized,
        showsGrantMicrophoneAccessButton: Bool = false,
        grantMicrophoneAccessButtonLabel: String? = nil
    ) {
        self.permissionRows = permissionRows
        self.hasAudioInputDevice = hasAudioInputDevice
        self.audioInputHardwareLabel = audioInputHardwareLabel
        self.speechLocaleRows = speechLocaleRows
        self.recheckButtonLabel = recheckButtonLabel
        self.microphoneAuthorizationState = microphoneAuthorizationState
        self.showsGrantMicrophoneAccessButton = showsGrantMicrophoneAccessButton
        self.grantMicrophoneAccessButtonLabel = grantMicrophoneAccessButtonLabel
    }

    @MainActor
    public static func resolve(from coordinator: any SessionCoordinating) -> PermissionsSettingsTabDescriptor {
        resolve(
            permissionStatuses: coordinator.permissionStatuses,
            hasAudioInputDevice: coordinator.hasAudioInputDevice,
            supportedSpeechLocales: coordinator.supportedSpeechLocales,
            installedSpeechLocales: coordinator.installedSpeechLocales,
            selectedSpeechLocale: coordinator.selectedSpeechLocale,
            microphoneAuthorizationState: coordinator.microphoneAuthorizationState,
            speechPackInstallProgressByLocale: coordinator.speechPackInstallProgressByLocale
        )
    }

    public static func resolve(
        permissionStatuses: [PermissionKind: Bool],
        hasAudioInputDevice: Bool,
        supportedSpeechLocales: Set<String>,
        installedSpeechLocales: Set<String>,
        selectedSpeechLocale: String,
        microphoneAuthorizationState: MicrophoneAuthorizationState? = nil,
        speechPackInstallProgressByLocale: [String: SpeechLocaleInstallProgress] = [:]
    ) -> PermissionsSettingsTabDescriptor {
        let resolvedMicAuthState: MicrophoneAuthorizationState =
            microphoneAuthorizationState
            ?? ((permissionStatuses[.microphone] ?? false) ? .authorized : .denied)
        let showsGrantButton = (resolvedMicAuthState == .notDetermined)

        let permissionRows: [PermissionReadinessRowDescriptor] = PermissionKind.allCases.map { kind in
            let granted = permissionStatuses[kind] ?? false
            let isOptional = (kind == .inputMonitoring || kind == .microphone)
            let badge: String
            if granted {
                badge = "Granted"
            } else if isOptional {
                badge = "Optional — Not Granted"
            } else {
                badge = "Required — Not Granted"
            }

            let guidance: String
            switch kind {
            case .screenRecording:
                guidance = "Required for screen inspection and visual ROI grounding. If Skydive is absent from the macOS list, drag Skydive.app into System Settings -> Privacy & Security -> Screen Recording."
            case .accessibility:
                guidance = "Required for AX tree grounding and assistive action execution. On macOS 27.3+, per-app System & App Protection Override may also prompt per target app (pausing cleanly in Paused: App Protected if denied)."
            case .inputMonitoring:
                guidance = "Optional — enables local-only global Esc×2 stop detection and cross-app physical keyboard takeover while another app is focused. Mouse takeover and HUD Stop work without Input Monitoring."
            case .microphone:
                guidance = "Optional — enables 100% on-device SpeechTranscriber voice input. Text Mode works immediately with zero microphones granted."
            }

            let showMicGrant = (kind == .microphone) && showsGrantButton

            return PermissionReadinessRowDescriptor(
                kind: kind,
                title: kind.displayName,
                isGranted: granted,
                isOptional: isOptional,
                statusBadgeLabel: badge,
                guidanceNote: guidance,
                openSettingsButtonLabel: openPrivacySettingsLabel,
                showsGrantMicrophoneAccessButton: showMicGrant,
                grantMicrophoneAccessButtonLabel: showMicGrant ? grantMicrophoneAccessLabel : nil
            )
        }

        let canonicalDefaultLocales = ["ja_JP", "en_US"]
        var orderedLocales: [String] = canonicalDefaultLocales
        for rawLocale in supportedSpeechLocales.sorted() {
            if !containsNormalizedLocale(rawLocale, in: orderedLocales) {
                orderedLocales.append(rawLocale)
            }
        }

        let localeRows: [SpeechLocalePackRowDescriptor] = orderedLocales.map { locale in
            let canonicalLocale = canonicalLocaleIdentifier(locale)
            let installed = containsNormalizedLocale(locale, in: installedSpeechLocales)
            let supported = installed || supportedSpeechLocales.isEmpty || containsNormalizedLocale(locale, in: supportedSpeechLocales)
            let selected = normalizedLocaleTag(locale) == normalizedLocaleTag(selectedSpeechLocale)
            let matchedProgress = findInstallProgress(for: locale, in: speechPackInstallProgressByLocale)

            let statusLabel: String
            let installButtonLabel: String?
            let installPhase: SpeechInstallPhase
            let isInstalling: Bool
            let isInstallButtonEnabled: Bool
            let installProgressLabel: String?
            let installErrorDetail: String?

            if installed {
                statusLabel = "Installed (On-Device)"
                installButtonLabel = nil
                installPhase = .installed
                isInstalling = false
                isInstallButtonEnabled = false
                installProgressLabel = nil
                installErrorDetail = nil
            } else if let progress = matchedProgress, progress.phase == .downloading {
                statusLabel = progress.formattedStatusLabel
                installButtonLabel = installSpeechPackLabel
                installPhase = .downloading
                isInstalling = true
                isInstallButtonEnabled = false
                installProgressLabel = progress.formattedStatusLabel
                installErrorDetail = nil
            } else if let progress = matchedProgress, progress.phase == .failed {
                statusLabel = progress.formattedStatusLabel
                installButtonLabel = installSpeechPackLabel
                installPhase = .failed
                isInstalling = false
                isInstallButtonEnabled = true
                installProgressLabel = progress.formattedStatusLabel
                installErrorDetail = progress.errorDescription
            } else {
                statusLabel = supported ? "Not Installed" : "Unsupported on Host"
                installButtonLabel = installSpeechPackLabel
                installPhase = .idle
                isInstalling = false
                isInstallButtonEnabled = true
                installProgressLabel = nil
                installErrorDetail = nil
            }

            return SpeechLocalePackRowDescriptor(
                localeIdentifier: canonicalLocale,
                isSupported: supported,
                isInstalled: installed,
                isSelected: selected,
                statusBadgeLabel: statusLabel,
                installButtonLabel: installButtonLabel,
                installProgress: matchedProgress,
                installPhase: installPhase,
                isInstalling: isInstalling,
                isInstallButtonEnabled: isInstallButtonEnabled,
                installProgressLabel: installProgressLabel,
                installErrorDetail: installErrorDetail
            )
        }

        let hardwareLabel = hasAudioInputDevice
            ? "Audio Input Device Detected"
            : "No Audio Input Device Detected (Text Mode Available)"

        return PermissionsSettingsTabDescriptor(
            permissionRows: permissionRows,
            hasAudioInputDevice: hasAudioInputDevice,
            audioInputHardwareLabel: hardwareLabel,
            speechLocaleRows: localeRows,
            recheckButtonLabel: recheckReadinessLabel,
            microphoneAuthorizationState: resolvedMicAuthState,
            showsGrantMicrophoneAccessButton: showsGrantButton,
            grantMicrophoneAccessButtonLabel: showsGrantButton ? grantMicrophoneAccessLabel : nil
        )
    }

    public static func canonicalLocaleIdentifier(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "_")
    }

    private static func normalizedLocaleTag(_ raw: String) -> String {
        canonicalLocaleIdentifier(raw).lowercased()
    }

    private static func containsNormalizedLocale<C: Collection>(
        _ target: String,
        in collection: C
    ) -> Bool where C.Element == String {
        let needle = normalizedLocaleTag(target)
        return collection.contains { normalizedLocaleTag($0) == needle }
    }

    private static func findInstallProgress(
        for locale: String,
        in progressMap: [String: SpeechLocaleInstallProgress]
    ) -> SpeechLocaleInstallProgress? {
        if let direct = progressMap[locale] {
            return direct
        }
        let needle = normalizedLocaleTag(locale)
        return progressMap.first { normalizedLocaleTag($0.key) == needle }?.value
    }
}

@MainActor
public struct PermissionsSettingsTabView: View {
    private let coordinator: any SessionCoordinating
    private let theme: SkydiveTheme

    public init(
        coordinator: any SessionCoordinating,
        theme: SkydiveTheme = .dark
    ) {
        self.coordinator = coordinator
        self.theme = theme
    }

    public var body: some View {
        let descriptor = PermissionsSettingsTabDescriptor.resolve(from: coordinator)

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("macOS Privacy Permissions & Readiness")
                            .font(FontLoader.bodyFont(size: 14, weight: .semiBold))
                            .foregroundStyle(theme.inkPrimary.color)

                        Text("All screen, AX, OCR, speech, and HID checks execute locally on this Mac.")
                            .font(FontLoader.bodyFont(size: 11, weight: .regular))
                            .foregroundStyle(theme.inkSecondary.color)
                    }

                    Spacer()

                    Button {
                        coordinator.refreshSystemReadiness()
                    } label: {
                        Text(descriptor.recheckButtonLabel)
                            .font(FontLoader.monoFont(size: 11))
                    }
                    .buttonStyle(
                        SkydiveHUDButtonStyle(
                            theme: theme,
                            tone: .activeCyan,
                            cornerRadius: 5,
                            horizontalPadding: 8,
                            verticalPadding: 4
                        )
                    )
                    .accessibilityIdentifier("settings.permissions.recheckButton")
                }

                VStack(alignment: .leading, spacing: 10) {
                    ForEach(descriptor.permissionRows) { row in
                        permissionCard(row: row)
                    }
                }

                speechPacksSection(descriptor: descriptor)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(theme.surfacePrimary.color)
        .background(
            permissionsAXBridge
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.tabContent.permissionsAndReadiness")
    }

    private var permissionsAXBridge: SkydiveAXBridgeRepresentable {
        let activeCoordinator = coordinator
        return SkydiveAXBridgeRepresentable {
            let liveDescriptor = PermissionsSettingsTabDescriptor.resolve(from: activeCoordinator)
            var rootChildren: [NSView] = [
                SkydiveAXButtonNode(
                    identifier: "settings.permissions.recheckButton",
                    label: liveDescriptor.recheckButtonLabel,
                    actionHandler: {
                        activeCoordinator.refreshSystemReadiness()
                    }
                ),
                SkydiveAXTextNode(
                    identifier: "settings.permissions.audioHardwareStatus",
                    text: liveDescriptor.audioInputHardwareLabel
                )
            ]

            for row in liveDescriptor.permissionRows {
                var rowChildren: [NSView] = [
                    SkydiveAXTextNode(
                        identifier: "settings.permissions.badge.\(row.kind.rawValue)",
                        text: row.statusBadgeLabel
                    )
                ]
                if row.showsGrantMicrophoneAccessButton, let grantLabel = row.grantMicrophoneAccessButtonLabel {
                    rowChildren.append(
                        SkydiveAXButtonNode(
                            identifier: "settings.permissions.grantMicrophoneAccess",
                            label: grantLabel,
                            actionHandler: {
                                Task { @MainActor in
                                    _ = await activeCoordinator.requestMicrophonePermissionIfNotDetermined()
                                }
                            }
                        )
                    )
                }
                let kind = row.kind
                rowChildren.append(
                    SkydiveAXButtonNode(
                        identifier: "settings.permissions.open.\(kind.rawValue)",
                        label: row.openSettingsButtonLabel,
                        actionHandler: {
                            activeCoordinator.openPrivacyOrSystemSettings(for: .permission(kind))
                        }
                    )
                )
                rootChildren.append(
                    SkydiveAXGroupNode(
                        identifier: "settings.permissions.row.\(kind.rawValue)",
                        label: row.title,
                        children: rowChildren
                    )
                )
            }

            for localeRow in liveDescriptor.speechLocaleRows {
                let canonicalLocale = PermissionsSettingsTabDescriptor.canonicalLocaleIdentifier(localeRow.localeIdentifier)
                if !localeRow.isSelected {
                    rootChildren.append(
                        SkydiveAXButtonNode(
                            identifier: "settings.permissions.selectLocale.\(canonicalLocale)",
                            label: PermissionsSettingsTabDescriptor.useLocaleButtonLabel,
                            actionHandler: {
                                activeCoordinator.setSelectedSpeechLocale(canonicalLocale)
                            }
                        )
                    )
                }
                if let installLabel = localeRow.installButtonLabel {
                    let isEnabled = localeRow.isInstallButtonEnabled
                    rootChildren.append(
                        SkydiveAXButtonNode(
                            identifier: "settings.permissions.installSpeechPack.\(canonicalLocale)",
                            label: installLabel,
                            isEnabledFlag: isEnabled,
                            actionHandler: {
                                guard isEnabled else { return }
                                activeCoordinator.requestSpeechPackInstall(locale: canonicalLocale)
                            }
                        )
                    )
                }
                if let progressLabel = localeRow.installProgressLabel {
                    rootChildren.append(
                        SkydiveAXTextNode(
                            identifier: "settings.permissions.installProgress.\(canonicalLocale)",
                            text: progressLabel
                        )
                    )
                }
            }

            let rootGroup = SkydiveAXGroupNode(
                identifier: "settings.tabContent.permissionsAndReadiness",
                label: "Permissions & Readiness",
                children: rootChildren
            )
            return ("permissions|\(String(describing: liveDescriptor))", [rootGroup])
        }
    }

    private func permissionCard(row: PermissionReadinessRowDescriptor) -> some View {
        let badgeTone = row.isGranted
            ? theme.accentCyan
            : (row.isOptional ? theme.inkSecondary : theme.accentAmber)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(badgeTone.color)
                    .frame(width: 7, height: 7)

                Text(row.title)
                    .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)

                Text(row.statusBadgeLabel)
                    .font(FontLoader.monoFont(size: 10))
                    .foregroundStyle(badgeTone.color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(theme.surfacePrimary.color)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(badgeTone.color, lineWidth: 1)
                    )
                    .accessibilityIdentifier("settings.permissions.badge.\(row.kind.rawValue)")

                Spacer()

                if row.showsGrantMicrophoneAccessButton, let grantLabel = row.grantMicrophoneAccessButtonLabel {
                    let targetCoordinator = coordinator
                    Button {
                        Task { @MainActor in
                            _ = await targetCoordinator.requestMicrophonePermissionIfNotDetermined()
                        }
                    } label: {
                        Text(grantLabel)
                            .font(FontLoader.monoFont(size: 11))
                    }
                    .buttonStyle(
                        SkydiveHUDButtonStyle(
                            theme: theme,
                            tone: .activeCyan,
                            cornerRadius: 5,
                            horizontalPadding: 8,
                            verticalPadding: 4
                        )
                    )
                    .accessibilityLabel(grantLabel)
                    .accessibilityIdentifier("settings.permissions.grantMicrophoneAccess")
                }

                Button {
                    coordinator.openPrivacyOrSystemSettings(for: .permission(row.kind))
                } label: {
                    Text(row.openSettingsButtonLabel)
                        .font(FontLoader.monoFont(size: 11))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: .neutral,
                        cornerRadius: 5,
                        horizontalPadding: 8,
                        verticalPadding: 4
                    )
                )
                .accessibilityIdentifier("settings.permissions.open.\(row.kind.rawValue)")
            }

            Text(row.guidanceNote)
                .font(FontLoader.bodyFont(size: 11, weight: .regular))
                .foregroundStyle(theme.inkSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfaceElevated.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.border.color, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.permissions.row.\(row.kind.rawValue)")
    }

    private func speechPacksSection(descriptor: PermissionsSettingsTabDescriptor) -> some View {
        let hwToken = descriptor.hasAudioInputDevice ? theme.accentCyan : theme.accentAmber

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Voice & On-Device SpeechTranscriber Locale Packs")
                    .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)

                Spacer()

                Text(descriptor.audioInputHardwareLabel)
                    .font(FontLoader.monoFont(size: 11))
                    .foregroundStyle(hwToken.color)
                    .accessibilityIdentifier("settings.permissions.audioHardwareStatus")
            }

            ForEach(descriptor.speechLocaleRows) { localeRow in
                let canonicalLocale = PermissionsSettingsTabDescriptor.canonicalLocaleIdentifier(localeRow.localeIdentifier)
                let statusColor: SkydiveColorToken = localeRow.isInstalled
                    ? theme.accentCyan
                    : (localeRow.installPhase == .failed ? theme.accentPink : theme.accentAmber)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(canonicalLocale)
                            .font(FontLoader.monoFont(size: 12))
                            .foregroundStyle(theme.inkPrimary.color)

                        Text(localeRow.statusBadgeLabel)
                            .font(FontLoader.monoFont(size: 10))
                            .foregroundStyle(statusColor.color)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(theme.surfacePrimary.color)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(statusColor.color, lineWidth: 1)
                            )

                        if localeRow.isSelected {
                            Text("Active Locale")
                                .font(FontLoader.monoFont(size: 10))
                                .foregroundStyle(theme.inkSecondary.color)
                        }

                        Spacer()

                        if !localeRow.isSelected {
                            Button {
                                coordinator.setSelectedSpeechLocale(canonicalLocale)
                            } label: {
                                Text(PermissionsSettingsTabDescriptor.useLocaleButtonLabel)
                                    .font(FontLoader.monoFont(size: 11))
                            }
                            .buttonStyle(
                                SkydiveHUDButtonStyle(
                                    theme: theme,
                                    tone: .neutral,
                                    cornerRadius: 5,
                                    horizontalPadding: 8,
                                    verticalPadding: 3
                                )
                            )
                            .accessibilityIdentifier("settings.permissions.selectLocale.\(canonicalLocale)")
                        }

                        if let installLabel = localeRow.installButtonLabel {
                            Button {
                                guard localeRow.isInstallButtonEnabled else {
                                    return
                                }
                                coordinator.requestSpeechPackInstall(locale: canonicalLocale)
                            } label: {
                                Text(installLabel)
                                    .font(FontLoader.monoFont(size: 11))
                            }
                            .buttonStyle(
                                SkydiveHUDButtonStyle(
                                    theme: theme,
                                    tone: localeRow.installPhase == .failed ? .pinkStop : .amber,
                                    isEnabled: localeRow.isInstallButtonEnabled,
                                    cornerRadius: 5,
                                    horizontalPadding: 8,
                                    verticalPadding: 3
                                )
                            )
                            .disabled(!localeRow.isInstallButtonEnabled)
                            .accessibilityLabel(installLabel)
                            .accessibilityIdentifier("settings.permissions.installSpeechPack.\(canonicalLocale)")
                        }
                    }

                    if let progressLabel = localeRow.installProgressLabel {
                        VStack(alignment: .leading, spacing: 4) {
                            if localeRow.installPhase == .downloading, let progress = localeRow.installProgress {
                                GeometryReader { proxy in
                                    ZStack(alignment: .leading) {
                                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                                            .fill(theme.surfaceElevated.color)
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
                                .font(FontLoader.monoFont(size: 11))
                                .foregroundStyle(
                                    localeRow.installPhase == .failed
                                        ? theme.accentPink.color
                                        : theme.accentCyan.color
                                )
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel(progressLabel)
                                .accessibilityValue(progressLabel)
                                .accessibilityIdentifier("settings.permissions.installProgress.\(canonicalLocale)")
                        }
                    }
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(theme.surfacePrimary.color)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(theme.border.color, lineWidth: 1)
                )
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings.permissions.localeRow.\(canonicalLocale)")
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfaceElevated.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.border.color, lineWidth: 1)
        )
    }
}
