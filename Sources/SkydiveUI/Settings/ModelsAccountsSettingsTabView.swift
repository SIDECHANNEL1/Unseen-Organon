import Foundation
import SkydiveCore
import SwiftUI

public struct KeychainPersistenceDisclosureDescriptor: Sendable, Equatable {
    public let mode: KeychainPersistenceMode
    public let isEphemeralFallbackActive: Bool
    public let badgeLabel: String
    public let headline: String
    public let disclosureText: String

    public init(mode: KeychainPersistenceMode) {
        self.mode = mode
        switch mode {
        case .sessionEphemeralFallback(let reason):
            self.isEphemeralFallbackActive = true
            self.badgeLabel = "Session-Memory Only (-34018)"
            self.headline = "Ad-Hoc Signing Keychain Notice (-34018 Session-Memory Fallback Active)"
            self.disclosureText = "macOS Keychain returned \(reason). Because M1 ad-hoc builds lack a Developer ID keychain-access-groups entitlement, live Data Protection Keychain persistence is unavailable: entered API keys stay strictly in volatile process memory for this session, remain pinned to canonical origin (scheme://host:port; 127.0.0.1 and localhost stay isolated), are never written to disk, and clear when Skydive quits."

        case .systemDataProtectionKeychain:
            self.isEphemeralFallbackActive = false
            self.badgeLabel = "Origin-Pinned Secret Seam (-34018 Session Fallback Ready)"
            self.headline = "Origin-Pinned API Key Storage (M1 Ad-Hoc -34018 Session-Memory Disclosure)"
            self.disclosureText = "API keys bind strictly to canonical origin (scheme://host:port; 127.0.0.1 and localhost remain separate origins, and editing an origin clears its key binding). Live Data Protection Keychain persistence is not claimed in M1 ad-hoc builds: when macOS SecItem returns errSecMissingEntitlement (-34018), keys are held strictly in volatile session memory — never written to disk and cleared on quit."
        }
    }
}

public struct ModelsAccountsSettingsTabDescriptor: Sendable, Equatable {
    public static let tabTitle = SettingsTabID.modelsAndAccounts.title

    public let activeSelectionLabel: String
    public let keychainDisclosure: KeychainPersistenceDisclosureDescriptor
    public let quotaOrLimitSummary: String
    public let modelPicker: ModelPickerDescriptor

    @MainActor
    public static func resolve(from coordinator: any SessionCoordinating) -> ModelsAccountsSettingsTabDescriptor {
        let picker = ModelPickerDescriptor.resolve(from: coordinator)
        let activeLabel: String
        switch coordinator.savedModelSelection {
        case .appleFoundationModels:
            activeLabel = EndpointPreset.appleFoundationModels.displayName
        case .configuredEndpoint(let endpointID):
            activeLabel = picker.endpointRows.first(where: { $0.id == endpointID })?.configuration.displayName
                ?? "Configured Endpoint (\(endpointID.uuidString.prefix(8)))"
        }

        let trimmedQuota = coordinator.lastQuotaOrLimitNotice?.trimmingCharacters(in: .whitespacesAndNewlines)
        let quotaSummary = (trimmedQuota?.isEmpty == false)
            ? trimmedQuota!
            : "No rate or plan quota limit events recorded in this session."

        return ModelsAccountsSettingsTabDescriptor(
            activeSelectionLabel: activeLabel,
            keychainDisclosure: KeychainPersistenceDisclosureDescriptor(mode: coordinator.keychainPersistenceMode),
            quotaOrLimitSummary: quotaSummary,
            modelPicker: picker
        )
    }
}

@MainActor
public struct ModelsAccountsSettingsTabView: View {
    private let coordinator: any SessionCoordinating
    private let draftState: ModelPickerDraftState
    private let cliSignInDrawerState: CLISignInDrawerState
    private let theme: SkydiveTheme

    public init(
        coordinator: any SessionCoordinating,
        draftState: ModelPickerDraftState = ModelPickerDraftState(),
        cliAuthController: (any CLIRuntimeAuthControlling)? = nil,
        cliSignInDrawerState: CLISignInDrawerState? = nil,
        theme: SkydiveTheme = .dark
    ) {
        self.coordinator = coordinator
        self.draftState = draftState
        self.cliSignInDrawerState = cliSignInDrawerState ?? CLISignInDrawerState(authController: cliAuthController)
        self.theme = theme
    }

    public var body: some View {
        let descriptor = ModelsAccountsSettingsTabDescriptor.resolve(from: coordinator)

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                activeSelectionSummaryCard(descriptor: descriptor)

                keychainDisclosureCard(disclosure: descriptor.keychainDisclosure)

                quotaAndAccountStatusCard(descriptor: descriptor)

                CLISignInDrawerView(
                    coordinator: coordinator,
                    state: cliSignInDrawerState,
                    theme: theme
                )

                ModelPickerView(
                    coordinator: coordinator,
                    draftState: draftState,
                    theme: theme
                )
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(theme.surfacePrimary.color)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.tabContent.modelsAndAccounts")
    }

    private func activeSelectionSummaryCard(descriptor: ModelsAccountsSettingsTabDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Active Model Selection:")
                    .font(FontLoader.bodyFont(size: 12, weight: .medium))
                    .foregroundStyle(theme.inkSecondary.color)

                Text(descriptor.activeSelectionLabel)
                    .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                    .foregroundStyle(theme.accentCyan.color)
                    .accessibilityIdentifier("settings.models.activeSelectionLabel")

                Spacer()
            }

            ProvenanceStripView(
                badge: coordinator.provenanceBadge,
                theme: theme
            )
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
        .accessibilityIdentifier("settings.models.activeSelectionCard")
    }

    private func keychainDisclosureCard(disclosure: KeychainPersistenceDisclosureDescriptor) -> some View {
        let borderColor = disclosure.isEphemeralFallbackActive ? theme.accentAmber : theme.border
        let badgeColor = disclosure.isEphemeralFallbackActive ? theme.accentAmber : theme.inkSecondary

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(theme.accentAmber.color)
                    .frame(width: 7, height: 7)

                Text(disclosure.headline)
                    .font(FontLoader.bodyFont(size: 12, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)
                    .accessibilityIdentifier("settings.models.keychainHeadline")

                Spacer(minLength: 4)

                Text(disclosure.badgeLabel)
                    .font(FontLoader.monoFont(size: 10))
                    .foregroundStyle(badgeColor.color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(theme.surfacePrimary.color)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(badgeColor.color, lineWidth: 1)
                    )
                    .accessibilityIdentifier("settings.models.keychainBadge")
            }

            Text(disclosure.disclosureText)
                .font(FontLoader.bodyFont(size: 11, weight: .regular))
                .foregroundStyle(theme.inkSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings.models.keychainDisclosureText")
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfaceElevated.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderColor.color, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.models.keychainDisclosure")
    }

    private func quotaAndAccountStatusCard(descriptor: ModelsAccountsSettingsTabDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Account & Rate / Quota Limit Status")
                .font(FontLoader.bodyFont(size: 12, weight: .semiBold))
                .foregroundStyle(theme.inkPrimary.color)

            Text(descriptor.quotaOrLimitSummary)
                .font(FontLoader.monoFont(size: 11))
                .foregroundStyle(
                    coordinator.lastQuotaOrLimitNotice == nil
                        ? theme.inkSecondary.color
                        : theme.accentAmber.color
                )
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings.models.quotaSummaryText")
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfaceElevated.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.border.color, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.models.quotaStatus")
    }
}
