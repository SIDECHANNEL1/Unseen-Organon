import AppKit
import Observation
import SkydiveCore
import SwiftUI

public struct SkydiveHUDTranscriptRowStyle: Sendable, Equatable {
    public let speakerLabel: String
    public let inkToken: SkydiveColorToken
    public let accessibilityIdentifier: String
    public let isVolatileUserSpeech: Bool

    public init(
        speakerLabel: String,
        inkToken: SkydiveColorToken,
        accessibilityIdentifier: String,
        isVolatileUserSpeech: Bool
    ) {
        self.speakerLabel = speakerLabel
        self.inkToken = inkToken
        self.accessibilityIdentifier = accessibilityIdentifier
        self.isVolatileUserSpeech = isVolatileUserSpeech
    }
}

public struct SkydiveHUDLayoutDescriptor: Sendable, Equatable {
    public let sessionState: SessionState
    public let inputModality: InputModality
    public let hudPillLabel: String
    public let provenanceFields: ProvenanceStripFields
    public let selectedActionSpeed: ActionSpeedProfile
    public let showsHeaderResumeButton: Bool
    public let headerResumeLabel: String
    public let headerStopLabel: String
    public let headerMinimiseLabel: String
    public let bannerDescriptor: SessionStateBannerDescriptor?
    public let isTurnInspectorPresented: Bool
    public let modalityToggleControl: InlineControlID
    public let modalityToggleLabel: String
    public let micMuteControl: InlineControlID?
    public let micMuteLabel: String?
    public let showsModelSelectorButton: Bool
    public let modelSelectorLabel: String
    public let showsClearAnnotationsButton: Bool
    public let clearAnnotationsLabel: String
    public let isTTSSpeaking: Bool
    public let speakingBadgeLabel: String?
    public let audioDiagnosticNotice: String?

    public static func transcriptRowStyle(
        for entry: TranscriptEntry,
        theme: SkydiveTheme
    ) -> SkydiveHUDTranscriptRowStyle {
        switch entry.role {
        case .user:
            if entry.isFinal {
                return SkydiveHUDTranscriptRowStyle(
                    speakerLabel: "You",
                    inkToken: theme.inkPrimary,
                    accessibilityIdentifier: "hud.transcript.finalUserRow",
                    isVolatileUserSpeech: false
                )
            } else {
                return SkydiveHUDTranscriptRowStyle(
                    speakerLabel: "You",
                    inkToken: theme.inkSecondary,
                    accessibilityIdentifier: "hud.transcript.volatileUserRow",
                    isVolatileUserSpeech: true
                )
            }
        case .assistant:
            return SkydiveHUDTranscriptRowStyle(
                speakerLabel: "Skydive",
                inkToken: entry.isFinal ? theme.inkPrimary : theme.inkSecondary,
                accessibilityIdentifier: "hud.transcript.assistantRow",
                isVolatileUserSpeech: false
            )
        }
    }

