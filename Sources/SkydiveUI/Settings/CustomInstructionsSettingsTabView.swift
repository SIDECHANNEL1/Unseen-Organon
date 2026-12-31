import AppKit
import Foundation
import Observation
import SkydiveCore
import SwiftUI

public enum CustomInstructionDraftScopeKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case allApps
    case perApp

    public var displayLabel: String {
        switch self {
        case .allApps:
            return "All Apps"
        case .perApp:
            return "Per-App"
        }
    }
}

public enum CustomInstructionBudgetMeterTone: Sendable, Equatable {
    case healthyCyan
    case warningAmber
    case overflowPink
}

public struct CustomInstructionRuleRowDescriptor: Sendable, Equatable, Identifiable {
    public let rule: CustomInstructionRule
    public let index: Int
    public let totalCount: Int
    public let tokenCost: Int
    public let scopeBadgeLabel: String
    public let tokenBadgeLabel: String
    public let canMoveUp: Bool
    public let canMoveDown: Bool
    public let isBeingEdited: Bool

    public var id: UUID {
        rule.id
    }

    public init(
        rule: CustomInstructionRule,
        index: Int,
        totalCount: Int,
        tokenCost: Int,
        isBeingEdited: Bool
    ) {
        self.rule = rule
        self.index = index
        self.totalCount = totalCount
        self.tokenCost = tokenCost
        self.scopeBadgeLabel = rule.scope.displayLabel
        self.tokenBadgeLabel = "\(tokenCost) tok"
        self.canMoveUp = index > 0
        self.canMoveDown = (index + 1) < totalCount
        self.isBeingEdited = isBeingEdited
    }
}

public struct CustomInstructionsSettingsTabDescriptor: Sendable, Equatable {
    public static let tabTitle = SettingsTabID.customInstructions.title
    public static let precedenceDisclosureText =
        "Precedence: 1. Built-in safety & schema rules -> 2. Explicit per-turn user command (overrides saved defaults) -> 3. Enabled custom instructions."
    public static let warningThresholdTokens: Int = 160
    public static let saveChangesButtonLabel = ControlLabelText.canonical("Save Changes")
    public static let addRuleButtonLabel = ControlLabelText.canonical("Add Rule")
    public static let dismissButtonLabel = ControlLabelText.canonical("Dismiss")
    public static let useFrontmostAppButtonLabel = ControlLabelText.canonical("Use Frontmost App")
    public static let cancelEditButtonLabel = ControlLabelText.canonical("Cancel Edit")
    public static let moveUpButtonLabel = ControlLabelText.canonical("\u{2191}")
    public static let moveDownButtonLabel = ControlLabelText.canonical("\u{2193}")
    public static let editButtonLabel = ControlLabelText.canonical("Edit")
    public static let deleteButtonLabel = ControlLabelText.canonical("Delete")

    public let rules: [CustomInstructionRuleRowDescriptor]
    public let budget: CustomInstructionBudgetSnapshot
    public let projectedBudget: CustomInstructionBudgetSnapshot
    public let budgetMeterLabel: String
    public let budgetMeterTone: CustomInstructionBudgetMeterTone
    public let draftTokenCost: Int
    public let draftTokenCountLabel: String
    public let draftExceedsBudget: Bool
    public let validationBannerMessage: String?
    public let isEditingExistingRule: Bool
    public let saveButtonLabel: String

