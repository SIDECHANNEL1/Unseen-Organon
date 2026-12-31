import Foundation
import SkydiveCore
import SwiftUI

public enum ModelSpeedSupportState: Sendable, Equatable {
    case supported(endpointID: UUID, selectedTier: ModelSpeedTier)
    case unsupportedByProvider(providerName: String)
    case missingSelectedEndpoint(endpointID: UUID)
}

/// Resolves the Model Speed selector state for the active model without implying
/// capabilities that the underlying provider does not implement.
public struct ModelSpeedSelectorDescriptor: Sendable, Equatable {
    public static let sectionTitle = "Model Speed"
    public static let providerDefaultSelectionLabel = "Provider default"
    public static let notSupportedBadgeLabel = "Not Supported"
    public static let unavailableBadgeLabel = "Unavailable"

    public let activeModelDisplayName: String
    public let supportState: ModelSpeedSupportState
    public let availableTiers: [ModelSpeedTier]
    public let currentSelectionLabel: String
    public let badgeLabel: String
    public let capabilityNote: String

    public init(
        activeModelDisplayName: String,
        supportState: ModelSpeedSupportState,
        availableTiers: [ModelSpeedTier],
        currentSelectionLabel: String,
        badgeLabel: String,
        capabilityNote: String
    ) {
        self.activeModelDisplayName = activeModelDisplayName
        self.supportState = supportState
        self.availableTiers = availableTiers
        self.currentSelectionLabel = currentSelectionLabel
        self.badgeLabel = badgeLabel
        self.capabilityNote = capabilityNote
    }

    public var isSupported: Bool {
        if case .supported = supportState {
            return true
        }
        return false
    }

    public var selectedTier: ModelSpeedTier? {
        if case .supported(_, let tier) = supportState {
            return tier
        }
        return nil
    }

    public var targetEndpointID: UUID? {
        if case .supported(let endpointID, _) = supportState {
            return endpointID
        }
        return nil
    }

    public static func capabilityNote(
        for preset: EndpointPreset,
        providerName: String,
        selectedTier: ModelSpeedTier
    ) -> String {
        switch preset {
        case .anthropicAPI:
            switch selectedTier {
            case .standard:
                return "Standard keeps provider default response settings (no temperature override or 1,024-token cap)."
            case .fastest:
                return "Fastest sets temperature 0.0 and caps max_tokens at 1,024 for Anthropic Messages API."
            }

        case .geminiAPI, .geminiVertexADC:
            switch selectedTier {
            case .standard:
                return "Standard uses thinkingBudget 1,024."
            case .fastest:
                return "Fastest sets thinkingBudget 0 for lower latency."
            }

        case .appleFoundationModels,
             .lmStudio,
             .ollama,
             .mlxLM,
             .openAICompatibleCustom,
             .codexCLI,
             .claudeCodeCLI,
             .openCodeCLI:
            return "\(providerName) does not expose Model Speed presets. Using provider default."
        }
    }

    public static func resolve(from pickerDescriptor: ModelPickerDescriptor) -> ModelSpeedSelectorDescriptor {
        switch pickerDescriptor.savedSelection {
        case .appleFoundationModels:
            let title = pickerDescriptor.appleFMRow.title
            return ModelSpeedSelectorDescriptor(
                activeModelDisplayName: title,
                supportState: .unsupportedByProvider(providerName: title),
                availableTiers: [],
                currentSelectionLabel: providerDefaultSelectionLabel,
                badgeLabel: notSupportedBadgeLabel,
                capabilityNote: capabilityNote(
                    for: .appleFoundationModels,
                    providerName: title,
                    selectedTier: .standard
                )
            )

        case .configuredEndpoint(let endpointID):
            guard let row = pickerDescriptor.endpointRows.first(where: { $0.id == endpointID }) else {
                return ModelSpeedSelectorDescriptor(
                    activeModelDisplayName: "Missing Endpoint (\(endpointID.uuidString.prefix(8)))",
                    supportState: .missingSelectedEndpoint(endpointID: endpointID),
                    availableTiers: [],
                    currentSelectionLabel: unavailableBadgeLabel,
                    badgeLabel: unavailableBadgeLabel,
                    capabilityNote: "Selected endpoint configuration was not found. No automatic fallback performed."
                )
            }

            let config = row.configuration
            guard config.preset.supportsModelSpeedTier else {
                return ModelSpeedSelectorDescriptor(
                    activeModelDisplayName: config.displayName,
                    supportState: .unsupportedByProvider(providerName: config.displayName),
                    availableTiers: [],
                    currentSelectionLabel: providerDefaultSelectionLabel,
                    badgeLabel: notSupportedBadgeLabel,
                    capabilityNote: capabilityNote(
                        for: config.preset,
                        providerName: config.displayName,
                        selectedTier: .standard
                    )
                )
            }

            return ModelSpeedSelectorDescriptor(
                activeModelDisplayName: config.displayName,
                supportState: .supported(endpointID: config.id, selectedTier: config.modelSpeedTier),
                availableTiers: ModelSpeedTier.allCases,
                currentSelectionLabel: config.modelSpeedTier.displayName,
                badgeLabel: config.modelSpeedTier.displayName,
                capabilityNote: capabilityNote(
                    for: config.preset,
                    providerName: config.displayName,
                    selectedTier: config.modelSpeedTier
                )
            )
        }
    }
}

