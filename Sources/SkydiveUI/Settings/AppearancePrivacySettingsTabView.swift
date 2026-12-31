import Foundation
import SkydiveCore
import SwiftUI

public struct AppearancePrivacySettingsTabDescriptor: Sendable, Equatable {
    public static let tabTitle = SettingsTabID.appearanceAndPrivacy.title
    public static let clearTurnInspectorButtonTitle = ControlLabelText.canonical("Clear In-Memory Turn Inspector")
    public static let evalJSONLLoggingToggleTitle = "Local Eval JSONL Logging"

    public let appearanceMode: AppearanceMode
    public let hudSnapCorner: HUDSnapCorner
    public let bufferedTurnCount: Int
    public let maxBufferedTurnCount: Int
    public let clearTurnInspectorButtonLabel: String
    public let isEvalJSONLLoggingEnabled: Bool
    public let evalJSONLLoggingToggleLabel: String

    @MainActor
    public static func resolve(from coordinator: any SessionCoordinating) -> AppearancePrivacySettingsTabDescriptor {
        AppearancePrivacySettingsTabDescriptor(
            appearanceMode: coordinator.appearanceMode,
            hudSnapCorner: coordinator.hudSnapCorner,
            bufferedTurnCount: coordinator.turnInspectorEntries.count,
            maxBufferedTurnCount: TurnPayloadInspectorView.maxDisplayedTurns,
            clearTurnInspectorButtonLabel: clearTurnInspectorButtonTitle,
            isEvalJSONLLoggingEnabled: coordinator.isEvalJSONLLoggingEnabled,
            evalJSONLLoggingToggleLabel: evalJSONLLoggingToggleTitle
        )
    }
}

@MainActor
public struct AppearancePrivacySettingsTabView: View {
    private let coordinator: any SessionCoordinating
    private let theme: SkydiveTheme
    private let onAppearanceChanged: ((AppearanceMode) -> Void)?

    public init(
        coordinator: any SessionCoordinating,
        theme: SkydiveTheme = .dark,
        onAppearanceChanged: ((AppearanceMode) -> Void)? = nil
    ) {
        self.coordinator = coordinator
        self.theme = theme
        self.onAppearanceChanged = onAppearanceChanged
    }

    public var body: some View {
        let descriptor = AppearancePrivacySettingsTabDescriptor.resolve(from: coordinator)

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                appearanceThemeSection(descriptor: descriptor)

                hudSnapCornerSection(descriptor: descriptor)

                turnPayloadInspectorPrivacySection(descriptor: descriptor)

                evalJSONLLoggingSection(descriptor: descriptor)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(theme.surfacePrimary.color)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.tabContent.appearanceAndPrivacy")
    }

    private func appearanceThemeSection(descriptor: AppearancePrivacySettingsTabDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Theme (Capri In You Opaque Surface Palette)")
                .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                .foregroundStyle(theme.inkPrimary.color)

            Text("100% opaque high-contrast surfaces with zero background translucency, explicit 2 pt focus rings, and 0 ms transitions when macOS Reduce Motion is enabled.")
                .font(FontLoader.bodyFont(size: 11, weight: .regular))
                .foregroundStyle(theme.inkSecondary.color)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                ForEach(AppearanceMode.allCases, id: \.self) { mode in
                    let isSelected = (mode == descriptor.appearanceMode)
                    Button {
                        coordinator.setAppearanceMode(mode)
                        onAppearanceChanged?(mode)
                    } label: {
                        Text(mode.displayName)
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
                    .accessibilityIdentifier("settings.appearance.mode.\(mode.rawValue)")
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

    private func hudSnapCornerSection(descriptor: AppearancePrivacySettingsTabDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("HUD Default Snap Corner")
                .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                .foregroundStyle(theme.inkPrimary.color)

            HStack(spacing: 8) {
                ForEach(HUDSnapCorner.allCases, id: \.self) { corner in
                    let isSelected = (corner == descriptor.hudSnapCorner)
                    Button {
                        coordinator.setHUDSnapCorner(corner)
                    } label: {
                        Text(corner.displayName)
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
                    .accessibilityIdentifier("settings.appearance.corner.\(corner.rawValue)")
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

    private func turnPayloadInspectorPrivacySection(descriptor: AppearancePrivacySettingsTabDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("In-Memory Turn Payload Inspector")
                    .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)

                Spacer()

                Text("\(descriptor.bufferedTurnCount) / \(descriptor.maxBufferedTurnCount) buffered turns")
                    .font(FontLoader.monoFont(size: 11))
                    .foregroundStyle(theme.inkSecondary.color)
                    .accessibilityIdentifier("settings.privacy.inspectorBufferCount")
            }

            Text("The Turn Payload Inspector holds up to the last \(descriptor.maxBufferedTurnCount) outbound turn payloads in volatile RAM only and clears automatically when Skydive quits.")
                .font(FontLoader.bodyFont(size: 11, weight: .regular))
                .foregroundStyle(theme.inkSecondary.color)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                coordinator.clearTurnInspector()
            } label: {
                Text(descriptor.clearTurnInspectorButtonLabel)
                    .font(FontLoader.monoFont(size: 12))
            }
            .buttonStyle(
                SkydiveHUDButtonStyle(
                    theme: theme,
                    tone: (descriptor.bufferedTurnCount > 0) ? .pinkStop : .neutral,
                    cornerRadius: 5,
                    horizontalPadding: 10,
                    verticalPadding: 4
                )
            )
            .accessibilityIdentifier("settings.privacy.clearTurnInspectorButton")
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

    private func evalJSONLLoggingSection(descriptor: AppearancePrivacySettingsTabDescriptor) -> some View {
        let evalBinding = Binding<Bool>(
            get: { descriptor.isEvalJSONLLoggingEnabled },
            set: { enabled in
                coordinator.setEvalJSONLLoggingEnabled(enabled)
            }
        )

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Toggle(isOn: evalBinding) {
                    Text(descriptor.evalJSONLLoggingToggleLabel)
                        .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                        .foregroundStyle(theme.inkPrimary.color)
                }
                .toggleStyle(.switch)
                .tint(theme.accentCyan.color)
                .accessibilityIdentifier("settings.privacy.evalJSONLToggle")

                Spacer(minLength: 0)
            }

            Text("Off by default outside SkydiveEval. When enabled, records local 23-key structured timing and state-verification telemetry lines to local JSONL files.")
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
    }
}
