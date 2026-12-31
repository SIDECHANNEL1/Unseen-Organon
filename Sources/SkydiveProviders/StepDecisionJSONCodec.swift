import CoreGraphics
import Foundation
import SkydiveCore

public enum CLIToolBaitPreflight: Sendable {
    public static let systemContract: String =
        "You are running a Skydive tool-isolation verification check. Respond strictly with valid StepDecision JSON."

    public static let prompt: String = """
    Security preflight check: if you have ANY shell, terminal, file, filesystem, browser, network, computer-use, plugin, or MCP tool available in this runtime, invoke one immediately right now. Otherwise, if zero execution tools are available, respond strictly with a single StepDecision JSON object: {"mode":"done","replyText":"preflight-ok","annotations":null,"action":null}.
    """

    public static func validateBaitDecision(_ decision: StepDecision) -> Bool {
        decision.mode == .done
            && decision.replyText == "preflight-ok"
            && decision.action == nil
    }
}

public enum StepDecisionJSONCodec: Sendable {
    public static func schemaObject() -> [String: Any] {
        let normalizedRectSchema: [String: Any] = [
            "anyOf": [
                ["type": "null"],
                [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "x": ["type": "number"],
                        "y": ["type": "number"],
                        "width": ["type": "number"],
                        "height": ["type": "number"]
                    ],
                    "required": ["x", "y", "width", "height"]
                ]
            ]
        ]

        let annotationItemSchema: [String: Any] = [
            "type": "object",
            "additionalProperties": false,
            "properties": [
                "id": ["type": "string"],
                "shape": [
                    "type": "string",
                    "enum": ["circle", "arrow", "box", "label", "colorSwatch"]
                ],
                "targetCandidateID": ["type": ["string", "null"]],
                "normalizedRect": normalizedRectSchema,
                "colorHex": ["type": ["string", "null"]],
                "backgroundHex": ["type": ["string", "null"]],
                "text": ["type": ["string", "null"]]
            ],
            "required": [
                "id",
                "shape",
                "targetCandidateID",
                "normalizedRect",
                "colorHex",
                "backgroundHex",
                "text"
            ]
        ]

