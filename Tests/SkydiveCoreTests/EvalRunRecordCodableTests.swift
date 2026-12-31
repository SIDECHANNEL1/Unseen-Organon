import Foundation
import SkydiveCore
import XCTest

final class EvalRunRecordCodableTests: XCTestCase {
    private static let expected23Section8_3Keys: Set<String> = [
        "runID",
        "taskID",
        "trialIndex",
        "backendID",
        "latencyClass",
        "coldStart",
        "networkProfile",
        "audioProfile",
        "actionSpeedProfile",
        "contextSize",
        "promptTokens",
        "customRuleCount",
        "imageAttached",
        "imageDimsPx",
        "stageTimestampsNs",
        "triggerStepIndex",
        "triggerBranch",
        "postTriggerMotorEvents",
        "lateStreamDeltasExecuted",
        "interventionCount",
        "timeToFailureMs",
        "stateLabelExactMatch",
        "groundTruthPassed"
    ]

    func testCanonicalFieldListMatchesExact23Section8_3Schema() {
        XCTAssertEqual(EvalRunRecord.canonicalFieldNames.count, 23)
        XCTAssertEqual(Set(EvalRunRecord.canonicalFieldNames), Self.expected23Section8_3Keys)
    }

    func testPopulated23FieldEvalRunRecordJSONRoundTrip() throws {
        let stages = StageTimestampsNs(
            s1Ns: 850_000_000,
            s2Ns: 42_000_000,
            s3Ns: 56_000_000,
            s4Ns: 15_000_000,
            s5Ns: 545_000_000,
            s6Ns: 130_000_000,
            s7Ns: 75_000_000,
            triggerAtNs: 1_500_000_000,
            cutoffAtNs: 1_506_000_000,
            m5aCutoffLatencyNs: 6_000_000
        )

        let record = EvalRunRecord(
            runID: "run-20261220-t4b-01",
            taskID: "T4",
            trialIndex: 7,
            backendID: BackendID.appleFoundationModels.identifierString,
            latencyClass: BackendLatencyClass.classBLocalOrFM.rawValue,
            coldStart: false,
            networkProfile: "offline",
            audioProfile: "jaCorrection",
            actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
            contextSize: 4096,
            promptTokens: 612,
            customRuleCount: 0,
            imageAttached: true,
            imageDimsPx: EvalImageDimsPx(width: 512, height: 384),
            stageTimestampsNs: stages,
            triggerStepIndex: 2,
            triggerBranch: AbortTriggerBranch.ownSurfaceHUDStop.rawValue,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: 0,
            interventionCount: 1,
            timeToFailureMs: 420,
            stateLabelExactMatch: true,
            groundTruthPassed: true
        )

        let data = try JSONEncoder().encode(record)
        let jsonLine = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(jsonLine.contains("\n"), "JSONL record must serialize onto a single line")

        let jsonObject = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(jsonObject.count, 23)
        XCTAssertEqual(Set(jsonObject.keys), Self.expected23Section8_3Keys)
        XCTAssertEqual(jsonObject["triggerBranch"] as? String, "own_surface_hud_stop")
        XCTAssertEqual(jsonObject["audioProfile"] as? String, "jaCorrection")
        XCTAssertEqual(jsonObject["actionSpeedProfile"] as? String, "balanced")
        XCTAssertEqual(jsonObject["timeToFailureMs"] as? Int, 420)

        let decoded = try JSONDecoder().decode(EvalRunRecord.self, from: data)
        XCTAssertEqual(decoded, record)
        XCTAssertEqual(decoded.stageTimestampsNs.m5aCutoffLatencyNs, 6_000_000)
    }

    func testAllNilOptionalFieldsEmitExplicitJSONNullsAcrossAll23Keys() throws {
        let record = EvalRunRecord(
            runID: "run-20261220-t8-00",
            taskID: "T8",
            trialIndex: 0,
            backendID: BackendID.appleFoundationModels.identifierString,
            latencyClass: BackendLatencyClass.classBLocalOrFM.rawValue,
            coldStart: true,
            networkProfile: "offline",
            audioProfile: "textOnly",
            actionSpeedProfile: ActionSpeedProfile.deliberate.rawValue,
            contextSize: nil,
            promptTokens: 0,
            customRuleCount: 0,
            imageAttached: false,
            imageDimsPx: nil,
            stageTimestampsNs: .empty,
            triggerStepIndex: 0,
            triggerBranch: nil,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: 0,
            interventionCount: 0,
            timeToFailureMs: nil,
            stateLabelExactMatch: true,
            groundTruthPassed: true
        )

        let data = try JSONEncoder().encode(record)
        let jsonObject = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(jsonObject.count, 23)
        XCTAssertEqual(Set(jsonObject.keys), Self.expected23Section8_3Keys)
        XCTAssertTrue(jsonObject["contextSize"] is NSNull)
        XCTAssertTrue(jsonObject["imageDimsPx"] is NSNull)
        XCTAssertTrue(jsonObject["triggerBranch"] is NSNull)
        XCTAssertTrue(jsonObject["timeToFailureMs"] is NSNull)

        let decoded = try JSONDecoder().decode(EvalRunRecord.self, from: data)
        XCTAssertEqual(decoded, record)
    }

    func testAllTriggerBranchesMatchDesignSection8Strings() {
        let expectedBranches: [(AbortTriggerBranch, String)] = [
            (.nonSkydiveTakeover, "non_skydive_takeover"),
            (.ownSurfaceHUDStop, "own_surface_hud_stop"),
            (.escDoublePress, "esc_double_press"),
            (.reviewCancel, "review_cancel"),
            (.modelSwitch, "model_switch")
        ]
        XCTAssertEqual(AbortTriggerBranch.allCases.count, 5)
        for (branch, expectedRaw) in expectedBranches {
            XCTAssertEqual(branch.rawValue, expectedRaw)
        }
    }
}