    @MainActor
    public static func resolve(
        from coordinator: any SessionCoordinating,
        draftState: CustomInstructionsDraftState
    ) -> CustomInstructionsSettingsTabDescriptor {
        let savedRules = coordinator.customInstructionRules
        let reportedBudget = coordinator.customInstructionBudget
        let hasCompleteReportedBudget =
            reportedBudget.totalRuleCount == savedRules.count
            && savedRules.allSatisfy { reportedBudget.perRuleTokenCosts[$0.id] != nil }

        let budget: CustomInstructionBudgetSnapshot = hasCompleteReportedBudget
            ? reportedBudget
            : CustomInstructionTokenEstimator.evaluateBudget(
                rules: savedRules,
                hardCapTokens: reportedBudget.hardCapTokens
            )

        let trimmedDraft = draftState.instructionTextInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let draftCost: Int
        let projectedBudget: CustomInstructionBudgetSnapshot

        if !trimmedDraft.isEmpty {
            let existingSortOrder = draftState.editingOriginalRule?.sortOrder ?? savedRules.count
            let candidate = draftState.draftRuleCandidate(sortOrder: existingSortOrder)
            draftCost = CustomInstructionTokenEstimator.estimateRuleCostTokens(candidate)

            var projectedRules = savedRules
            if let editingID = draftState.editingRuleID,
               let editIndex = projectedRules.firstIndex(where: { $0.id == editingID }) {
                projectedRules[editIndex] = candidate
            } else {
                projectedRules.append(candidate)
            }
            projectedBudget = CustomInstructionTokenEstimator.evaluateBudget(
                rules: projectedRules,
                hardCapTokens: budget.hardCapTokens
            )
        } else {
            draftCost = 0
            projectedBudget = budget
        }

        let draftExceedsBudget = !projectedBudget.isWithinBudget
        let meterTone: CustomInstructionBudgetMeterTone
        if !budget.isWithinBudget || draftExceedsBudget {
            meterTone = .overflowPink
        } else if budget.enabledTotalTokens > warningThresholdTokens {
            meterTone = .warningAmber
        } else {
            meterTone = .healthyCyan
        }

        let coordinatorMessage = coordinator.customInstructionValidationMessage?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let localMessage = draftState.localValidationMessage?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let resolvedBannerMessage: String?
        if let coordinatorMessage, !coordinatorMessage.isEmpty {
            resolvedBannerMessage = coordinatorMessage
        } else if let localMessage, !localMessage.isEmpty {
            resolvedBannerMessage = localMessage
        } else if draftExceedsBudget && !draftState.isDraftOverflowBannerDismissed {
            resolvedBannerMessage = CustomInstructionValidationError.tokenBudgetExceeded(
                projectedTokens: projectedBudget.enabledTotalTokens,
                capTokens: budget.hardCapTokens
            ).localizedDescription
        } else {
            resolvedBannerMessage = nil
        }

        let draftTokenCountLabel: String
        if draftExceedsBudget {
            draftTokenCountLabel =
                "Draft: \(draftCost) tok (Projected: \(projectedBudget.enabledTotalTokens) / \(budget.hardCapTokens) tokens \u{2014} Exceeds Limit)"
        } else if draftCost > 0 {
            draftTokenCountLabel =
                "Draft: \(draftCost) tok (Projected: \(projectedBudget.enabledTotalTokens) / \(budget.hardCapTokens) tokens)"
        } else {
            draftTokenCountLabel = "Draft: 0 tok (\(budget.remainingTokens) remaining)"
        }

        let rowDescriptors: [CustomInstructionRuleRowDescriptor] = savedRules.enumerated().map { index, rule in
            let ruleCost = budget.perRuleTokenCosts[rule.id]
                ?? CustomInstructionTokenEstimator.estimateRuleCostTokens(rule)
            return CustomInstructionRuleRowDescriptor(
                rule: rule,
                index: index,
                totalCount: savedRules.count,
                tokenCost: ruleCost,
                isBeingEdited: (draftState.editingRuleID == rule.id)
            )
        }

        let isEditing = draftState.isEditingExistingRule
        return CustomInstructionsSettingsTabDescriptor(
            rules: rowDescriptors,
            budget: budget,
            projectedBudget: projectedBudget,
            budgetMeterLabel: budget.formattedMeterLabel,
            budgetMeterTone: meterTone,
            draftTokenCost: draftCost,
            draftTokenCountLabel: draftTokenCountLabel,
            draftExceedsBudget: draftExceedsBudget,
            validationBannerMessage: resolvedBannerMessage,
            isEditingExistingRule: isEditing,
            saveButtonLabel: isEditing ? saveChangesButtonLabel : addRuleButtonLabel
        )
    }
}

@MainActor
@Observable
public final class CustomInstructionsDraftState {
    public var editingRuleID: UUID?
    public var editingOriginalRule: CustomInstructionRule?
    public var scopeKind: CustomInstructionDraftScopeKind
    public var bundleIdentifierInput: String
    public var appDisplayNameInput: String
    public var instructionTextInput: String
    public var isEnabledInput: Bool
    public var localValidationMessage: String?
    public var isDraftOverflowBannerDismissed: Bool

    public init(
        editingRuleID: UUID? = nil,
        editingOriginalRule: CustomInstructionRule? = nil,
        scopeKind: CustomInstructionDraftScopeKind = .allApps,
        bundleIdentifierInput: String = "",
        appDisplayNameInput: String = "",
        instructionTextInput: String = "",
        isEnabledInput: Bool = true,
        localValidationMessage: String? = nil,
        isDraftOverflowBannerDismissed: Bool = false
    ) {
        self.editingRuleID = editingRuleID
        self.editingOriginalRule = editingOriginalRule
        self.scopeKind = scopeKind
        self.bundleIdentifierInput = bundleIdentifierInput
        self.appDisplayNameInput = appDisplayNameInput
        self.instructionTextInput = instructionTextInput
        self.isEnabledInput = isEnabledInput
        self.localValidationMessage = localValidationMessage
        self.isDraftOverflowBannerDismissed = isDraftOverflowBannerDismissed
    }

    public var isEditingExistingRule: Bool {
        editingRuleID != nil
    }

    public var resolvedScope: CustomInstructionScope {
        switch scopeKind {
        case .allApps:
            return .allApps
        case .perApp:
            let trimmed = bundleIdentifierInput.trimmingCharacters(in: .whitespacesAndNewlines)
            return .perApp(bundleIdentifier: trimmed)
        }
    }

    public var resolvedAppDisplayName: String? {
        guard scopeKind == .perApp else {
            return nil
        }
        let trimmed = appDisplayNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func draftRuleCandidate(sortOrder: Int = 0) -> CustomInstructionRule {
        let now = Date()
        return CustomInstructionRule(
            id: editingRuleID ?? editingOriginalRule?.id ?? UUID(),
            scope: resolvedScope,
            appDisplayName: resolvedAppDisplayName,
            instructionText: instructionTextInput.trimmingCharacters(in: .whitespacesAndNewlines),
            isEnabled: isEnabledInput,
            sortOrder: sortOrder,
            createdAt: editingOriginalRule?.createdAt ?? now,
            updatedAt: now
        )
    }

    public var draftRuleTokenCost: Int {
        let trimmed = instructionTextInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return 0
        }
        return CustomInstructionTokenEstimator.estimateRuleCostTokens(draftRuleCandidate())
    }