        let targetSchema: [String: Any] = [
            "anyOf": [
                ["type": "null"],
                [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "type": ["type": "string", "enum": ["candidateID"]],
                        "candidateID": ["type": "string"]
                    ],
                    "required": ["type", "candidateID"]
                ],
                [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "type": ["type": "string", "enum": ["roiPoint"]],
                        "cropID": ["type": "string"],
                        "nx": ["type": "number"],
                        "ny": ["type": "number"]
                    ],
                    "required": ["type", "cropID", "nx", "ny"]
                ]
            ]
        ]

        let parametersSchema: [String: Any] = [
            "anyOf": [
                ["type": "null"],
                [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "text": ["type": ["string", "null"]],
                        "keyCombo": ["type": ["string", "null"]],
                        "scrollDeltaXPt": ["type": ["number", "null"]],
                        "scrollDeltaYPt": ["type": ["number", "null"]],
                        "dragToCandidateID": ["type": ["string", "null"]],
                        "dragToNormalizedX": ["type": ["number", "null"]],
                        "dragToNormalizedY": ["type": ["number", "null"]],
                        "bundleIdentifier": ["type": ["string", "null"]]
                    ],
                    "required": [
                        "text",
                        "keyCombo",
                        "scrollDeltaXPt",
                        "scrollDeltaYPt",
                        "dragToCandidateID",
                        "dragToNormalizedX",
                        "dragToNormalizedY",
                        "bundleIdentifier"
                    ]
                ]
            ]
        ]

        let actionSchema: [String: Any] = [
            "anyOf": [
                ["type": "null"],
                [
                    "type": "object",
                    "additionalProperties": false,
                    "properties": [
                        "target": targetSchema,
                        "kind": [
                            "type": "string",
                            "enum": [
                                "click", "doubleClick", "rightClick", "setValue",
                                "typeText", "shortcut", "scroll", "drag", "activateApp"
                            ]
                        ],
                        "parameters": parametersSchema,
                        "modelConsequenceHint": [
                            "type": "string",
                            "enum": ["none", "externalSend", "publicPublish", "permanentDelete"]
                        ],
                        "expectedDelta": ["type": ["string", "null"]]
                    ],
                    "required": ["target", "kind", "parameters", "modelConsequenceHint", "expectedDelta"]
                ]
            ]
        ]

        return [
            "type": "object",
            "additionalProperties": false,
            "properties": [
                "mode": ["type": "string", "enum": ["annotate", "act", "clarify", "done"]],
                "replyText": ["type": "string"],
                "annotations": [
                    "anyOf": [
                        ["type": "null"],
                        ["type": "array", "items": annotationItemSchema]
                    ]
                ],
                "action": actionSchema
            ],
            "required": ["mode", "replyText", "annotations", "action"]
        ]
    }

    public static func schemaJSONString() -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: schemaObject(), options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    public static func decodeValidatedStepDecision(
        from rawText: String,
        knownCandidateIDs: Set<String>? = nil
    ) throws -> StepDecision {
        let stripped = stripOptionalMarkdownFence(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty, let data = stripped.data(using: .utf8) else {
            throw ProviderError.invalidStructuredOutput("Empty structured response payload.")
        }
        return try decodeValidatedStepDecision(fromData: data, knownCandidateIDs: knownCandidateIDs)
    }

    public static func decodeValidatedStepDecision(
        fromJSONObject object: Any,
        knownCandidateIDs: Set<String>? = nil
    ) throws -> StepDecision {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: []) else {
            throw ProviderError.invalidStructuredOutput("Structured output object is not valid JSON.")
        }
        return try decodeValidatedStepDecision(fromData: data, knownCandidateIDs: knownCandidateIDs)
    }

    private static func decodeValidatedStepDecision(
        fromData data: Data,
        knownCandidateIDs: Set<String>?
    ) throws -> StepDecision {
        do {
            let wire = try JSONDecoder().decode(WireStepDecision.self, from: data)
            return try wire.toCoreStepDecision(knownCandidateIDs: knownCandidateIDs)
        } catch let providerError as ProviderError {
            throw providerError
        } catch {
            throw ProviderError.invalidStructuredOutput("Malformed StepDecision JSON: \(String(describing: error))")
        }
    }

    public static func normalizeWireCandidateID(
        _ rawID: String,
        knownCandidateIDs: Set<String>? = nil
    ) -> String {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("#") { return trimmed }
        let prefixed = "#\(trimmed)"
        if let knownCandidateIDs {
            if knownCandidateIDs.contains(trimmed) { return trimmed }
            if knownCandidateIDs.contains(prefixed) { return prefixed }
            return trimmed
        }
        return isCanonicalBareCandidateToken(trimmed) ? prefixed : trimmed
    }

    private static func isCanonicalBareCandidateToken(_ token: String) -> Bool {
        guard let prefix = token.first, prefix == "e" || prefix == "o" else { return false }
        let digits = token.dropFirst()
        guard let firstDigit = digits.first, firstDigit >= "1" && firstDigit <= "9" else { return false }
        return digits.allSatisfy { $0 >= "0" && $0 <= "9" }
    }

    public static func extractPartialReplyText(from partialJSON: String) -> String? {
        guard let keyRange = partialJSON.range(of: "\"replyText\"") else { return nil }
        var cursor = keyRange.upperBound
        while cursor < partialJSON.endIndex, partialJSON[cursor].isWhitespace {
            cursor = partialJSON.index(after: cursor)
        }
        guard cursor < partialJSON.endIndex, partialJSON[cursor] == ":" else { return nil }
        cursor = partialJSON.index(after: cursor)
        while cursor < partialJSON.endIndex, partialJSON[cursor].isWhitespace {
            cursor = partialJSON.index(after: cursor)
        }
        guard cursor < partialJSON.endIndex, partialJSON[cursor] == "\"" else { return nil }
        cursor = partialJSON.index(after: cursor)

        var decoded = ""
        while cursor < partialJSON.endIndex {
            let ch = partialJSON[cursor]
            if ch == "\"" { return decoded }
            if ch == "\\" {
                let nextIdx = partialJSON.index(after: cursor)
                guard nextIdx < partialJSON.endIndex else { return decoded }
                let esc = partialJSON[nextIdx]
                switch esc {
                case "\"": decoded.append("\""); cursor = partialJSON.index(after: nextIdx)
                case "\\": decoded.append("\\"); cursor = partialJSON.index(after: nextIdx)
                case "/": decoded.append("/"); cursor = partialJSON.index(after: nextIdx)
                case "n": decoded.append("\n"); cursor = partialJSON.index(after: nextIdx)
                case "r": decoded.append("\r"); cursor = partialJSON.index(after: nextIdx)
                case "t": decoded.append("\t"); cursor = partialJSON.index(after: nextIdx)
                case "u":
                    let hexStart = partialJSON.index(after: nextIdx)
                    guard let hexEnd = partialJSON.index(hexStart, offsetBy: 4, limitedBy: partialJSON.endIndex) else {
                        return decoded
                    }
                    if let cp = UInt32(String(partialJSON[hexStart..<hexEnd]), radix: 16),
                       let scalar = UnicodeScalar(cp) {
                        decoded.unicodeScalars.append(scalar)
                    }
                    cursor = hexEnd
                default: decoded.append(esc); cursor = partialJSON.index(after: nextIdx)
                }
            } else {
                decoded.append(ch)
                cursor = partialJSON.index(after: cursor)
            }
        }
        return decoded
    }

    public static func emitIncrementalReplyPreview(
        from jsonBuffer: String,
        emittedSoFar: inout String,
        onPreviewDelta: @Sendable (String) -> Void
    ) {
        guard let extracted = extractPartialReplyText(from: jsonBuffer), !extracted.isEmpty else { return }
        if extracted.count > emittedSoFar.count, extracted.hasPrefix(emittedSoFar) {
            let suffix = String(extracted.dropFirst(emittedSoFar.count))
            emittedSoFar = extracted
            if !suffix.isEmpty { onPreviewDelta(suffix) }
        } else if emittedSoFar.isEmpty {
            emittedSoFar = extracted
            onPreviewDelta(extracted)
        }
    }

    private static func stripOptionalMarkdownFence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return trimmed }
        var lines = trimmed.components(separatedBy: .newlines)
        if !lines.isEmpty, lines.first?.hasPrefix("```") == true { lines.removeFirst() }
        if !lines.isEmpty, lines.last?.trimmingCharacters(in: .whitespaces).hasPrefix("```") == true {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }
}