    public static func resolve(
        sessionState: SessionState,
        inputModality: InputModality,
        actionSpeedProfile: ActionSpeedProfile,
        provenanceBadge: ProvenanceBadge,
        isTurnInspectorPresented: Bool,
        hasActiveOverlays: Bool,
        quotaOrLimitNotice: String? = nil,
        isTTSSpeaking: Bool = false,
        lastAudioDiagnosticNotice: String? = nil
    ) -> SkydiveHUDLayoutDescriptor {
        let presentation = SessionStatePresentation.resolve(for: sessionState, modality: inputModality)
        let showsResume = sessionState.isPaused && presentation.controls.contains(.resume)
        let toggleTarget = inputModality.toggled
        let toggleControl = InlineControlID.modalityToggle(target: toggleTarget)

        let resolvedMicControl: InlineControlID?
        if inputModality == .voice {
            resolvedMicControl = (sessionState == .muted || sessionState == .stopped) ? .unmuteMic : .muteMic
        } else {
            resolvedMicControl = nil
        }

        let trimmedDiagnostic = lastAudioDiagnosticNotice?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDiagnostic = (trimmedDiagnostic?.isEmpty == false) ? trimmedDiagnostic : nil

        return SkydiveHUDLayoutDescriptor(
            sessionState: sessionState,
            inputModality: inputModality,
            hudPillLabel: presentation.hudPill,
            provenanceFields: ProvenanceStripFields(badge: provenanceBadge),
            selectedActionSpeed: actionSpeedProfile,
            showsHeaderResumeButton: showsResume,
            headerResumeLabel: InlineControlID.resume.label,
            headerStopLabel: InlineControlID.stopPink.label,
            headerMinimiseLabel: "X",
            bannerDescriptor: SessionStateBannerDescriptor.resolve(
                for: sessionState,
                modality: inputModality,
                quotaOrLimitNotice: quotaOrLimitNotice
            ),
            isTurnInspectorPresented: isTurnInspectorPresented,
            modalityToggleControl: toggleControl,
            modalityToggleLabel: toggleControl.label,
            micMuteControl: resolvedMicControl,
            micMuteLabel: resolvedMicControl?.label,
            showsModelSelectorButton: presentation.controls.contains(.modelSelector),
            modelSelectorLabel: InlineControlID.modelSelector.label,
            showsClearAnnotationsButton: hasActiveOverlays,
            clearAnnotationsLabel: "Clear Annotations",
            isTTSSpeaking: isTTSSpeaking,
            speakingBadgeLabel: isTTSSpeaking ? "Speaking" : nil,
            audioDiagnosticNotice: resolvedDiagnostic
        )
    }

    @MainActor
    public static func resolve(from coordinator: any SessionCoordinating) -> SkydiveHUDLayoutDescriptor {
        resolve(
            sessionState: coordinator.sessionState,
            inputModality: coordinator.inputModality,
            actionSpeedProfile: coordinator.actionSpeedProfile,
            provenanceBadge: coordinator.provenanceBadge,
            isTurnInspectorPresented: coordinator.isTurnInspectorPresented,
            hasActiveOverlays: coordinator.hasActiveOverlays,
            quotaOrLimitNotice: coordinator.lastQuotaOrLimitNotice,
            isTTSSpeaking: coordinator.isTTSSpeaking,
            lastAudioDiagnosticNotice: coordinator.lastAudioDiagnosticNotice
        )
    }
}

@MainActor
@Observable
public final class SkydiveHUDComposerState {
    public var draftText: String
    public var composerTypingState: ComposerTypingState

    public init(
        draftText: String = "",
        composerTypingState: ComposerTypingState = .inactive
    ) {
        self.draftText = draftText
        self.composerTypingState = composerTypingState
    }
}

@MainActor
public struct SkydiveHUDView: View {
    private let coordinator: any SessionCoordinating
    private let composerState: SkydiveHUDComposerState
    private let effectiveAppearanceOverride: NSAppearance?
    private let onMinimise: () -> Void
    private let onComposerFocusChanged: ((Bool) -> Void)?
    private let onInspectorExpansionChanged: ((Bool) -> Void)?

    public init(
        coordinator: any SessionCoordinating,
        composerState: SkydiveHUDComposerState = SkydiveHUDComposerState(),
        effectiveAppearanceOverride: NSAppearance? = nil,
        onMinimise: @escaping () -> Void = {},
        onComposerFocusChanged: ((Bool) -> Void)? = nil,
        onInspectorExpansionChanged: ((Bool) -> Void)? = nil
    ) {
        self.coordinator = coordinator
        self.composerState = composerState
        self.effectiveAppearanceOverride = effectiveAppearanceOverride
        self.onMinimise = onMinimise
        self.onComposerFocusChanged = onComposerFocusChanged
        self.onInspectorExpansionChanged = onInspectorExpansionChanged
    }

