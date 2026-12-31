import Foundation
import Observation
import SkydiveCore
import SkydiveOrchestrator
import SwiftUI

// MARK: - 4-Field Provenance & Model Picker Descriptors

public struct ModelPickerProvenanceRow: Sendable, Equatable {
    public let brainOrDestinationLabel: String
    public let payerLabel: String
    public let sentLabel: String
    public let motorLabel: String
    public let transmitsExternally: Bool
    public let externalHopWarning: String?

    public init(
        brainOrDestinationLabel: String,
        payerLabel: String,
        sentLabel: String,
        motorLabel: String = ProvenanceBadge.defaultMotorEnvironmentLabel,
        transmitsExternally: Bool,
        externalHopWarning: String? = nil
    ) {
        self.brainOrDestinationLabel = brainOrDestinationLabel
        self.payerLabel = payerLabel
        self.sentLabel = sentLabel
        self.motorLabel = motorLabel
        self.transmitsExternally = transmitsExternally
        self.externalHopWarning = externalHopWarning
    }

    public init(badge: ProvenanceBadge) {
        self.brainOrDestinationLabel = badge.brainLabel
        self.payerLabel = badge.payerLabel
        self.sentLabel = badge.formattedSentSummary
        self.motorLabel = badge.motorEnvironmentLabel
        self.transmitsExternally = badge.transmitsExternally
        self.externalHopWarning = badge.externalHopWarning
    }

    public var orderedFieldPairs: [(fieldTitle: String, value: String)] {
        [
            ("Brain / Destination", brainOrDestinationLabel),
            ("Payer", payerLabel),
            ("Sent", sentLabel),
            ("Motor", motorLabel)
        ]
    }

    public var orderedDisplayFields: [String] {
        orderedFieldPairs.map { "\($0.fieldTitle): \($0.value)" }
    }
}

public struct ModelPickerAppleFMRowDescriptor: Sendable, Equatable {
    public let title: String
    public let isSelected: Bool
    public let isFirstLaunchDefaultPresentation: Bool
    public let unavailableBannerTitle: String?
    public let availability: ModelPickerAvailabilityDescriptor
    public let provenance: ModelPickerProvenanceRow

    public init(
        title: String = EndpointPreset.appleFoundationModels.displayName,
        isSelected: Bool,
        isFirstLaunchDefaultPresentation: Bool,
        unavailableBannerTitle: String?,
        availability: ModelPickerAvailabilityDescriptor = .unchecked,
        provenance: ModelPickerProvenanceRow
    ) {
        self.title = title
        self.isSelected = isSelected
        self.isFirstLaunchDefaultPresentation = isFirstLaunchDefaultPresentation
        self.unavailableBannerTitle = unavailableBannerTitle
        self.availability = availability
        self.provenance = provenance
    }
}

public struct ModelPickerEndpointRowDescriptor: Sendable, Equatable, Identifiable {
    public let configuration: EndpointConfiguration
    public let isConfiguredInStore: Bool
    public let isSelected: Bool
    public let canonicalOriginString: String?
    public let availability: ModelPickerAvailabilityDescriptor
    public let provenance: ModelPickerProvenanceRow
    public let effectiveSendStillImages: Bool
    public let effectiveStructuredJSONMode: Bool
    public let ollamaLocalityStatus: OllamaLocalityStatus?
    public let ollamaLocalityBadgeLabel: String?
    public let requiresExternalRouteAcknowledgement: Bool
    public let showsExternalRouteAcknowledgeControl: Bool
    public let externalRouteAcknowledgeButtonLabel: String
    public let mlxVisionOffNotice: String?
    public let mlxHuggingFaceDownloadNotice: String?
    public let latestProbeResult: ConnectionProbeResult?
    public let vertexADCDisclosure: VertexADCStatusSummary?
    public let testConnectionButtonLabel: String

    public var id: UUID {
        configuration.id
    }

    public var canSelectImmediately: Bool {
        !requiresExternalRouteAcknowledgement
    }

    public var showsClearStoredKeyButton: Bool {
        configuration.preset.usesStoredAPIKey
    }
}

public struct ModelPickerDescriptor: Sendable, Equatable {
    public static let passiveLMStudioTemplateID = UUID(uuidString: "00000000-0000-4000-8000-000000001234")!
    public static let passiveOllamaTemplateID = UUID(uuidString: "00000000-0000-4000-8000-000000011434")!
    public static let passiveMLXLMTemplateID = UUID(uuidString: "00000000-0000-4000-8000-000000008080")!
    public static let passiveCodexCLITemplateID = UUID(uuidString: "00000000-0000-4000-8000-00000000C0DE")!
    public static let passiveClaudeCodeCLITemplateID = UUID(uuidString: "00000000-0000-4000-8000-00000000C1AD")!
    public static let passiveAnthropicAPITemplateID = UUID(uuidString: "00000000-0000-4000-8000-00000000A471")!
    public static let passiveGeminiAPITemplateID = UUID(uuidString: "00000000-0000-4000-8000-000000006E01")!
    public static let passiveGeminiVertexADCTemplateID = UUID(uuidString: "00000000-0000-4000-8000-000000006E02")!
    public static let passiveOpenCodeCLITemplateID = UUID(uuidString: "00000000-0000-4000-8000-000000000C0D")!

    public static let testConnectionButtonTitle = ControlLabelText.canonical("Test Connection & Capabilities")
    public static let acknowledgeOllamaRouteButtonTitle = ControlLabelText.canonical("Acknowledge External Ollama Route")
    public static let selectModelButtonTitle = ControlLabelText.canonical("Select Model")
    public static let sendStillImagesToggleTitle = "Send Still Images (Vision)"
    public static let structuredJSONModeToggleTitle = "Structured JSON Mode"

    public static let mlxVisionOffNoticeText =
        "Vision disabled by default (acceptsStillImages = false): standard MLX LM server is text-only; visual steps pause in Paused: Vision Unsupported."
    public static let mlxHuggingFaceDownloadNoticeText =
        "Hugging Face weight download notice: requesting an uncached model ID causes MLX LM to download weights externally from Hugging Face."

    public let savedSelection: SavedModelSelection
    public let appleFMRow: ModelPickerAppleFMRowDescriptor
    public let endpointRows: [ModelPickerEndpointRowDescriptor]

    public static func passivePresetTemplate(for preset: EndpointPreset) -> EndpointConfiguration? {
        switch preset {
        case .appleFoundationModels, .openAICompatibleCustom:
            return nil
        case .lmStudio:
            return EndpointConfiguration(
                id: passiveLMStudioTemplateID,
                displayName: EndpointPreset.lmStudio.displayName,
                preset: .lmStudio,
                baseURLString: EndpointPreset.lmStudio.defaultBaseURLString ?? "http://127.0.0.1:1234/v1",
                apiStyle: .chatCompletions,
                modelIdentifier: "local-model",
                visionOverride: nil,
                structuredJSONOverride: nil,
                externalRouteAcknowledged: false
            )
        case .ollama:
            return EndpointConfiguration(
                id: passiveOllamaTemplateID,
                displayName: EndpointPreset.ollama.displayName,
                preset: .ollama,
                baseURLString: EndpointPreset.ollama.defaultBaseURLString ?? "http://127.0.0.1:11434/v1",
                apiStyle: .chatCompletions,
                modelIdentifier: "llama3.2",
                visionOverride: nil,
                structuredJSONOverride: nil,
                externalRouteAcknowledged: false
            )
        case .mlxLM:
            return EndpointConfiguration(
                id: passiveMLXLMTemplateID,
                displayName: EndpointPreset.mlxLM.displayName,
                preset: .mlxLM,
                baseURLString: EndpointPreset.mlxLM.defaultBaseURLString ?? "http://127.0.0.1:8080",
                apiStyle: .chatCompletions,
                modelIdentifier: "mlx-community/Llama-3.2-3B-Instruct-4bit",
                visionOverride: nil,
                structuredJSONOverride: nil,
                externalRouteAcknowledged: false
            )
        case .codexCLI:
            return EndpointConfiguration(
                id: passiveCodexCLITemplateID,
                displayName: EndpointPreset.codexCLI.displayName,
                preset: .codexCLI,
                baseURLString: "",
                apiStyle: .responses,
                modelIdentifier: EndpointPreset.codexCLI.defaultModelIdentifier ?? "gpt-5.4",
                visionOverride: nil,
                structuredJSONOverride: nil,
                externalRouteAcknowledged: false
            )
        case .claudeCodeCLI:
            return EndpointConfiguration(
                id: passiveClaudeCodeCLITemplateID,
                displayName: EndpointPreset.claudeCodeCLI.displayName,
                preset: .claudeCodeCLI,
                baseURLString: "",
                apiStyle: .responses,
                modelIdentifier: EndpointPreset.claudeCodeCLI.defaultModelIdentifier ?? "sonnet",
                visionOverride: nil,
                structuredJSONOverride: nil,
                externalRouteAcknowledged: false
            )
        case .anthropicAPI:
            return EndpointConfiguration(
                id: passiveAnthropicAPITemplateID,
                displayName: EndpointPreset.anthropicAPI.displayName,
                preset: .anthropicAPI,
                baseURLString: EndpointPreset.anthropicAPI.defaultBaseURLString ?? "https://api.anthropic.com",
                apiStyle: .chatCompletions,
                modelIdentifier: EndpointPreset.anthropicAPI.defaultModelIdentifier ?? "claude-sonnet-4-6"
            )
        case .geminiAPI:
            return EndpointConfiguration(
                id: passiveGeminiAPITemplateID,
                displayName: EndpointPreset.geminiAPI.displayName,
                preset: .geminiAPI,
                baseURLString: EndpointPreset.geminiAPI.defaultBaseURLString ?? "https://generativelanguage.googleapis.com",
                apiStyle: .chatCompletions,
                modelIdentifier: EndpointPreset.geminiAPI.defaultModelIdentifier ?? "gemini-2.5-flash"
            )
        case .geminiVertexADC:
            return EndpointConfiguration(
                id: passiveGeminiVertexADCTemplateID,
                displayName: EndpointPreset.geminiVertexADC.displayName,
                preset: .geminiVertexADC,
                baseURLString: "",
                apiStyle: .chatCompletions,
                modelIdentifier: EndpointPreset.geminiVertexADC.defaultModelIdentifier ?? "gemini-2.5-flash"
            )
        case .openCodeCLI:
            return EndpointConfiguration(
                id: passiveOpenCodeCLITemplateID,
                displayName: EndpointPreset.openCodeCLI.displayName,
                preset: .openCodeCLI,
                baseURLString: "",
                apiStyle: .chatCompletions,
                modelIdentifier: ""
            )
        }
    }

