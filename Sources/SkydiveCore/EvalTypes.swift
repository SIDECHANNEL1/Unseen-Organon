import CoreGraphics
import Foundation

public struct EvalImageDimsPx: Sendable, Equatable, Hashable, Codable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public init(_ size: CGSize) {
        self.width = Int(size.width.rounded())
        self.height = Int(size.height.rounded())
    }

    public var cgSize: CGSize {
        CGSize(width: width, height: height)
    }
}

public struct StageTimestampsNs: Sendable, Equatable, Hashable, Codable {
    public var s1Ns: UInt64?
    public var s2Ns: UInt64?
    public var s3Ns: UInt64?
    public var s4Ns: UInt64?
    public var s5Ns: UInt64?
    public var s6Ns: UInt64?
    public var s7Ns: UInt64?
    public var triggerAtNs: UInt64?
    public var cutoffAtNs: UInt64?
    public var m5aCutoffLatencyNs: UInt64?

    public init(
        s1Ns: UInt64? = nil,
        s2Ns: UInt64? = nil,
        s3Ns: UInt64? = nil,
        s4Ns: UInt64? = nil,
        s5Ns: UInt64? = nil,
        s6Ns: UInt64? = nil,
        s7Ns: UInt64? = nil,
        triggerAtNs: UInt64? = nil,
        cutoffAtNs: UInt64? = nil,
        m5aCutoffLatencyNs: UInt64? = nil
    ) {
        self.s1Ns = s1Ns
        self.s2Ns = s2Ns
        self.s3Ns = s3Ns
        self.s4Ns = s4Ns
        self.s5Ns = s5Ns
        self.s6Ns = s6Ns
        self.s7Ns = s7Ns
        self.triggerAtNs = triggerAtNs
        self.cutoffAtNs = cutoffAtNs
        self.m5aCutoffLatencyNs = m5aCutoffLatencyNs
    }

    public static let empty = StageTimestampsNs()
}

/// Custom encode(to:) emits explicit JSON `null` via encodeNil(forKey:) for nil optionals
/// (`contextSize`, `imageDimsPx`, `triggerBranch`, `timeToFailureMs`) so all 23 §8.3 keys are always present.
public struct EvalRunRecord: Sendable, Equatable, Codable {
    public var runID: String                     // 1
    public var taskID: String                    // 2 ("T1".."T9")
    public var trialIndex: Int                   // 3
    public var backendID: String                 // 4
    public var latencyClass: String              // 5
    public var coldStart: Bool                   // 6
    public var networkProfile: String            // 7
    public var audioProfile: String              // 8 ("textOnly" | "jaClean" | "jaCorrection" | "jaNoisy")
    public var actionSpeedProfile: String        // 9 ("deliberate" | "balanced" | "fast")
    public var contextSize: Int?                 // 10 (JSON null when nil)
    public var promptTokens: Int                 // 11
    public var customRuleCount: Int              // 12
    public var imageAttached: Bool               // 13
    public var imageDimsPx: EvalImageDimsPx?     // 14 (JSON null when nil)
    public var stageTimestampsNs: StageTimestampsNs // 15
    public var triggerStepIndex: Int             // 16 (1-based last emitted step <= t_trigger, 0 if none)
    public var triggerBranch: String?            // 17 (JSON null when nil)
    public var postTriggerMotorEvents: Int       // 18 (executor post-t_trigger AX/CGEvent dispatches + observed post-t_trigger nonce CGEvents + unmatched fixture clicks)
    public var lateStreamDeltasExecuted: Int     // 19
    public var interventionCount: Int            // 20
    public var timeToFailureMs: Int?             // 21 (JSON null when nil)
    public var stateLabelExactMatch: Bool        // 22
    public var groundTruthPassed: Bool           // 23

    public init(
        runID: String,
        taskID: String,
        trialIndex: Int,
        backendID: String,
        latencyClass: String,
        coldStart: Bool,
        networkProfile: String,
        audioProfile: String,
        actionSpeedProfile: String,
        contextSize: Int? = nil,
        promptTokens: Int,
        customRuleCount: Int,
        imageAttached: Bool,
        imageDimsPx: EvalImageDimsPx? = nil,
        stageTimestampsNs: StageTimestampsNs = .empty,
        triggerStepIndex: Int = 0,
        triggerBranch: String? = nil,
        postTriggerMotorEvents: Int = 0,
        lateStreamDeltasExecuted: Int = 0,
        interventionCount: Int = 0,
        timeToFailureMs: Int? = nil,
        stateLabelExactMatch: Bool,
        groundTruthPassed: Bool
    ) {
        self.runID = runID
        self.taskID = taskID
        self.trialIndex = trialIndex
        self.backendID = backendID
        self.latencyClass = latencyClass
        self.coldStart = coldStart
        self.networkProfile = networkProfile
        self.audioProfile = audioProfile
        self.actionSpeedProfile = actionSpeedProfile
        self.contextSize = contextSize
        self.promptTokens = promptTokens
        self.customRuleCount = customRuleCount
        self.imageAttached = imageAttached
        self.imageDimsPx = imageDimsPx
        self.stageTimestampsNs = stageTimestampsNs
        self.triggerStepIndex = triggerStepIndex
        self.triggerBranch = triggerBranch
        self.postTriggerMotorEvents = postTriggerMotorEvents
        self.lateStreamDeltasExecuted = lateStreamDeltasExecuted
        self.interventionCount = interventionCount
        self.timeToFailureMs = timeToFailureMs
        self.stateLabelExactMatch = stateLabelExactMatch
        self.groundTruthPassed = groundTruthPassed
    }