@MainActor
public struct ModelSpeedSelectorView: View {
    public let descriptor: ModelSpeedSelectorDescriptor
    public let theme: SkydiveTheme
    public let onSelectTier: (ModelSpeedTier) -> Void

    public init(
        descriptor: ModelSpeedSelectorDescriptor,
        theme: SkydiveTheme = .dark,
        onSelectTier: @escaping (ModelSpeedTier) -> Void
    ) {
        self.descriptor = descriptor
        self.theme = theme
        self.onSelectTier = onSelectTier
    }

    public var body: some View {
        let badgeBorder = badgeColorToken
        let badgeText = descriptor.isSupported
            ? theme.accentCyan
            : (isMissingEndpoint ? theme.accentAmber : theme.inkSecondary)

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Text(ModelSpeedSelectorDescriptor.sectionTitle)
                    .font(FontLoader.bodyFont(size: 12, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)

                Text(descriptor.activeModelDisplayName)
                    .font(FontLoader.monoFont(size: 11))
                    .foregroundStyle(theme.inkSecondary.color)
                    .lineLimit(1)
                    .accessibilityIdentifier("modelPicker.speedSelector.activeModel")

                Spacer(minLength: 4)

                Text(descriptor.badgeLabel)
                    .font(FontLoader.monoFont(size: 10))
                    .foregroundStyle(badgeText.color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(theme.surfacePrimary.color)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(badgeBorder.color, lineWidth: 1)
                    )
                    .accessibilityIdentifier("modelPicker.speedSelector.statusBadge")
            }

            HStack(spacing: 8) {
                Text("Current: \(descriptor.currentSelectionLabel)")
                    .font(FontLoader.monoFont(size: 11))
                    .foregroundStyle(
                        descriptor.isSupported ? theme.accentCyan.color : theme.inkSecondary.color
                    )
                    .accessibilityIdentifier("modelPicker.speedSelector.currentSelection")

                if descriptor.isSupported {
                    ForEach(descriptor.availableTiers, id: \.self) { tier in
                        let isSelected = (descriptor.selectedTier == tier)
                        Button {
                            onSelectTier(tier)
                        } label: {
                            Text(tier.displayName)
                                .font(FontLoader.monoFont(size: 11))
                        }
                        .buttonStyle(
                            SkydiveHUDButtonStyle(
                                theme: theme,
                                tone: isSelected ? .activeCyan : .neutral,
                                cornerRadius: 5,
                                horizontalPadding: 8,
                                verticalPadding: 3
                            )
                        )
                        .accessibilityIdentifier("modelPicker.speedSelector.tier.\(tier.rawValue)")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityValue(isSelected ? "Selected" : "Not selected")
                    }
                }

                Spacer(minLength: 0)
            }

            Text(descriptor.capabilityNote)
                .font(FontLoader.bodyFont(size: 11, weight: .regular))
                .foregroundStyle(isMissingEndpoint ? theme.accentAmber.color : theme.inkSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("modelPicker.speedSelector.notice")
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfaceElevated.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(badgeBorder.color, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("modelPicker.speedSelector")
    }

    private var isMissingEndpoint: Bool {
        if case .missingSelectedEndpoint = descriptor.supportState {
            return true
        }
        return false
    }

    private var badgeColorToken: SkydiveColorToken {
        if descriptor.isSupported {
            return theme.accentCyan
        }
        if isMissingEndpoint {
            return theme.accentAmber
        }
        return theme.border
    }
}

@MainActor
public struct ModelSpeedInlineRowControls: View {
    public let configuration: EndpointConfiguration
    public let theme: SkydiveTheme
    public let onSelectTier: (ModelSpeedTier) -> Void

    public init(
        configuration: EndpointConfiguration,
        theme: SkydiveTheme = .dark,
        onSelectTier: @escaping (ModelSpeedTier) -> Void
    ) {
        self.configuration = configuration
        self.theme = theme
        self.onSelectTier = onSelectTier
    }

    public var body: some View {
        let idString = configuration.id.uuidString

        if configuration.preset.supportsModelSpeedTier {
            HStack(spacing: 6) {
                Text("Model Speed:")
                    .font(FontLoader.bodyFont(size: 11, weight: .medium))
                    .foregroundStyle(theme.inkSecondary.color)

                ForEach(ModelSpeedTier.allCases, id: \.self) { tier in
                    let isSelected = (configuration.modelSpeedTier == tier)
                    Button {
                        onSelectTier(tier)
                    } label: {
                        Text(tier.displayName)
                            .font(FontLoader.monoFont(size: 11))
                    }
                    .buttonStyle(
                        SkydiveHUDButtonStyle(
                            theme: theme,
                            tone: isSelected ? .activeCyan : .neutral,
                            cornerRadius: 5,
                            horizontalPadding: 6,
                            verticalPadding: 3
                        )
                    )
                    .accessibilityIdentifier("modelPicker.rowSpeed.\(tier.rawValue).\(idString)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityValue(isSelected ? "Selected" : "Not selected")
                }

                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("modelPicker.rowSpeed.\(idString)")
        } else {
            Text("Model Speed: \(ModelSpeedSelectorDescriptor.providerDefaultSelectionLabel) (not configurable)")
                .font(FontLoader.bodyFont(size: 11, weight: .regular))
                .foregroundStyle(theme.inkSecondary.color)
                .accessibilityIdentifier("modelPicker.rowSpeed.unsupported.\(idString)")
        }
    }
}
