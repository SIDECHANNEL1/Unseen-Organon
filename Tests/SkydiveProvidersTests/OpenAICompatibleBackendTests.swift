import CoreGraphics
import Foundation
import SkydiveCore
@testable import SkydiveProviders
import XCTest
import os

final class OpenAICompatibleBackendTests: XCTestCase {
    func testResponsesAPIEnforcesStoreFalseStreamTrueAndStreamsStepDecision() async throws {
        let sseChunks = [
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"{\\\"mode\\\":\\\"act\\\",\\\"replyText\\\":\\\"Step 1 \"}\n\n",
            "data: {\"type\":\"response.output_text.delta\",\"delta\":\"をクリックします。\\\",\\\"annotations\\\":null,\\\"action\\\":{\\\"target\\\":{\\\"type\\\":\\\"candidateID\\\",\\\"candidateID\\\":\\\"#e1\\\",\\\"cropID\\\":null,\\\"nx\\\":null,\\\"ny\\\":null},\\\"kind\\\":\\\"click\\\",\\\"parameters\\\":{\\\"text\\\":null,\\\"keyCombo\\\":null,\\\"scrollDeltaXPt\\\":null,\\\"scrollDeltaYPt\\\":null,\\\"dragToCandidateID\\\":null,\\\"dragToNormalizedX\\\":null,\\\"dragToNormalizedY\\\":null,\\\"bundleIdentifier\\\":null},\\\"modelConsequenceHint\\\":\\\"none\\\",\\\"expectedDelta\\\":\\\"Clicked Step 1\\\"}}\"}\n\n",
            "data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":412}}}\n\n",
            "data: [DONE]\n\n"
        ]
        let transport = MockOpenAITransport(scriptedSteps: [
            .sseStream(statusCode: 200, chunks: sseChunks)
        ])

        let config = EndpointConfiguration(
            displayName: "OpenAI Cloud",
            preset: .openAICompatibleCustom,
            baseURLString: "https://api.example.com/v1",
            apiStyle: .responses,
            modelIdentifier: "gpt-test-mini"
        )
        let backend = OpenAICompatibleBackend(
            configuration: config,
            transport: transport,
            apiKeyProvider: { "sk-responses-test" },
            requiresAPIKey: true,
            sleep: { _ in }
        )

        let readiness = await backend.probeReadiness()
        XCTAssertEqual(readiness, .ready)
        XCTAssertEqual(backend.latencyClass, .classADirectAPI)

        let provenance = await backend.provenance(activeCustomRuleCount: 1, imageAttached: true)
        XCTAssertEqual(provenance.brainLabel, "OpenAI Cloud -> api.example.com")
        XCTAssertEqual(provenance.payerLabel, "User API Key")
        XCTAssertTrue(provenance.transmitsExternally)
        XCTAssertEqual(provenance.formattedSentSummary, "Text + 1 Custom Rule + AX/OCR (+ROI Img)")

        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47])
        let request = makeOpenAIDecisionRequest(roiPNG: pngHeader)
        let events = try await runAndCollectOpenAITurn(backend: backend, request: request)

        // Verify outbound /v1/responses contract: store == false, stream == true, Authorization header, input_image.
        let sentRequest = try XCTUnwrap(transport.capturedRequests.first)
        XCTAssertEqual(sentRequest.url?.absoluteString, "https://api.example.com/v1/responses")
        XCTAssertEqual(sentRequest.value(forHTTPHeaderField: "Authorization"), "Bearer sk-responses-test")

        let sentBody = try XCTUnwrap(sentRequest.httpBody)
        let rawSentJSON = try JSONSerialization.jsonObject(with: sentBody)
        let json = try XCTUnwrap(rawSentJSON as? [String: Any])
        XCTAssertEqual(json["store"] as? Bool, false)
        XCTAssertEqual(json["stream"] as? Bool, true)
        XCTAssertEqual(json["model"] as? String, "gpt-test-mini")

        let inputItems = try XCTUnwrap(json["input"] as? [[String: Any]])
        let contentItems = try XCTUnwrap(inputItems.first?["content"] as? [[String: Any]])
        XCTAssertEqual(contentItems.count, 2)
        XCTAssertEqual(contentItems.last?["type"] as? String, "input_image")

        // Verify progressive reply preview + final StepDecision.
        XCTAssertEqual(
            events,
            [
                .replyPreviewDelta("Step 1 "),
                .replyPreviewDelta("をクリックします。"),
                .completed(
                    StepDecision(
                        mode: .act,
                        replyText: "Step 1 をクリックします。",
                        annotations: nil,
                        action: ActionSpec(
                            target: .candidateID("#e1"),
                            kind: .click,
                            parameters: .empty,
                            modelConsequenceHint: .none,
                            expectedDelta: "Clicked Step 1"
                        )
                    ),
                    promptTokens: 412
                )
            ]
        )
    }

    func testChatCompletionsFallsBackFromJSONSchemaToSingleToolOnSameEndpointOnly() async throws {
        let toolArgsChunk1 = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"emit_step_decision\",\"arguments\":\"{\\\"mode\\\":\\\"annotate\\\",\\\"replyText\\\":\\\"ここです。\\\",\"}}]}}]}\n\n"
        let toolArgsChunk2 = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"annotations\\\":[{\\\"id\\\":\\\"a1\\\",\\\"shape\\\":\\\"circle\\\",\\\"targetCandidateID\\\":\\\"#e1\\\",\\\"normalizedRect\\\":{\\\"x\\\":0.1,\\\"y\\\":0.2,\\\"width\\\":0.3,\\\"height\\\":0.4},\\\"colorHex\\\":\\\"#38d9f5\\\",\\\"backgroundHex\\\":null,\\\"text\\\":\\\"グラフ\\\"}],\\\"action\\\":null}\"}}]}}],\"usage\":{\"prompt_tokens\":288}}\n\n"

        let transport = MockOpenAITransport(scriptedSteps: [
            // Attempt 1 with response_format: json_schema rejected with HTTP 400.
            .sseStream(statusCode: 400, chunks: ["{\"error\":{\"message\":\"response_format json_schema unsupported\"}}"]),
            // Attempt 2 on the exact same /v1/chat/completions endpoint succeeds via single-tool JSON.
            .sseStream(statusCode: 200, chunks: [toolArgsChunk1, toolArgsChunk2, "data: [DONE]\n\n"]),
            // Turn 2 goes directly to toolCallJSON without repeating the failed json_schema call.
            .sseStream(statusCode: 200, chunks: [toolArgsChunk1, toolArgsChunk2, "data: [DONE]\n\n"])
        ])

        let config = EndpointConfiguration(
            preset: .mlxLM,
            baseURLString: "http://127.0.0.1:8080", // root URL without /v1 -> resolves to /v1/chat/completions
            apiStyle: .chatCompletions,
            modelIdentifier: "mlx-community/Qwen2.5-7B-Instruct-4bit"
        )
        let backend = OpenAICompatibleBackend(
            configuration: config,
            transport: transport,
            sleep: { _ in }
        )

        XCTAssertEqual(backend.latencyClass, .classBLocalOrFM)
        let localProvenance = await backend.provenance(activeCustomRuleCount: 0, imageAttached: true)
        XCTAssertFalse(localProvenance.transmitsExternally)
        XCTAssertEqual(localProvenance.formattedSentSummary, "0 bytes external")
        // MLX LM defaults acceptsStillImages == false, so stillImageROI must not be claimed or sent.
        XCTAssertFalse(localProvenance.transmittedModalities.contains(.stillImageROI))

        let events = try await runAndCollectOpenAITurn(
            backend: backend,
            request: makeOpenAIDecisionRequest(roiPNG: Data([0x01, 0x02]))
        )
        XCTAssertEqual(transport.capturedRequests.count, 2)
        XCTAssertEqual(
            transport.capturedRequests[0].url?.absoluteString,
            "http://127.0.0.1:8080/v1/chat/completions"
        )
        XCTAssertEqual(
            transport.capturedRequests[1].url?.absoluteString,
            "http://127.0.0.1:8080/v1/chat/completions"
        )

        let firstBodyData = try XCTUnwrap(transport.capturedRequests[0].httpBody)
        let firstRawJSON = try JSONSerialization.jsonObject(with: firstBodyData)
        let firstBody = try XCTUnwrap(firstRawJSON as? [String: Any])
        XCTAssertNotNil(firstBody["response_format"])
        XCTAssertNil(firstBody["tools"])

        let fallbackBodyData = try XCTUnwrap(transport.capturedRequests[1].httpBody)
        let fallbackRawJSON = try JSONSerialization.jsonObject(with: fallbackBodyData)
        let fallbackBody = try XCTUnwrap(fallbackRawJSON as? [String: Any])
        XCTAssertNil(fallbackBody["response_format"])
        XCTAssertNotNil(fallbackBody["tools"])

        guard case .completed(let decision, let promptTokens) = events.last else {
            return XCTFail("Expected .completed event")
        }
        XCTAssertEqual(decision.mode, .annotate)
        XCTAssertEqual(decision.replyText, "ここです。")
        XCTAssertEqual(decision.annotations?.first?.normalizedRect, CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4))
        XCTAssertEqual(promptTokens, 288)

        // Second turn uses cached .toolCallJSON mode in a single HTTP request.
        let updatedCaps = await backend.capabilities()
        XCTAssertEqual(updatedCaps.structuredOutput, .toolCallJSON)
        _ = try await runAndCollectOpenAITurn(
            backend: backend,
            request: makeOpenAIDecisionRequest()
        )
        XCTAssertEqual(transport.capturedRequests.count, 3)
    }

    func testExplicitAuthOllamaAcknowledgementAndZeroSilentBackendFallback() async throws {
        // Missing required API key fails closed before making any HTTP call.
        let transport = MockOpenAITransport(scriptedSteps: [])
        let cloudConfig = EndpointConfiguration(
            preset: .openAICompatibleCustom,
            baseURLString: "https://api.example.com/v1",
            apiStyle: .chatCompletions,
            modelIdentifier: "model-a"
        )
        let unauthedBackend = OpenAICompatibleBackend(
            configuration: cloudConfig,
            transport: transport,
            apiKeyProvider: { nil },
            requiresAPIKey: true
        )
        let authReadiness = await unauthedBackend.probeReadiness()
        XCTAssertEqual(authReadiness, .authRequired)

        do {
            _ = try await runAndCollectOpenAITurn(
                backend: unauthedBackend,
                request: makeOpenAIDecisionRequest()
            )
            XCTFail("Expected ProviderError.authRequired")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .authRequired)
        }
        XCTAssertTrue(transport.capturedRequests.isEmpty)

        // Unacknowledged Ollama cloud tag fails closed in probeReadiness and provenance flags external hop.
        let ollamaConfig = EndpointConfiguration(
            preset: .ollama,
            baseURLString: "http://127.0.0.1:11434/v1",
            apiStyle: .chatCompletions,
            modelIdentifier: "qwen3-coder:480b-cloud",
            externalRouteAcknowledged: false
        )
        let cloudLocality = OllamaLocalityStatus.externalOllamaCloud(reason: "-cloud suffix")
        let ollamaBackend = OpenAICompatibleBackend(
            configuration: ollamaConfig,
            transport: transport,
            ollamaLocalityStatus: cloudLocality
        )
        let ollamaReadiness = await ollamaBackend.probeReadiness()
        XCTAssertEqual(ollamaReadiness, .requiresExternalRouteAcknowledgement(cloudLocality))

        let ollamaProvenance = await ollamaBackend.provenance(activeCustomRuleCount: 0, imageAttached: false)
        XCTAssertTrue(ollamaProvenance.transmitsExternally)
        XCTAssertEqual(ollamaProvenance.externalHopWarning, "External: Ollama Cloud")
        XCTAssertEqual(ollamaProvenance.formattedSentSummary, "Text + AX/OCR")
    }

    func testMidStreamCancellationTerminatesCleanly() async {
        let hangingTransport = MockOpenAITransport(scriptedSteps: [.hangingStream])
        let config = EndpointConfiguration(
            preset: .openAICompatibleCustom,
            baseURLString: "https://api.example.com/v1",
            apiStyle: .responses,
            modelIdentifier: "gpt-test"
        )
        let backend = OpenAICompatibleBackend(
            configuration: config,
            transport: hangingTransport,
            apiKeyProvider: { "sk-cancel-test" }
        )

        let epochSource = AbortEpochSource()
        let abortToken = epochSource.issueToken()
        let stream = backend.decide(request: makeOpenAIDecisionRequest(), abortToken: abortToken)

        var previews: [String] = []
        do {
            for try await event in stream {
                if case .replyPreviewDelta(let text) = event {
                    previews.append(text)
                    epochSource.bumpEpoch()
                } else {
                    XCTFail("Must not emit .completed after abort")
                }
            }
            XCTFail("Expected ProviderError.cancelled")
        } catch let error as ProviderError {
            XCTAssertEqual(error, .cancelled)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(previews, ["中断前プレビュー"])
    }

    func testWireDecodingNormalizesBareCandidateIDsPreservesPrefixedAndRejectsEmptyOrUnknown() throws {
        let knownIDs: Set<String> = ["#e12", "#e16", "#o3"]

        // 1. Bare action target + bare dragToCandidateID with surrounding whitespace normalize to `#<id>`.
        let bareActJSON = """
        {
          "mode": "act",
          "replyText": "ドラッグします。",
          "annotations": null,
          "action": {
            "target": {
              "type": "candidateID",
              "candidateID": "  e16 \\n",
              "cropID": null,
              "nx": null,
              "ny": null
            },
            "kind": "drag",
            "parameters": {
              "text": null,
              "keyCombo": null,
              "scrollDeltaXPt": null,
              "scrollDeltaYPt": null,
              "dragToCandidateID": " o3 ",
              "dragToNormalizedX": null,
              "dragToNormalizedY": null,
              "bundleIdentifier": null
            },
            "modelConsequenceHint": "none",
            "expectedDelta": "Dragged item"
          }
        }
        """
        let decodedBareAct = try OpenAICompatibleBackend.decodeValidatedStepDecision(
            from: bareActJSON,
            knownCandidateIDs: knownIDs
        )
        XCTAssertEqual(decodedBareAct.action?.target, .candidateID("#e16"))
        XCTAssertEqual(decodedBareAct.action?.parameters.dragToCandidateID, "#o3")

        // 2. Bare and already-prefixed annotation targetCandidateIDs normalize cleanly while preserving `#`.
        let annotateJSON = """
        {
          "mode": "annotate",
          "replyText": "ここを変更します。",
          "annotations": [
            {
              "id": "a1",
              "shape": "box",
              "targetCandidateID": " e12 ",
              "normalizedRect": null,
              "colorHex": "#38d9f5",
              "backgroundHex": null,
              "text": null
            },
            {
              "id": "a2",
              "shape": "circle",
              "targetCandidateID": "#o3",
              "normalizedRect": null,
              "colorHex": "#38d9f5",
              "backgroundHex": null,
              "text": null
            }
          ],
          "action": null
        }
        """
        let decodedAnnotate = try OpenAICompatibleBackend.decodeValidatedStepDecision(
            from: annotateJSON,
            knownCandidateIDs: knownIDs
        )
        XCTAssertEqual(decodedAnnotate.annotations?.map(\.targetCandidateID), ["#e12", "#o3"])

        // 3. Unknown bare IDs are never promoted to `#<id>` when absent from knownCandidateIDs; prefixed unknown stays verbatim.
        let unknownBareJSON = """
        {
          "mode": "act",
          "replyText": "不明ターゲット。",
          "annotations": null,
          "action": {
            "target": "e999",
            "kind": "click",
            "parameters": null,
            "modelConsequenceHint": "none",
            "expectedDelta": null
          }
        }
        """
        let decodedUnknownBare = try OpenAICompatibleBackend.decodeValidatedStepDecision(
            from: unknownBareJSON,
            knownCandidateIDs: knownIDs
        )
        XCTAssertEqual(decodedUnknownBare.action?.target, .candidateID("e999"))
        XCTAssertEqual(
            OpenAICompatibleBackend.normalizeWireCandidateID("#e999", knownCandidateIDs: knownIDs),
            "#e999"
        )

        // 4. Empty, whitespace-only, or lone-`#` candidate IDs fail closed with invalidStructuredOutput.
        for badID in ["", "   ", "#"] {
            let badTargetJSON = """
            {
              "mode": "act",
              "replyText": "不正。",
              "annotations": null,
              "action": {
                "target": {"type": "candidateID", "candidateID": "\(badID)", "cropID": null, "nx": null, "ny": null},
                "kind": "click",
                "parameters": null,
                "modelConsequenceHint": "none",
                "expectedDelta": null
              }
            }
            """
            XCTAssertThrowsError(
                try OpenAICompatibleBackend.decodeValidatedStepDecision(
                    from: badTargetJSON,
                    knownCandidateIDs: knownIDs
                )
            ) { error in
                guard case ProviderError.invalidStructuredOutput = error else {
                    return XCTFail("Expected ProviderError.invalidStructuredOutput for '\(badID)', got \(error)")
                }
            }
        }
    }

    func testStreamingEndpointsForward2048ReservedTokensAndNormalizeBareCandidateIDAgainstRequestPayload() async throws {
        // 1. /v1/chat/completions sends max_tokens == 2048 and normalizes bare "e1" against request.payload.candidates ([#e1]).
        let chatChunk = "data: {\"choices\":[{\"delta\":{\"content\":\"{\\\"mode\\\":\\\"act\\\",\\\"replyText\\\":\\\"押します。\\\",\\\"annotations\\\":null,\\\"action\\\":{\\\"target\\\":{\\\"type\\\":\\\"candidateID\\\",\\\"candidateID\\\":\\\"e1\\\",\\\"cropID\\\":null,\\\"nx\\\":null,\\\"ny\\\":null},\\\"kind\\\":\\\"click\\\",\\\"parameters\\\":{\\\"text\\\":null,\\\"keyCombo\\\":null,\\\"scrollDeltaXPt\\\":null,\\\"scrollDeltaYPt\\\":null,\\\"dragToCandidateID\\\":null,\\\"dragToNormalizedX\\\":null,\\\"dragToNormalizedY\\\":null,\\\"bundleIdentifier\\\":null},\\\"modelConsequenceHint\\\":\\\"none\\\",\\\"expectedDelta\\\":null}}\"}}],\"usage\":{\"prompt_tokens\":210}}\n\n"
        let chatTransport = MockOpenAITransport(scriptedSteps: [
            .sseStream(statusCode: 200, chunks: [chatChunk, "data: [DONE]\n\n"])
        ])
        let chatBackend = OpenAICompatibleBackend(
            configuration: EndpointConfiguration(
                preset: .openAICompatibleCustom,
                baseURLString: "https://api.example.com/v1",
                apiStyle: .chatCompletions,
                modelIdentifier: "vision-model"
            ),
            transport: chatTransport,
            apiKeyProvider: { "sk-chat-2048" },
            requiresAPIKey: true,
            sleep: { _ in }
        )

        var budgetedRequest = makeOpenAIDecisionRequest()
        budgetedRequest.maxResponseTokens = ContextBudgeter.externalReservedResponseTokens
        let chatEvents = try await runAndCollectOpenAITurn(backend: chatBackend, request: budgetedRequest)

        let chatBodyData = try XCTUnwrap(chatTransport.capturedRequests.first?.httpBody)
        let rawChatBody = try JSONSerialization.jsonObject(with: chatBodyData)
        let chatBody = try XCTUnwrap(rawChatBody as? [String: Any])
        XCTAssertEqual(chatBody["max_tokens"] as? Int, 2_048)

        guard case .completed(let chatDecision, _) = chatEvents.last else {
            return XCTFail("Expected .completed event from chatCompletions")
        }
        XCTAssertEqual(chatDecision.action?.target, .candidateID("#e1"))

        // 2. /v1/responses sends max_output_tokens == 2048 and normalizes bare annotation target "e1" -> "#e1".
        let respChunk = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"{\\\"mode\\\":\\\"annotate\\\",\\\"replyText\\\":\\\"ここです。\\\",\\\"annotations\\\":[{\\\"id\\\":\\\"a1\\\",\\\"shape\\\":\\\"box\\\",\\\"targetCandidateID\\\":\\\"e1\\\",\\\"normalizedRect\\\":null,\\\"colorHex\\\":\\\"#38d9f5\\\",\\\"backgroundHex\\\":null,\\\"text\\\":null}],\\\"action\\\":null}\"}\n\n"
        let respDone = "data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":195}}}\n\n"
        let respTransport = MockOpenAITransport(scriptedSteps: [
            .sseStream(statusCode: 200, chunks: [respChunk, respDone, "data: [DONE]\n\n"])
        ])
        let respBackend = OpenAICompatibleBackend(
            configuration: EndpointConfiguration(
                preset: .openAICompatibleCustom,
                baseURLString: "https://api.example.com/v1",
                apiStyle: .responses,
                modelIdentifier: "vision-model"
            ),
            transport: respTransport,
            apiKeyProvider: { "sk-resp-2048" },
            requiresAPIKey: true,
            sleep: { _ in }
        )

        let respEvents = try await runAndCollectOpenAITurn(backend: respBackend, request: budgetedRequest)
        let respBodyData = try XCTUnwrap(respTransport.capturedRequests.first?.httpBody)
        let rawRespBody = try JSONSerialization.jsonObject(with: respBodyData)
        let respBody = try XCTUnwrap(rawRespBody as? [String: Any])
        XCTAssertEqual(respBody["max_output_tokens"] as? Int, 2_048)

        guard case .completed(let respDecision, _) = respEvents.last else {
            return XCTFail("Expected .completed event from responses")
        }
        XCTAssertEqual(respDecision.annotations?.first?.targetCandidateID, "#e1")
    }

    func testStepDecisionJSONSchemaEncodesDiscriminatedTargetAndNullableParametersAndDecodesConciseAndLegacyPayloads() throws {
        let schema = OpenAICompatibleBackend.stepDecisionJSONSchema()
        XCTAssertTrue(JSONSerialization.isValidJSONObject(schema))

        let topProps = try XCTUnwrap(schema["properties"] as? [String: Any])
        let actionSchema = try XCTUnwrap(topProps["action"] as? [String: Any])
        let actionAnyOf = try XCTUnwrap(actionSchema["anyOf"] as? [[String: Any]])
        XCTAssertEqual(actionAnyOf.count, 2)
        XCTAssertEqual(actionAnyOf[0]["type"] as? String, "null")

        let actionObject = actionAnyOf[1]
        XCTAssertEqual(actionObject["additionalProperties"] as? Bool, false)
        let actionProps = try XCTUnwrap(actionObject["properties"] as? [String: Any])

        // 1. Verify discriminated `target` (`null` | `candidateID` | `roiPoint`).
        let targetSchema = try XCTUnwrap(actionProps["target"] as? [String: Any])
        let targetAnyOf = try XCTUnwrap(targetSchema["anyOf"] as? [[String: Any]])
        XCTAssertEqual(targetAnyOf.count, 3)
        XCTAssertEqual(targetAnyOf[0]["type"] as? String, "null")

        let candidateTargetBranch = targetAnyOf[1]
        XCTAssertEqual(candidateTargetBranch["type"] as? String, "object")
        XCTAssertEqual(candidateTargetBranch["additionalProperties"] as? Bool, false)
        XCTAssertEqual(candidateTargetBranch["required"] as? [String], ["type", "candidateID"])
        let candidateProps = try XCTUnwrap(candidateTargetBranch["properties"] as? [String: Any])
        XCTAssertEqual(Set(candidateProps.keys), Set(["type", "candidateID"]))
        let candidateTypeProp = try XCTUnwrap(candidateProps["type"] as? [String: Any])
        XCTAssertEqual(candidateTypeProp["type"] as? String, "string")
        XCTAssertEqual(candidateTypeProp["enum"] as? [String], ["candidateID"])
        let candidateIDProp = try XCTUnwrap(candidateProps["candidateID"] as? [String: Any])
        XCTAssertEqual(candidateIDProp["type"] as? String, "string")

        let roiTargetBranch = targetAnyOf[2]
        XCTAssertEqual(roiTargetBranch["type"] as? String, "object")
        XCTAssertEqual(roiTargetBranch["additionalProperties"] as? Bool, false)
        XCTAssertEqual(roiTargetBranch["required"] as? [String], ["type", "cropID", "nx", "ny"])
        let roiProps = try XCTUnwrap(roiTargetBranch["properties"] as? [String: Any])
        XCTAssertEqual(Set(roiProps.keys), Set(["type", "cropID", "nx", "ny"]))
        let roiTypeProp = try XCTUnwrap(roiProps["type"] as? [String: Any])
        XCTAssertEqual(roiTypeProp["type"] as? String, "string")
        XCTAssertEqual(roiTypeProp["enum"] as? [String], ["roiPoint"])
        XCTAssertEqual((roiProps["cropID"] as? [String: Any])?["type"] as? String, "string")
        XCTAssertEqual((roiProps["nx"] as? [String: Any])?["type"] as? String, "number")
        XCTAssertEqual((roiProps["ny"] as? [String: Any])?["type"] as? String, "number")

        // 2. Verify nullable `parameters` (`null` | strict 8-property object).
        let parametersSchema = try XCTUnwrap(actionProps["parameters"] as? [String: Any])
        let parametersAnyOf = try XCTUnwrap(parametersSchema["anyOf"] as? [[String: Any]])
        XCTAssertEqual(parametersAnyOf.count, 2)
        XCTAssertEqual(parametersAnyOf[0]["type"] as? String, "null")

        let parametersObjectBranch = parametersAnyOf[1]
        XCTAssertEqual(parametersObjectBranch["type"] as? String, "object")
        XCTAssertEqual(parametersObjectBranch["additionalProperties"] as? Bool, false)
        let expectedParameterKeys = [
            "text",
            "keyCombo",
            "scrollDeltaXPt",
            "scrollDeltaYPt",
            "dragToCandidateID",
            "dragToNormalizedX",
            "dragToNormalizedY",
            "bundleIdentifier"
        ]
        XCTAssertEqual(parametersObjectBranch["required"] as? [String], expectedParameterKeys)
        let parameterProps = try XCTUnwrap(parametersObjectBranch["properties"] as? [String: Any])
        XCTAssertEqual(Set(parameterProps.keys), Set(expectedParameterKeys))

        // 3. Verify concise discriminated payloads (`parameters: null`, 2-field candidateID & 4-field roiPoint) decode cleanly.
        let knownIDs: Set<String> = ["#e1", "#e2"]
        let conciseCandidateClickJSON = """
        {
          "mode": "act",
          "replyText": "棒グラフを選択します。",
          "annotations": null,
          "action": {
            "target": {
              "type": "candidateID",
              "candidateID": "#e2"
            },
            "kind": "click",
            "parameters": null,
            "modelConsequenceHint": "none",
            "expectedDelta": "Selected bar chart"
          }
        }
        """
        let conciseCandidateDecision = try OpenAICompatibleBackend.decodeValidatedStepDecision(
            from: conciseCandidateClickJSON,
            knownCandidateIDs: knownIDs
        )
        XCTAssertEqual(conciseCandidateDecision.mode, .act)
        XCTAssertEqual(conciseCandidateDecision.action?.target, .candidateID("#e2"))
        XCTAssertEqual(conciseCandidateDecision.action?.kind, .click)
        XCTAssertEqual(conciseCandidateDecision.action?.parameters, .empty)

        let conciseROIClickJSON = """
        {
          "mode": "act",
          "replyText": "チャート要素をクリックします。",
          "annotations": null,
          "action": {
            "target": {
              "type": "roiPoint",
              "cropID": "roi_current",
              "nx": 0.35,
              "ny": 0.72
            },
            "kind": "click",
            "parameters": null,
            "modelConsequenceHint": "none",
            "expectedDelta": null
          }
        }
        """
        let conciseROIDecision = try OpenAICompatibleBackend.decodeValidatedStepDecision(
            from: conciseROIClickJSON,
            knownCandidateIDs: knownIDs
        )
        XCTAssertEqual(
            conciseROIDecision.action?.target,
            .roiPoint(cropID: "roi_current", nx: 0.35, ny: 0.72)
        )
        XCTAssertEqual(conciseROIDecision.action?.parameters, .empty)

        // 4. Verify legacy 5-field target + 8-field nullable parameters payloads remain backward-compatible.
        let legacyCandidateJSON = """
        {
          "mode": "act",
          "replyText": "クリックします。",
          "annotations": null,
          "action": {
            "target": {
              "type": "candidateID",
              "candidateID": "e1",
              "cropID": null,
              "nx": null,
              "ny": null
            },
            "kind": "click",
            "parameters": {
              "text": null,
              "keyCombo": null,
              "scrollDeltaXPt": null,
              "scrollDeltaYPt": null,
              "dragToCandidateID": null,
              "dragToNormalizedX": null,
              "dragToNormalizedY": null,
              "bundleIdentifier": null
            },
            "modelConsequenceHint": "none",
            "expectedDelta": "Clicked #e1"
          }
        }
        """
        let legacyCandidateDecision = try OpenAICompatibleBackend.decodeValidatedStepDecision(
            from: legacyCandidateJSON,
            knownCandidateIDs: knownIDs
        )
        XCTAssertEqual(legacyCandidateDecision.action?.target, .candidateID("#e1"))
        XCTAssertEqual(legacyCandidateDecision.action?.parameters, .empty)

        let legacyROIWithParamsJSON = """
        {
          "mode": "act",
          "replyText": "ショートカットを送信します。",
          "annotations": null,
          "action": {
            "target": {
              "type": "roiPoint",
              "candidateID": null,
              "cropID": "roi_current",
              "nx": 0.5,
              "ny": 0.5
            },
            "kind": "shortcut",
            "parameters": {
              "text": null,
              "keyCombo": "cmd+s",
              "scrollDeltaXPt": null,
              "scrollDeltaYPt": null,
              "dragToCandidateID": null,
              "dragToNormalizedX": null,
              "dragToNormalizedY": null,
              "bundleIdentifier": null
            },
            "modelConsequenceHint": "none",
            "expectedDelta": "Saved"
          }
        }
        """
        let legacyROIDecision = try OpenAICompatibleBackend.decodeValidatedStepDecision(
            from: legacyROIWithParamsJSON,
            knownCandidateIDs: knownIDs
        )
        XCTAssertEqual(
            legacyROIDecision.action?.target,
            .roiPoint(cropID: "roi_current", nx: 0.5, ny: 0.5)
        )
        XCTAssertEqual(legacyROIDecision.action?.parameters.keyCombo, "cmd+s")
    }

    func testChatCompletionsRetriesOnceOnInvalidStructuredOutputAndFailsClosedAfterTwoMalformedAttempts() async throws {
        let truncatedChunk = "data: {\"choices\":[{\"delta\":{\"content\":\"{\\\"mode\\\":\\\"act\\\",\\\"replyText\\\":\\\"Step 1 を\"}}]}\n\n"
        let validChunk = "data: {\"choices\":[{\"delta\":{\"content\":\"{\\\"mode\\\":\\\"act\\\",\\\"replyText\\\":\\\"Step 1 をクリックします。\\\",\\\"annotations\\\":null,\\\"action\\\":{\\\"target\\\":{\\\"type\\\":\\\"candidateID\\\",\\\"candidateID\\\":\\\"#e1\\\"},\\\"kind\\\":\\\"click\\\",\\\"parameters\\\":null,\\\"modelConsequenceHint\\\":\\\"none\\\",\\\"expectedDelta\\\":\\\"Clicked Step 1\\\"}}\"}}],\"usage\":{\"prompt_tokens\":245}}\n\n"

        // 1. Attempt 1 returns truncated SSE JSON (invalidStructuredOutput) -> Attempt 2 on same endpoint & mode recovers cleanly.
        let recoveryTransport = MockOpenAITransport(scriptedSteps: [
            .sseStream(statusCode: 200, chunks: [truncatedChunk, "data: [DONE]\n\n"]),
            .sseStream(statusCode: 200, chunks: [validChunk, "data: [DONE]\n\n"])
        ])
        let config = EndpointConfiguration(
            preset: .openAICompatibleCustom,
            baseURLString: "https://api.example.com/v1",
            apiStyle: .chatCompletions,
            modelIdentifier: "gpt-chat-structured"
        )
        let recoveryBackend = OpenAICompatibleBackend(
            configuration: config,
            transport: recoveryTransport,
            apiKeyProvider: { "sk-retry-test" },
            requiresAPIKey: true,
            sleep: { _ in }
        )

        let recoveryEvents = try await runAndCollectOpenAITurn(
            backend: recoveryBackend,
            request: makeOpenAIDecisionRequest()
        )
        XCTAssertEqual(recoveryTransport.capturedRequests.count, 2)
        for req in recoveryTransport.capturedRequests {
            XCTAssertEqual(req.url?.absoluteString, "https://api.example.com/v1/chat/completions")
            let bodyData = try XCTUnwrap(req.httpBody)
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
            XCTAssertNotNil(body["response_format"])
            XCTAssertNil(body["tools"])
        }

        guard case .completed(let decision, let promptTokens) = recoveryEvents.last else {
            return XCTFail("Expected .completed event on second attempt recovery")
        }
        XCTAssertEqual(decision.mode, .act)
        XCTAssertEqual(decision.replyText, "Step 1 をクリックします。")
        XCTAssertEqual(decision.action?.target, .candidateID("#e1"))
        XCTAssertEqual(decision.action?.kind, .click)
        XCTAssertEqual(promptTokens, 245)

        // 2. When both attempts return malformed JSON, fail closed with ProviderError.invalidStructuredOutput after exactly 2 requests.
        let secondMalformedChunk = "data: {\"choices\":[{\"delta\":{\"content\":\"{\\\"mode\\\":\\\"act\\\",\\\"replyText\\\":\\\"壊れたJSON\"}}]}\n\n"
        let failClosedTransport = MockOpenAITransport(scriptedSteps: [
            .sseStream(statusCode: 200, chunks: [truncatedChunk, "data: [DONE]\n\n"]),
            .sseStream(statusCode: 200, chunks: [secondMalformedChunk, "data: [DONE]\n\n"]),
            .sseStream(statusCode: 200, chunks: [validChunk, "data: [DONE]\n\n"])
        ])
        let failClosedBackend = OpenAICompatibleBackend(
            configuration: config,
            transport: failClosedTransport,
            apiKeyProvider: { "sk-retry-test" },
            requiresAPIKey: true,
            sleep: { _ in }
        )

        do {
            _ = try await runAndCollectOpenAITurn(
                backend: failClosedBackend,
                request: makeOpenAIDecisionRequest()
            )
            XCTFail("Expected ProviderError.invalidStructuredOutput after 2 malformed attempts")
        } catch let error as ProviderError {
            guard case .invalidStructuredOutput = error else {
                return XCTFail("Expected ProviderError.invalidStructuredOutput, got \(error)")
            }
        }
        XCTAssertEqual(failClosedTransport.capturedRequests.count, 2)
    }

    func testSetValueWithoutTextAndIncompleteActionsTriggerInvalidStructuredOutputAndBoundedOneRetryRecovery() async throws {
        // 1. Verify PromptRenderer.defaultSystemContract includes the exact replacement string instruction.
        XCTAssertTrue(
            PromptRenderer.defaultSystemContract.contains(
                "When replacing a field's value via `setValue` or `typeText`, write only the exact replacement string requested by the user without prepending the previous title or item name."
            )
        )

        let knownIDs: Set<String> = ["#e1", "#e2"]

        // 2. Structural action-parameter validation rejects missing target/parameters while preserving unknown candidate IDs.
        let invalidPayloads: [(label: String, json: String)] = [
            (
                "setValue without parameters.text",
                """
                {"mode":"act","replyText":"変更します。","annotations":null,"action":{"target":{"type":"candidateID","candidateID":"#e1"},"kind":"setValue","parameters":null,"modelConsequenceHint":"none","expectedDelta":null}}
                """
            ),
            (
                "setValue without target",
                """
                {"mode":"act","replyText":"変更します。","annotations":null,"action":{"target":null,"kind":"setValue","parameters":{"text":"週次レビュー","keyCombo":null,"scrollDeltaXPt":null,"scrollDeltaYPt":null,"dragToCandidateID":null,"dragToNormalizedX":null,"dragToNormalizedY":null,"bundleIdentifier":null},"modelConsequenceHint":"none","expectedDelta":null}}
                """
            ),
            (
                "click without target",
                """
                {"mode":"act","replyText":"押します。","annotations":null,"action":{"target":null,"kind":"click","parameters":null,"modelConsequenceHint":"none","expectedDelta":null}}
                """
            ),
            (
                "typeText without parameters.text",
                """
                {"mode":"act","replyText":"入力します。","annotations":null,"action":{"target":null,"kind":"typeText","parameters":null,"modelConsequenceHint":"none","expectedDelta":null}}
                """
            ),
            (
                "shortcut with whitespace keyCombo",
                """
                {"mode":"act","replyText":"ショートカット。","annotations":null,"action":{"target":null,"kind":"shortcut","parameters":{"text":null,"keyCombo":"   ","scrollDeltaXPt":null,"scrollDeltaYPt":null,"dragToCandidateID":null,"dragToNormalizedX":null,"dragToNormalizedY":null,"bundleIdentifier":null},"modelConsequenceHint":"none","expectedDelta":null}}
                """
            ),
            (
                "scroll without deltas",
                """
                {"mode":"act","replyText":"スクロール。","annotations":null,"action":{"target":{"type":"candidateID","candidateID":"#e1"},"kind":"scroll","parameters":null,"modelConsequenceHint":"none","expectedDelta":null}}
                """
            )
        ]

        for item in invalidPayloads {
            XCTAssertThrowsError(
                try OpenAICompatibleBackend.decodeValidatedStepDecision(
                    from: item.json,
                    knownCandidateIDs: knownIDs
                ),
                "Expected invalidStructuredOutput for \(item.label)"
            ) { error in
                guard case ProviderError.invalidStructuredOutput = error else {
                    return XCTFail("Expected ProviderError.invalidStructuredOutput for \(item.label), got \(error)")
                }
            }
        }

        // Unknown candidate ID "e999" with complete parameters continues to pass through un-prefixed.
        let unknownSetValueJSON = """
        {"mode":"act","replyText":"入力します。","annotations":null,"action":{"target":{"type":"candidateID","candidateID":"e999"},"kind":"setValue","parameters":{"text":"確定版","keyCombo":null,"scrollDeltaXPt":null,"scrollDeltaYPt":null,"dragToCandidateID":null,"dragToNormalizedX":null,"dragToNormalizedY":null,"bundleIdentifier":null},"modelConsequenceHint":"none","expectedDelta":null}}
        """
        let unknownSetValueDecision = try OpenAICompatibleBackend.decodeValidatedStepDecision(
            from: unknownSetValueJSON,
            knownCandidateIDs: knownIDs
        )
        XCTAssertEqual(unknownSetValueDecision.action?.target, .candidateID("e999"))
        XCTAssertEqual(unknownSetValueDecision.action?.parameters.text, "確定版")

        // 3. `runChatCompletionsTurn` bounded 1-retry recovers automatically when attempt 1 returns `setValue` with `parameters: null`.
        let missingTextSetValueChunk = "data: {\"choices\":[{\"delta\":{\"content\":\"{\\\"mode\\\":\\\"act\\\",\\\"replyText\\\":\\\"タイトルを更新します。\\\",\\\"annotations\\\":null,\\\"action\\\":{\\\"target\\\":{\\\"type\\\":\\\"candidateID\\\",\\\"candidateID\\\":\\\"#e1\\\"},\\\"kind\\\":\\\"setValue\\\",\\\"parameters\\\":null,\\\"modelConsequenceHint\\\":\\\"none\\\",\\\"expectedDelta\\\":null}}\"}}]}\n\n"
        let validSetValueChunk = "data: {\"choices\":[{\"delta\":{\"content\":\"{\\\"mode\\\":\\\"act\\\",\\\"replyText\\\":\\\"タイトルを更新します。\\\",\\\"annotations\\\":null,\\\"action\\\":{\\\"target\\\":{\\\"type\\\":\\\"candidateID\\\",\\\"candidateID\\\":\\\"e1\\\"},\\\"kind\\\":\\\"setValue\\\",\\\"parameters\\\":{\\\"text\\\":\\\"確定スケジュール\\\",\\\"keyCombo\\\":null,\\\"scrollDeltaXPt\\\":null,\\\"scrollDeltaYPt\\\":null,\\\"dragToCandidateID\\\":null,\\\"dragToNormalizedX\\\":null,\\\"dragToNormalizedY\\\":null,\\\"bundleIdentifier\\\":null},\\\"modelConsequenceHint\\\":\\\"none\\\",\\\"expectedDelta\\\":\\\"Title set\\\"}}\"}}],\"usage\":{\"prompt_tokens\":312}}\n\n"

        let retryTransport = MockOpenAITransport(scriptedSteps: [
            .sseStream(statusCode: 200, chunks: [missingTextSetValueChunk, "data: [DONE]\n\n"]),
            .sseStream(statusCode: 200, chunks: [validSetValueChunk, "data: [DONE]\n\n"])
        ])
        let retryBackend = OpenAICompatibleBackend(
            configuration: EndpointConfiguration(
                preset: .openAICompatibleCustom,
                baseURLString: "https://api.example.com/v1",
                apiStyle: .chatCompletions,
                modelIdentifier: "vision-model"
            ),
            transport: retryTransport,
            apiKeyProvider: { "sk-setvalue-retry" },
            requiresAPIKey: true,
            sleep: { _ in }
        )

        let events = try await runAndCollectOpenAITurn(
            backend: retryBackend,
            request: makeOpenAIDecisionRequest()
        )
        XCTAssertEqual(retryTransport.capturedRequests.count, 2)
        guard case .completed(let recoveredDecision, let promptTokens) = events.last else {
            return XCTFail("Expected .completed event after bounded 1-retry recovery")
        }
        XCTAssertEqual(recoveredDecision.mode, .act)
        XCTAssertEqual(recoveredDecision.action?.kind, .setValue)
        XCTAssertEqual(recoveredDecision.action?.target, .candidateID("#e1"))
        XCTAssertEqual(recoveredDecision.action?.parameters.text, "確定スケジュール")
        XCTAssertEqual(promptTokens, 312)
    }

    func testR36B4OpenAICompatibleBackendReverifiesOllamaLocalityAfterKeyResolveAndBeforeRetries() async throws {
        final class R36B4Transport: HTTPTransport, Sendable {
            enum ScriptedResponse: Sendable {
                case stream(statusCode: Int, headers: [String: String], chunks: [String], onFinish: (@Sendable () async -> Void)?)
            }
            private struct State: Sendable {
                var responses: [ScriptedResponse]
                var requestCount: Int = 0
                var capturedBodies: [Data] = []
            }
            private let lock: OSAllocatedUnfairLock<State>
            init(_ responses: [ScriptedResponse]) {
                self.lock = OSAllocatedUnfairLock(initialState: State(responses: responses))
            }
            var requestCount: Int { lock.withLock { $0.requestCount } }
            var capturedBodies: [Data] { lock.withLock { $0.capturedBodies } }
            func send(_ request: URLRequest) async throws -> HTTPResponseData {
                let s = try await stream(request)
                var body = Data()
                for try await c in s.chunks { body.append(c) }
                return HTTPResponseData(statusCode: s.statusCode, headers: s.headers, body: body, url: s.url)
            }
            func stream(_ request: URLRequest) async throws -> HTTPByteStreamResponse {
                let bodyCopy = request.httpBody ?? Data()
                let item = lock.withLock { st -> ScriptedResponse in
                    st.requestCount += 1
                    st.capturedBodies.append(bodyCopy)
                    guard !st.responses.isEmpty else {
                        return .stream(statusCode: 500, headers: [:], chunks: ["exhausted"], onFinish: nil)
                    }
                    return st.responses.removeFirst()
                }
                switch item {
                case .stream(let code, let headers, let chunks, let onFinish):
                    return HTTPByteStreamResponse(
                        statusCode: code,
                        headers: headers,
                        url: request.url,
                        chunks: AsyncThrowingStream { continuation in
                            Task {
                                for chunk in chunks {
                                    continuation.yield(Data(chunk.utf8))
                                }
                                if let onFinish {
                                    await onFinish()
                                }
                                continuation.finish()
                            }
                        }
                    )
                }
            }
        }

        let makeConfig: (OpenAIAPIStyle) -> EndpointConfiguration = { style in
            EndpointConfiguration(
                id: UUID(),
                displayName: "Local Ollama R36B4",
                preset: .ollama,
                baseURLString: "http://127.0.0.1:11434/v1",
                apiStyle: style,
                modelIdentifier: "qwen2.5-vl:7b",
                externalRouteAcknowledged: false
            )
        }

        // 0. probeReadiness(requiresAPIKey: true) re-checks locality after apiKeyProvider returns.
        do {
            let config = makeConfig(.chatCompletions)
            let route = OllamaRouteDescriptor(endpoint: config)
            let box = OSAllocatedUnfairLock<OpenAICompatibleBackend?>(initialState: nil)
            let backend = OpenAICompatibleBackend(
                configuration: config,
                transport: R36B4Transport([]),
                apiKeyProvider: {
                    if let b = box.withLock({ $0 }) {
                        _ = await b.synchronizeOllamaLocalityStatus(
                            .externalOllamaCloud(reason: "r36b4-probe-flip"),
                            expectedRoute: route,
                            observationSequence: 1
                        )
                    }
                    return "sk-local"
                },
                requiresAPIKey: true,
                ollamaLocalityStatus: .verifiedLocal(digest: "sha256:r36b4-local"),
                sleep: { _ in }
            )
            box.withLock { $0 = backend }
            let readiness = await backend.probeReadiness()
            XCTAssertEqual(readiness, .requiresExternalRouteAcknowledgement(.externalOllamaCloud(reason: "r36b4-probe-flip")))
        }

        // 0b. probeReadiness(requiresAPIKey: true) re-checks locality when apiKeyProvider throws.
        do {
            let config = makeConfig(.chatCompletions)
            let route = OllamaRouteDescriptor(endpoint: config)
            let box = OSAllocatedUnfairLock<OpenAICompatibleBackend?>(initialState: nil)
            let backend = OpenAICompatibleBackend(
                configuration: config,
                transport: R36B4Transport([]),
                apiKeyProvider: {
                    if let b = box.withLock({ $0 }) {
                        _ = await b.synchronizeOllamaLocalityStatus(
                            .externalOllamaCloud(reason: "r36b4-probe-throw-flip"),
                            expectedRoute: route,
                            observationSequence: 1
                        )
                    }
                    throw ProviderError.authRequired
                },
                requiresAPIKey: true,
                ollamaLocalityStatus: .verifiedLocal(digest: "sha256:r36b4-local"),
                sleep: { _ in }
            )
            box.withLock { $0 = backend }
            let readiness = await backend.probeReadiness()
            XCTAssertEqual(readiness, .requiresExternalRouteAcknowledgement(.externalOllamaCloud(reason: "r36b4-probe-throw-flip")))
        }

        // 1. .responses locality flip during apiKeyProvider -> ProviderError.networkError, 0 HTTP calls.
        do {
            let config = makeConfig(.responses)
            let route = OllamaRouteDescriptor(endpoint: config)
            let transport = R36B4Transport([
                .stream(statusCode: 200, headers: [:], chunks: ["data: [DONE]\n\n"], onFinish: nil)
            ])
            let box = OSAllocatedUnfairLock<OpenAICompatibleBackend?>(initialState: nil)
            let backend = OpenAICompatibleBackend(
                configuration: config,
                transport: transport,
                apiKeyProvider: {
                    if let b = box.withLock({ $0 }) {
                        _ = await b.synchronizeOllamaLocalityStatus(
                            .externalOllamaCloud(reason: "r36b4-responses-key-flip"),
                            expectedRoute: route,
                            observationSequence: 1
                        )
                    }
                    return "sk-r36b4"
                },
                requiresAPIKey: true,
                ollamaLocalityStatus: .verifiedLocal(digest: "sha256:r36b4-local"),
                sleep: { _ in }
            )
            box.withLock { $0 = backend }
            var threwNetworkError = false
            do {
                _ = try await runAndCollectOpenAITurn(backend: backend, request: makeOpenAIDecisionRequest())
            } catch ProviderError.networkError {
                threwNetworkError = true
            }
            XCTAssertTrue(threwNetworkError)
            XCTAssertEqual(transport.requestCount, 0)
        }

        // 2. .chatCompletions locality flip during apiKeyProvider -> ProviderError.networkError, 0 HTTP calls.
        do {
            let config = makeConfig(.chatCompletions)
            let route = OllamaRouteDescriptor(endpoint: config)
            let transport = R36B4Transport([
                .stream(statusCode: 200, headers: [:], chunks: ["data: [DONE]\n\n"], onFinish: nil)
            ])
            let box = OSAllocatedUnfairLock<OpenAICompatibleBackend?>(initialState: nil)
            let backend = OpenAICompatibleBackend(
                configuration: config,
                transport: transport,
                apiKeyProvider: {
                    if let b = box.withLock({ $0 }) {
                        _ = await b.synchronizeOllamaLocalityStatus(
                            .externalOllamaCloud(reason: "r36b4-chat-key-flip"),
                            expectedRoute: route,
                            observationSequence: 1
                        )
                    }
                    return "sk-r36b4"
                },
                requiresAPIKey: true,
                ollamaLocalityStatus: .verifiedLocal(digest: "sha256:r36b4-local"),
                sleep: { _ in }
            )
            box.withLock { $0 = backend }
            var threwNetworkError = false
            do {
                _ = try await runAndCollectOpenAITurn(backend: backend, request: makeOpenAIDecisionRequest())
            } catch ProviderError.networkError {
                threwNetworkError = true
            }
            XCTAssertTrue(threwNetworkError)
            XCTAssertEqual(transport.requestCount, 0)
        }

        // 3. .chatCompletions locality flip before HTTP 400 single-tool fallback -> ProviderError.networkError, 1 HTTP call.
        do {
            let config = makeConfig(.chatCompletions)
            let route = OllamaRouteDescriptor(endpoint: config)
            let box = OSAllocatedUnfairLock<OpenAICompatibleBackend?>(initialState: nil)
            let transport = R36B4Transport([
                .stream(statusCode: 400, headers: [:], chunks: ["{\"error\":\"json_schema unsupported\"}"], onFinish: {
                    if let b = box.withLock({ $0 }) {
                        _ = await b.synchronizeOllamaLocalityStatus(
                            .externalOllamaCloud(reason: "r36b4-400-fallback-flip"),
                            expectedRoute: route,
                            observationSequence: 1
                        )
                    }
                }),
                .stream(statusCode: 200, headers: [:], chunks: ["data: [DONE]\n\n"], onFinish: nil)
            ])
            let backend = OpenAICompatibleBackend(
                configuration: config,
                transport: transport,
                apiKeyProvider: { "sk-r36b4" },
                requiresAPIKey: true,
                ollamaLocalityStatus: .verifiedLocal(digest: "sha256:r36b4-local"),
                sleep: { _ in }
            )
            box.withLock { $0 = backend }
            var threwNetworkError = false
            do {
                _ = try await runAndCollectOpenAITurn(backend: backend, request: makeOpenAIDecisionRequest())
            } catch ProviderError.networkError {
                threwNetworkError = true
            }
            XCTAssertTrue(threwNetworkError)
            XCTAssertEqual(transport.requestCount, 1)
        }

        // 3b. .chatCompletions locality flip before HTTP 422 single-tool fallback -> ProviderError.networkError, 1 HTTP call.
        do {
            let config = makeConfig(.chatCompletions)
            let route = OllamaRouteDescriptor(endpoint: config)
            let box = OSAllocatedUnfairLock<OpenAICompatibleBackend?>(initialState: nil)
            let transport = R36B4Transport([
                .stream(statusCode: 422, headers: [:], chunks: ["{\"error\":\"json_schema unsupported\"}"], onFinish: {
                    if let b = box.withLock({ $0 }) {
                        _ = await b.synchronizeOllamaLocalityStatus(
                            .externalOllamaCloud(reason: "r36b4-422-fallback-flip"),
                            expectedRoute: route,
                            observationSequence: 1
                        )
                    }
                }),
                .stream(statusCode: 200, headers: [:], chunks: ["data: [DONE]\n\n"], onFinish: nil)
            ])
            let backend = OpenAICompatibleBackend(
                configuration: config,
                transport: transport,
                apiKeyProvider: { "sk-r36b4" },
                requiresAPIKey: true,
                ollamaLocalityStatus: .verifiedLocal(digest: "sha256:r36b4-local"),
                sleep: { _ in }
            )
            box.withLock { $0 = backend }
            var threwNetworkError = false
            do {
                _ = try await runAndCollectOpenAITurn(backend: backend, request: makeOpenAIDecisionRequest())
            } catch ProviderError.networkError {
                threwNetworkError = true
            }
            XCTAssertTrue(threwNetworkError)
            XCTAssertEqual(transport.requestCount, 1)
        }

        // 3c. R38-A1: .chatCompletions HTTP 422 while locality stays .verifiedLocal falls back to single-tool JSON and succeeds.
        do {
            let config = makeConfig(.chatCompletions)
            let toolChunk = "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"emit_step_decision\",\"arguments\":\"{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"422 fallback OK\\\",\\\"annotations\\\":null,\\\"action\\\":null}\"}}]}}]}\n\n"
            let transport = R36B4Transport([
                .stream(statusCode: 422, headers: [:], chunks: ["{\"error\":\"json_schema unsupported\"}"], onFinish: nil),
                .stream(statusCode: 200, headers: ["Content-Type": "text/event-stream"], chunks: [toolChunk, "data: [DONE]\n\n"], onFinish: nil)
            ])
            let backend = OpenAICompatibleBackend(
                configuration: config,
                transport: transport,
                apiKeyProvider: { "sk-r36b4" },
                requiresAPIKey: true,
                ollamaLocalityStatus: .verifiedLocal(digest: "sha256:r36b4-local"),
                sleep: { _ in }
            )
            let events = try await runAndCollectOpenAITurn(backend: backend, request: makeOpenAIDecisionRequest())
            XCTAssertEqual(transport.requestCount, 2)
            let bodies = transport.capturedBodies
            guard bodies.count == 2 else {
                return XCTFail("Expected 2 request bodies for HTTP 422 fallback, got \(bodies.count)")
            }
            let body1 = try XCTUnwrap(JSONSerialization.jsonObject(with: bodies[0]) as? [String: Any])
            let responseFormat1 = try XCTUnwrap(body1["response_format"] as? [String: Any])
            XCTAssertEqual(responseFormat1["type"] as? String, "json_schema")
            XCTAssertNil(body1["tools"])
            XCTAssertNil(body1["tool_choice"])

            let body2 = try XCTUnwrap(JSONSerialization.jsonObject(with: bodies[1]) as? [String: Any])
            XCTAssertNil(body2["response_format"])
            let tools2 = try XCTUnwrap(body2["tools"] as? [[String: Any]])
            XCTAssertEqual(tools2.count, 1)
            let firstToolFunction = try XCTUnwrap(tools2.first?["function"] as? [String: Any])
            XCTAssertEqual(firstToolFunction["name"] as? String, "emit_step_decision")
            let toolChoice2 = try XCTUnwrap(body2["tool_choice"] as? [String: Any])
            let toolChoiceFunction = try XCTUnwrap(toolChoice2["function"] as? [String: Any])
            XCTAssertEqual(toolChoiceFunction["name"] as? String, "emit_step_decision")

            guard case .completed(let decision, _) = events.last else {
                return XCTFail("Expected .completed event after HTTP 422 fallback")
            }
            XCTAssertEqual(decision.mode, .done)
            XCTAssertEqual(decision.replyText, "422 fallback OK")
        }
        do {
            let config = makeConfig(.chatCompletions)
            let route = OllamaRouteDescriptor(endpoint: config)
            let box = OSAllocatedUnfairLock<OpenAICompatibleBackend?>(initialState: nil)
            let invalidChunk = "data: {\"choices\":[{\"delta\":{\"content\":\"{\\\"mode\\\":\\\"act\\\",\\\"replyText\\\":\\\"bad\\\",\\\"annotations\\\":null,\\\"action\\\":null}\"}}]}\n\n"
            let transport = R36B4Transport([
                .stream(statusCode: 200, headers: ["Content-Type": "text/event-stream"], chunks: [invalidChunk, "data: [DONE]\n\n"], onFinish: {
                    if let b = box.withLock({ $0 }) {
                        _ = await b.synchronizeOllamaLocalityStatus(
                            .externalOllamaCloud(reason: "r36b4-invalid-json-retry-flip"),
                            expectedRoute: route,
                            observationSequence: 1
                        )
                    }
                }),
                .stream(statusCode: 200, headers: ["Content-Type": "text/event-stream"], chunks: ["data: [DONE]\n\n"], onFinish: nil)
            ])
            let backend = OpenAICompatibleBackend(
                configuration: config,
                transport: transport,
                apiKeyProvider: { "sk-r36b4" },
                requiresAPIKey: true,
                ollamaLocalityStatus: .verifiedLocal(digest: "sha256:r36b4-local"),
                sleep: { _ in }
            )
            box.withLock { $0 = backend }
            var threwNetworkError = false
            do {
                _ = try await runAndCollectOpenAITurn(backend: backend, request: makeOpenAIDecisionRequest())
            } catch ProviderError.networkError {
                threwNetworkError = true
            }
            XCTAssertTrue(threwNetworkError)
            XCTAssertEqual(transport.requestCount, 1)
        }

        // 5. .responses locality flip during HTTP 429 backoff sleep -> ProviderError.networkError, 1 HTTP call.
        do {
            let config = makeConfig(.responses)
            let route = OllamaRouteDescriptor(endpoint: config)
            let box = OSAllocatedUnfairLock<OpenAICompatibleBackend?>(initialState: nil)
            let sleepCalled = OSAllocatedUnfairLock<Bool>(initialState: false)
            let transport = R36B4Transport([
                .stream(statusCode: 429, headers: ["Retry-After": "0.1"], chunks: ["rate limited"], onFinish: nil),
                .stream(statusCode: 200, headers: [:], chunks: ["data: [DONE]\n\n"], onFinish: nil)
            ])
            let backend = OpenAICompatibleBackend(
                configuration: config,
                transport: transport,
                apiKeyProvider: { "sk-r36b4" },
                requiresAPIKey: true,
                ollamaLocalityStatus: .verifiedLocal(digest: "sha256:r36b4-local"),
                sleep: { _ in
                    sleepCalled.withLock { $0 = true }
                    if let b = box.withLock({ $0 }) {
                        _ = await b.synchronizeOllamaLocalityStatus(
                            .externalOllamaCloud(reason: "r36b4-429-sleep-flip"),
                            expectedRoute: route,
                            observationSequence: 1
                        )
                    }
                }
            )
            box.withLock { $0 = backend }
            var threwNetworkError = false
            do {
                _ = try await runAndCollectOpenAITurn(backend: backend, request: makeOpenAIDecisionRequest())
            } catch ProviderError.networkError {
                threwNetworkError = true
            }
            XCTAssertTrue(sleepCalled.withLock { $0 })
            XCTAssertTrue(threwNetworkError)
            XCTAssertEqual(transport.requestCount, 1)
        }
    }

    func testR37B1URLSessionHTTPTransportSameOriginRedirectReverifiesOllamaLocalityGate() async throws {
        enum ScriptedHopResponse: Sendable {
            case redirect(
                statusCode: Int,
                location: String,
                onBeforeRedirect: (@Sendable () async -> Void)?
            )
            case sseOK(body: String)
        }

        final class R37B1RedirectURLProtocol: URLProtocol, @unchecked Sendable {
            private struct State: Sendable {
                var handler: (@Sendable (URLRequest) async -> ScriptedHopResponse)?
                var handledURLs: [URL] = []
            }

            private static let state = OSAllocatedUnfairLock(initialState: State())
            private let taskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

            static func configure(handler: @escaping @Sendable (URLRequest) async -> ScriptedHopResponse) {
                state.withLock {
                    $0.handler = handler
                    $0.handledURLs = []
                }
            }

            static func reset() {
                state.withLock {
                    $0.handler = nil
                    $0.handledURLs = []
                }
            }

            static func handledURLs() -> [URL] {
                state.withLock { $0.handledURLs }
            }

            override class func canInit(with request: URLRequest) -> Bool {
                true
            }

            override class func canonicalRequest(for request: URLRequest) -> URLRequest {
                request
            }

            override func startLoading() {
                let req = request
                guard let url = req.url else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                    return
                }
                let handler = Self.state.withLock { state -> (@Sendable (URLRequest) async -> ScriptedHopResponse)? in
                    state.handledURLs.append(url)
                    return state.handler
                }
                guard let handler else {
                    client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
                    return
                }
                struct WeakProtocolRef: @unchecked Sendable {
                    weak var proto: R37B1RedirectURLProtocol?
                }
                let weakRef = WeakProtocolRef(proto: self)
                let work = Task {
                    let scripted = await handler(req)
                    guard !Task.isCancelled, let proto = weakRef.proto, let protoClient = proto.client else {
                        return
                    }
                    switch scripted {
                    case .redirect(let statusCode, let location, let onBeforeRedirect):
                        if let onBeforeRedirect {
                            await onBeforeRedirect()
                        }
                        guard !Task.isCancelled, let targetURL = URL(string: location, relativeTo: url)?.absoluteURL else {
                            return
                        }
                        guard let redirectResponse = HTTPURLResponse(
                            url: url,
                            statusCode: statusCode,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Location": targetURL.absoluteString]
                        ) else {
                            protoClient.urlProtocol(proto, didFailWithError: URLError(.badServerResponse))
                            return
                        }
                        var nextRequest = req
                        nextRequest.url = targetURL
                        protoClient.urlProtocol(proto, wasRedirectedTo: nextRequest, redirectResponse: redirectResponse)
                        protoClient.urlProtocol(proto, didReceive: redirectResponse, cacheStoragePolicy: .notAllowed)
                        protoClient.urlProtocolDidFinishLoading(proto)
                    case .sseOK(let body):
                        guard let response = HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "text/event-stream"]
                        ) else {
                            protoClient.urlProtocol(proto, didFailWithError: URLError(.badServerResponse))
                            return
                        }
                        protoClient.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                        protoClient.urlProtocol(proto, didLoad: Data(body.utf8))
                        protoClient.urlProtocolDidFinishLoading(proto)
                    }
                }
                taskLock.withLock { $0 = work }
            }

            override func stopLoading() {
                let work = taskLock.withLock { task -> Task<Void, Never>? in
                    let current = task
                    task = nil
                    return current
                }
                work?.cancel()
            }
        }

        defer { R37B1RedirectURLProtocol.reset() }

        let makeTransport: (CanonicalOrigin) -> URLSessionHTTPTransport = { origin in
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [R37B1RedirectURLProtocol.self]
            return URLSessionHTTPTransport(configuration: config, pinnedOrigin: origin)
        }

        let makeConfig: (OpenAIAPIStyle) -> EndpointConfiguration = { style in
            EndpointConfiguration(
                id: UUID(),
                displayName: "Local Ollama R37B1",
                preset: .ollama,
                baseURLString: "http://127.0.0.1:11434/v1",
                apiStyle: style,
                modelIdentifier: "qwen2.5-vl:7b",
                externalRouteAcknowledged: false
            )
        }

        // Sub-case 1: .responses + 307 same-origin redirect flips locality to .externalOllamaCloud -> hop 2 never sent.
        do {
            let config = makeConfig(.responses)
            let origin = try XCTUnwrap(config.canonicalOrigin)
            let route = OllamaRouteDescriptor(endpoint: config)
            let box = OSAllocatedUnfairLock<OpenAICompatibleBackend?>(initialState: nil)
            R37B1RedirectURLProtocol.configure { req in
                if req.url?.path == "/v1/responses" {
                    return .redirect(
                        statusCode: 307,
                        location: "http://127.0.0.1:11434/v1/responses-hop2",
                        onBeforeRedirect: {
                            if let b = box.withLock({ $0 }) {
                                _ = await b.synchronizeOllamaLocalityStatus(
                                    .externalOllamaCloud(reason: "r37b1-307-cloud"),
                                    expectedRoute: route,
                                    observationSequence: 1
                                )
                            }
                        }
                    )
                }
                return .sseOK(body: "data: [DONE]\n\n")
            }
            let backend = OpenAICompatibleBackend(
                configuration: config,
                transport: makeTransport(origin),
                ollamaLocalityStatus: .verifiedLocal(digest: "sha256:r37b1-local"),
                sleep: { _ in }
            )
            box.withLock { $0 = backend }
            var threwNetworkError = false
            do {
                _ = try await runAndCollectOpenAITurn(backend: backend, request: makeOpenAIDecisionRequest())
            } catch ProviderError.networkError {
                threwNetworkError = true
            }
            XCTAssertTrue(threwNetworkError)
            XCTAssertEqual(R37B1RedirectURLProtocol.handledURLs().count, 1)
        }

        // Sub-case 2: .chatCompletions + 308 same-origin redirect flips locality to .externalUnverifiedRoute -> hop 2 never sent.
        do {
            let config = makeConfig(.chatCompletions)
            let origin = try XCTUnwrap(config.canonicalOrigin)
            let route = OllamaRouteDescriptor(endpoint: config)
            let box = OSAllocatedUnfairLock<OpenAICompatibleBackend?>(initialState: nil)
            R37B1RedirectURLProtocol.configure { req in
                if req.url?.path == "/v1/chat/completions" {
                    return .redirect(
                        statusCode: 308,
                        location: "http://127.0.0.1:11434/v1/chat/completions-hop2",
                        onBeforeRedirect: {
                            if let b = box.withLock({ $0 }) {
                                _ = await b.synchronizeOllamaLocalityStatus(
                                    .externalUnverifiedRoute(reason: "r37b1-308-unverified"),
                                    expectedRoute: route,
                                    observationSequence: 1
                                )
                            }
                        }
                    )
                }
                return .sseOK(body: "data: [DONE]\n\n")
            }
            let backend = OpenAICompatibleBackend(
                configuration: config,
                transport: makeTransport(origin),
                ollamaLocalityStatus: .verifiedLocal(digest: "sha256:r37b1-local"),
                sleep: { _ in }
            )
            box.withLock { $0 = backend }
            var threwNetworkError = false
            do {
                _ = try await runAndCollectOpenAITurn(backend: backend, request: makeOpenAIDecisionRequest())
            } catch ProviderError.networkError {
                threwNetworkError = true
            }
            XCTAssertTrue(threwNetworkError)
            XCTAssertEqual(R37B1RedirectURLProtocol.handledURLs().count, 1)
        }

        // Sub-case 3: positive control (.responses + 307 while staying .verifiedLocal) follows hop 2 via OriginPinnedHTTPClient.
        do {
            let config = makeConfig(.responses)
            let origin = try XCTUnwrap(config.canonicalOrigin)
            R37B1RedirectURLProtocol.configure { req in
                if req.url?.path == "/v1/responses" {
                    return .redirect(
                        statusCode: 307,
                        location: "http://127.0.0.1:11434/v1/responses-hop2",
                        onBeforeRedirect: nil
                    )
                }
                return .sseOK(
                    body: "data: {\"type\":\"response.output_text.done\",\"text\":\"{\\\"mode\\\":\\\"done\\\",\\\"replyText\\\":\\\"Redirected OK\\\",\\\"annotations\\\":null,\\\"action\\\":null}\"}\n\ndata: [DONE]\n\n"
                )
            }
            let backend = OpenAICompatibleBackend(
                configuration: config,
                transport: makeTransport(origin),
                ollamaLocalityStatus: .verifiedLocal(digest: "sha256:r37b1-local"),
                sleep: { _ in }
            )
            let events = try await runAndCollectOpenAITurn(backend: backend, request: makeOpenAIDecisionRequest())
            XCTAssertEqual(R37B1RedirectURLProtocol.handledURLs().count, 2)
            XCTAssertEqual(R37B1RedirectURLProtocol.handledURLs().map(\.path), ["/v1/responses", "/v1/responses-hop2"])
            guard case .completed(let decision, _) = events.last else {
                return XCTFail("Expected .completed event after same-origin verified-local redirect")
            }
            XCTAssertEqual(decision.mode, .done)
            XCTAssertEqual(decision.replyText, "Redirected OK")
        }
    }
}