    /// Fail-closed locality resolution for Ollama rows:
    /// checks explicit classifier status, latest probe status, deterministic `-cloud`/`:cloud`/`:*-cloud` tag patterns,
    /// and otherwise fails closed to `External: Unverified Ollama Route`.
    public static func resolveOllamaLocality(
        for config: EndpointConfiguration,
        classifiedStatuses: [UUID: OllamaLocalityStatus],
        probeResults: [UUID: ConnectionProbeResult]
    ) -> OllamaLocalityStatus? {
        guard config.preset == .ollama else {
            return nil
        }
        if isOllamaCloudTag(config.modelIdentifier) {
            return .externalOllamaCloud(
                reason: "Model tag '\(config.modelIdentifier)' matches Ollama Cloud suffix (-cloud / :cloud)."
            )
        }
        if let classified = classifiedStatuses[config.id] {
            return classified
        }
        if let probed = probeResults[config.id]?.ollamaLocality {
            return probed
        }
        return .externalUnverifiedRoute(
            reason: "Local weight digest not yet verified via /api/tags and /api/show (fail-closed)."
        )
    }

    public static func isOllamaCloudTag(_ rawModelTag: String) -> Bool {
        let normalized = rawModelTag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else {
            return false
        }
        if normalized.hasSuffix("-cloud") || normalized.hasSuffix(":cloud") {
            return true
        }
        if let colonIndex = normalized.lastIndex(of: ":") {
            let tagPart = normalized[normalized.index(after: colonIndex)...]
            if tagPart == "cloud" || tagPart.hasSuffix("-cloud") {
                return true
            }
        }
        return false
    }

