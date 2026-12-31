import AppKit
import Foundation
import Observation
import SkydiveCore
import SwiftUI

@MainActor
@Observable
public final class CLISignInDrawerState {
    private static let unavailableControllerMessage = "CLI auth controller is unavailable in this session."

    public var selectedKind: CLIRuntimeKind
    public var snapshotsByKind: [CLIRuntimeKind: CLIRuntimeAuthSnapshot]
    public var isExpanded: Bool
    public var inlineNotice: String?

    @ObservationIgnored
    private let authController: (any CLIRuntimeAuthControlling)?
    @ObservationIgnored
    private var pollingTask: Task<Void, Never>?

    public init(
        authController: (any CLIRuntimeAuthControlling)? = nil,
        selectedKind: CLIRuntimeKind = .codexCLI,
        isExpanded: Bool = true
    ) {
        self.authController = authController
        self.selectedKind = selectedKind
        self.snapshotsByKind = [:]
        self.isExpanded = isExpanded
        self.inlineNotice = nil
    }

    public func currentSnapshot(for kind: CLIRuntimeKind? = nil) -> CLIRuntimeAuthSnapshot {
        let target = kind ?? selectedKind
        if let existing = snapshotsByKind[target] {
            return existing
        }
        return CLIRuntimeAuthSnapshot(
            kind: target,
            phase: authController == nil ? .error(Self.unavailableControllerMessage) : .unknown,
            binaryVerification: nil,
            isolatedRuntimeDirectoryPath: "Application Support/Skydive/\(target.isolatedDirectoryFolderName)",
            lastCheckedAt: nil
        )
    }

    public func applySnapshot(_ snapshot: CLIRuntimeAuthSnapshot) {
        snapshotsByKind[snapshot.kind] = snapshot
    }

    public func selectRuntime(_ kind: CLIRuntimeKind) {
        selectedKind = kind
        inlineNotice = nil
    }

    public func refreshStatus(for kind: CLIRuntimeKind? = nil) async {
        let target = kind ?? selectedKind
        guard let authController else {
            var current = currentSnapshot(for: target)
            current.phase = .error(Self.unavailableControllerMessage)
            applySnapshot(current)
            inlineNotice = Self.unavailableControllerMessage
            return
        }
        var checking = currentSnapshot(for: target)
        checking.phase = .checking
        applySnapshot(checking)
        let updated = await authController.refreshStatus(for: target)
        applySnapshot(updated)
        inlineNotice = nil
    }

    public func startSignIn(for kind: CLIRuntimeKind? = nil) async {
        let target = kind ?? selectedKind
        guard let authController else {
            var current = currentSnapshot(for: target)
            current.phase = .error(Self.unavailableControllerMessage)
            applySnapshot(current)
            inlineNotice = Self.unavailableControllerMessage
            return
        }
        let updated = await authController.startSignIn(for: target)
        applySnapshot(updated)
        if updated.phase.isSigningIn {
            startPolling(for: target)
        } else {
            stopPolling()
        }
    }

    public func cancelSignIn(for kind: CLIRuntimeKind? = nil) async {
        let target = kind ?? selectedKind
        stopPolling()
        guard let authController else {
            var current = currentSnapshot(for: target)
            current.phase = .error(Self.unavailableControllerMessage)
            applySnapshot(current)
            inlineNotice = Self.unavailableControllerMessage
            return
        }
        let updated = await authController.cancelSignIn(for: target)
        applySnapshot(updated)
        switch updated.phase {
        case .signedOut:
            inlineNotice = "Cancelled \(target.displayName) sign-in."
        case .signedIn:
            inlineNotice = "\(target.displayName) is still signed in."
        case .error(let message):
            inlineNotice = "Failed to cancel \(target.displayName) sign-in: \(message)"
        case .runtimeInvalid(let reason):
            inlineNotice = "Cancelled \(target.displayName) sign-in blocked: \(reason)"
        default:
            inlineNotice = "\(target.displayName) sign-in cancellation status: \(updated.phase.statusLabel)."
        }
    }