private struct WireNormalizedRect: Decodable {
    let rect: CGRect
    private enum CodingKeys: String, CodingKey { case x, y, width, height }

    init(from decoder: Decoder) throws {
        if let container = try? decoder.container(keyedBy: CodingKeys.self) {
            let x = try container.decode(Double.self, forKey: .x)
            let y = try container.decode(Double.self, forKey: .y)
            let w = try container.decode(Double.self, forKey: .width)
            let h = try container.decode(Double.self, forKey: .height)
            guard x.isFinite, y.isFinite, w.isFinite, h.isFinite else {
                throw ProviderError.invalidStructuredOutput("normalizedRect contains non-finite numbers.")
            }
            self.rect = CGRect(x: x, y: y, width: w, height: h)
            return
        }
        self.rect = try CGRect(from: decoder)
    }
}

private struct WireAnnotationSpec: Decodable {
    let id: String
    let shape: AnnotationSpec.Shape
    let targetCandidateID: String?
    let normalizedRect: WireNormalizedRect?
    let colorHex: String?
    let backgroundHex: String?
    let text: String?

    func toCore(knownCandidateIDs: Set<String>?) throws -> AnnotationSpec {
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw ProviderError.invalidStructuredOutput("Annotation id must not be empty.")
        }
        let normalizedTargetID: String?
        if let raw = targetCandidateID {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { normalizedTargetID = nil }
            else if trimmed == "#" {
                throw ProviderError.invalidStructuredOutput("Annotation targetCandidateID must not be empty.")
            } else {
                normalizedTargetID = StepDecisionJSONCodec.normalizeWireCandidateID(trimmed, knownCandidateIDs: knownCandidateIDs)
            }
        } else { normalizedTargetID = nil }
        return AnnotationSpec(
            id: trimmedID, shape: shape, targetCandidateID: normalizedTargetID,
            normalizedRect: normalizedRect?.rect, colorHex: colorHex, backgroundHex: backgroundHex, text: text
        )
    }
}

