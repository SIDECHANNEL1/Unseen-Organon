import Foundation
import SkydiveCore
import SwiftUI

public struct TTSVoicePresetOption: Sendable, Equatable, Identifiable {
    public let voiceIdentifier: String?
    public let displayName: String

    public var id: String {
        voiceIdentifier ?? "system-default"
    }

    public static let defaultPresets: [TTSVoicePresetOption] = [
        TTSVoicePresetOption(voiceIdentifier: nil, displayName: "System Default Voice"),
        TTSVoicePresetOption(voiceIdentifier: "com.apple.voice.compact.ja-JP.Kyoko", displayName: "Kyoko (ja-JP)"),
        TTSVoicePresetOption(voiceIdentifier: "com.apple.voice.compact.en-US.Samantha", displayName: "Samantha (en-US)")
    ]
}

public struct InteractionSpeedSettingsTabDescriptor: Sendable, Equatable {
    public static let tabTitle = SettingsTabID.interactionAndSpeed.title
    public static let resetShortcutButtonLabel = ControlLabelText.canonical("Reset to Control+Space")

    /// Option+Space (`kVK_Space = 49`, `optionKey = 1 << 11 = 2048`).
    public static let optionSpaceShortcut = KeyboardShortcutSpec(
        keyCode: 49,
        carbonModifiers: 2048,
        displayLabel: "\u{2325}Space"
    )

    /// Control+Shift+Space (`kVK_Space = 49`, `controlKey | shiftKey = 4096 | 512 = 4608`).
    public static let controlShiftSpaceShortcut = KeyboardShortcutSpec(
        keyCode: 49,
        carbonModifiers: 4608,
        displayLabel: "\u{2303}\u{21E7}Space"
    )

    public static let shortcutPresets: [KeyboardShortcutSpec] = [
        .defaultControlSpace,
        optionSpaceShortcut,
        controlShiftSpaceShortcut
    ]

    public static let ttsRatePresets: [(label: String, value: Float)] = [
        ("Slow (0.35)", 0.35),
        ("Default (0.50)", 0.50),
        ("Brisk (0.62)", 0.62)
    ]

    public let summonShortcut: KeyboardShortcutSpec
    public let actionSpeedProfile: ActionSpeedProfile
    public let initialInputModalityPreference: InputModality
    public let liveInputModality: InputModality
    public let liveModalitySwitchLabel: String
    public let selectedSpeechLocale: String
    public let availableSpeechLocales: [String]
    public let ttsVoiceIdentifier: String?
    public let ttsRate: Float
    public let isTTSMuted: Bool

    @MainActor
    public static func resolve(from coordinator: any SessionCoordinating) -> InteractionSpeedSettingsTabDescriptor {
        var locales: [String] = ["ja_JP", "en_US"]
        for supported in coordinator.supportedSpeechLocales.sorted() {
            let normalized = supported.replacingOccurrences(of: "-", with: "_").lowercased()
            if !locales.contains(where: { $0.replacingOccurrences(of: "-", with: "_").lowercased() == normalized }) {
                locales.append(supported)
            }
        }

        let toggleControl = InlineControlID.modalityToggle(target: coordinator.inputModality.toggled)

        return InteractionSpeedSettingsTabDescriptor(
            summonShortcut: coordinator.summonShortcut,
            actionSpeedProfile: coordinator.actionSpeedProfile,
            initialInputModalityPreference: coordinator.initialInputModalityPreference,
            liveInputModality: coordinator.inputModality,
            liveModalitySwitchLabel: toggleControl.label,
            selectedSpeechLocale: coordinator.selectedSpeechLocale,
            availableSpeechLocales: locales,
            ttsVoiceIdentifier: coordinator.ttsVoiceIdentifier,
            ttsRate: coordinator.ttsRate,
            isTTSMuted: coordinator.isTTSMuted
        )
    }

    public static func timingSummary(for profile: ActionSpeedProfile) -> String {
        "\(profile.easeDurationMs) ms ease + \(profile.dwellDurationMs) ms dwell + \(profile.settleDurationMs) ms settle = \(profile.totalStepDurationMs) ms/step"
    }
}

@MainActor
public struct InteractionSpeedSettingsTabView: View {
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
        let descriptor = InteractionSpeedSettingsTabDescriptor.resolve(from: coordinator)

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                summonShortcutSection(descriptor: descriptor)

                actionSpeedSection(descriptor: descriptor)