private func makeOpenAIDecisionRequest(roiPNG: Data? = nil) -> DecisionRequest {
    DecisionRequest(
        snapshotEpoch: 1,
        payload: PromptPayload(
            systemContract: PromptRenderer.defaultSystemContract,
            activeCustomRules: ["[Global] Keep replies brief."],
            stepHistorySummary: [],
            userUtterance: "Step 1 をクリック",
            candidates: [
                CandidateElement(
                    id: "#e1",
                    snapshotEpoch: 1,
                    pid: 12,
                    windowID: 1,
                    role: "AXButton",
                    title: "Step 1",
                    screenRectPt: CGRect(x: 10, y: 10, width: 80, height: 24)
                )
            ],
            roiImagePNG: roiPNG,
            roiImageDimsPx: roiPNG != nil ? CGSize(width: 256, height: 256) : nil
        )
    )
}

private func runAndCollectOpenAITurn(
    backend: OpenAICompatibleBackend,
    request: DecisionRequest,
    abortToken: AbortToken = .never
) async throws -> [DecisionStreamEvent] {
    var events: [DecisionStreamEvent] = []
    for try await event in backend.decide(request: request, abortToken: abortToken) {
        events.append(event)
    }
    return events
}

// MARK: - Offline OpenAI Transport Double