    public var body: some View {
        let theme = SkydiveTheme.resolveForAppAppearance(
            appearanceMode: coordinator.appearanceMode,
            effectiveAppearance: effectiveAppearanceOverride ?? NSApp?.effectiveAppearance
        )
        let layout = SkydiveHUDLayoutDescriptor.resolve(from: coordinator)
        let livePresentation = SessionStatePresentation.resolve(
            for: coordinator.sessionState,
            modality: coordinator.inputModality,
            composerTyping: composerState.composerTypingState
        )

        VStack(alignment: .leading, spacing: 10) {
            headerRow(layout: layout, livePresentation: livePresentation, theme: theme)

            if layout.isTurnInspectorPresented {
                TurnPayloadInspectorView(
                    entries: coordinator.turnInspectorEntries,
                    theme: theme,
                    onClose: {
                        coordinator.isTurnInspectorPresented = false
                        onInspectorExpansionChanged?(false)
                    }
                )
            }

            transcriptAndBannerSection(layout: layout, theme: theme)

            inputBarRow(layout: layout, theme: theme)
        }
        .padding(12)
        .background(theme.surfacePrimary.color)
        .background(
            hudAXBridge
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
        .overlay(
            Rectangle()
                .strokeBorder(theme.border.color, lineWidth: 1)
        )
        .environment(\.skydiveTheme, theme)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("hud.root")
    }

    private var hudAXBridge: SkydiveAXBridgeRepresentable {
        let activeCoordinator = coordinator
        let state = composerState
        let appearanceOverride = effectiveAppearanceOverride
        let minimiseCallback = onMinimise
        return SkydiveAXBridgeRepresentable {
            let liveTheme = SkydiveTheme.resolveForAppAppearance(
                appearanceMode: activeCoordinator.appearanceMode,
                effectiveAppearance: appearanceOverride ?? NSApp?.effectiveAppearance
            )
            let liveLayout = SkydiveHUDLayoutDescriptor.resolve(from: activeCoordinator)
            let livePresentation = SessionStatePresentation.resolve(
                for: activeCoordinator.sessionState,
                modality: activeCoordinator.inputModality,
                composerTyping: state.composerTypingState
            )

            var children: [NSView] = [
                SkydiveAXTextNode(
                    identifier: "hud.header.statePill",
                    text: liveLayout.hudPillLabel
                )
            ]

            if let speakingLabel = liveLayout.speakingBadgeLabel {
                children.append(
                    SkydiveAXTextNode(
                        identifier: "hud.header.speakingBadge",
                        text: speakingLabel
                    )
                )
            }
            if livePresentation.isMotorHeld {
                children.append(
                    SkydiveAXTextNode(
                        identifier: "hud.header.motorHoldBadge",
                        text: "Hold"
                    )
                )
            }
            if liveLayout.showsHeaderResumeButton {
                children.append(
                    SkydiveAXButtonNode(
                        identifier: "hud.header.resumeButton",
                        label: liveLayout.headerResumeLabel,
                        actionHandler: {
                            activeCoordinator.resumeSession()
                        }
                    )
                )
            }
            children.append(
                SkydiveAXButtonNode(
                    identifier: "hud.header.stopButton",
                    label: liveLayout.headerStopLabel,
                    actionHandler: {
                        activeCoordinator.stopSession()
                    }
                )
            )
            children.append(
                SkydiveAXButtonNode(
                    identifier: "hud.header.minimiseButton",
                    label: "Minimise HUD",
                    actionHandler: {
                        minimiseCallback()
                    }
                )
            )

            if let diagnosticNotice = liveLayout.audioDiagnosticNotice {
                children.append(
                    SkydiveAXTextNode(
                        identifier: "hud.audio.diagnosticNotice",
                        text: diagnosticNotice
                    )
                )
            }

            let visibleEntries = Array(activeCoordinator.transcriptEntries.suffix(6))
            if !visibleEntries.isEmpty {
                let rowNodes: [NSView] = visibleEntries.map { entry in
                    let rowStyle = Self.transcriptRowStyle(for: entry, theme: liveTheme)
                    return SkydiveAXTextNode(
                        identifier: rowStyle.accessibilityIdentifier,
                        text: "\(rowStyle.speakerLabel): \(entry.text)"
                    )
                }
                children.append(
                    SkydiveAXGroupNode(
                        identifier: "hud.transcriptList",
                        label: "Transcript",
                        children: rowNodes
                    )
                )
            }

            children.append(
                SkydiveAXButtonNode(
                    identifier: "hud.input.modalityToggle",
                    label: liveLayout.modalityToggleLabel,
                    actionHandler: {
                        activeCoordinator.toggleInputModality()
                    }
                )
            )

            if let micControl = liveLayout.micMuteControl, let micLabel = liveLayout.micMuteLabel {
                let willMute = (micControl == .muteMic)
                children.append(
                    SkydiveAXButtonNode(
                        identifier: "hud.input.micMuteButton",
                        label: micLabel,
                        actionHandler: {
                            activeCoordinator.setMicMuted(willMute)
                        }
                    )
                )
            }

            if liveLayout.showsModelSelectorButton {
                children.append(
                    SkydiveAXButtonNode(
                        identifier: "hud.input.modelButton",
                        label: liveLayout.modelSelectorLabel,
                        actionHandler: {
                            if let openTab = activeCoordinator.onOpenSettingsTab {
                                openTab(.modelsAndAccounts)
                            } else {
                                activeCoordinator.handleInlineControl(.modelSelector)
                            }
                        }
                    )
                )
            }

            if liveLayout.showsClearAnnotationsButton {
                children.append(
                    SkydiveAXButtonNode(
                        identifier: "hud.input.clearAnnotationsButton",
                        label: liveLayout.clearAnnotationsLabel,
                        actionHandler: {
                            activeCoordinator.clearAnnotations()
                        }
                    )
                )
            }

            let rootGroup = SkydiveAXGroupNode(
                identifier: "hud.root",
                label: "Skydive HUD",
                children: children
            )
            let transcriptSig = visibleEntries.map { "\($0.id.uuidString):\($0.isFinal):\($0.text)" }.joined(separator: ";")
            let signature = "hud|\(String(describing: liveLayout))|\(livePresentation.isMotorHeld)|\(transcriptSig)"
            return (signature, [rootGroup])
        }
    }

    public static func transcriptRowStyle(
        for entry: TranscriptEntry,
        theme: SkydiveTheme
    ) -> SkydiveHUDTranscriptRowStyle {
        SkydiveHUDLayoutDescriptor.transcriptRowStyle(for: entry, theme: theme)
    }

    private func headerRow(
        layout: SkydiveHUDLayoutDescriptor,
        livePresentation: SessionStatePresentation,
        theme: SkydiveTheme
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                statePillView(
                    label: layout.hudPillLabel,
                    state: layout.sessionState,
                    isMotorHeld: livePresentation.isMotorHeld,
                    theme: theme
                )

                if let speakingLabel = layout.speakingBadgeLabel {
                    Text(speakingLabel)
                        .font(FontLoader.monoFont(size: 10))
                        .foregroundStyle(theme.accentCyan.color)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(theme.surfaceElevated.color)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(theme.accentCyan.color, lineWidth: 1)
                        )
                        .lineLimit(1)
                        .accessibilityLabel(speakingLabel)
                        .accessibilityValue(speakingLabel)
                        .accessibilityIdentifier("hud.header.speakingBadge")
                }

                Spacer(minLength: 4)

                actionSpeedSelector(selected: layout.selectedActionSpeed, theme: theme)

                if layout.showsHeaderResumeButton {
                    Button {
                        coordinator.resumeSession()
                    } label: {
                        Text(layout.headerResumeLabel)
                            .font(FontLoader.monoFont(size: 12))
                    }
                    .buttonStyle(
                        SkydiveHUDButtonStyle(
                            theme: theme,
                            tone: .activeCyan,
                            cornerRadius: 6,
                            horizontalPadding: 8,
                            verticalPadding: 4
                        )
                    )
                    .accessibilityIdentifier("hud.header.resumeButton")
                }

                Button {
                    coordinator.stopSession()
                } label: {
                    Text(layout.headerStopLabel)
                        .font(FontLoader.bodyFont(size: 12, weight: .semiBold))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: .pinkStop,
                        cornerRadius: 6,
                        horizontalPadding: 10,
                        verticalPadding: 4
                    )
                )
                .accessibilityIdentifier("hud.header.stopButton")