    public static func isLoopbackOrigin(_ origin: CanonicalOrigin?) -> Bool {
        guard let host = origin?.host.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    public static func resolveProvenance(
        for config: EndpointConfiguration,
        ollamaLocality: OllamaLocalityStatus?,
        activeCustomRuleCount: Int = 0
    ) -> ModelPickerProvenanceRow {
        let origin = config.canonicalOrigin
        let originDestination: String
        if let origin {
            originDestination = "\(origin.host):\(origin.port)"
        } else {
            let trimmed = config.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
            originDestination = trimmed.isEmpty ? "Unconfigured URL" : trimmed
        }

        let visionEnabled = config.effectiveAcceptsStillImages
        var outboundModalities: Set<TransmittedModality> = [
            .systemPrompt,
            .userTranscript,
            .axOcrCandidates
        ]
        if activeCustomRuleCount > 0 {
            outboundModalities.insert(.customInstructions)
        }
        if visionEnabled {
            outboundModalities.insert(.stillImageROI)
        }

        let loopback = isLoopbackOrigin(origin)

        switch config.preset {
        case .appleFoundationModels:
            return ModelPickerProvenanceRow(badge: .appleFoundationModelsDefault)

        case .lmStudio:
            let transmitsExternally = !loopback
            let badge = ProvenanceBadge(
                brainLabel: "LM Studio -> \(originDestination)",
                payerLabel: transmitsExternally ? "User API Key" : "Local Hardware",
                transmittedModalities: transmitsExternally ? outboundModalities : [],
                transmitsExternally: transmitsExternally,
                activeCustomRuleCount: activeCustomRuleCount
            )
            return ModelPickerProvenanceRow(badge: badge)

        case .mlxLM:
            let transmitsExternally = !loopback
            let badge = ProvenanceBadge(
                brainLabel: "MLX LM -> \(originDestination)",
                payerLabel: transmitsExternally ? "User API Key" : "Local Hardware",
                transmittedModalities: transmitsExternally ? outboundModalities : [],
                transmitsExternally: transmitsExternally,
                activeCustomRuleCount: activeCustomRuleCount
            )
            return ModelPickerProvenanceRow(badge: badge)

        case .ollama:
            let status = ollamaLocality ?? .externalUnverifiedRoute(
                reason: "Local weight digest not yet verified."
            )
            let verifiedLocalOnLoopback = loopback && status.isVerifiedLocal
            let transmitsExternally = !verifiedLocalOnLoopback
            let hopWarning: String? = verifiedLocalOnLoopback ? nil : status.badgeLabel
            let payer: String
            switch status {
            case .verifiedLocal:
                payer = loopback ? "Local Hardware" : "User API Key"
            case .externalOllamaCloud:
                payer = "Ollama Cloud / Account"
            case .externalUnverifiedRoute:
                payer = "Unverified Ollama Route"
            }
            let badge = ProvenanceBadge(
                brainLabel: "Ollama -> \(originDestination)",
                payerLabel: payer,
                transmittedModalities: transmitsExternally ? outboundModalities : [],
                transmitsExternally: transmitsExternally,
                activeCustomRuleCount: activeCustomRuleCount,
                externalHopWarning: hopWarning
            )
            return ModelPickerProvenanceRow(badge: badge)

        case .openAICompatibleCustom:
            let labelPrefix = config.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "OpenAI-Compatible"
                : config.displayName
            let badge = ProvenanceBadge(
                brainLabel: "\(labelPrefix) -> \(originDestination)",
                payerLabel: "User API Key",
                transmittedModalities: outboundModalities,
                transmitsExternally: true,
                activeCustomRuleCount: activeCustomRuleCount
            )
            return ModelPickerProvenanceRow(badge: badge)

        case .codexCLI:
            let trimmedModel = config.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            let modelDisplay = trimmedModel.isEmpty ? "gpt-5.4" : trimmedModel
            let badge = ProvenanceBadge(
                brainLabel: "Codex CLI (\(modelDisplay)) -> OpenAI (ChatGPT)",
                payerLabel: "ChatGPT Subscription (Codex CLI)",
                transmittedModalities: outboundModalities,
                transmitsExternally: true,
                activeCustomRuleCount: activeCustomRuleCount
            )
            return ModelPickerProvenanceRow(badge: badge)

        case .claudeCodeCLI:
            let trimmedModel = config.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            let modelDisplay = trimmedModel.isEmpty ? "sonnet" : trimmedModel
            let badge = ProvenanceBadge(
                brainLabel: "Claude Code CLI (\(modelDisplay)) -> Anthropic (Claude)",
                payerLabel: "Claude Subscription (Claude Code CLI)",
                transmittedModalities: outboundModalities,
                transmitsExternally: true,
                activeCustomRuleCount: activeCustomRuleCount
            )
            return ModelPickerProvenanceRow(badge: badge)

        case .anthropicAPI:
            let trimmedModel = config.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            let host = origin?.host ?? "api.anthropic.com"
            let badge = ProvenanceBadge(
                brainLabel: "Anthropic API (\(trimmedModel.isEmpty ? "unset" : trimmedModel)) -> \(host)",
                payerLabel: "User API Key",
                transmittedModalities: outboundModalities,
                transmitsExternally: true,
                activeCustomRuleCount: activeCustomRuleCount
            )
            return ModelPickerProvenanceRow(badge: badge)

        case .geminiAPI:
            let host = origin?.host ?? "generativelanguage.googleapis.com"
            let badge = ProvenanceBadge(
                brainLabel: "Gemini API -> \(host)",
                payerLabel: "User API Key",
                transmittedModalities: outboundModalities,
                transmitsExternally: true,
                activeCustomRuleCount: activeCustomRuleCount
            )
            return ModelPickerProvenanceRow(badge: badge)

        case .geminiVertexADC:
            let loc = (config.vertexLocation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let host = loc == "global" ? "aiplatform.googleapis.com" : (loc.isEmpty ? "aiplatform.googleapis.com" : "\(loc)-aiplatform.googleapis.com")
            let badge = ProvenanceBadge(
                brainLabel: "Vertex AI -> \(host)",
                payerLabel: "Google Cloud Billing (Vertex ADC)",
                transmittedModalities: outboundModalities,
                transmitsExternally: true,
                activeCustomRuleCount: activeCustomRuleCount
            )
            return ModelPickerProvenanceRow(badge: badge)

        case .openCodeCLI:
            let badge = ProvenanceBadge(
                brainLabel: "OpenCode (127.0.0.1) -> Unverified (Preflight Pending)",
                payerLabel: "OpenCode / Upstream Unverified (Preflight Pending)",
                transmittedModalities: outboundModalities,
                transmitsExternally: true,
                activeCustomRuleCount: activeCustomRuleCount,
                externalHopWarning: "External via OpenCode (Unverified — Preflight Pending)"
            )
            return ModelPickerProvenanceRow(badge: badge)
        }
    }

    @MainActor
    public static func resolve(from coordinator: any SessionCoordinating) -> ModelPickerDescriptor {
        resolve(
            savedSelection: coordinator.savedModelSelection,
            sessionState: coordinator.sessionState,
            activeProvenanceBadge: coordinator.provenanceBadge,
            storedEndpoints: coordinator.endpointConfigurations,
            ollamaLocalityStatuses: coordinator.ollamaLocalityStatuses,
            probeResults: coordinator.latestConnectionProbeResults
        )
    }

    public static func resolve(
        savedSelection: SavedModelSelection,
        sessionState: SessionState,
        activeProvenanceBadge: ProvenanceBadge = .appleFoundationModelsDefault,
        storedEndpoints: [EndpointConfiguration],
        ollamaLocalityStatuses: [UUID: OllamaLocalityStatus],
        probeResults: [UUID: ConnectionProbeResult]
    ) -> ModelPickerDescriptor {
        let isAppleFMSelected = (savedSelection == .appleFoundationModels)
        let fmUnavailableTitle: String?
        if isAppleFMSelected,
           case .paused(.modelUnavailable(let reason)) = sessionState,
           reason != .runtimeMissingOrInvalid {
            fmUnavailableTitle = SessionStatePresentation.resolve(
                for: sessionState,
                modality: .text
            ).inlineBannerTitle
        } else {
            fmUnavailableTitle = nil
        }

        let fmProvenance: ModelPickerProvenanceRow
        if isAppleFMSelected && activeProvenanceBadge.brainLabel.contains("Apple FM") {
            fmProvenance = ModelPickerProvenanceRow(badge: activeProvenanceBadge)
        } else {
            fmProvenance = ModelPickerProvenanceRow(badge: .appleFoundationModelsDefault)
        }

        let appleFMAvailability = ModelPickerAvailabilityDescriptor.resolveForAppleFM(
            isSelected: isAppleFMSelected,
            sessionState: sessionState
        )

        let appleFMRow = ModelPickerAppleFMRowDescriptor(
            isSelected: isAppleFMSelected,
            isFirstLaunchDefaultPresentation: isAppleFMSelected && storedEndpoints.isEmpty,
            unavailableBannerTitle: fmUnavailableTitle,
            availability: appleFMAvailability,
            provenance: fmProvenance
        )

        var combinedEntries: [(config: EndpointConfiguration, inStore: Bool)] = storedEndpoints.map {
            (config: $0, inStore: true)
        }

        for passivePreset in [EndpointPreset.lmStudio, .ollama, .mlxLM] {
            let alreadyPresent = storedEndpoints.contains { $0.preset == passivePreset }
            if !alreadyPresent, let template = passivePresetTemplate(for: passivePreset) {
                combinedEntries.append((config: template, inStore: false))
            }
        }

        let endpointRows: [ModelPickerEndpointRowDescriptor] = combinedEntries.map { item in
            let config = item.config
            let isSelected = (savedSelection == .configuredEndpoint(endpointID: config.id))
            let locality = resolveOllamaLocality(
                for: config,
                classifiedStatuses: ollamaLocalityStatuses,
                probeResults: probeResults
            )
            let resolvedProbe = probeResults[config.id]
            let activeMatchesThisRow = isSelected && (activeProvenanceBadge.sourceEndpointID == config.id)
            let rowProject = (config.vertexProjectID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let rowLocation = (config.vertexLocation ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let matchesVertexRow: (VertexADCStatusSummary?) -> VertexADCStatusSummary? = { summary in
                guard let summary,
                      !rowProject.isEmpty,
                      !rowLocation.isEmpty,
                      summary.projectID == rowProject,
                      summary.location == rowLocation else { return nil }
                return summary
            }
            let badgeMatchesVertexRow: (ProvenanceBadge) -> Bool = { badge in
                guard !rowProject.isEmpty, !rowLocation.isEmpty else { return false }
                if let disclosure = badge.vertexADCDisclosure {
                    return disclosure.projectID == rowProject && disclosure.location == rowLocation
                }
                return badge.brainLabel.contains("(\(rowProject)/\(rowLocation))")
            }
            let effectiveProbeResult: ConnectionProbeResult?
            if config.preset == .geminiVertexADC, let probe = resolvedProbe {
                let disclosureMatches = matchesVertexRow(probe.vertexADCDisclosure) != nil
                let badgeMatches = probe.resolvedProvenanceBadge.map(badgeMatchesVertexRow) ?? false
                let hasMismatchMetadata =
                    (probe.vertexADCDisclosure != nil && !disclosureMatches)
                    || (probe.resolvedProvenanceBadge != nil && !badgeMatches)
                if probe.reachable {
                    effectiveProbeResult = (!hasMismatchMetadata && (disclosureMatches || badgeMatches)) ? probe : nil
                } else {
                    effectiveProbeResult = hasMismatchMetadata ? nil : probe
                }
            } else {
                effectiveProbeResult = resolvedProbe
            }
            let provenance: ModelPickerProvenanceRow
            if config.preset == .openCodeCLI {
                if activeMatchesThisRow {
                    provenance = ModelPickerProvenanceRow(badge: activeProvenanceBadge)
                } else if !isSelected, let probeBadge = resolvedProbe?.resolvedProvenanceBadge {
                    provenance = ModelPickerProvenanceRow(badge: probeBadge)
                } else {
                    provenance = resolveProvenance(for: config, ollamaLocality: locality)
                }
            } else if config.preset == .geminiVertexADC {
                let activeVertexMatches = activeMatchesThisRow && badgeMatchesVertexRow(activeProvenanceBadge)
                let probeBadge = effectiveProbeResult?.resolvedProvenanceBadge
                let probeVertexMatches = probeBadge.map(badgeMatchesVertexRow) ?? false
                if activeVertexMatches {
                    provenance = ModelPickerProvenanceRow(badge: activeProvenanceBadge)
                } else if probeVertexMatches, let probeBadge {
                    provenance = ModelPickerProvenanceRow(badge: probeBadge)
                } else {
                    provenance = resolveProvenance(for: config, ollamaLocality: locality)
                }
            } else {
                provenance = resolveProvenance(for: config, ollamaLocality: locality)
            }
            let adcDisclosure: VertexADCStatusSummary? = (config.preset == .geminiVertexADC)
                ? (matchesVertexRow(activeMatchesThisRow ? activeProvenanceBadge.vertexADCDisclosure : nil)
                    ?? matchesVertexRow(effectiveProbeResult?.vertexADCDisclosure))
                : nil
            let effectiveVision = config.effectiveAcceptsStillImages
            let effectiveJSON = config.structuredJSONOverride ?? true

            let needsOllamaAck: Bool
            if let locality, !locality.isVerifiedLocal {
                needsOllamaAck = !config.externalRouteAcknowledged
            } else {
                needsOllamaAck = false
            }

            let mlxVisionNotice: String? = (config.preset == .mlxLM)
                ? mlxVisionOffNoticeText
                : nil
            let mlxHFNotice: String? = (config.preset == .mlxLM)
                ? mlxHuggingFaceDownloadNoticeText
                : nil

            let endpointAvailability = ModelPickerAvailabilityDescriptor.resolveForEndpoint(
                configuration: config,
                isSelected: isSelected,
                sessionState: sessionState,
                ollamaLocality: locality,
                requiresExternalRouteAcknowledgement: needsOllamaAck,
                probeResult: effectiveProbeResult
            )

            return ModelPickerEndpointRowDescriptor(
                configuration: config,
                isConfiguredInStore: item.inStore,
                isSelected: isSelected,
                canonicalOriginString: config.canonicalOrigin?.originString,
                availability: endpointAvailability,
                provenance: provenance,
                effectiveSendStillImages: effectiveVision,
                effectiveStructuredJSONMode: effectiveJSON,
                ollamaLocalityStatus: locality,
                ollamaLocalityBadgeLabel: locality?.badgeLabel,
                requiresExternalRouteAcknowledgement: needsOllamaAck,
                showsExternalRouteAcknowledgeControl: needsOllamaAck,
                externalRouteAcknowledgeButtonLabel: acknowledgeOllamaRouteButtonTitle,
                mlxVisionOffNotice: mlxVisionNotice,
                mlxHuggingFaceDownloadNotice: mlxHFNotice,
                latestProbeResult: effectiveProbeResult,
                vertexADCDisclosure: adcDisclosure,
                testConnectionButtonLabel: testConnectionButtonTitle
            )
        }

        return ModelPickerDescriptor(
            savedSelection: savedSelection,
            appleFMRow: appleFMRow,
            endpointRows: endpointRows
        )
    }
}

// MARK: - Observation-Backed Draft State (Zero SwiftUI Property-Wrapper Macros)

@MainActor
@Observable
public final class ModelPickerDraftState {
    public struct EndpointFormDraft: Sendable, Equatable {
        public var displayName: String
        public var preset: EndpointPreset
        public var baseURLString: String
        public var apiStyle: OpenAIAPIStyle
        public var modelIdentifier: String
        public var apiKeyInput: String
        public var baselineOrigin: CanonicalOrigin?
        public var modelSpeedTier: ModelSpeedTier
        public var vertexProjectID: String
        public var vertexLocation: String
        public var openCodeProviderID: String

        public init(from config: EndpointConfiguration) {
            self.displayName = config.displayName
            self.preset = config.preset
            self.baseURLString = config.baseURLString
            self.apiStyle = config.apiStyle
            self.modelIdentifier = config.modelIdentifier
            self.apiKeyInput = ""
            self.baselineOrigin = config.canonicalOrigin
            self.modelSpeedTier = config.modelSpeedTier
            self.vertexProjectID = config.vertexProjectID ?? ""
            self.vertexLocation = config.vertexLocation ?? ""
            self.openCodeProviderID = config.openCodeProviderID ?? ""
        }

        public init(
            displayName: String = EndpointPreset.openAICompatibleCustom.displayName,
            preset: EndpointPreset = .openAICompatibleCustom,
            baseURLString: String = "https://api.openai.com/v1",
            apiStyle: OpenAIAPIStyle = .responses,
            modelIdentifier: String = "",
            apiKeyInput: String = "",
            baselineOrigin: CanonicalOrigin? = nil,
            modelSpeedTier: ModelSpeedTier = .standard,
            vertexProjectID: String = "",
            vertexLocation: String = "",
            openCodeProviderID: String = ""
        ) {
            self.displayName = displayName
            self.preset = preset
            self.baseURLString = baseURLString
            self.apiStyle = apiStyle
            self.modelIdentifier = modelIdentifier
            self.apiKeyInput = apiKeyInput
            self.baselineOrigin = baselineOrigin
            self.modelSpeedTier = modelSpeedTier
            self.vertexProjectID = vertexProjectID
            self.vertexLocation = vertexLocation
            self.openCodeProviderID = openCodeProviderID
        }

        public var currentCanonicalOrigin: CanonicalOrigin? {
            CanonicalOrigin(urlString: baseURLString)
        }

        public var didCanonicalOriginChange: Bool {
            guard let baselineOrigin else {
                return false
            }
            return baselineOrigin != currentCanonicalOrigin
        }
    }

    public var expandedEditorEndpointID: UUID?
    public var endpointDrafts: [UUID: EndpointFormDraft]
    public var isNewCustomEndpointDrawerExpanded: Bool
    public var newCustomEndpointDraft: EndpointFormDraft
    public var inlineStatusNotice: String?

    public init(
        expandedEditorEndpointID: UUID? = nil,
        endpointDrafts: [UUID: EndpointFormDraft] = [:],
        isNewCustomEndpointDrawerExpanded: Bool = false,
        newCustomEndpointDraft: EndpointFormDraft = EndpointFormDraft(),
        inlineStatusNotice: String? = nil
    ) {
        self.expandedEditorEndpointID = expandedEditorEndpointID
        self.endpointDrafts = endpointDrafts
        self.isNewCustomEndpointDrawerExpanded = isNewCustomEndpointDrawerExpanded
        self.newCustomEndpointDraft = newCustomEndpointDraft
        self.inlineStatusNotice = inlineStatusNotice
    }

    public func draft(for config: EndpointConfiguration) -> EndpointFormDraft {
        if let existing = endpointDrafts[config.id] {
            return existing
        }
        return EndpointFormDraft(from: config)
    }

    public func updateDraft(for config: EndpointConfiguration, _ mutate: (inout EndpointFormDraft) -> Void) {
        var current = draft(for: config)
        mutate(&current)
        endpointDrafts[config.id] = current
    }
}

// MARK: - ModelPickerInteractionController

@MainActor
public struct ModelPickerInteractionController {
    public let coordinator: any SessionCoordinating
    public let draftState: ModelPickerDraftState

    public init(
        coordinator: any SessionCoordinating,
        draftState: ModelPickerDraftState
    ) {
        self.coordinator = coordinator
        self.draftState = draftState
    }

    public func selectAppleFoundationModels() {
        coordinator.selectModel(.appleFoundationModels)
    }

    public func recheckAppleFoundationModelsReadiness() {
        coordinator.handleInlineControl(.recheckReadiness)
    }

    @discardableResult
    public func selectEndpoint(_ row: ModelPickerEndpointRowDescriptor) -> Bool {
        guard row.canSelectImmediately else {
            return false
        }
        ensurePersistedInStore(row: row)
        coordinator.selectModel(.configuredEndpoint(endpointID: row.configuration.id))
        return true
    }

    public func acknowledgeExternalOllamaRoute(_ row: ModelPickerEndpointRowDescriptor) {
        ensurePersistedInStore(row: row)
        coordinator.acknowledgeExternalRoute(
            for: row.configuration.id,
            expectedRoute: OllamaRouteDescriptor(endpoint: row.configuration)
        )
    }

    public func testConnectionAndCapabilities(_ row: ModelPickerEndpointRowDescriptor) {
        ensurePersistedInStore(row: row)
        coordinator.testConnectionAndCapabilities(for: row.configuration.id)
    }

    public func setSendStillImages(_ enabled: Bool, for row: ModelPickerEndpointRowDescriptor) {
        coordinator.updateEndpointCapabilityOverrides(
            for: row.configuration.id,
            fallbackConfiguration: row.configuration,
            visionOverride: enabled,
            structuredJSONOverride: nil
        )
    }

    public func setStructuredJSONMode(_ enabled: Bool, for row: ModelPickerEndpointRowDescriptor) {
        coordinator.updateEndpointCapabilityOverrides(
            for: row.configuration.id,
            fallbackConfiguration: row.configuration,
            visionOverride: nil,
            structuredJSONOverride: enabled
        )
    }

    @discardableResult
    public func setModelSpeedTier(_ tier: ModelSpeedTier, for config: EndpointConfiguration) -> Bool {
        let liveConfig = coordinator.endpointConfigurations.first(where: { $0.id == config.id }) ?? config
        guard liveConfig.preset.supportsModelSpeedTier else {
            draftState.inlineStatusNotice = ModelSpeedSelectorDescriptor.capabilityNote(
                for: liveConfig.preset,
                providerName: liveConfig.displayName,
                selectedTier: .standard
            )
            return false
        }
        guard tier != liveConfig.modelSpeedTier else {
            return true
        }
        var updated = liveConfig
        updated.modelSpeedTier = tier
        if let validationError = ModelSwitchController.validateEndpointConfigurationErrorDescription(updated) {
            draftState.inlineStatusNotice = validationError
            return false
        }
        coordinator.upsertEndpointConfiguration(updated, apiKey: nil)
        if draftState.endpointDrafts[updated.id] != nil {
            draftState.endpointDrafts[updated.id]?.modelSpeedTier = tier
        }
        draftState.inlineStatusNotice = "Saving \(updated.displayName) Model Speed: \(tier.displayName)\u{2026}"
        return true
    }

    @discardableResult
    public func setActiveModelSpeedTier(_ tier: ModelSpeedTier, using descriptor: ModelPickerDescriptor) -> Bool {
        let speedDescriptor = ModelSpeedSelectorDescriptor.resolve(from: descriptor)
        guard case .supported(let endpointID, _) = speedDescriptor.supportState,
              let config = coordinator.endpointConfigurations.first(where: { $0.id == endpointID }) else {
            draftState.inlineStatusNotice = speedDescriptor.capabilityNote
            return false
        }
        return setModelSpeedTier(tier, for: config)
    }

    @discardableResult
    public func saveEditedEndpoint(for config: EndpointConfiguration) -> Bool {
        let draft = draftState.draft(for: config)
        let trimmedURL = draft.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        if config.preset.requiresEmptyBaseURL {
            guard trimmedURL.isEmpty else {
                draftState.inlineStatusNotice = "Leave Base URL empty for isolated runtimes."
                return false
            }
        } else if !config.preset.allowsEmptyBaseURL || !trimmedURL.isEmpty {
            guard CanonicalOrigin(urlString: trimmedURL) != nil else {
                draftState.inlineStatusNotice = "Enter a valid http:// or https:// base URL before saving."
                return false
            }
        }

        let trimmedName = draft.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if draft.modelIdentifier.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\r" || $0 == "\t" }) {
            draftState.inlineStatusNotice = "Model identifier must not contain whitespace or control characters."
            return false
        }
        let trimmedModel = draft.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let routeChanged = (trimmedURL != config.baseURLString)
            || (trimmedModel != config.modelIdentifier)
            || (draft.apiStyle != config.apiStyle)
            || (draft.modelSpeedTier != config.modelSpeedTier)
            || (draft.vertexProjectID.trimmingCharacters(in: .whitespacesAndNewlines) != (config.vertexProjectID ?? ""))
            || (draft.vertexLocation.trimmingCharacters(in: .whitespacesAndNewlines) != (config.vertexLocation ?? ""))
            || (draft.openCodeProviderID.trimmingCharacters(in: .whitespacesAndNewlines) != (config.openCodeProviderID ?? ""))

        var updated = config
        updated.displayName = trimmedName.isEmpty ? config.preset.displayName : trimmedName
        updated.baseURLString = trimmedURL
        updated.apiStyle = draft.apiStyle
        updated.modelIdentifier = trimmedModel
        updated.modelSpeedTier = config.preset.supportsModelSpeedTier ? draft.modelSpeedTier : .standard
        updated.vertexProjectID = config.preset == .geminiVertexADC ? draft.vertexProjectID.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        updated.vertexLocation = config.preset == .geminiVertexADC ? draft.vertexLocation.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let trimmedOC = draft.openCodeProviderID.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.openCodeProviderID = (config.preset == .openCodeCLI && !trimmedOC.isEmpty) ? trimmedOC : nil
        if let validationError = ModelSwitchController.validateEndpointConfigurationErrorDescription(updated) {
            draftState.inlineStatusNotice = validationError
            return false
        }
        if routeChanged && (config.preset == .ollama || config.externalRouteAcknowledged) {
            updated.externalRouteAcknowledged = false
        }

        let trimmedKey = draft.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let destinationSharedWithAnotherEndpoint = updated.canonicalOrigin.map { targetOrigin in
            coordinator.endpointConfigurations.contains { $0.id != updated.id && $0.preset.usesStoredAPIKey && $0.canonicalOrigin == targetOrigin }
        } ?? false
        let keyPayload: String?
        if !config.preset.usesStoredAPIKey {
            keyPayload = nil
        } else if !trimmedKey.isEmpty {
            keyPayload = trimmedKey
        } else if draft.didCanonicalOriginChange && !destinationSharedWithAnotherEndpoint {
            keyPayload = ""
        } else {
            keyPayload = nil
        }

        coordinator.upsertEndpointConfiguration(updated, apiKey: keyPayload)
        draftState.endpointDrafts[updated.id] = ModelPickerDraftState.EndpointFormDraft(from: updated)
        draftState.expandedEditorEndpointID = nil
        draftState.inlineStatusNotice = "Saving \(updated.displayName)\u{2026}"
        return true
    }

    public func clearStoredAPIKey(for config: EndpointConfiguration) {
        guard config.preset.usesStoredAPIKey else {
            draftState.inlineStatusNotice = "This runtime preset does not use stored Keychain API keys."
            return
        }
        coordinator.upsertEndpointConfiguration(config, apiKey: "")
        draftState.updateDraft(for: config) { $0.apiKeyInput = "" }
        draftState.inlineStatusNotice = "Cleared stored API key for \(config.canonicalOrigin?.originString ?? config.displayName)."
    }

    public func selectCreatorPreset(_ preset: EndpointPreset) {
        draftState.newCustomEndpointDraft = ModelPickerDraftState.EndpointFormDraft(
            displayName: preset.displayName,
            preset: preset,
            baseURLString: preset.defaultBaseURLString ?? "",
            apiStyle: preset == .openAICompatibleCustom ? .responses : .chatCompletions,
            modelIdentifier: preset.defaultModelIdentifier ?? "",
            apiKeyInput: "",
            baselineOrigin: nil,
            modelSpeedTier: .standard,
            vertexProjectID: "",
            vertexLocation: "",
            openCodeProviderID: ""
        )
    }

    @discardableResult
    public func addCustomEndpointFromDraft() -> EndpointConfiguration? {
        let draft = draftState.newCustomEndpointDraft
        let preset = draft.preset
        let trimmedURL = draft.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        if preset.requiresEmptyBaseURL {
            guard trimmedURL.isEmpty else {
                draftState.inlineStatusNotice = "Leave Base URL empty for isolated runtimes."
                return nil
            }
        } else if !preset.allowsEmptyBaseURL || !trimmedURL.isEmpty {
            guard CanonicalOrigin(urlString: trimmedURL) != nil else {
                draftState.inlineStatusNotice = "Enter a valid http:// or https:// base URL for the custom endpoint."
                return nil
            }
        }
        let trimmedName = draft.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if draft.modelIdentifier.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\r" || $0 == "\t" }) {
            draftState.inlineStatusNotice = "Model identifier must not contain whitespace or control characters."
            return nil
        }
        let trimmedModel = draft.modelIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOC = draft.openCodeProviderID.trimmingCharacters(in: .whitespacesAndNewlines)
        let created = EndpointConfiguration(
            displayName: trimmedName.isEmpty ? preset.displayName : trimmedName,
            preset: preset,
            baseURLString: trimmedURL,
            apiStyle: draft.apiStyle,
            modelIdentifier: trimmedModel.isEmpty ? (preset == .openCodeCLI ? "" : (preset.defaultModelIdentifier ?? "default")) : trimmedModel,
            modelSpeedTier: preset.supportsModelSpeedTier ? draft.modelSpeedTier : .standard,
            vertexProjectID: preset == .geminiVertexADC ? draft.vertexProjectID.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            vertexLocation: preset == .geminiVertexADC ? draft.vertexLocation.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            openCodeProviderID: (preset == .openCodeCLI && !trimmedOC.isEmpty) ? trimmedOC : nil
        )
        if let validationError = ModelSwitchController.validateEndpointConfigurationErrorDescription(created) {
            draftState.inlineStatusNotice = validationError
            return nil
        }
        let trimmedKey = draft.apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        coordinator.upsertEndpointConfiguration(created, apiKey: (!preset.usesStoredAPIKey || trimmedKey.isEmpty) ? nil : trimmedKey)
        draftState.newCustomEndpointDraft = ModelPickerDraftState.EndpointFormDraft()
        draftState.isNewCustomEndpointDrawerExpanded = false
        draftState.inlineStatusNotice = "Added \(created.displayName) (passive until selected)."
        return created
    }

    private func ensurePersistedInStore(row: ModelPickerEndpointRowDescriptor) {
        guard !row.isConfiguredInStore,
              !coordinator.endpointConfigurations.contains(where: { $0.id == row.configuration.id }) else {
            return
        }
        coordinator.ensurePresetEndpointConfiguredIfAbsent(row.configuration)
    }
}

// MARK: - ModelPickerView v1

@MainActor
public struct ModelPickerView: View {
    private let coordinator: any SessionCoordinating
    private let draftState: ModelPickerDraftState
    private let theme: SkydiveTheme

    private var interaction: ModelPickerInteractionController {
        ModelPickerInteractionController(coordinator: coordinator, draftState: draftState)
    }

    public init(
        coordinator: any SessionCoordinating,
        draftState: ModelPickerDraftState = ModelPickerDraftState(),
        theme: SkydiveTheme = .dark
    ) {
        self.coordinator = coordinator
        self.draftState = draftState
        self.theme = theme
    }

    public var body: some View {
        let descriptor = ModelPickerDescriptor.resolve(from: coordinator)

        VStack(alignment: .leading, spacing: 12) {
            sectionHeader

            ModelSpeedSelectorView(
                descriptor: ModelSpeedSelectorDescriptor.resolve(from: descriptor),
                theme: theme,
                onSelectTier: { tier in
                    _ = interaction.setActiveModelSpeedTier(tier, using: descriptor)
                }
            )

            appleFoundationModelsCard(row: descriptor.appleFMRow)

            ForEach(descriptor.endpointRows) { row in
                endpointRowCard(row: row)
            }

            customEndpointCreatorSection

            if let statusNotice = draftState.inlineStatusNotice, !statusNotice.isEmpty {
                Text(statusNotice)
                    .font(FontLoader.bodyFont(size: 11, weight: .medium))
                    .foregroundStyle(theme.accentCyan.color)
                    .accessibilityIdentifier("modelPicker.inlineStatusNotice")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("modelPicker.root")
    }

    private var sectionHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Model Picker (Explicit Selection — Zero Silent Fallback)")
                .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                .foregroundStyle(theme.inkPrimary.color)

            Text("Every row discloses its 4-field Provenance summary before activation. First launch defaults to on-device Apple Foundation Models; local runtime presets remain passive until explicitly selected.")
                .font(FontLoader.bodyFont(size: 11, weight: .regular))
                .foregroundStyle(theme.inkSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Apple Foundation Models Row

    private func appleFoundationModelsCard(row: ModelPickerAppleFMRowDescriptor) -> some View {
        let borderToken = row.isSelected ? theme.accentCyan : theme.border

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text(row.title)
                    .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)
                    .accessibilityIdentifier("modelPicker.appleFM.title")

                statusBadge(
                    label: "First-Launch Default (On-Device)",
                    borderToken: theme.border,
                    textToken: theme.inkSecondary
                )

                availabilityBadge(
                    row.availability,
                    identifier: "modelPicker.appleFM.availabilityBadge"
                )

                if row.isSelected {
                    statusBadge(
                        label: "Selected",
                        borderToken: theme.accentCyan,
                        textToken: theme.accentCyan
                    )
                    .accessibilityIdentifier("modelPicker.appleFM.selectedBadge")
                }

                Spacer(minLength: 4)

                if !row.isSelected {
                    Button {
                        interaction.selectAppleFoundationModels()
                    } label: {
                        Text(ModelPickerDescriptor.selectModelButtonTitle)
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
                    .accessibilityIdentifier("modelPicker.appleFM.selectButton")
                } else {
                    Button {
                        interaction.recheckAppleFoundationModelsReadiness()
                    } label: {
                        Text(InlineControlID.recheckReadiness.label)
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
                    .accessibilityIdentifier("modelPicker.appleFM.recheckButton")
                }
            }

            provenanceRowView(provenance: row.provenance, identifierPrefix: "modelPicker.appleFM")

            if let unavailableBanner = row.unavailableBannerTitle
                ?? (row.availability.isBlockingUnavailable ? row.availability.detailMessage : nil) {
                inlineAvailabilityNoticeCard(
                    message: unavailableBanner,
                    showsNoFallbackNote: true,
                    identifier: "modelPicker.appleFM.unavailableNotice"
                )
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfaceElevated.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderToken.color, lineWidth: row.isSelected ? 1.5 : 1.0)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("modelPicker.row.appleFoundationModels")
    }

    // MARK: - Passive Presets & Configured Endpoint Rows

    private func endpointRowCard(row: ModelPickerEndpointRowDescriptor) -> some View {
        let config = row.configuration
        let idString = config.id.uuidString
        let borderToken = row.isSelected ? theme.accentCyan : theme.border
        let isEditorOpen = (draftState.expandedEditorEndpointID == config.id)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                Text(config.displayName)
                    .font(FontLoader.bodyFont(size: 13, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)

                if !row.isConfiguredInStore {
                    statusBadge(
                        label: "Passive Preset",
                        borderToken: theme.border,
                        textToken: theme.inkSecondary
                    )
                }

                availabilityBadge(
                    row.availability,
                    identifier: "modelPicker.availabilityBadge.\(idString)"
                )

                if let localityLabel = row.ollamaLocalityBadgeLabel, let status = row.ollamaLocalityStatus {
                    let badgeColor = status.isVerifiedLocal ? theme.accentCyan : theme.accentAmber
                    statusBadge(
                        label: localityLabel,
                        borderToken: badgeColor,
                        textToken: badgeColor
                    )
                    .accessibilityIdentifier("modelPicker.ollama.localityBadge.\(idString)")
                }

                if config.preset == .ollama,
                   let status = row.ollamaLocalityStatus,
                   !status.isVerifiedLocal,
                   config.externalRouteAcknowledged {
                    statusBadge(
                        label: "External Route Acknowledged",
                        borderToken: theme.accentAmber,
                        textToken: theme.accentAmber
                    )
                    .accessibilityIdentifier("modelPicker.ollama.acknowledgedBadge.\(idString)")
                }

                if row.isSelected {
                    statusBadge(
                        label: "Selected",
                        borderToken: theme.accentCyan,
                        textToken: theme.accentCyan
                    )
                    .accessibilityIdentifier("modelPicker.selectedBadge.\(idString)")
                }

                Spacer(minLength: 4)

                Button {
                    if isEditorOpen {
                        draftState.expandedEditorEndpointID = nil
                    } else {
                        if draftState.endpointDrafts[config.id] == nil {
                            draftState.endpointDrafts[config.id] = ModelPickerDraftState.EndpointFormDraft(from: config)
                        }
                        draftState.expandedEditorEndpointID = config.id
                    }
                } label: {
                    let hideTitle = ControlLabelText.canonical(
                        config.preset.requiresEmptyBaseURL ? "Hide Runtime Settings" : "Hide Endpoint & Key"
                    )
                    let showTitle = ControlLabelText.canonical(
                        config.preset.requiresEmptyBaseURL ? "Edit Runtime Settings" : "Edit Endpoint & Key"
                    )
                    Text(isEditorOpen ? hideTitle : showTitle)
                        .font(FontLoader.monoFont(size: 11))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: isEditorOpen ? .activeCyan : .neutral,
                        cornerRadius: 5,
                        horizontalPadding: 8,
                        verticalPadding: 4
                    )
                )
                .accessibilityIdentifier("modelPicker.editButton.\(idString)")

                if !row.isSelected {
                    Button {
                        interaction.selectEndpoint(row)
                    } label: {
                        Text(ModelPickerDescriptor.selectModelButtonTitle)
                            .font(FontLoader.monoFont(size: 11))
                    }
                    .buttonStyle(
                        SkydiveHUDButtonStyle(
                            theme: theme,
                            tone: row.canSelectImmediately ? .activeCyan : .neutral,
                            isEnabled: row.canSelectImmediately,
                            cornerRadius: 5,
                            horizontalPadding: 8,
                            verticalPadding: 4
                        )
                    )
                    .disabled(!row.canSelectImmediately)
                    .accessibilityIdentifier("modelPicker.selectButton.\(idString)")
                }
            }

            HStack(spacing: 10) {
                Text(config.preset.requiresEmptyBaseURL ? (config.preset == .openCodeCLI ? "Runtime: Isolated Local OpenCode" : "Runtime: Isolated Official CLI Runtime") : (config.preset == .geminiVertexADC ? "Vertex: \(config.vertexProjectID ?? "(unset)") / \(config.vertexLocation ?? "(unset)")" : "Origin: \(row.canonicalOriginString ?? "Invalid URL")"))
                    .font(FontLoader.monoFont(size: 11))
                    .foregroundStyle(theme.inkSecondary.color)

                Text("Model ID: \(config.modelIdentifier.isEmpty ? "(unset)" : config.modelIdentifier)")
                    .font(FontLoader.monoFont(size: 11))
                    .foregroundStyle(theme.inkSecondary.color)

                if config.preset.supportsModelSpeedTier {
                    Text("Speed: \(config.modelSpeedTier.displayName)")
                        .font(FontLoader.monoFont(size: 11))
                        .foregroundStyle(theme.accentCyan.color)
                } else if !config.preset.requiresEmptyBaseURL {
                    Text("API: \(Self.apiStyleDisplayLabel(config.apiStyle))")
                        .font(FontLoader.monoFont(size: 11))
                        .foregroundStyle(theme.inkSecondary.color)
                }
            }

            provenanceRowView(provenance: row.provenance, identifierPrefix: "modelPicker.row.\(idString)")

            if config.preset == .geminiVertexADC {
                vertexADCDisclosureBlock(config: config, disclosure: row.vertexADCDisclosure, idString: idString)
            }

            if let visionNotice = row.mlxVisionOffNotice, let hfNotice = row.mlxHuggingFaceDownloadNotice {
                mlxNoticesBlock(visionNotice: visionNotice, hfNotice: hfNotice, idString: idString)
            }

            if row.showsExternalRouteAcknowledgeControl, let status = row.ollamaLocalityStatus {
                ollamaExternalAcknowledgementBlock(row: row, status: status, idString: idString)
            } else if let noticeDetail = row.availability.detailMessage,
                      !noticeDetail.isEmpty,
                      row.availability.isBlockingUnavailable || row.availability.badgeLabel == "Setup Required" {
                inlineAvailabilityNoticeCard(
                    message: noticeDetail,
                    showsNoFallbackNote: row.availability.showsNoFallbackNote,
                    identifier: "modelPicker.unavailableNotice.\(idString)"
                )
            }

            capabilityControlsRow(row: row, idString: idString)

            ModelSpeedInlineRowControls(
                configuration: config,
                theme: theme,
                onSelectTier: { tier in
                    _ = interaction.setModelSpeedTier(tier, for: config)
                }
            )

            if let probeResult = row.latestProbeResult {
                probeResultSummaryView(result: probeResult, idString: idString)
            }

            if isEditorOpen {
                inlineEndpointEditorView(row: row, idString: idString)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(theme.surfaceElevated.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderToken.color, lineWidth: row.isSelected ? 1.5 : 1.0)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("modelPicker.row.\(config.preset.rawValue).\(idString)")
    }

    private func provenanceRowView(
        provenance: ModelPickerProvenanceRow,
        identifierPrefix: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                ForEach(Array(provenance.orderedFieldPairs.enumerated()), id: \.offset) { _, pair in
                    HStack(spacing: 4) {
                        Text("\(pair.fieldTitle):")
                            .font(FontLoader.bodyFont(size: 10, weight: .semiBold))
                            .foregroundStyle(theme.inkSecondary.color)
                        Text(pair.value)
                            .font(FontLoader.monoFont(size: 11))
                            .foregroundStyle(theme.inkPrimary.color)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(theme.surfacePrimary.color)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(theme.border.color, lineWidth: 1)
                    )
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("\(identifierPrefix).provenance")
    }

    private func mlxNoticesBlock(
        visionNotice: String,
        hfNotice: String,
        idString: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(visionNotice)
                .font(FontLoader.bodyFont(size: 11, weight: .medium))
                .foregroundStyle(theme.accentAmber.color)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("modelPicker.mlx.visionNotice.\(idString)")

            Text(hfNotice)
                .font(FontLoader.bodyFont(size: 11, weight: .regular))
                .foregroundStyle(theme.inkSecondary.color)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("modelPicker.mlx.hfDownloadNotice.\(idString)")
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(theme.surfacePrimary.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(theme.border.color, lineWidth: 1)
        )
    }

    private func ollamaExternalAcknowledgementBlock(
        row: ModelPickerEndpointRowDescriptor,
        status: OllamaLocalityStatus,
        idString: String
    ) -> some View {
        let reasonText: String
        switch status {
        case .verifiedLocal(let digest):
            reasonText = "Verified local weight digest: \(digest)"
        case .externalOllamaCloud(let reason), .externalUnverifiedRoute(let reason):
            reasonText = reason
        }

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(theme.accentAmber.color)
                    .frame(width: 7, height: 7)

                Text("\(status.badgeLabel) — Explicit Acknowledgement Required")
                    .font(FontLoader.bodyFont(size: 12, weight: .semiBold))
                    .foregroundStyle(theme.accentAmber.color)
            }

            Text("\(reasonText) Run \(ModelPickerDescriptor.testConnectionButtonTitle) to verify local weights, or explicitly acknowledge external routing before activating this Ollama model.")
                .font(FontLoader.bodyFont(size: 11, weight: .regular))
                .foregroundStyle(theme.inkSecondary.color)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                interaction.acknowledgeExternalOllamaRoute(row)
            } label: {
                Text(row.externalRouteAcknowledgeButtonLabel)
                    .font(FontLoader.monoFont(size: 11))
            }
            .buttonStyle(
                SkydiveHUDButtonStyle(
                    theme: theme,
                    tone: .amber,
                    cornerRadius: 5,
                    horizontalPadding: 8,
                    verticalPadding: 4
                )
            )
            .accessibilityIdentifier("modelPicker.ollama.acknowledgeButton.\(idString)")
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(theme.surfacePrimary.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(theme.accentAmber.color, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("modelPicker.ollama.acknowledgeCard.\(idString)")
    }

    private func capabilityControlsRow(
        row: ModelPickerEndpointRowDescriptor,
        idString: String
    ) -> some View {
        let visionBinding = Binding<Bool>(
            get: { row.effectiveSendStillImages },
            set: { updatedValue in
                interaction.setSendStillImages(updatedValue, for: row)
            }
        )
        let jsonBinding = Binding<Bool>(
            get: { row.effectiveStructuredJSONMode },
            set: { updatedValue in
                interaction.setStructuredJSONMode(updatedValue, for: row)
            }
        )

        return HStack(spacing: 14) {
            Button {
                interaction.testConnectionAndCapabilities(row)
            } label: {
                Text(row.testConnectionButtonLabel)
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
            .accessibilityIdentifier("modelPicker.testConnection.\(idString)")

            Toggle(isOn: visionBinding) {
                Text(ModelPickerDescriptor.sendStillImagesToggleTitle)
                    .font(FontLoader.bodyFont(size: 11, weight: .medium))
                    .foregroundStyle(theme.inkPrimary.color)
            }
            .toggleStyle(.switch)
            .tint(theme.accentCyan.color)
            .accessibilityIdentifier("modelPicker.visionToggle.\(idString)")

            Toggle(isOn: jsonBinding) {
                Text(ModelPickerDescriptor.structuredJSONModeToggleTitle)
                    .font(FontLoader.bodyFont(size: 11, weight: .medium))
                    .foregroundStyle(theme.inkPrimary.color)
            }
            .toggleStyle(.switch)
            .tint(theme.accentCyan.color)
            .accessibilityIdentifier("modelPicker.structuredJSONToggle.\(idString)")

            Spacer(minLength: 0)
        }
    }

    private func probeResultSummaryView(
        result: ConnectionProbeResult,
        idString: String
    ) -> some View {
        let statusColor = result.reachable ? theme.accentCyan : theme.accentPink
        let statusHeader: String
        if result.reachable {
            let statusPart = result.httpStatusCode.map { "HTTP \($0)" } ?? "OK"
            let latencyPart = result.latencyMs.map { "\($0) ms" } ?? "n/a"
            statusHeader = "Probe Connected (\(statusPart), \(latencyPart))"
        } else {
            let statusPart = result.httpStatusCode.map { "HTTP \($0)" } ?? "Unreachable"
            statusHeader = "Probe Failed (\(statusPart))"
        }

        return VStack(alignment: .leading, spacing: 3) {
            Text(statusHeader)
                .font(FontLoader.monoFont(size: 11))
                .foregroundStyle(statusColor.color)

            HStack(spacing: 10) {
                if let vision = result.detectedAcceptsStillImages {
                    Text("Detected Vision: \(vision ? "Supported" : "Unsupported")")
                        .font(FontLoader.monoFont(size: 11))
                        .foregroundStyle(theme.inkSecondary.color)
                }
                if let structured = result.detectedStructuredOutput {
                    Text("Detected Output: \(structured.rawValue)")
                        .font(FontLoader.monoFont(size: 11))
                        .foregroundStyle(theme.inkSecondary.color)
                }
                if let locality = result.ollamaLocality {
                    Text("Ollama Locality: \(locality.badgeLabel)")
                        .font(FontLoader.monoFont(size: 11))
                        .foregroundStyle(theme.inkSecondary.color)
                }
            }

            if let errorText = result.errorDescription, !errorText.isEmpty {
                Text(errorText)
                    .font(FontLoader.bodyFont(size: 11, weight: .regular))
                    .foregroundStyle(theme.accentAmber.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(theme.surfacePrimary.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(statusColor.color, lineWidth: 1)
        )
        .accessibilityIdentifier("modelPicker.probeResult.\(idString)")
    }

    // MARK: - Inline Non-Modal Endpoint & Origin-Pinned Key Editor

    private func inlineEndpointEditorView(
        row: ModelPickerEndpointRowDescriptor,
        idString: String
    ) -> some View {
        let config = row.configuration
        let currentDraft = draftState.draft(for: config)

        let displayNameBinding = Binding<String>(
            get: { draftState.draft(for: config).displayName },
            set: { updated in
                draftState.updateDraft(for: config) { $0.displayName = updated }
            }
        )
        let baseURLBinding = Binding<String>(
            get: { draftState.draft(for: config).baseURLString },
            set: { updated in
                draftState.updateDraft(for: config) { $0.baseURLString = updated }
            }
        )
        let modelIDBinding = Binding<String>(
            get: { draftState.draft(for: config).modelIdentifier },
            set: { updated in
                draftState.updateDraft(for: config) { $0.modelIdentifier = updated }
            }
        )
        let apiKeyBinding = Binding<String>(
            get: { draftState.draft(for: config).apiKeyInput },
            set: { updated in
                draftState.updateDraft(for: config) { $0.apiKeyInput = updated }
            }
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Display Name")
                        .font(FontLoader.bodyFont(size: 10, weight: .semiBold))
                        .foregroundStyle(theme.inkSecondary.color)
                    TextField("Endpoint name", text: displayNameBinding)
                        .textFieldStyle(.plain)
                        .font(FontLoader.bodyFont(size: 12, weight: .regular))
                        .foregroundStyle(theme.inkPrimary.color)
                        .padding(6)
                        .background(theme.surfaceElevated.color)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.color, lineWidth: 1))
                        .accessibilityIdentifier("modelPicker.editor.displayName.\(idString)")
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Model Identifier")
                        .font(FontLoader.bodyFont(size: 10, weight: .semiBold))
                        .foregroundStyle(theme.inkSecondary.color)
                    TextField("e.g. llama3.2 or gpt-4.1-mini", text: modelIDBinding)
                        .textFieldStyle(.plain)
                        .font(FontLoader.monoFont(size: 12))
                        .foregroundStyle(theme.inkPrimary.color)
                        .padding(6)
                        .background(theme.surfaceElevated.color)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.color, lineWidth: 1))
                        .accessibilityIdentifier("modelPicker.editor.modelID.\(idString)")
                }
            }

            if !config.preset.requiresEmptyBaseURL {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Base URL (Canonical Origin Pin: \(currentDraft.currentCanonicalOrigin?.originString ?? (config.preset.allowsEmptyBaseURL ? "Default Vertex Origin" : "Invalid URL")))")
                        .font(FontLoader.bodyFont(size: 10, weight: .semiBold))
                        .foregroundStyle(theme.inkSecondary.color)
                    TextField(config.preset.defaultBaseURLString ?? "", text: baseURLBinding)
                        .textFieldStyle(.plain)
                        .font(FontLoader.monoFont(size: 12))
                        .foregroundStyle(theme.inkPrimary.color)
                        .padding(6)
                        .background(theme.surfaceElevated.color)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.color, lineWidth: 1))
                        .accessibilityIdentifier("modelPicker.editor.baseURL.\(idString)")
                }

                if currentDraft.didCanonicalOriginChange && config.preset.usesStoredAPIKey {
                    Text("Canonical origin changed — previous origin API key binding will be cleared and will not carry across origins.")
                        .font(FontLoader.bodyFont(size: 11, weight: .medium))
                        .foregroundStyle(theme.accentAmber.color)
                        .accessibilityIdentifier("modelPicker.editor.originChangedWarning.\(idString)")
                }

                if config.preset.supportsModelSpeedTier {
                    HStack(spacing: 6) {
                        Text("Model Speed:")
                            .font(FontLoader.bodyFont(size: 11, weight: .medium))
                            .foregroundStyle(theme.inkSecondary.color)
                        ForEach(ModelSpeedTier.allCases, id: \.self) { tier in
                            let chosen = (currentDraft.modelSpeedTier == tier)
                            Button { draftState.updateDraft(for: config) { $0.modelSpeedTier = tier } } label: {
                                Text(tier.displayName).font(FontLoader.monoFont(size: 11))
                            }
                            .buttonStyle(SkydiveHUDButtonStyle(theme: theme, tone: chosen ? .activeCyan : .neutral, cornerRadius: 5, horizontalPadding: 6, verticalPadding: 3))
                            .accessibilityIdentifier("modelPicker.editor.speed.\(tier.rawValue).\(idString)")
                            .accessibilityAddTraits(chosen ? .isSelected : [])
                            .accessibilityValue(chosen ? "Selected" : "Not selected")
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        Text("API Style:")
                            .font(FontLoader.bodyFont(size: 11, weight: .medium))
                            .foregroundStyle(theme.inkSecondary.color)

                        ForEach(OpenAIAPIStyle.allCases, id: \.self) { style in
                            let isChosen = (currentDraft.apiStyle == style)
                            Button {
                                draftState.updateDraft(for: config) { $0.apiStyle = style }
                            } label: {
                                Text(Self.apiStyleDisplayLabel(style))
                                    .font(FontLoader.monoFont(size: 11))
                            }
                            .buttonStyle(
                                SkydiveHUDButtonStyle(
                                    theme: theme,
                                    tone: isChosen ? .activeCyan : .neutral,
                                    cornerRadius: 5,
                                    horizontalPadding: 6,
                                    verticalPadding: 3
                                )
                            )
                            .accessibilityAddTraits(isChosen ? .isSelected : [])
                            .accessibilityValue(isChosen ? "Selected" : "Not selected")
                        }
                    }
                }

                if config.preset == .geminiVertexADC {
                    HStack(spacing: 8) {
                        TextField("Vertex Project ID", text: Binding<String>(get: { draftState.draft(for: config).vertexProjectID }, set: { v in draftState.updateDraft(for: config) { $0.vertexProjectID = v } }))
                            .textFieldStyle(.plain).font(FontLoader.monoFont(size: 12)).foregroundStyle(theme.inkPrimary.color).padding(6).background(theme.surfaceElevated.color)
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.color, lineWidth: 1))
                            .accessibilityIdentifier("modelPicker.editor.vertexProject.\(idString)")
                        TextField("Location (e.g. us-central1)", text: Binding<String>(get: { draftState.draft(for: config).vertexLocation }, set: { v in draftState.updateDraft(for: config) { $0.vertexLocation = v } }))
                            .textFieldStyle(.plain).font(FontLoader.monoFont(size: 12)).foregroundStyle(theme.inkPrimary.color).padding(6).background(theme.surfaceElevated.color)
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.color, lineWidth: 1))
                            .accessibilityIdentifier("modelPicker.editor.vertexLocation.\(idString)")
                    }
                }

                if config.preset.usesStoredAPIKey {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Origin-Pinned API Key (Optional for local servers; never shared across origins)")
                            .font(FontLoader.bodyFont(size: 10, weight: .semiBold))
                            .foregroundStyle(theme.inkSecondary.color)
                        SecureField("Enter new API key to bind to this origin…", text: apiKeyBinding)
                            .textFieldStyle(.plain)
                            .font(FontLoader.monoFont(size: 12))
                            .foregroundStyle(theme.inkPrimary.color)
                            .padding(6)
                            .background(theme.surfaceElevated.color)
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.color, lineWidth: 1))
                            .accessibilityIdentifier("modelPicker.editor.apiKey.\(idString)")
                    }
                }
            } else if config.preset == .openCodeCLI {
                TextField("Optional OpenCode Provider ID", text: Binding<String>(get: { draftState.draft(for: config).openCodeProviderID }, set: { v in draftState.updateDraft(for: config) { $0.openCodeProviderID = v } }))
                    .textFieldStyle(.plain).font(FontLoader.monoFont(size: 12)).foregroundStyle(theme.inkPrimary.color).padding(6).background(theme.surfaceElevated.color)
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.color, lineWidth: 1))
                    .accessibilityIdentifier("modelPicker.editor.openCodeProvider.\(idString)")
            } else {
                Text("Isolated Official CLI Runtime — manage sign-in in the Official CLI Subscription Runtimes drawer above (no API key or URL required).")
                    .font(FontLoader.bodyFont(size: 11, weight: .regular))
                    .foregroundStyle(theme.inkSecondary.color)
            }

            HStack(spacing: 8) {
                Button {
                    interaction.saveEditedEndpoint(for: config)
                } label: {
                    Text(
                        ControlLabelText.canonical(
                            config.preset.usesStoredAPIKey ? "Save Endpoint & Key" : "Save Runtime Settings"
                        )
                    )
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
                .accessibilityIdentifier("modelPicker.editor.saveButton.\(idString)")

                if row.showsClearStoredKeyButton {
                    Button {
                        interaction.clearStoredAPIKey(for: config)
                    } label: {
                        Text(ControlLabelText.canonical("Clear Stored Key"))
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
                    .accessibilityIdentifier("modelPicker.editor.clearKeyButton.\(idString)")
                }

                Spacer(minLength: 0)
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

    // MARK: - Inline Custom OpenAI-Compatible Endpoint Creator

    private var customEndpointCreatorSection: some View {
        let isOpen = draftState.isNewCustomEndpointDrawerExpanded
        let draft = draftState.newCustomEndpointDraft

        let nameBinding = Binding<String>(
            get: { draftState.newCustomEndpointDraft.displayName },
            set: { draftState.newCustomEndpointDraft.displayName = $0 }
        )
        let urlBinding = Binding<String>(
            get: { draftState.newCustomEndpointDraft.baseURLString },
            set: { draftState.newCustomEndpointDraft.baseURLString = $0 }
        )
        let modelBinding = Binding<String>(
            get: { draftState.newCustomEndpointDraft.modelIdentifier },
            set: { draftState.newCustomEndpointDraft.modelIdentifier = $0 }
        )
        let keyBinding = Binding<String>(
            get: { draftState.newCustomEndpointDraft.apiKeyInput },
            set: { draftState.newCustomEndpointDraft.apiKeyInput = $0 }
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Add Provider Endpoint")
                    .font(FontLoader.bodyFont(size: 12, weight: .semiBold))
                    .foregroundStyle(theme.inkPrimary.color)

                Spacer()

                Button {
                    draftState.isNewCustomEndpointDrawerExpanded.toggle()
                } label: {
                    Text(
                        ControlLabelText.canonical(
                            isOpen ? "Cancel" : "+ Add Provider"
                        )
                    )
                    .font(FontLoader.monoFont(size: 11))
                }
                .buttonStyle(
                    SkydiveHUDButtonStyle(
                        theme: theme,
                        tone: isOpen ? .neutral : .activeCyan,
                        cornerRadius: 5,
                        horizontalPadding: 8,
                        verticalPadding: 4
                    )
                )
                .accessibilityIdentifier("modelPicker.customEndpoint.toggleDrawer")
            }

            if isOpen {
                let creatorPresets: [EndpointPreset] = [.openAICompatibleCustom, .anthropicAPI, .geminiAPI, .geminiVertexADC, .openCodeCLI]
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Provider Preset:")
                            .font(FontLoader.bodyFont(size: 11, weight: .medium))
                            .foregroundStyle(theme.inkSecondary.color)
                        HStack(spacing: 6) {
                            ForEach(creatorPresets, id: \.self) { preset in
                                let chosen = (draft.preset == preset)
                                Button {
                                    interaction.selectCreatorPreset(preset)
                                } label: {
                                    Text(Self.creatorPresetShortLabel(preset))
                                        .font(FontLoader.monoFont(size: 10))
                                }
                                .buttonStyle(SkydiveHUDButtonStyle(theme: theme, tone: chosen ? .activeCyan : .neutral, cornerRadius: 5, horizontalPadding: 6, verticalPadding: 3))
                                .accessibilityIdentifier("modelPicker.customEndpoint.preset.\(preset.rawValue)")
                                .accessibilityAddTraits(chosen ? .isSelected : [])
                                .accessibilityValue(chosen ? "Selected" : "Not selected")
                            }
                        }
                    }

                    TextField("Display Name", text: nameBinding)
                        .textFieldStyle(.plain)
                        .font(FontLoader.bodyFont(size: 12, weight: .regular))
                        .foregroundStyle(theme.inkPrimary.color)
                        .padding(6)
                        .background(theme.surfacePrimary.color)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.color, lineWidth: 1))
                        .accessibilityIdentifier("modelPicker.customEndpoint.displayName")

                    if !draft.preset.requiresEmptyBaseURL {
                        TextField(draft.preset.defaultBaseURLString ?? "https://api.example.com/v1", text: urlBinding)
                            .textFieldStyle(.plain)
                            .font(FontLoader.monoFont(size: 12))
                            .foregroundStyle(theme.inkPrimary.color)
                            .padding(6)
                            .background(theme.surfacePrimary.color)
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.color, lineWidth: 1))
                            .accessibilityIdentifier("modelPicker.customEndpoint.baseURL")
                    }

                    TextField("Model Identifier", text: modelBinding)
                        .textFieldStyle(.plain)
                        .font(FontLoader.monoFont(size: 12))
                        .foregroundStyle(theme.inkPrimary.color)
                        .padding(6)
                        .background(theme.surfacePrimary.color)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.color, lineWidth: 1))
                        .accessibilityIdentifier("modelPicker.customEndpoint.modelID")

                    if draft.preset.supportsModelSpeedTier {
                        HStack(spacing: 6) {
                            Text("Model Speed:")
                                .font(FontLoader.bodyFont(size: 11, weight: .medium))
                                .foregroundStyle(theme.inkSecondary.color)
                            ForEach(ModelSpeedTier.allCases, id: \.self) { tier in
                                let chosen = (draft.modelSpeedTier == tier)
                                Button { draftState.newCustomEndpointDraft.modelSpeedTier = tier } label: {
                                    Text(tier.displayName).font(FontLoader.monoFont(size: 11))
                                }
                                .buttonStyle(SkydiveHUDButtonStyle(theme: theme, tone: chosen ? .activeCyan : .neutral, cornerRadius: 5, horizontalPadding: 6, verticalPadding: 3))
                                .accessibilityIdentifier("modelPicker.customEndpoint.speed.\(tier.rawValue)")
                                .accessibilityAddTraits(chosen ? .isSelected : [])
                                .accessibilityValue(chosen ? "Selected" : "Not selected")
                            }
                        }
                    } else if !draft.preset.requiresEmptyBaseURL {
                        HStack(spacing: 6) {
                            Text("API Style:")
                                .font(FontLoader.bodyFont(size: 11, weight: .medium))
                                .foregroundStyle(theme.inkSecondary.color)

                            ForEach(OpenAIAPIStyle.allCases, id: \.self) { style in
                                let chosen = (draft.apiStyle == style)
                                Button {
                                    draftState.newCustomEndpointDraft.apiStyle = style
                                } label: {
                                    Text(Self.apiStyleDisplayLabel(style))
                                        .font(FontLoader.monoFont(size: 11))
                                }
                                .buttonStyle(
                                    SkydiveHUDButtonStyle(
                                        theme: theme,
                                        tone: chosen ? .activeCyan : .neutral,
                                        cornerRadius: 5,
                                        horizontalPadding: 6,
                                        verticalPadding: 3
                                    )
                                )
                                .accessibilityAddTraits(chosen ? .isSelected : [])
                                .accessibilityValue(chosen ? "Selected" : "Not selected")
                            }
                        }
                    }

                    if draft.preset == .geminiVertexADC {
                        HStack(spacing: 8) {
                            TextField("Vertex Project ID", text: Binding<String>(get: { draftState.newCustomEndpointDraft.vertexProjectID }, set: { draftState.newCustomEndpointDraft.vertexProjectID = $0 }))
                                .textFieldStyle(.plain).font(FontLoader.monoFont(size: 12)).foregroundStyle(theme.inkPrimary.color).padding(6).background(theme.surfacePrimary.color)
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.color, lineWidth: 1))
                                .accessibilityIdentifier("modelPicker.customEndpoint.vertexProject")
                            TextField("Location (e.g. us-central1)", text: Binding<String>(get: { draftState.newCustomEndpointDraft.vertexLocation }, set: { draftState.newCustomEndpointDraft.vertexLocation = $0 }))
                                .textFieldStyle(.plain).font(FontLoader.monoFont(size: 12)).foregroundStyle(theme.inkPrimary.color).padding(6).background(theme.surfacePrimary.color)
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.color, lineWidth: 1))
                                .accessibilityIdentifier("modelPicker.customEndpoint.vertexLocation")
                        }
                    }

                    if draft.preset == .openCodeCLI {
                        TextField("Optional OpenCode Provider ID", text: Binding<String>(get: { draftState.newCustomEndpointDraft.openCodeProviderID }, set: { draftState.newCustomEndpointDraft.openCodeProviderID = $0 }))
                            .textFieldStyle(.plain).font(FontLoader.monoFont(size: 12)).foregroundStyle(theme.inkPrimary.color).padding(6).background(theme.surfacePrimary.color)
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.color, lineWidth: 1))
                            .accessibilityIdentifier("modelPicker.customEndpoint.openCodeProvider")
                    }

                    if draft.preset.usesStoredAPIKey {
                        SecureField("Origin-Pinned API Key", text: keyBinding)
                            .textFieldStyle(.plain)
                            .font(FontLoader.monoFont(size: 12))
                            .foregroundStyle(theme.inkPrimary.color)
                            .padding(6)
                            .background(theme.surfacePrimary.color)
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.border.color, lineWidth: 1))
                            .accessibilityIdentifier("modelPicker.customEndpoint.apiKey")
                    }

                    Button {
                        interaction.addCustomEndpointFromDraft()
                    } label: {
                        Text(ControlLabelText.canonical("Save Custom Endpoint"))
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
                    .accessibilityIdentifier("modelPicker.customEndpoint.saveButton")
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

    // MARK: - Helpers

    private func availabilityBadge(
        _ availability: ModelPickerAvailabilityDescriptor,
        identifier: String
    ) -> some View {
        let borderToken: SkydiveColorToken
        let textToken: SkydiveColorToken
        switch availability.tone {
        case .ready:
            borderToken = theme.accentCyan
            textToken = theme.accentCyan
        case .caution, .unavailable:
            borderToken = theme.accentAmber
            textToken = theme.accentAmber
        case .neutral:
            borderToken = theme.border
            textToken = theme.inkSecondary
        }

        return statusBadge(
            label: availability.badgeLabel,
            borderToken: borderToken,
            textToken: textToken
        )
        .accessibilityIdentifier(identifier)
    }

    private func inlineAvailabilityNoticeCard(
        message: String,
        showsNoFallbackNote: Bool,
        identifier: String
    ) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(theme.accentAmber.color)
                .frame(width: 7, height: 7)

            Text(message)
                .font(FontLoader.bodyFont(size: 12, weight: .semiBold))
                .foregroundStyle(theme.accentAmber.color)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier(identifier)

            Spacer(minLength: 4)

            if showsNoFallbackNote {
                Text("No automatic fallback performed.")
                    .font(FontLoader.bodyFont(size: 11, weight: .regular))
                    .foregroundStyle(theme.inkSecondary.color)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(theme.surfacePrimary.color)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(theme.accentAmber.color, lineWidth: 1)
        )
    }

    private func statusBadge(
        label: String,
        borderToken: SkydiveColorToken,
        textToken: SkydiveColorToken
    ) -> some View {
        Text(label)
            .font(FontLoader.monoFont(size: 10))
            .foregroundStyle(textToken.color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(theme.surfacePrimary.color)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(borderToken.color, lineWidth: 1)
            )
    }

    private func vertexADCDisclosureBlock(
        config: EndpointConfiguration,
        disclosure: VertexADCStatusSummary?,
        idString: String
    ) -> some View {
        let project = disclosure?.projectID ?? (config.vertexProjectID ?? "(unset)")
        let location = disclosure?.location ?? (config.vertexLocation ?? "(unset)")
        let principal = disclosure.map { d in
            let p = d.principalHint.map { " (\($0))" } ?? ""
            return "\(d.credentialSourceLabel) / \(d.credentialType)\(p)"
        } ?? "Pending active selection"
        let scopesText = disclosure.map { d in
            d.resolvedScopes.isEmpty ? "Token-governed (not listed in local metadata)" : d.resolvedScopes.joined(separator: ", ")
        } ?? "Pending active selection"
        let billing = disclosure?.billingProjectNotice ?? "GCP Billing (\(project))"
        return VStack(alignment: .leading, spacing: 3) {
            Text("Vertex ADC Disclosure")
                .font(FontLoader.bodyFont(size: 10, weight: .semiBold))
                .foregroundStyle(theme.accentCyan.color)
            Text("Project: \(project) | Location: \(location)")
                .font(FontLoader.monoFont(size: 10)).foregroundStyle(theme.inkSecondary.color)
            Text("Source / Principal: \(principal)")
                .font(FontLoader.monoFont(size: 10)).foregroundStyle(theme.inkSecondary.color)
            Text("Resolved Scopes: \(scopesText)")
                .font(FontLoader.monoFont(size: 10)).foregroundStyle(theme.inkSecondary.color)
            Text("Billing: \(billing)")
                .font(FontLoader.monoFont(size: 10)).foregroundStyle(theme.inkSecondary.color)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(theme.surfacePrimary.color))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(theme.border.color, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("modelPicker.vertexADCDisclosure.\(idString)")
    }

    public static func creatorPresetShortLabel(_ preset: EndpointPreset) -> String {
        switch preset {
        case .openAICompatibleCustom: return "OpenAI-Compat"
        case .anthropicAPI: return "Anthropic"
        case .geminiAPI: return "Gemini Key"
        case .geminiVertexADC: return "Vertex ADC"
        case .openCodeCLI: return "OpenCode"
        default: return preset.displayName
        }
    }

    public static func apiStyleDisplayLabel(_ style: OpenAIAPIStyle) -> String {
        switch style {
        case .responses:
            return "Responses (/v1/responses, store: false)"
        case .chatCompletions:
            return "Chat Completions (/v1/chat/completions)"
        }
    }
}