    public func signOut(for kind: CLIRuntimeKind? = nil) async {
        let target = kind ?? selectedKind
        stopPolling()
        guard let authController else {
            var current = currentSnapshot(for: target)
            current.phase = .error(Self.unavailableControllerMessage)
            applySnapshot(current)
            inlineNotice = Self.unavailableControllerMessage
            return
        }
        let updated = await authController.signOut(for: target)
        applySnapshot(updated)
        switch updated.phase {
        case .signedOut:
            inlineNotice = "Signed out of isolated \(target.displayName) runtime."
        case .error(let message):
            inlineNotice = "Sign-out failed for \(target.displayName): \(message)"
        case .runtimeInvalid(let reason):
            inlineNotice = "Sign-out blocked for \(target.displayName): \(reason)"
        case .signedIn:
            inlineNotice = "Sign-out did not complete: \(target.displayName) is still signed in."
        default:
            inlineNotice = "Sign-out status for \(target.displayName): \(updated.phase.statusLabel)."
        }
    }

    public func addPassivePresetEndpoint(for kind: CLIRuntimeKind, to coordinator: any SessionCoordinating) {
        guard let template = ModelPickerDescriptor.passivePresetTemplate(for: kind.endpointPreset) else {
            return
        }
        coordinator.ensurePresetEndpointConfiguredIfAbsent(template)
        inlineNotice = "Added \(kind.displayName) to Model Picker (passive until explicitly selected)."
    }

    public func stopPolling() {
        pollingTask?.cancel()
        pollingTask = nil
    }

    private func startPolling(for kind: CLIRuntimeKind) {
        stopPolling()
        guard let authController else { return }
        pollingTask = Task { [weak self] in
            for _ in 0..<240 {
                try? await Task.sleep(for: .milliseconds(500))
                if Task.isCancelled { return }
                let latest = await authController.snapshot(for: kind)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.applySnapshot(latest)
                }
                if !latest.phase.isSigningIn {
                    return
                }
            }
        }
    }
}

@MainActor
public struct CLISignInDrawerView: View {
    private let coordinator: any SessionCoordinating
    private let state: CLISignInDrawerState
    private let theme: SkydiveTheme

    public init(
        coordinator: any SessionCoordinating,
        state: CLISignInDrawerState,
        theme: SkydiveTheme = .dark
    ) {
        self.coordinator = coordinator
        self.state = state
        self.theme = theme
    }

    public var body: some View {
        let snapshot = state.currentSnapshot(for: state.selectedKind)
        VStack(alignment: .leading, spacing: 10) {
            headerRow
            if state.isExpanded {
                runtimeSelectorRow
                runtimeDetailsCard(snapshot: snapshot)
                signInPhaseCard(snapshot: snapshot)
                actionButtonsRow(snapshot: snapshot)
                passivePresetRow
                provenanceNoticeRow(kind: state.selectedKind)
                if let notice = state.inlineNotice, !notice.isEmpty {
                    Text(notice)
                        .font(FontLoader.bodyFont(size: 11, weight: .medium))
                        .foregroundStyle(isErrorNoticePhase(snapshot.phase) ? theme.accentAmber.color : theme.accentCyan.color)
                        .accessibilityIdentifier("cliSignIn.inlineNotice")
                }
            }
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
        .accessibilityIdentifier("cliSignIn.drawer")
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Text("Official CLI Subscription Runtimes (Isolated, Zero Credential Sharing)")
                .font(FontLoader.bodyFont(size: 12, weight: .semiBold))
                .foregroundStyle(theme.inkPrimary.color)
            Spacer(minLength: 4)
            Button {
                state.isExpanded.toggle()
            } label: {
                Text(ControlLabelText.canonical(state.isExpanded ? "Hide" : "Show"))
                    .font(FontLoader.monoFont(size: 11))
            }
            .buttonStyle(
                SkydiveHUDButtonStyle(theme: theme, tone: .neutral, cornerRadius: 5, horizontalPadding: 8, verticalPadding: 3)
            )
            .accessibilityIdentifier("cliSignIn.toggleExpanded")
        }
    }