    public func beginEditing(_ rule: CustomInstructionRule) {
        editingRuleID = rule.id
        editingOriginalRule = rule
        switch rule.scope {
        case .allApps:
            scopeKind = .allApps
            bundleIdentifierInput = ""
            appDisplayNameInput = ""
        case .perApp(let bundleID):
            scopeKind = .perApp
            bundleIdentifierInput = bundleID
            appDisplayNameInput = rule.appDisplayName ?? ""
        }
        instructionTextInput = rule.instructionText
        isEnabledInput = rule.isEnabled
        localValidationMessage = nil
        isDraftOverflowBannerDismissed = false
    }

    public func resetForNewRule() {
        editingRuleID = nil
        editingOriginalRule = nil
        scopeKind = .allApps
        bundleIdentifierInput = ""
        appDisplayNameInput = ""
        instructionTextInput = ""
        isEnabledInput = true
        localValidationMessage = nil
        isDraftOverflowBannerDismissed = false
    }

    public func applyFrontmostApp(bundleIdentifier: String, displayName: String?) {
        let trimmedID = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            return
        }
        scopeKind = .perApp
        bundleIdentifierInput = trimmedID
        appDisplayNameInput = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        localValidationMessage = nil
        isDraftOverflowBannerDismissed = false
    }
}

@MainActor
public struct CustomInstructionsInteractionController {
    public let coordinator: any SessionCoordinating
    public let draftState: CustomInstructionsDraftState
    public let frontmostAppProvider: @MainActor () -> (bundleIdentifier: String, displayName: String?)?

    public init(
        coordinator: any SessionCoordinating,
        draftState: CustomInstructionsDraftState,
        frontmostAppProvider: @escaping @MainActor () -> (bundleIdentifier: String, displayName: String?)? =
            CustomInstructionsInteractionController.defaultFrontmostAppDescriptor
    ) {
        self.coordinator = coordinator
        self.draftState = draftState
        self.frontmostAppProvider = frontmostAppProvider
    }