                modalityAndSpeechLocaleSection(descriptor: descriptor)

                localTTSSection(descriptor: descriptor)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(theme.surfacePrimary.color)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.tabContent.interactionAndSpeed")
    }

    private func summonShortcutSection(descriptor: InteractionSpeedSettingsTabDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Global Summon Shortcut")
                    .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)

                Spacer()

                Text("Active: \(descriptor.summonShortcut.displayLabel)")
                    .font(FontLoader.monoFont(size: 12))
                    .foregroundStyle(theme.accentCyan.color)
                    .accessibilityIdentifier("settings.interaction.activeShortcut")
            }

            Text("Toggles the non-activating Skydive HUD without stealing target-app focus (default Control+Space).")
                .font(FontLoader.bodyFont(size: 11, weight: .regular))
                .foregroundStyle(theme.inkSecondary.color)

            HStack(spacing: 8) {
                ForEach(Array(InteractionSpeedSettingsTabDescriptor.shortcutPresets.enumerated()), id: \.offset) { _, preset in
                    let isCurrent = (preset == descriptor.summonShortcut)
                    Button {
                        coordinator.setSummonShortcut(preset)
                    } label: {
                        Text(preset.displayLabel)
                            .font(FontLoader.monoFont(size: 12))
                    }
                    .buttonStyle(
                        SkydiveHUDButtonStyle(
                            theme: theme,
                            tone: isCurrent ? .activeCyan : .neutral,
                            cornerRadius: 5,
                            horizontalPadding: 10,
                            verticalPadding: 4
                        )
                    )
                    .accessibilityIdentifier("settings.interaction.shortcut.\(preset.carbonModifiers)")
                }

                if descriptor.summonShortcut != .defaultControlSpace {
                    Button {
                        coordinator.setSummonShortcut(.defaultControlSpace)
                    } label: {
                        Text(InteractionSpeedSettingsTabDescriptor.resetShortcutButtonLabel)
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
                    .accessibilityIdentifier("settings.interaction.resetShortcut")
                }

                Spacer(minLength: 0)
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

    private func actionSpeedSection(descriptor: InteractionSpeedSettingsTabDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Action Speed")
                .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                .foregroundStyle(theme.inkPrimary.color)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(ActionSpeedProfile.allCases, id: \.self) { profile in
                    let isSelected = (profile == descriptor.actionSpeedProfile)
                    HStack(spacing: 10) {
                        Button {
                            coordinator.setActionSpeedProfile(profile)
                        } label: {
                            Text(profile.displayName)
                                .font(FontLoader.bodyFont(size: 12, weight: isSelected ? .semiBold : .regular))
                        }
                        .buttonStyle(
                            SkydiveHUDButtonStyle(
                                theme: theme,
                                tone: isSelected ? .activeCyan : .neutral,
                                cornerRadius: 5,
                                horizontalPadding: 10,
                                verticalPadding: 4
                            )
                        )
                        .accessibilityIdentifier("settings.interaction.speed.\(profile.rawValue)")

                        Text(InteractionSpeedSettingsTabDescriptor.timingSummary(for: profile))
                            .font(FontLoader.monoFont(size: 11))
                            .foregroundStyle(theme.inkSecondary.color)

                        Spacer(minLength: 0)
                    }
                }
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

    private func modalityAndSpeechLocaleSection(descriptor: InteractionSpeedSettingsTabDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Input Modality & Speech Locale")
                .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                .foregroundStyle(theme.inkPrimary.color)

            HStack(spacing: 8) {
                Text("Initial Launch Modality:")
                    .font(FontLoader.bodyFont(size: 12, weight: .medium))
                    .foregroundStyle(theme.inkSecondary.color)

                ForEach(InputModality.allCases, id: \.self) { modality in
                    let isSelected = (modality == descriptor.initialInputModalityPreference)
                    Button {
                        coordinator.setInitialInputModalityPreference(modality)
                    } label: {
                        Text(modality.displayName)
                            .font(FontLoader.bodyFont(size: 12, weight: isSelected ? .semiBold : .regular))
                    }
                    .buttonStyle(
                        SkydiveHUDButtonStyle(
                            theme: theme,
                            tone: isSelected ? .activeCyan : .neutral,
                            cornerRadius: 5,
                            horizontalPadding: 8,
                            verticalPadding: 4
                        )
                    )
                    .accessibilityIdentifier("settings.interaction.initialModality.\(modality.rawValue)")
                }

                Spacer()

                Button {
                    coordinator.toggleInputModality()
                } label: {
                    Text(descriptor.liveModalitySwitchLabel)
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
                .accessibilityIdentifier("settings.interaction.liveModalityToggle")
            }

            HStack(spacing: 8) {
                Text("Speech Locale:")
                    .font(FontLoader.bodyFont(size: 12, weight: .medium))
                    .foregroundStyle(theme.inkSecondary.color)

                ForEach(descriptor.availableSpeechLocales, id: \.self) { locale in
                    let isCurrent = locale.replacingOccurrences(of: "-", with: "_").caseInsensitiveCompare(
                        descriptor.selectedSpeechLocale.replacingOccurrences(of: "-", with: "_")
                    ) == .orderedSame
                    Button {
                        coordinator.setSelectedSpeechLocale(locale)
                    } label: {
                        Text(locale)
                            .font(FontLoader.monoFont(size: 11))
                    }
                    .buttonStyle(
                        SkydiveHUDButtonStyle(
                            theme: theme,
                            tone: isCurrent ? .activeCyan : .neutral,
                            cornerRadius: 5,
                            horizontalPadding: 8,
                            verticalPadding: 4
                        )
                    )
                    .accessibilityIdentifier("settings.interaction.speechLocale.\(locale)")
                }

                Spacer(minLength: 0)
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

    private func localTTSSection(descriptor: InteractionSpeedSettingsTabDescriptor) -> some View {
        let muteBinding = Binding<Bool>(
            get: { descriptor.isTTSMuted },
            set: { muted in
                coordinator.setTTSPreferences(
                    voiceID: descriptor.ttsVoiceIdentifier,
                    rate: descriptor.ttsRate,
                    muted: muted
                )
            }
        )

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Local Spoken Output (AVSpeechSynthesizer)")
                    .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)

                Spacer()

                Toggle(isOn: muteBinding) {
                    Text("Mute Spoken Replies")
                        .font(FontLoader.bodyFont(size: 11, weight: .medium))
                        .foregroundStyle(theme.inkPrimary.color)
                }
                .toggleStyle(.switch)
                .tint(theme.accentCyan.color)
                .accessibilityIdentifier("settings.interaction.ttsMuteToggle")
            }

            HStack(spacing: 8) {
                Text("Voice:")
                    .font(FontLoader.bodyFont(size: 12, weight: .medium))
                    .foregroundStyle(theme.inkSecondary.color)

                ForEach(TTSVoicePresetOption.defaultPresets) { option in
                    let isSelected = (option.voiceIdentifier == descriptor.ttsVoiceIdentifier)
                    Button {
                        coordinator.setTTSPreferences(
                            voiceID: option.voiceIdentifier,
                            rate: descriptor.ttsRate,
                            muted: descriptor.isTTSMuted
                        )
                    } label: {
                        Text(option.displayName)
                            .font(FontLoader.bodyFont(size: 11, weight: isSelected ? .semiBold : .regular))
                    }
                    .buttonStyle(
                        SkydiveHUDButtonStyle(
                            theme: theme,
                            tone: isSelected ? .activeCyan : .neutral,
                            cornerRadius: 5,
                            horizontalPadding: 8,
                            verticalPadding: 4
                        )
                    )
                    .accessibilityIdentifier("settings.interaction.ttsVoice.\(option.id)")
                }

                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                Text("Speech Rate (\(String(format: "%.2f", descriptor.ttsRate))):")
                    .font(FontLoader.monoFont(size: 11))
                    .foregroundStyle(theme.inkSecondary.color)

                ForEach(Array(InteractionSpeedSettingsTabDescriptor.ttsRatePresets.enumerated()), id: \.offset) { _, preset in
                    let isClose = abs(descriptor.ttsRate - preset.value) < 0.015
                    Button {
                        coordinator.setTTSPreferences(
                            voiceID: descriptor.ttsVoiceIdentifier,
                            rate: preset.value,
                            muted: descriptor.isTTSMuted
                        )
                    } label: {
                        Text(preset.label)
                            .font(FontLoader.monoFont(size: 11))
                    }
                    .buttonStyle(
                        SkydiveHUDButtonStyle(
                            theme: theme,
                            tone: isClose ? .activeCyan : .neutral,
                            cornerRadius: 5,
                            horizontalPadding: 8,
                            verticalPadding: 3
                        )
                    )
                }

                Spacer(minLength: 0)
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