                Button(action: onMinimise) {
                    Text(layout.headerMinimiseLabel)
                        .font(FontLoader.monoFont(size: 12))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: .neutral,
                        cornerRadius: 6,
                        horizontalPadding: 7,
                        verticalPadding: 4
                    )
                )
                .accessibilityLabel("Minimise HUD")
                .accessibilityIdentifier("hud.header.minimiseButton")
            }

            ProvenanceStripView(
                badge: coordinator.provenanceBadge,
                theme: theme,
                isInspectorExpanded: layout.isTurnInspectorPresented,
                onToggleInspector: {
                    coordinator.isTurnInspectorPresented.toggle()
                    onInspectorExpansionChanged?(coordinator.isTurnInspectorPresented)
                }
            )
        }
    }

    private func statePillView(
        label: String,
        state: SessionState,
        isMotorHeld: Bool,
        theme: SkydiveTheme
    ) -> some View {
        let accent = theme.accentToken(for: state)

        return HStack(spacing: 6) {
            Circle()
                .fill(accent.color)
                .frame(width: 8, height: 8)

            Text(label)
                .font(FontLoader.bodyFont(size: 12, weight: .semiBold))
                .foregroundStyle(theme.inkPrimary.color)
                .lineLimit(1)
                .accessibilityIdentifier("hud.header.statePill")

            if isMotorHeld {
                Text("Hold")
                    .font(FontLoader.monoFont(size: 10))
                    .foregroundStyle(theme.accentCyan.color)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(theme.surfacePrimary.color)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(theme.accentCyan.color, lineWidth: 1)
                    )
                    .accessibilityIdentifier("hud.header.motorHoldBadge")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(theme.surfaceElevated.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(accent.color, lineWidth: 1)
        )
    }

    private func actionSpeedSelector(
        selected: ActionSpeedProfile,
        theme: SkydiveTheme
    ) -> some View {
        HStack(spacing: 4) {
            Text("Action Speed:")
                .font(FontLoader.bodyFont(size: 11, weight: .medium))
                .foregroundStyle(theme.inkSecondary.color)

            ForEach(ActionSpeedProfile.allCases, id: \.self) { profile in
                let isSelected = (profile == selected)
                Button {
                    coordinator.setActionSpeedProfile(profile)
                } label: {
                    Text(profile.displayName)
                        .font(FontLoader.bodyFont(size: 11, weight: isSelected ? .semiBold : .regular))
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
                .accessibilityIdentifier("hud.header.speed.\(profile.rawValue)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("hud.header.actionSpeedSelector")
    }

    @ViewBuilder
    private func transcriptAndBannerSection(
        layout: SkydiveHUDLayoutDescriptor,
        theme: SkydiveTheme
    ) -> some View {
        let entries = coordinator.transcriptEntries

        if layout.bannerDescriptor != nil || layout.audioDiagnosticNotice != nil || !entries.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if let banner = layout.bannerDescriptor {
                    SessionStateBannerView(
                        descriptor: banner,
                        theme: theme,
                        onSelectControl: { control in
                            coordinator.handleInlineControl(control)
                        }
                    )
                }

                if let diagnosticNotice = layout.audioDiagnosticNotice {
                    Text(diagnosticNotice)
                        .font(FontLoader.bodyFont(size: 11, weight: .regular))
                        .foregroundStyle(theme.inkSecondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(theme.surfaceElevated.color)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(theme.border.color, lineWidth: 1)
                        )
                        .accessibilityLabel(diagnosticNotice)
                        .accessibilityValue(diagnosticNotice)
                        .accessibilityIdentifier("hud.audio.diagnosticNotice")
                }

                if !entries.isEmpty {
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(entries.suffix(6)) { entry in
                                transcriptRow(entry: entry, theme: theme)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 96)
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(theme.surfaceElevated.color)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(theme.border.color, lineWidth: 1)
                    )
                    .accessibilityIdentifier("hud.transcriptList")
                }
            }
        }
    }

    private func transcriptRow(entry: TranscriptEntry, theme: SkydiveTheme) -> some View {
        let rowStyle = Self.transcriptRowStyle(for: entry, theme: theme)

        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(rowStyle.speakerLabel):")
                .font(FontLoader.monoFont(size: 11))
                .foregroundStyle(theme.inkSecondary.color)

            Text(entry.text)
                .font(FontLoader.bodyFont(size: 12, weight: .regular))
                .foregroundStyle(rowStyle.inkToken.color)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(rowStyle.speakerLabel): \(entry.text)")
        .accessibilityValue(entry.text)
        .accessibilityIdentifier(rowStyle.accessibilityIdentifier)
    }

    private func inputBarRow(
        layout: SkydiveHUDLayoutDescriptor,
        theme: SkydiveTheme
    ) -> some View {
        let state = composerState
        let draftBinding = Binding<String>(
            get: { state.draftText },
            set: { state.draftText = $0 }
        )

        return HStack(alignment: .center, spacing: 8) {
            IMETextComposerView(
                text: draftBinding,
                placeholder: "Ask a question or give a desktop command…",
                theme: theme,
                isEnabled: true,
                onSubmit: { submittedText in
                    coordinator.submitUserText(submittedText)
                },
                onFocusAndTypingHoldChange: { isFocused, hasActiveTyping in
                    coordinator.setComposerFocusAndTypingHold(
                        isFocused: isFocused,
                        hasActiveTyping: hasActiveTyping
                    )
                },
                onFocusChange: { isFocused in
                    onComposerFocusChanged?(isFocused)
                },
                onTypingStateChange: { updatedState in
                    state.composerTypingState = updatedState
                }
            )
            .frame(minWidth: 260, minHeight: 36, maxHeight: 60)
            .accessibilityIdentifier("hud.input.composer")

            Button {
                coordinator.toggleInputModality()
            } label: {
                Text(layout.modalityToggleLabel)
                    .font(FontLoader.bodyFont(size: 11, weight: .medium))
            }
            .buttonStyle(
                SkydiveHUDButtonStyle(
                    theme: theme,
                    tone: (layout.inputModality == .voice) ? .activeCyan : .neutral,
                    cornerRadius: 6,
                    horizontalPadding: 8,
                    verticalPadding: 6
                )
            )
            .keyboardShortcut("d", modifiers: .command)
            .accessibilityIdentifier("hud.input.modalityToggle")

            if let micControl = layout.micMuteControl, let micLabel = layout.micMuteLabel {
                let willMute = (micControl == .muteMic)
                Button {
                    coordinator.setMicMuted(willMute)
                } label: {
                    Text(micLabel)
                        .font(FontLoader.bodyFont(size: 11, weight: .medium))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: willMute ? .neutral : .amber,
                        cornerRadius: 6,
                        horizontalPadding: 8,
                        verticalPadding: 6
                    )
                )
                .accessibilityIdentifier("hud.input.micMuteButton")
            }

            if layout.showsModelSelectorButton {
                Button {
                    if let openTab = coordinator.onOpenSettingsTab {
                        openTab(.modelsAndAccounts)
                    } else {
                        coordinator.handleInlineControl(.modelSelector)
                    }
                } label: {
                    Text(layout.modelSelectorLabel)
                        .font(FontLoader.bodyFont(size: 11, weight: .medium))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: .neutral,
                        cornerRadius: 6,
                        horizontalPadding: 8,
                        verticalPadding: 6
                    )
                )
                .accessibilityIdentifier("hud.input.modelButton")
            }

            if layout.showsClearAnnotationsButton {
                Button {
                    coordinator.clearAnnotations()
                } label: {
                    Text(layout.clearAnnotationsLabel)
                        .font(FontLoader.bodyFont(size: 11, weight: .medium))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: .amber,
                        cornerRadius: 6,
                        horizontalPadding: 8,
                        verticalPadding: 6
                    )
                )
                .accessibilityIdentifier("hud.input.clearAnnotationsButton")
            }
        }
    }
}
