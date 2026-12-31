import AppKit
import CoreGraphics
import Foundation
import SkydiveCore
import SwiftUI

@MainActor
public struct TurnInspectorItemPresentation: Identifiable {
    public let id: UUID
    public let entry: TurnInspectorEntry
    public let decodedROIImage: NSImage?
    public let roiStatusSummary: String

    public init(entry: TurnInspectorEntry) {
        self.id = entry.turnID
        self.entry = entry
        if let pngData = entry.roiImagePNG {
            let decoded = NSImage(data: pngData)
            self.decodedROIImage = decoded
            if let dims = entry.imageDimsPx {
                self.roiStatusSummary = "ROI PNG (\(Int(dims.width))×\(Int(dims.height)) px, \(pngData.count) bytes)"
            } else if let decoded {
                self.roiStatusSummary = "ROI PNG (\(Int(decoded.size.width))×\(Int(decoded.size.height)) pt, \(pngData.count) bytes)"
            } else {
                self.roiStatusSummary = "ROI PNG (\(pngData.count) bytes — preview unavailable)"
            }
        } else {
            self.decodedROIImage = nil
            self.roiStatusSummary = "No ROI image attached"
        }
    }
}

@MainActor
public struct TurnPayloadInspectorView: View {
    public static let maxDisplayedTurns: Int = 5
    public static let closeButtonLabel = ControlLabelText.canonical("Close")

    public let entries: [TurnInspectorEntry]
    public let theme: SkydiveTheme
    public let onClose: (() -> Void)?

    public init(
        entries: [TurnInspectorEntry],
        theme: SkydiveTheme = .dark,
        onClose: (() -> Void)? = nil
    ) {
        self.entries = entries
        self.theme = theme
        self.onClose = onClose
    }

    /// Returns up to the 5 most recent turns in reverse-chronological order (newest first).
    public static func visibleEntries(from allEntries: [TurnInspectorEntry]) -> [TurnInspectorEntry] {
        Array(allEntries.suffix(maxDisplayedTurns).reversed())
    }

    public static func presentations(for allEntries: [TurnInspectorEntry]) -> [TurnInspectorItemPresentation] {
        visibleEntries(from: allEntries).map(TurnInspectorItemPresentation.init(entry:))
    }

    public var body: some View {
        let items = Self.presentations(for: entries)

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Turn Payload Inspector (Last \(Self.maxDisplayedTurns) Turns, Volatile In-Memory)")
                    .font(FontLoader.bodyFont(size: 12, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)

                Spacer()

                Text("\(items.count) / \(Self.maxDisplayedTurns)")
                    .font(FontLoader.monoFont(size: 11))
                    .foregroundStyle(theme.inkSecondary.color)

                if let onClose {
                    Button(action: onClose) {
                        Text(Self.closeButtonLabel)
                            .font(FontLoader.monoFont(size: 11))
                    }
                    .buttonStyle(
                        SkydiveHUDButtonStyle(
                            theme: theme,
                            tone: .neutral,
                            cornerRadius: 5,
                            horizontalPadding: 6,
                            verticalPadding: 2
                        )
                    )
                    .accessibilityIdentifier("inspector.closeButton")
                }
            }

            if items.isEmpty {
                Text("No turns recorded in this session.")
                    .font(FontLoader.bodyFont(size: 12, weight: .regular))
                    .foregroundStyle(theme.inkSecondary.color)
                    .padding(.vertical, 6)
                    .accessibilityIdentifier("inspector.emptyState")
            } else {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(items) { item in
                            turnCard(for: item)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 240)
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
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inspector.container")
    }

    private func turnCard(for item: TurnInspectorItemPresentation) -> some View {
        let entry = item.entry

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(entry.backendBrainLabel)
                    .font(FontLoader.monoFont(size: 11))
                    .foregroundStyle(theme.accentCyan.color)

                Spacer()

                Text("\(entry.promptTokens) tokens")
                    .font(FontLoader.monoFont(size: 11))
                    .foregroundStyle(theme.inkSecondary.color)
            }

            labeledBlock(title: "User Transcript") {
                Text(entry.userTranscript)
                    .font(FontLoader.bodyFont(size: 12, weight: .regular))
                    .foregroundStyle(theme.inkPrimary.color)
                    .textSelection(.enabled)
            }

            labeledBlock(title: "System Contract") {
                Text(entry.systemContractText)
                    .font(FontLoader.monoFont(size: 11))
                    .foregroundStyle(theme.inkSecondary.color)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }

            labeledBlock(title: "Active Custom Rules (\(entry.activeCustomRules.count))") {
                if entry.activeCustomRules.isEmpty {
                    Text("None (0 active custom rules)")
                        .font(FontLoader.bodyFont(size: 11, weight: .regular))
                        .foregroundStyle(theme.inkSecondary.color)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(entry.activeCustomRules.enumerated()), id: \.offset) { index, rule in
                            Text("\(index + 1). \(rule)")
                                .font(FontLoader.bodyFont(size: 11, weight: .regular))
                                .foregroundStyle(theme.inkPrimary.color)
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            labeledBlock(title: "Candidate Rows Sent (\(entry.candidateRowsSent.count))") {
                if entry.candidateRowsSent.isEmpty {
                    Text("None (0 candidates)")
                        .font(FontLoader.monoFont(size: 11))
                        .foregroundStyle(theme.inkSecondary.color)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(entry.candidateRowsSent.enumerated()), id: \.offset) { _, row in
                            Text(row)
                                .font(FontLoader.monoFont(size: 11))
                                .foregroundStyle(theme.inkPrimary.color)
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            labeledBlock(title: "ROI Image") {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.roiStatusSummary)
                        .font(FontLoader.monoFont(size: 11))
                        .foregroundStyle(theme.inkSecondary.color)

                    if let nsImage = item.decodedROIImage {
                        Image(nsImage: nsImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxHeight: 132)
                            .background(theme.surfacePrimary.color)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(theme.border.color, lineWidth: 1)
                            )
                            .accessibilityLabel("Transmitted ROI crop preview")
                    }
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
    }

    private func labeledBlock<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(FontLoader.bodyFont(size: 10, weight: .semiBold))
                .foregroundStyle(theme.inkSecondary.color)
            content()
        }
    }
}
