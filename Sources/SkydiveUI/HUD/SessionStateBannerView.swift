import SkydiveCore
import SwiftUI

public struct SessionStateBannerDescriptor: Sendable, Equatable {
    public let state: SessionState
    public let hudPill: String
    public let title: String
    public let controls: [InlineControlID]
    public let detailNotice: String?

    public init(
        state: SessionState,
        hudPill: String,
        title: String,
        controls: [InlineControlID],
        detailNotice: String? = nil
    ) {
        self.state = state
        self.hudPill = hudPill
        self.title = title
        self.controls = controls
        self.detailNotice = detailNotice
    }

    public var controlLabels: [String] {
        controls.map(\.label)
    }

    public var isHighConsequenceReview: Bool {
        state == .awaitingApproval
    }

    public static func resolve(
        for state: SessionState,
        modality: InputModality = .text,
        quotaOrLimitNotice: String? = nil
    ) -> SessionStateBannerDescriptor? {
        let presentation = SessionStatePresentation.resolve(for: state, modality: modality)
        guard let bannerTitle = presentation.inlineBannerTitle else {
            return nil
        }

        let actionControls = presentation.controls.filter { $0 != .composer }
        let trimmedDetail: String?
        if state == .paused(.quotaOrRateLimited),
           let raw = quotaOrLimitNotice?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            trimmedDetail = raw
        } else {
            trimmedDetail = nil
        }

        return SessionStateBannerDescriptor(
            state: state,
            hudPill: presentation.hudPill,
            title: bannerTitle,
            controls: actionControls,
            detailNotice: trimmedDetail
        )
    }
}

@MainActor
public struct SessionStateBannerView: View {
    public let descriptor: SessionStateBannerDescriptor
    public let theme: SkydiveTheme
    public let onSelectControl: (InlineControlID) -> Void

    public init(
        descriptor: SessionStateBannerDescriptor,
        theme: SkydiveTheme = .dark,
        onSelectControl: @escaping (InlineControlID) -> Void
    ) {
        self.descriptor = descriptor
        self.theme = theme
        self.onSelectControl = onSelectControl
    }

    public init?(
        state: SessionState,
        modality: InputModality = .text,
        quotaOrLimitNotice: String? = nil,
        theme: SkydiveTheme = .dark,
        onSelectControl: @escaping (InlineControlID) -> Void
    ) {
        guard let resolved = SessionStateBannerDescriptor.resolve(
            for: state,
            modality: modality,
            quotaOrLimitNotice: quotaOrLimitNotice
        ) else {
            return nil
        }
        self.init(descriptor: resolved, theme: theme, onSelectControl: onSelectControl)
    }

    public init?(
        coordinator: any SessionCoordinating,
        theme: SkydiveTheme = .dark
    ) {
        self.init(
            state: coordinator.sessionState,
            modality: coordinator.inputModality,
            quotaOrLimitNotice: coordinator.lastQuotaOrLimitNotice,
            theme: theme,
            onSelectControl: { control in
                coordinator.handleInlineControl(control)
            }
        )
    }

    private var accentBorderToken: SkydiveColorToken {
        descriptor.isHighConsequenceReview ? theme.accentPink : theme.accentAmber
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle()
                    .fill(accentBorderToken.color)
                    .frame(width: 7, height: 7)

                Text(descriptor.title)
                    .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("banner.title")

                Spacer(minLength: 0)
            }

            if let detail = descriptor.detailNotice {
                Text(detail)
                    .font(FontLoader.bodyFont(size: 11, weight: .regular))
                    .foregroundStyle(theme.inkSecondary.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("banner.detailNotice")
            }

            if !descriptor.controls.isEmpty {
                HStack(spacing: 8) {
                    ForEach(Array(descriptor.controls.enumerated()), id: \.offset) { _, control in
                        Button {
                            onSelectControl(control)
                        } label: {
                            Text(control.label)
                                .font(FontLoader.monoFont(size: 12))
                        }
                        .buttonStyle(
                            SkydiveHUDButtonStyle(
                                theme: theme,
                                tone: Self.buttonTone(for: control),
                                cornerRadius: 5,
                                horizontalPadding: 8,
                                verticalPadding: 4
                            )
                        )
                        .accessibilityLabel(control.label)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(theme.surfaceElevated.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(accentBorderToken.color, lineWidth: 1.5)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("hud.stateBanner")
    }

    public static func buttonTone(for control: InlineControlID) -> SkydiveButtonTone {
        switch control {
        case .stopPink, .stopInline, .cancelReview:
            return .pinkStop
        case .resume, .approveOnce:
            return .activeCyan
        case .resumeTaskOnlyMuted, .selectModel, .recheckReadiness, .openSystemSettings,
             .openPrivacySettings, .signInOrUpdateKey, .installSpeechPack, .switchToTextCmdD,
             .composer, .modalityToggle, .muteMic, .unmuteMic, .modelSelector:
            return .neutral
        }
    }
}