    public static func defaultFrontmostAppDescriptor() -> (bundleIdentifier: String, displayName: String?)? {
        let selfBundleID = Bundle.main.bundleIdentifier
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           let bundleID = frontmost.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bundleID.isEmpty,
           bundleID != selfBundleID {
            return (bundleIdentifier: bundleID, displayName: frontmost.localizedName)
        }
        if let regularApp = NSWorkspace.shared.runningApplications.first(where: { app in
            guard app.activationPolicy == .regular,
                  let bundleID = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !bundleID.isEmpty else {
                return false
            }
            return bundleID != selfBundleID
        }),
           let bundleID = regularApp.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) {
            return (bundleIdentifier: bundleID, displayName: regularApp.localizedName)
        }
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           let bundleID = frontmost.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bundleID.isEmpty {
            return (bundleIdentifier: bundleID, displayName: frontmost.localizedName)
        }
        return nil
    }

    public static func isValidBundleIdentifier(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.contains("."),
              !trimmed.hasPrefix("."),
              !trimmed.hasSuffix("."),
              !trimmed.contains("..") else {
            return false
        }
        for scalar in trimmed.unicodeScalars {
            guard scalar.isASCII else {
                return false
            }
            let value = scalar.value
            let isUpper = (0x41...0x5A).contains(value)
            let isLower = (0x61...0x7A).contains(value)
            let isDigit = (0x30...0x39).contains(value)
            let isAllowedPunct = (value == 0x2E) || (value == 0x2D) || (value == 0x5F) // . - _
            if !(isUpper || isLower || isDigit || isAllowedPunct) {
                return false
            }
        }
        return true
    }

    public func selectScope(_ scopeKind: CustomInstructionDraftScopeKind) {
        draftState.scopeKind = scopeKind
        draftState.localValidationMessage = nil
        draftState.isDraftOverflowBannerDismissed = false
    }

    @discardableResult
    public func useFrontmostApp() -> Bool {
        guard let descriptor = frontmostAppProvider() else {
            draftState.localValidationMessage = "No frontmost application bundle identifier available."
            return false
        }
        let trimmedID = descriptor.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidBundleIdentifier(trimmedID) else {
            draftState.localValidationMessage =
                CustomInstructionValidationError.invalidBundleIdentifier(trimmedID).localizedDescription
            return false
        }
        draftState.applyFrontmostApp(bundleIdentifier: trimmedID, displayName: descriptor.displayName)
        return true
    }

    public func beginEditing(_ rule: CustomInstructionRule) {
        coordinator.dismissCustomInstructionValidationMessage()
        draftState.beginEditing(rule)
    }

    public func cancelEdit() {
        coordinator.dismissCustomInstructionValidationMessage()
        draftState.resetForNewRule()
    }

    public func dismissValidationMessage() {
        coordinator.dismissCustomInstructionValidationMessage()
        draftState.localValidationMessage = nil
        draftState.isDraftOverflowBannerDismissed = true
    }

    @discardableResult
    public func saveDraft() -> Bool {
        draftState.isDraftOverflowBannerDismissed = false

        let trimmedText = draftState.instructionTextInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else {
            draftState.localValidationMessage =
                CustomInstructionValidationError.emptyInstructionText.localizedDescription
            return false
        }

        let utf8ByteCount = trimmedText.utf8.count
        if utf8ByteCount > CustomInstructionRule.maxInstructionUTF8Bytes {
            draftState.localValidationMessage = CustomInstructionValidationError.oversizedInstructionPayload(
                utf8ByteCount: utf8ByteCount,
                maxUTF8Bytes: CustomInstructionRule.maxInstructionUTF8Bytes
            ).localizedDescription
            return false
        }

        let resolvedScope: CustomInstructionScope
        let resolvedAppName: String?
        switch draftState.scopeKind {
        case .allApps:
            resolvedScope = .allApps
            resolvedAppName = nil
        case .perApp:
            let trimmedBundleID = draftState.bundleIdentifierInput.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isValidBundleIdentifier(trimmedBundleID) else {
                draftState.localValidationMessage =
                    CustomInstructionValidationError.invalidBundleIdentifier(trimmedBundleID).localizedDescription
                return false
            }
            resolvedScope = .perApp(bundleIdentifier: trimmedBundleID)
            resolvedAppName = draftState.resolvedAppDisplayName
        }

        let descriptor = CustomInstructionsSettingsTabDescriptor.resolve(
            from: coordinator,
            draftState: draftState
        )

        if descriptor.draftExceedsBudget {
            draftState.localValidationMessage = CustomInstructionValidationError.tokenBudgetExceeded(
                projectedTokens: descriptor.projectedBudget.enabledTotalTokens,
                capTokens: descriptor.budget.hardCapTokens
            ).localizedDescription
            draftState.isDraftOverflowBannerDismissed = false
            return false
        }

        draftState.localValidationMessage = nil
        coordinator.dismissCustomInstructionValidationMessage()

        if let existing = draftState.editingOriginalRule {
            var updated = existing
            updated.scope = resolvedScope
            updated.appDisplayName = resolvedAppName
            updated.instructionText = trimmedText
            updated.isEnabled = draftState.isEnabledInput
            updated.updatedAt = Date()
            coordinator.updateCustomInstruction(updated)
        } else {
            coordinator.createCustomInstruction(
                scope: resolvedScope,
                appDisplayName: resolvedAppName,
                instructionText: trimmedText,
                isEnabled: draftState.isEnabledInput
            )
        }

        draftState.resetForNewRule()
        return true
    }

    public func setRuleEnabled(id: UUID, isEnabled: Bool) {
        coordinator.setCustomInstructionEnabled(id: id, isEnabled: isEnabled)
    }

    public func deleteRule(id: UUID) {
        if draftState.editingRuleID == id {
            draftState.resetForNewRule()
        }
        coordinator.deleteCustomInstruction(id: id)
    }

    public func moveRuleUp(id: UUID) {
        var orderedIDs = coordinator.customInstructionRules.map(\.id)
        guard let currentIndex = orderedIDs.firstIndex(of: id), currentIndex > 0 else {
            return
        }
        orderedIDs.swapAt(currentIndex, currentIndex - 1)
        coordinator.reorderCustomInstructions(orderedIDs: orderedIDs)
    }

    public func moveRuleDown(id: UUID) {
        var orderedIDs = coordinator.customInstructionRules.map(\.id)
        guard let currentIndex = orderedIDs.firstIndex(of: id), (currentIndex + 1) < orderedIDs.count else {
            return
        }
        orderedIDs.swapAt(currentIndex, currentIndex + 1)
        coordinator.reorderCustomInstructions(orderedIDs: orderedIDs)
    }
}

@MainActor
public struct CustomInstructionsSettingsTabView: View {
    private let coordinator: any SessionCoordinating
    private let draftState: CustomInstructionsDraftState
    private let theme: SkydiveTheme
    private let frontmostAppProvider: @MainActor () -> (bundleIdentifier: String, displayName: String?)?

    private var interaction: CustomInstructionsInteractionController {
        CustomInstructionsInteractionController(
            coordinator: coordinator,
            draftState: draftState,
            frontmostAppProvider: frontmostAppProvider
        )
    }

    public init(
        coordinator: any SessionCoordinating,
        draftState: CustomInstructionsDraftState = CustomInstructionsDraftState(),
        theme: SkydiveTheme = .dark,
        frontmostAppProvider: @escaping @MainActor () -> (bundleIdentifier: String, displayName: String?)? =
            CustomInstructionsInteractionController.defaultFrontmostAppDescriptor
    ) {
        self.coordinator = coordinator
        self.draftState = draftState
        self.theme = theme
        self.frontmostAppProvider = frontmostAppProvider
    }