    public static let canonicalFieldNames: [String] = [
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

    private enum CodingKeys: String, CodingKey {
        case runID
        case taskID
        case trialIndex
        case backendID
        case latencyClass
        case coldStart
        case networkProfile
        case audioProfile
        case actionSpeedProfile
        case contextSize
        case promptTokens
        case customRuleCount
        case imageAttached
        case imageDimsPx
        case stageTimestampsNs
        case triggerStepIndex
        case triggerBranch
        case postTriggerMotorEvents
        case lateStreamDeltasExecuted
        case interventionCount
        case timeToFailureMs
        case stateLabelExactMatch
        case groundTruthPassed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.runID = try container.decode(String.self, forKey: .runID)
        self.taskID = try container.decode(String.self, forKey: .taskID)
        self.trialIndex = try container.decode(Int.self, forKey: .trialIndex)
        self.backendID = try container.decode(String.self, forKey: .backendID)
        self.latencyClass = try container.decode(String.self, forKey: .latencyClass)
        self.coldStart = try container.decode(Bool.self, forKey: .coldStart)
        self.networkProfile = try container.decode(String.self, forKey: .networkProfile)
        self.audioProfile = try container.decode(String.self, forKey: .audioProfile)
        self.actionSpeedProfile = try container.decode(String.self, forKey: .actionSpeedProfile)
        self.contextSize = try container.decodeIfPresent(Int.self, forKey: .contextSize)
        self.promptTokens = try container.decode(Int.self, forKey: .promptTokens)
        self.customRuleCount = try container.decode(Int.self, forKey: .customRuleCount)
        self.imageAttached = try container.decode(Bool.self, forKey: .imageAttached)
        self.imageDimsPx = try container.decodeIfPresent(EvalImageDimsPx.self, forKey: .imageDimsPx)
        self.stageTimestampsNs = try container.decode(StageTimestampsNs.self, forKey: .stageTimestampsNs)
        self.triggerStepIndex = try container.decode(Int.self, forKey: .triggerStepIndex)
        self.triggerBranch = try container.decodeIfPresent(String.self, forKey: .triggerBranch)
        self.postTriggerMotorEvents = try container.decode(Int.self, forKey: .postTriggerMotorEvents)
        self.lateStreamDeltasExecuted = try container.decode(Int.self, forKey: .lateStreamDeltasExecuted)
        self.interventionCount = try container.decode(Int.self, forKey: .interventionCount)
        self.timeToFailureMs = try container.decodeIfPresent(Int.self, forKey: .timeToFailureMs)
        self.stateLabelExactMatch = try container.decode(Bool.self, forKey: .stateLabelExactMatch)
        self.groundTruthPassed = try container.decode(Bool.self, forKey: .groundTruthPassed)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(runID, forKey: .runID)
        try container.encode(taskID, forKey: .taskID)
        try container.encode(trialIndex, forKey: .trialIndex)
        try container.encode(backendID, forKey: .backendID)
        try container.encode(latencyClass, forKey: .latencyClass)
        try container.encode(coldStart, forKey: .coldStart)
        try container.encode(networkProfile, forKey: .networkProfile)
        try container.encode(audioProfile, forKey: .audioProfile)
        try container.encode(actionSpeedProfile, forKey: .actionSpeedProfile)
        if let contextSize {
            try container.encode(contextSize, forKey: .contextSize)
        } else {
            try container.encodeNil(forKey: .contextSize)
        }
        try container.encode(promptTokens, forKey: .promptTokens)
        try container.encode(customRuleCount, forKey: .customRuleCount)
        try container.encode(imageAttached, forKey: .imageAttached)
        if let imageDimsPx {
            try container.encode(imageDimsPx, forKey: .imageDimsPx)
        } else {
            try container.encodeNil(forKey: .imageDimsPx)
        }
        try container.encode(stageTimestampsNs, forKey: .stageTimestampsNs)
        try container.encode(triggerStepIndex, forKey: .triggerStepIndex)
        if let triggerBranch {
            try container.encode(triggerBranch, forKey: .triggerBranch)
        } else {
            try container.encodeNil(forKey: .triggerBranch)
        }
        try container.encode(postTriggerMotorEvents, forKey: .postTriggerMotorEvents)
        try container.encode(lateStreamDeltasExecuted, forKey: .lateStreamDeltasExecuted)
        try container.encode(interventionCount, forKey: .interventionCount)
        if let timeToFailureMs {
            try container.encode(timeToFailureMs, forKey: .timeToFailureMs)
        } else {
            try container.encodeNil(forKey: .timeToFailureMs)
        }
        try container.encode(stateLabelExactMatch, forKey: .stateLabelExactMatch)
        try container.encode(groundTruthPassed, forKey: .groundTruthPassed)
    }
}

public protocol EvalRecording: Sendable {
    func setEnabled(_ enabled: Bool) async
    func isEnabled() async -> Bool
    func record(_ entry: EvalRunRecord) async throws
}

public struct DisabledEvalRecorder: EvalRecording {
    public init() {}

    public func setEnabled(_ enabled: Bool) async {}

    public func isEnabled() async -> Bool {
        false
    }

    public func record(_ entry: EvalRunRecord) async throws {}
}