    private var runtimeSelectorRow: some View {
        HStack(spacing: 6) {
            ForEach(CLIRuntimeKind.allCases) { kind in
                let isSelected = (state.selectedKind == kind)
                Button {
                    state.selectRuntime(kind)
                } label: {
                    Text(kind.displayName)
                        .font(FontLoader.monoFont(size: 11))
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
                .accessibilityIdentifier("cliSignIn.selectRuntime.\(kind.rawValue)")
            }
            Spacer(minLength: 0)
        }
    }

    private func runtimeDetailsCard(snapshot: CLIRuntimeAuthSnapshot) -> some View {
        let verification = snapshot.binaryVerification
        let sigValid = verification?.isValidOfficialSignature == true
        let sigLabel: String
        let sigColor: SkydiveColorToken
        if let verification {
            sigLabel = sigValid
                ? "Signature Valid (\(verification.teamIdentifier ?? "verified"))"
                : "Signature Invalid"
            sigColor = sigValid ? theme.accentCyan : theme.accentPink
        } else {
            sigLabel = "Signature Unchecked"
            sigColor = theme.inkSecondary
        }

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Auth Phase: \(snapshot.phase.statusLabel)")
                    .font(FontLoader.monoFont(size: 11))
                    .foregroundStyle(snapshot.phase.isSignedIn ? theme.accentCyan.color : theme.inkPrimary.color)
                    .accessibilityIdentifier("cliSignIn.phaseLabel")
                Text(sigLabel)
                    .font(FontLoader.monoFont(size: 10))
                    .foregroundStyle(sigColor.color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(theme.surfacePrimary.color))
                    .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(sigColor.color, lineWidth: 1))
                    .accessibilityIdentifier("cliSignIn.signatureBadge")
                Spacer(minLength: 0)
            }
            Text("Isolated Dir (0700): \(snapshot.isolatedRuntimeDirectoryPath)")
                .font(FontLoader.monoFont(size: 10))
                .foregroundStyle(theme.inkSecondary.color)
                .lineLimit(2)
                .accessibilityIdentifier("cliSignIn.isolatedDirPath")
            if let diag = verification?.diagnosticMessage, !diag.isEmpty {
                Text(diag)
                    .font(FontLoader.bodyFont(size: 11, weight: .regular))
                    .foregroundStyle(theme.accentAmber.color)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(theme.surfacePrimary.color))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(theme.border.color, lineWidth: 1))
    }

    @ViewBuilder
    private func signInPhaseCard(snapshot: CLIRuntimeAuthSnapshot) -> some View {
        switch snapshot.phase {
        case .signingIn(let verificationURL, let userCode, let instructions):
            VStack(alignment: .leading, spacing: 6) {
                if let instructions, !instructions.isEmpty {
                    Text(instructions)
                        .font(FontLoader.bodyFont(size: 11, weight: .medium))
                        .foregroundStyle(theme.inkPrimary.color)
                }
                if let verificationURL, let url = URL(string: verificationURL), url.scheme?.lowercased() == "https" {
                    HStack(spacing: 8) {
                        Button {
                            NSWorkspace.shared.open(url)
                        } label: {
                            Text(ControlLabelText.canonical("Open Official Sign-In URL"))
                                .font(FontLoader.monoFont(size: 11))
                        }
                        .buttonStyle(SkydiveHUDButtonStyle(theme: theme, tone: .activeCyan, cornerRadius: 5, horizontalPadding: 8, verticalPadding: 3))
                        .accessibilityIdentifier("cliSignIn.openURLButton")

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(verificationURL, forType: .string)
                            state.inlineNotice = "Copied sign-in URL."
                        } label: {
                            Text(ControlLabelText.canonical("Copy URL"))
                                .font(FontLoader.monoFont(size: 11))
                        }
                        .buttonStyle(SkydiveHUDButtonStyle(theme: theme, tone: .neutral, cornerRadius: 5, horizontalPadding: 8, verticalPadding: 3))
                    }
                    Text(verificationURL)
                        .font(FontLoader.monoFont(size: 10))
                        .foregroundStyle(theme.inkSecondary.color)
                        .lineLimit(2)
                        .accessibilityIdentifier("cliSignIn.verificationURL")
                }
                if let userCode, !userCode.isEmpty {
                    HStack(spacing: 8) {
                        Text("One-Time Code: \(userCode)")
                            .font(FontLoader.monoFont(size: 12))
                            .foregroundStyle(theme.accentCyan.color)
                            .accessibilityIdentifier("cliSignIn.userCode")
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(userCode, forType: .string)
                            state.inlineNotice = "Copied one-time code."
                        } label: {
                            Text(ControlLabelText.canonical("Copy Code"))
                                .font(FontLoader.monoFont(size: 11))
                        }
                        .buttonStyle(SkydiveHUDButtonStyle(theme: theme, tone: .neutral, cornerRadius: 5, horizontalPadding: 8, verticalPadding: 3))
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(theme.surfacePrimary.color))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(theme.accentCyan.color, lineWidth: 1))

        case .signedIn(let summary):
            Text("Signed in to isolated runtime: \(summary ?? state.selectedKind.payerLabel)")
                .font(FontLoader.bodyFont(size: 11, weight: .medium))
                .foregroundStyle(theme.accentCyan.color)

        case .runtimeInvalid(let reason):
            Text("Runtime blocked (fail-closed): \(reason)")
                .font(FontLoader.bodyFont(size: 11, weight: .medium))
                .foregroundStyle(theme.accentPink.color)

        case .error(let message):
            Text("Error: \(message)")
                .font(FontLoader.bodyFont(size: 11, weight: .medium))
                .foregroundStyle(theme.accentAmber.color)

        case .unknown, .checking, .signedOut:
            EmptyView()
        }
    }

    private func actionButtonsRow(snapshot: CLIRuntimeAuthSnapshot) -> some View {
        HStack(spacing: 8) {
            Button {
                Task { await state.startSignIn() }
            } label: {
                Text(ControlLabelText.canonical("Sign In via Official CLI"))
                    .font(FontLoader.monoFont(size: 11))
            }
            .buttonStyle(SkydiveHUDButtonStyle(theme: theme, tone: .activeCyan, cornerRadius: 5, horizontalPadding: 8, verticalPadding: 4))
            .accessibilityIdentifier("cliSignIn.startButton")

            if snapshot.phase.isSigningIn {
                Button {
                    Task { await state.cancelSignIn() }
                } label: {
                    Text(ControlLabelText.canonical("Cancel"))
                        .font(FontLoader.monoFont(size: 11))
                }
                .buttonStyle(SkydiveHUDButtonStyle(theme: theme, tone: .neutral, cornerRadius: 5, horizontalPadding: 8, verticalPadding: 4))
                .accessibilityIdentifier("cliSignIn.cancelButton")
            }

            Button {
                Task { await state.refreshStatus() }
            } label: {
                Text(ControlLabelText.canonical("Check Status"))
                    .font(FontLoader.monoFont(size: 11))
            }
            .buttonStyle(SkydiveHUDButtonStyle(theme: theme, tone: .neutral, cornerRadius: 5, horizontalPadding: 8, verticalPadding: 4))
            .accessibilityIdentifier("cliSignIn.checkStatusButton")

            Button {
                Task { await state.signOut() }
            } label: {
                Text(ControlLabelText.canonical("Sign Out"))
                    .font(FontLoader.monoFont(size: 11))
            }
            .buttonStyle(SkydiveHUDButtonStyle(theme: theme, tone: .neutral, cornerRadius: 5, horizontalPadding: 8, verticalPadding: 4))
            .accessibilityIdentifier("cliSignIn.signOutButton")

            Spacer(minLength: 0)
        }
    }

    private var passivePresetRow: some View {
        HStack(spacing: 8) {
            Button {
                state.addPassivePresetEndpoint(for: .codexCLI, to: coordinator)
            } label: {
                Text(ControlLabelText.canonical("Add Codex CLI"))
                    .font(FontLoader.monoFont(size: 11))
            }
            .buttonStyle(SkydiveHUDButtonStyle(theme: theme, tone: .neutral, cornerRadius: 5, horizontalPadding: 8, verticalPadding: 4))
            .accessibilityIdentifier("cliSignIn.addCodexPreset")

            Button {
                state.addPassivePresetEndpoint(for: .claudeCodeCLI, to: coordinator)
            } label: {
                Text(ControlLabelText.canonical("Add Claude Code CLI"))
                    .font(FontLoader.monoFont(size: 11))
            }
            .buttonStyle(SkydiveHUDButtonStyle(theme: theme, tone: .neutral, cornerRadius: 5, horizontalPadding: 8, verticalPadding: 4))
            .accessibilityIdentifier("cliSignIn.addClaudePreset")

            Spacer(minLength: 0)
        }
    }

    private func isErrorNoticePhase(_ phase: CLIRuntimeAuthPhase) -> Bool {
        switch phase {
        case .error, .runtimeInvalid:
            return true
        default:
            return false
        }
    }

    private func provenanceNoticeRow(kind: CLIRuntimeKind) -> some View {
        let model = kind.defaultModelIdentifier
        let brain = (kind == .codexCLI)
            ? "Codex CLI (\(model)) -> OpenAI (ChatGPT)"
            : "Claude Code CLI (\(model)) -> Anthropic (Claude)"
        return Text("Provenance — Brain: \(brain) | Payer: \(kind.payerLabel) | Sent: Text + AX/OCR (+ROI Img) | Motor: \(ProvenanceBadge.defaultMotorEnvironmentLabel)")
            .font(FontLoader.monoFont(size: 10))
            .foregroundStyle(theme.inkSecondary.color)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("cliSignIn.provenanceNotice")
    }
}