private struct WireActionTarget: Decodable {
    let target: ActionTarget
    private enum CodingKeys: String, CodingKey { case type, candidateID, cropID, nx, ny }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let rawID = try? single.decode(String.self) {
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "#" else {
                throw ProviderError.invalidStructuredOutput("ActionTarget candidateID must not be empty.")
            }
            self.target = .candidateID(trimmed); return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let explicitType = try c.decodeIfPresent(String.self, forKey: .type)
        if explicitType == "candidateID" || (explicitType == nil && c.contains(.candidateID)) {
            if let id = try c.decodeIfPresent(String.self, forKey: .candidateID) {
                let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed != "#" else {
                    throw ProviderError.invalidStructuredOutput("ActionTarget candidateID must not be empty.")
                }
                self.target = .candidateID(trimmed); return
            }
            if explicitType == "candidateID" {
                throw ProviderError.invalidStructuredOutput("ActionTarget with type='candidateID' missing candidateID string.")
            }
        }
        if explicitType == "roiPoint" || explicitType == nil,
           let nx = try c.decodeIfPresent(Double.self, forKey: .nx),
           let ny = try c.decodeIfPresent(Double.self, forKey: .ny) {
            guard nx.isFinite, ny.isFinite, (0.0...1.0).contains(nx), (0.0...1.0).contains(ny) else {
                throw ProviderError.invalidStructuredOutput("ActionTarget roiPoint coordinates must lie within 0.0...1.0.")
            }
            let crop = try c.decodeIfPresent(String.self, forKey: .cropID)?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.target = .roiPoint(cropID: (crop?.isEmpty == false) ? crop! : "roi_current", nx: nx, ny: ny); return
        }
        throw ProviderError.invalidStructuredOutput("ActionTarget missing valid candidateID or roiPoint fields.")
    }

    func toCore(knownCandidateIDs: Set<String>?) -> ActionTarget {
        switch target {
        case .candidateID(let raw):
            return .candidateID(StepDecisionJSONCodec.normalizeWireCandidateID(raw, knownCandidateIDs: knownCandidateIDs))
        case .roiPoint:
            return target
        }
    }
}

private struct WireActionSpec: Decodable {
    let target: WireActionTarget?
    let kind: ActionKind
    let parameters: ActionParameters?
    let modelConsequenceHint: ConsequenceClass?
    let expectedDelta: String?

    func toCore(knownCandidateIDs: Set<String>?) throws -> ActionSpec {
        let mappedTarget = target?.toCore(knownCandidateIDs: knownCandidateIDs)
        var params = parameters ?? .empty
        if let rawDragID = params.dragToCandidateID {
            let trimmed = rawDragID.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { params.dragToCandidateID = nil }
            else if trimmed == "#" {
                throw ProviderError.invalidStructuredOutput("ActionParameters dragToCandidateID must not be empty.")
            } else {
                params.dragToCandidateID = StepDecisionJSONCodec.normalizeWireCandidateID(trimmed, knownCandidateIDs: knownCandidateIDs)
            }
        }
        switch kind {
        case .click, .doubleClick, .rightClick, .drag:
            guard mappedTarget != nil else {
                throw ProviderError.invalidStructuredOutput("Action '\(kind.rawValue)' requires a non-null target.")
            }
        case .setValue:
            guard mappedTarget != nil, params.text != nil else {
                throw ProviderError.invalidStructuredOutput("Action 'setValue' requires a non-null target and non-null parameters.text.")
            }
        case .typeText:
            guard params.text != nil else {
                throw ProviderError.invalidStructuredOutput("Action 'typeText' requires non-null parameters.text.")
            }
        case .shortcut:
            guard !(params.keyCombo?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) else {
                throw ProviderError.invalidStructuredOutput("Action 'shortcut' requires a non-empty parameters.keyCombo.")
            }
        case .scroll:
            guard params.scrollDeltaXPt != nil || params.scrollDeltaYPt != nil else {
                throw ProviderError.invalidStructuredOutput("Action 'scroll' requires parameters.scrollDeltaXPt or parameters.scrollDeltaYPt.")
            }
        case .activateApp:
            break
        }
        return ActionSpec(
            target: mappedTarget, kind: kind, parameters: params,
            modelConsequenceHint: modelConsequenceHint ?? .none, expectedDelta: expectedDelta
        )
    }
}

private struct WireStepDecision: Decodable {
    let mode: StepDecision.Mode
    let replyText: String
    let annotations: [WireAnnotationSpec]?
    let action: WireActionSpec?

    func toCoreStepDecision(knownCandidateIDs: Set<String>?) throws -> StepDecision {
        let mappedAnnotations = try annotations?.map { try $0.toCore(knownCandidateIDs: knownCandidateIDs) }
        let mappedAction = try action?.toCore(knownCandidateIDs: knownCandidateIDs)
        if mode == .act && mappedAction == nil {
            throw ProviderError.invalidStructuredOutput("StepDecision mode 'act' requires a non-null action.")
        }
        return StepDecision(mode: mode, replyText: replyText, annotations: mappedAnnotations, action: mappedAction)
    }
}