private final class MockOpenAITransport: HTTPTransport, Sendable {
    enum Step: Sendable {
        case sseStream(statusCode: Int, chunks: [String])
        case hangingStream
    }

    private struct State: Sendable {
        var steps: [Step]
        var requests: [URLRequest] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(scriptedSteps: [Step]) {
        self.state = OSAllocatedUnfairLock(initialState: State(steps: scriptedSteps))
    }

    var capturedRequests: [URLRequest] {
        state.withLock { $0.requests }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponseData {
        let streamResp = try await stream(request)
        var body = Data()
        for try await chunk in streamResp.chunks {
            body.append(chunk)
        }
        return HTTPResponseData(
            statusCode: streamResp.statusCode,
            headers: streamResp.headers,
            body: body,
            url: streamResp.url
        )
    }

    func stream(_ request: URLRequest) async throws -> HTTPByteStreamResponse {
        let step: Step = state.withLock { s in
            s.requests.append(request)
            guard !s.steps.isEmpty else {
                return .sseStream(statusCode: 500, chunks: ["Internal mock exhaustion"])
            }
            return s.steps.removeFirst()
        }

        switch step {
        case .sseStream(let statusCode, let chunks):
            return HTTPByteStreamResponse(
                statusCode: statusCode,
                headers: ["Content-Type": "text/event-stream"],
                url: request.url,
                chunks: AsyncThrowingStream { continuation in
                    for chunk in chunks {
                        continuation.yield(Data(chunk.utf8))
                    }
                    continuation.finish()
                }
            )
        case .hangingStream:
            return HTTPByteStreamResponse(
                statusCode: 200,
                headers: ["Content-Type": "text/event-stream"],
                url: request.url,
                chunks: AsyncThrowingStream { continuation in
                    let firstDelta = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"{\\\"mode\\\":\\\"act\\\",\\\"replyText\\\":\\\"中断前プレビュー\"}\n\n"
                    continuation.yield(Data(firstDelta.utf8))
                }
            )
        }
    }
}