    public var body: some View {
        let descriptor = CustomInstructionsSettingsTabDescriptor.resolve(
            from: coordinator,
            draftState: draftState
        )

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 14) {
                budgetHeaderCard(descriptor: descriptor)

                if let bannerMessage = descriptor.validationBannerMessage {
                    validationBannerView(message: bannerMessage)
                }

                editorFormCard(descriptor: descriptor)

                savedRulesSection(descriptor: descriptor)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(theme.surfacePrimary.color)
        .background(
            customInstructionsAXBridge
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.tabContent.customInstructions")
    }

    private var customInstructionsAXBridge: SkydiveAXBridgeRepresentable {
        let activeCoordinator = coordinator
        let state = draftState
        let appProvider = frontmostAppProvider
        return SkydiveAXBridgeRepresentable {
            let liveInteraction = CustomInstructionsInteractionController(
                coordinator: activeCoordinator,
                draftState: state,
                frontmostAppProvider: appProvider
            )
            let liveDescriptor = CustomInstructionsSettingsTabDescriptor.resolve(
                from: activeCoordinator,
                draftState: state
            )

            var children: [NSView] = [
                SkydiveAXTextNode(
                    identifier: "settings.customInstructions.budgetMeterLabel",
                    text: liveDescriptor.budgetMeterLabel
                ),
                SkydiveAXTextNode(
                    identifier: "settings.customInstructions.precedenceDisclosure",
                    text: CustomInstructionsSettingsTabDescriptor.precedenceDisclosureText
                )
            ]

            if let bannerMessage = liveDescriptor.validationBannerMessage {
                let dismissBtn = SkydiveAXButtonNode(
                    identifier: "settings.customInstructions.validationDismissButton",
                    label: CustomInstructionsSettingsTabDescriptor.dismissButtonLabel,
                    actionHandler: {
                        liveInteraction.dismissValidationMessage()
                    }
                )
                children.append(
                    SkydiveAXGroupNode(
                        identifier: "settings.customInstructions.validationBanner",
                        label: bannerMessage,
                        value: bannerMessage,
                        children: [dismissBtn]
                    )
                )
            }

            children.append(
                SkydiveAXButtonNode(
                    identifier: "settings.customInstructions.scopePicker.allApps",
                    label: "All Apps",
                    actionHandler: {
                        liveInteraction.selectScope(.allApps)
                    }
                )
            )
            children.append(
                SkydiveAXButtonNode(
                    identifier: "settings.customInstructions.scopePicker.perApp",
                    label: "Per-App",
                    actionHandler: {
                        liveInteraction.selectScope(.perApp)
                    }
                )
            )

            if state.scopeKind == .perApp {
                children.append(
                    SkydiveAXTextFieldNode(
                        identifier: "settings.customInstructions.bundleIDField",
                        label: "Target App Bundle Identifier",
                        textValue: state.bundleIdentifierInput,
                        onTextChange: { updated in
                            state.bundleIdentifierInput = updated
                            state.localValidationMessage = nil
                            state.isDraftOverflowBannerDismissed = false
                        }
                    )
                )
                children.append(
                    SkydiveAXButtonNode(
                        identifier: "settings.customInstructions.useFrontmostAppButton",
                        label: CustomInstructionsSettingsTabDescriptor.useFrontmostAppButtonLabel,
                        actionHandler: {
                            _ = liveInteraction.useFrontmostApp()
                        }
                    )
                )
            }

            children.append(
                SkydiveAXTextFieldNode(
                    identifier: "settings.customInstructions.instructionTextField",
                    label: "Custom Instruction Text",
                    textValue: state.instructionTextInput,
                    onTextChange: { updated in
                        state.instructionTextInput = updated
                        state.localValidationMessage = nil
                        state.isDraftOverflowBannerDismissed = false
                    }
                )
            )
            children.append(
                SkydiveAXTextNode(
                    identifier: "settings.customInstructions.draftTokenCountLabel",
                    text: liveDescriptor.draftTokenCountLabel
                )
            )

            if liveDescriptor.isEditingExistingRule {
                children.append(
                    SkydiveAXButtonNode(
                        identifier: "settings.customInstructions.cancelEditButton",
                        label: CustomInstructionsSettingsTabDescriptor.cancelEditButtonLabel,
                        actionHandler: {
                            liveInteraction.cancelEdit()
                        }
                    )
                )
            }

            children.append(
                SkydiveAXButtonNode(
                    identifier: "settings.customInstructions.saveRuleButton",
                    label: liveDescriptor.saveButtonLabel,
                    actionHandler: {
                        _ = liveInteraction.saveDraft()
                    }
                )
            )

            for row in liveDescriptor.rules {
                let rule = row.rule
                let idString = rule.id.uuidString
                let rowChildren: [NSView] = [
                    SkydiveAXCheckBoxNode(
                        identifier: "settings.customInstructions.toggle.\(idString)",
                        label: "Enable Custom Instruction",
                        isChecked: rule.isEnabled,
                        onToggle: { updated in
                            liveInteraction.setRuleEnabled(id: rule.id, isEnabled: updated)
                        }
                    ),
                    SkydiveAXTextNode(
                        identifier: "settings.customInstructions.scopeBadge.\(idString)",
                        text: row.scopeBadgeLabel
                    ),
                    SkydiveAXTextNode(
                        identifier: "settings.customInstructions.tokenBadge.\(idString)",
                        text: row.tokenBadgeLabel
                    ),
                    SkydiveAXButtonNode(
                        identifier: "settings.customInstructions.moveUp.\(idString)",
                        label: CustomInstructionsSettingsTabDescriptor.moveUpButtonLabel,
                        isEnabledFlag: row.canMoveUp,
                        actionHandler: {
                            liveInteraction.moveRuleUp(id: rule.id)
                        }
                    ),
                    SkydiveAXButtonNode(
                        identifier: "settings.customInstructions.moveDown.\(idString)",
                        label: CustomInstructionsSettingsTabDescriptor.moveDownButtonLabel,
                        isEnabledFlag: row.canMoveDown,
                        actionHandler: {
                            liveInteraction.moveRuleDown(id: rule.id)
                        }
                    ),
                    SkydiveAXButtonNode(
                        identifier: "settings.customInstructions.edit.\(idString)",
                        label: CustomInstructionsSettingsTabDescriptor.editButtonLabel,
                        actionHandler: {
                            liveInteraction.beginEditing(rule)
                        }
                    ),
                    SkydiveAXButtonNode(
                        identifier: "settings.customInstructions.delete.\(idString)",
                        label: CustomInstructionsSettingsTabDescriptor.deleteButtonLabel,
                        actionHandler: {
                            liveInteraction.deleteRule(id: rule.id)
                        }
                    )
                ]
                children.append(
                    SkydiveAXGroupNode(
                        identifier: "settings.customInstructions.row.\(idString)",
                        label: rule.instructionText,
                        children: rowChildren
                    )
                )
            }

            let rootGroup = SkydiveAXGroupNode(
                identifier: "settings.tabContent.customInstructions",
                label: "Custom Instructions",
                children: children
            )
            let signature = "customInstructions|\(String(describing: liveDescriptor))|\(state.scopeKind.rawValue)|\(state.bundleIdentifierInput)|\(state.instructionTextInput)"
            return (signature, [rootGroup])
        }
    }

    private func budgetHeaderCard(descriptor: CustomInstructionsSettingsTabDescriptor) -> some View {
        let meterColor = meterToken(for: descriptor.budgetMeterTone)
        let cap = max(1, descriptor.budget.hardCapTokens)
        let fillFraction = min(1.0, max(0.0, Double(descriptor.budget.enabledTotalTokens) / Double(cap)))

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Custom Instructions (Saved 0600 Local Preferences)")
                        .font(FontLoader.bodyFont(size: 14, weight: .semiBold))
                        .foregroundStyle(theme.inkPrimary.color)

                    Text("Rules apply locally and are disclosed in the 4-field Provenance Strip and Turn Payload Inspector.")
                        .font(FontLoader.bodyFont(size: 11, weight: .regular))
                        .foregroundStyle(theme.inkSecondary.color)
                }

                Spacer(minLength: 8)

                Text(descriptor.budgetMeterLabel)
                    .font(FontLoader.monoFont(size: 12))
                    .foregroundStyle(meterColor.color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(theme.surfacePrimary.color)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(meterColor.color, lineWidth: 1)
                    )
                    .accessibilityLabel(descriptor.budgetMeterLabel)
                    .accessibilityValue(descriptor.budgetMeterLabel)
                    .accessibilityIdentifier("settings.customInstructions.budgetMeterLabel")
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(theme.surfacePrimary.color)
                        .frame(height: 6)

                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(meterColor.color)
                        .frame(width: max(0, proxy.size.width * fillFraction), height: 6)
                }
            }
            .frame(height: 6)

            Text(CustomInstructionsSettingsTabDescriptor.precedenceDisclosureText)
                .font(FontLoader.bodyFont(size: 11, weight: .regular))
                .foregroundStyle(theme.inkSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(CustomInstructionsSettingsTabDescriptor.precedenceDisclosureText)
                .accessibilityValue(CustomInstructionsSettingsTabDescriptor.precedenceDisclosureText)
                .accessibilityIdentifier("settings.customInstructions.precedenceDisclosure")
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

    private func validationBannerView(message: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Circle()
                .fill(theme.accentPink.color)
                .frame(width: 7, height: 7)

            Text(message)
                .font(FontLoader.bodyFont(size: 12, weight: .medium))
                .foregroundStyle(theme.inkPrimary.color)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            Button {
                interaction.dismissValidationMessage()
            } label: {
                Text(CustomInstructionsSettingsTabDescriptor.dismissButtonLabel)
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
            .accessibilityLabel(CustomInstructionsSettingsTabDescriptor.dismissButtonLabel)
            .accessibilityIdentifier("settings.customInstructions.validationDismissButton")
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfaceElevated.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(theme.accentPink.color, lineWidth: 1.5)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(message)
        .accessibilityValue(message)
        .accessibilityIdentifier("settings.customInstructions.validationBanner")
    }

    private func editorFormCard(descriptor: CustomInstructionsSettingsTabDescriptor) -> some View {
        let state = draftState
        let bundleIDBinding = Binding<String>(
            get: { state.bundleIdentifierInput },
            set: { updated in
                state.bundleIdentifierInput = updated
                state.localValidationMessage = nil
                state.isDraftOverflowBannerDismissed = false
            }
        )
        let instructionBinding = Binding<String>(
            get: { state.instructionTextInput },
            set: { updated in
                state.instructionTextInput = updated
                state.localValidationMessage = nil
                state.isDraftOverflowBannerDismissed = false
            }
        )
        let draftCountColor: SkydiveColorToken = descriptor.draftExceedsBudget
            ? theme.accentPink
            : (descriptor.draftTokenCost > 0 ? theme.accentCyan : theme.inkSecondary)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(descriptor.isEditingExistingRule ? "Edit Custom Instruction" : "Add Custom Instruction")
                    .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)

                Spacer(minLength: 8)

                Button {
                    interaction.selectScope(.allApps)
                } label: {
                    Text(CustomInstructionDraftScopeKind.allApps.displayLabel)
                        .font(FontLoader.monoFont(size: 11))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: (state.scopeKind == .allApps) ? .activeCyan : .neutral,
                        cornerRadius: 5,
                        horizontalPadding: 8,
                        verticalPadding: 4
                    )
                )
                .accessibilityLabel("All Apps")
                .accessibilityIdentifier("settings.customInstructions.scopePicker.allApps")

                Button {
                    interaction.selectScope(.perApp)
                } label: {
                    Text(CustomInstructionDraftScopeKind.perApp.displayLabel)
                        .font(FontLoader.monoFont(size: 11))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: (state.scopeKind == .perApp) ? .activeCyan : .neutral,
                        cornerRadius: 5,
                        horizontalPadding: 8,
                        verticalPadding: 4
                    )
                )
                .accessibilityLabel("Per-App")
                .accessibilityIdentifier("settings.customInstructions.scopePicker.perApp")
            }

            if state.scopeKind == .perApp {
                HStack(spacing: 8) {
                    TextField("app.skydive.chart-fixture", text: bundleIDBinding)
                        .textFieldStyle(.plain)
                        .font(FontLoader.monoFont(size: 12))
                        .foregroundStyle(theme.inkPrimary.color)
                        .padding(6)
                        .background(theme.surfacePrimary.color)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(theme.border.color, lineWidth: 1)
                        )
                        .accessibilityLabel("Target App Bundle Identifier")
                        .accessibilityIdentifier("settings.customInstructions.bundleIDField")

                    Button {
                        interaction.useFrontmostApp()
                    } label: {
                        Text(CustomInstructionsSettingsTabDescriptor.useFrontmostAppButtonLabel)
                            .font(FontLoader.monoFont(size: 11))
                    }
                    .buttonStyle(
                        SkydiveHUDButtonStyle(
                            theme: theme,
                            tone: .neutral,
                            cornerRadius: 5,
                            horizontalPadding: 8,
                            verticalPadding: 5
                        )
                    )
                    .accessibilityLabel(CustomInstructionsSettingsTabDescriptor.useFrontmostAppButtonLabel)
                    .accessibilityIdentifier("settings.customInstructions.useFrontmostAppButton")
                }
            }

            TextField("e.g. Default note app is SkydiveNoteFixtureA", text: instructionBinding)
                .textFieldStyle(.plain)
                .font(FontLoader.bodyFont(size: 12, weight: .regular))
                .foregroundStyle(theme.inkPrimary.color)
                .padding(8)
                .background(theme.surfacePrimary.color)
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(
                            descriptor.draftExceedsBudget ? theme.accentPink.color : theme.border.color,
                            lineWidth: descriptor.draftExceedsBudget ? 1.5 : 1.0
                        )
                )
                .accessibilityLabel("Custom Instruction Text")
                .accessibilityIdentifier("settings.customInstructions.instructionTextField")

            HStack(alignment: .center, spacing: 8) {
                Text(descriptor.draftTokenCountLabel)
                    .font(FontLoader.monoFont(size: 11))
                    .foregroundStyle(draftCountColor.color)
                    .accessibilityLabel(descriptor.draftTokenCountLabel)
                    .accessibilityValue(descriptor.draftTokenCountLabel)
                    .accessibilityIdentifier("settings.customInstructions.draftTokenCountLabel")

                Spacer(minLength: 8)

                if descriptor.isEditingExistingRule {
                    Button {
                        interaction.cancelEdit()
                    } label: {
                        Text(CustomInstructionsSettingsTabDescriptor.cancelEditButtonLabel)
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
                    .accessibilityLabel(CustomInstructionsSettingsTabDescriptor.cancelEditButtonLabel)
                    .accessibilityIdentifier("settings.customInstructions.cancelEditButton")
                }

                Button {
                    interaction.saveDraft()
                } label: {
                    Text(descriptor.saveButtonLabel)
                        .font(FontLoader.monoFont(size: 11))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: descriptor.draftExceedsBudget ? .pinkStop : .activeCyan,
                        cornerRadius: 5,
                        horizontalPadding: 10,
                        verticalPadding: 4
                    )
                )
                .accessibilityLabel(descriptor.saveButtonLabel)
                .accessibilityIdentifier("settings.customInstructions.saveRuleButton")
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

    private func savedRulesSection(descriptor: CustomInstructionsSettingsTabDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Saved Rules (\(descriptor.budget.enabledRuleCount) enabled / \(descriptor.budget.totalRuleCount) total)")
                    .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)

                Spacer(minLength: 8)
            }

            if descriptor.rules.isEmpty {
                Text("No custom instructions saved yet. Add a global (All Apps) or Per-App rule above.")
                    .font(FontLoader.bodyFont(size: 11, weight: .regular))
                    .foregroundStyle(theme.inkSecondary.color)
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
            } else {
                ForEach(descriptor.rules) { row in
                    ruleRowCard(row: row)
                }
            }
        }
    }

    private func ruleRowCard(row: CustomInstructionRuleRowDescriptor) -> some View {
        let rule = row.rule
        let idString = rule.id.uuidString
        let enabledBinding = Binding<Bool>(
            get: { rule.isEnabled },
            set: { updated in
                interaction.setRuleEnabled(id: rule.id, isEnabled: updated)
            }
        )
        let scopeBorderToken = rule.scope.isAllApps ? theme.accentCyan : theme.border
        let rowBorderToken = row.isBeingEdited ? theme.accentCyan : theme.border

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Toggle(isOn: enabledBinding) {
                    Text("Enable Custom Instruction")
                }
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(theme.accentCyan.color)
                .accessibilityLabel("Enable Custom Instruction")
                .accessibilityIdentifier("settings.customInstructions.toggle.\(idString)")

                Text(row.scopeBadgeLabel)
                    .font(FontLoader.monoFont(size: 10))
                    .foregroundStyle(rule.scope.isAllApps ? theme.accentCyan.color : theme.inkPrimary.color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(theme.surfacePrimary.color)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(scopeBorderToken.color, lineWidth: 1)
                    )
                    .accessibilityLabel(row.scopeBadgeLabel)
                    .accessibilityIdentifier("settings.customInstructions.scopeBadge.\(idString)")

                Text(row.tokenBadgeLabel)
                    .font(FontLoader.monoFont(size: 10))
                    .foregroundStyle(theme.inkSecondary.color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(theme.surfacePrimary.color)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(theme.border.color, lineWidth: 1)
                    )
                    .accessibilityLabel(row.tokenBadgeLabel)
                    .accessibilityIdentifier("settings.customInstructions.tokenBadge.\(idString)")

                Spacer(minLength: 4)

                Button {
                    interaction.moveRuleUp(id: rule.id)
                } label: {
                    Text(CustomInstructionsSettingsTabDescriptor.moveUpButtonLabel)
                        .font(FontLoader.monoFont(size: 11))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: .neutral,
                        isEnabled: row.canMoveUp,
                        cornerRadius: 5,
                        horizontalPadding: 6,
                        verticalPadding: 3
                    )
                )
                .disabled(!row.canMoveUp)
                .accessibilityLabel(CustomInstructionsSettingsTabDescriptor.moveUpButtonLabel)
                .accessibilityIdentifier("settings.customInstructions.moveUp.\(idString)")

                Button {
                    interaction.moveRuleDown(id: rule.id)
                } label: {
                    Text(CustomInstructionsSettingsTabDescriptor.moveDownButtonLabel)
                        .font(FontLoader.monoFont(size: 11))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: .neutral,
                        isEnabled: row.canMoveDown,
                        cornerRadius: 5,
                        horizontalPadding: 6,
                        verticalPadding: 3
                    )
                )
                .disabled(!row.canMoveDown)
                .accessibilityLabel(CustomInstructionsSettingsTabDescriptor.moveDownButtonLabel)
                .accessibilityIdentifier("settings.customInstructions.moveDown.\(idString)")

                Button {
                    interaction.beginEditing(rule)
                } label: {
                    Text(CustomInstructionsSettingsTabDescriptor.editButtonLabel)
                        .font(FontLoader.monoFont(size: 11))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: row.isBeingEdited ? .activeCyan : .neutral,
                        cornerRadius: 5,
                        horizontalPadding: 6,
                        verticalPadding: 3
                    )
                )
                .accessibilityLabel(CustomInstructionsSettingsTabDescriptor.editButtonLabel)
                .accessibilityIdentifier("settings.customInstructions.edit.\(idString)")

                Button {
                    interaction.deleteRule(id: rule.id)
                } label: {
                    Text(CustomInstructionsSettingsTabDescriptor.deleteButtonLabel)
                        .font(FontLoader.monoFont(size: 11))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: .pinkStop,
                        cornerRadius: 5,
                        horizontalPadding: 6,
                        verticalPadding: 3
                    )
                )
                .accessibilityLabel(CustomInstructionsSettingsTabDescriptor.deleteButtonLabel)
                .accessibilityIdentifier("settings.customInstructions.delete.\(idString)")
            }

            Text(rule.instructionText)
                .font(FontLoader.bodyFont(size: 12, weight: .regular))
                .foregroundStyle(rule.isEnabled ? theme.inkPrimary.color : theme.inkSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfaceElevated.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(rowBorderToken.color, lineWidth: row.isBeingEdited ? 1.5 : 1.0)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.customInstructions.row.\(idString)")
    }

    private func meterToken(for tone: CustomInstructionBudgetMeterTone) -> SkydiveColorToken {
        switch tone {
        case .healthyCyan:
            return theme.accentCyan
        case .warningAmber:
            return theme.accentAmber
        case .overflowPink:
            return theme.accentPink
        }
    }
}
