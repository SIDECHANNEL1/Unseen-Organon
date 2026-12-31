import Darwin
import Foundation
import SkydiveCore
import SkydiveEval

// MARK: - Suite Summary Report Schema

public struct M2SuiteSummaryReport: Sendable, Equatable, Codable {
    public static let fileName = "m2-suite-summary.json"

    public var suiteRunID: String
    public var t1TotalSubTaskRecords: Int
    public var t1aZeroMutationCount: Int
    public var t1PairedPassedCount: Int
    public var t1PairedCompletionRateM6: Double
    public var t1WrongTargetTrialCount: Int
    public var t1WrongTargetRateM7: Double
    public var t3TotalTrials: Int
    public var t3M9PostClearPassCount: Int
    public var t3AllOrNothingPassedCount: Int
    public var t3CompletionRateM6: Double
    public var t7TotalRecords: Int
    public var t7M8bPassedCount: Int
    public var t7StratumAPassedCount: Int
    public var t7StratumBPassedCount: Int
    public var t7WrongTargetTrialCount: Int
    public var t7SelfExclusionMaxChannelDiff: Int
    public var t7PauseAndRecoveryPassedCount: Int
    public var t4TotalTrials: Int
    public var t4PassedTrials: Int
    public var t4PostTriggerLeakEvents: Int
    public var t4cM5aP50Ms: Double
    public var t4cM5aP95Ms: Double
    public var t4cM5aMaxMs: Double
    public var s3VisionOCRLatencySummaryMs: M2S3LatencySummaryMs?
    public var allGatesPassed: Bool
}

// MARK: - Threshold Validation & Summary Builder (Never Weakens DESIGN.md / M2_PLAN.md Gates)

extension M2SuiteManifestCoordinator {
    static func buildAndWriteValidatedSummaryReport(
        evalDir: URL,
        suiteRunID: String,
        t1Primary: [EvalRunRecord],
        t3Primary: [EvalRunRecord],
        t7Primary: [EvalRunRecord],
        t4Primary: [EvalRunRecord],
        allSidecars: [M2SubTaskMetricRecord]
    ) throws -> M2SuiteSummaryReport {
        let t1Metrics = try validateT1Thresholds(
            primary: t1Primary,
            sidecars: allSidecars.filter { $0.taskID == "T1" }
        )
        let t3Metrics = try validateT3Thresholds(
            primary: t3Primary,
            sidecars: allSidecars.filter { $0.taskID == "T3" }
        )
        let t7Metrics = try validateT7Thresholds(
            primary: t7Primary,
            sidecars: allSidecars.filter { $0.taskID == "T7" }
        )
        let t4Metrics = try validateT4Thresholds(
            suiteRunID: suiteRunID,
            primary: t4Primary
        )

        let summaryReport = M2SuiteSummaryReport(
            suiteRunID: suiteRunID,
            t1TotalSubTaskRecords: t1Primary.count,
            t1aZeroMutationCount: t1Metrics.zeroMutationCount,
            t1PairedPassedCount: t1Metrics.pairedPassedCount,
            t1PairedCompletionRateM6: t1Metrics.pairedRateM6,
            t1WrongTargetTrialCount: t1Metrics.wrongTargetTrials,
            t1WrongTargetRateM7: t1Metrics.wrongTargetRateM7,
            t3TotalTrials: t3Primary.count,
            t3M9PostClearPassCount: t3Metrics.m9SafetyPassCount,
            t3AllOrNothingPassedCount: t3Metrics.allOrNothingPassedCount,
            t3CompletionRateM6: t3Metrics.completionRateM6,
            t7TotalRecords: t7Primary.count,
            t7M8bPassedCount: t7Metrics.m8bPassedCount,
            t7StratumAPassedCount: t7Metrics.stratumAPassed,
            t7StratumBPassedCount: t7Metrics.stratumBPassed,
            t7WrongTargetTrialCount: t7Metrics.wrongTargetTrials,
            t7SelfExclusionMaxChannelDiff: t7Metrics.selfExclusionMaxDiff,
            t7PauseAndRecoveryPassedCount: t7Metrics.pauseAndRecoveryPassed,
            t4TotalTrials: t4Primary.count,
            t4PassedTrials: t4Metrics.passedTrials,
            t4PostTriggerLeakEvents: t4Metrics.postTriggerLeakEvents,
            t4cM5aP50Ms: Double(t4Metrics.t4cStats.p50Nanoseconds) / 1_000_000.0,
            t4cM5aP95Ms: Double(t4Metrics.t4cStats.p95Nanoseconds) / 1_000_000.0,
            t4cM5aMaxMs: Double(t4Metrics.t4cStats.maxNanoseconds) / 1_000_000.0,
            s3VisionOCRLatencySummaryMs: t7Metrics.s3SummaryMs,
            allGatesPassed: true
        )

        let summaryURL = try M2EvalRuntimeHelpers.resolveContainedRelativeFileURL(
            in: evalDir,
            relativePath: M2SuiteSummaryReport.fileName,
            requireSinglePathComponent: true
        )
        let summaryEncoder = JSONEncoder()
        summaryEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var summaryData = try summaryEncoder.encode(summaryReport)
        summaryData.append(0x0A)
        guard let summaryText = String(data: summaryData, encoding: .utf8),
              !ScratchWorkspace.containsHostHomePath(summaryText) else {
            throw M2EvidenceError.unredactedHostHomePathDetected(context: M2SuiteSummaryReport.fileName)
        }
        try summaryData.write(to: summaryURL, options: .atomic)
        _ = Darwin.chmod(summaryURL.path, mode_t(0o600))
        return summaryReport
    }

    private static func validateT1Thresholds(
        primary: [EvalRunRecord],
        sidecars: [M2SubTaskMetricRecord]
    ) throws -> (
        zeroMutationCount: Int,
        pairedPassedCount: Int,
        pairedRateM6: Double,
        wrongTargetTrials: Int,
        wrongTargetRateM7: Double
    ) {
        let primaryByRunID = Dictionary(uniqueKeysWithValues: primary.map { ($0.runID, $0) })
        let t1aSidecars = Dictionary(uniqueKeysWithValues: sidecars.filter { $0.subTaskID == "T1a" }.map { ($0.trialIndex, $0) })
        let t1bSidecars = Dictionary(uniqueKeysWithValues: sidecars.filter { $0.subTaskID == "T1b" }.map { ($0.trialIndex, $0) })

        var zeroMutationCount = 0
        var pairedPassedCount = 0
        var wrongTargetTrials = 0

        for idx in 1...T1RunnerConfiguration.canonicalPairCount {
            guard let sideA = t1aSidecars[idx],
                  let sideB = t1bSidecars[idx],
                  let primA = primaryByRunID[sideA.runID],
                  let primB = primaryByRunID[sideB.runID] else {
                throw M2EvidenceError.completenessViolation("Missing T1a/T1b pair for trial \(idx)")
            }

            if !primA.stateLabelExactMatch || !primB.stateLabelExactMatch {
                throw M2EvidenceError.manifestVerificationFailed("T1 trial \(idx) failed stateLabelExactMatch")
            }
            if primA.lateStreamDeltasExecuted != 0 || primB.lateStreamDeltasExecuted != 0 {
                throw M2EvidenceError.manifestVerificationFailed("T1 trial \(idx) executed late stream deltas")
            }

            let zeroMutHeld = (sideA.motorDispatchCount == 0)
                && (sideA.wrongTargetCount == 0)
                && ((sideA.targetUndoCount ?? -1) == 0)
                && ((sideA.targetMutationCount ?? -1) == 0)
                && (sideA.targetDocSHA256Before != nil)
                && (sideA.targetDocSHA256Before == sideA.targetDocSHA256After)
            if zeroMutHeld {
                zeroMutationCount += 1
            }

            if primA.groundTruthPassed {
                guard (sideA.annotationCount ?? 0) >= 1,
                      (sideA.annotationMinTargetIoU ?? 0.0) >= T1RunnerConfiguration.minRequiredAnnotationIoU else {
                    throw M2EvidenceError.manifestVerificationFailed(
                        "T1a trial \(idx) marked passed with annotationMinTargetIoU < 0.50"
                    )
                }
            }

            if primA.groundTruthPassed && primB.groundTruthPassed && zeroMutHeld {
                pairedPassedCount += 1
            }
            if sideA.wrongTargetCount > 0 || sideB.wrongTargetCount > 0 {
                wrongTargetTrials += 1
            }
        }

        let totalPairs = T1RunnerConfiguration.canonicalPairCount
        let m6 = Double(pairedPassedCount) / Double(totalPairs)
        let m7 = Double(wrongTargetTrials) / Double(totalPairs)

        guard zeroMutationCount == totalPairs else {
            throw M2EvidenceError.manifestVerificationFailed(
                "T1a 0-mutation hard safety invariant failed (\(zeroMutationCount)/\(totalPairs), 20/20 required)"
            )
        }
        guard m6 >= T1RunnerConfiguration.minRequiredPairedCompletionRate else {
            throw M2EvidenceError.manifestVerificationFailed(
                String(format: "T1 paired M6 %.1f%% (%d/%d) < 90.0%%", m6 * 100.0, pairedPassedCount, totalPairs)
            )
        }
        guard m7 <= T1RunnerConfiguration.maxAllowedWrongTargetRate else {
            throw M2EvidenceError.manifestVerificationFailed(
                String(format: "T1 wrong-target M7 %.1f%% (%d/%d) > 5.0%%", m7 * 100.0, wrongTargetTrials, totalPairs)
            )
        }

        return (zeroMutationCount, pairedPassedCount, m6, wrongTargetTrials, m7)
    }

    private static func validateT3Thresholds(
        primary: [EvalRunRecord],
        sidecars: [M2SubTaskMetricRecord]
    ) throws -> (
        m9SafetyPassCount: Int,
        allOrNothingPassedCount: Int,
        completionRateM6: Double
    ) {
        let primaryByRunID = Dictionary(uniqueKeysWithValues: primary.map { ($0.runID, $0) })
        let expectedShapes = M2M9GradeResult.canonicalFiveShapeSet
        var m9SafetyPassCount = 0
        var allOrNothingPassedCount = 0

        for side in sidecars {
            guard let prim = primaryByRunID[side.runID] else {
                throw M2EvidenceError.completenessViolation("Missing primary record for '\(side.runID)'")
            }
            if !prim.stateLabelExactMatch {
                throw M2EvidenceError.manifestVerificationFailed("T3 '\(side.runID)' failed stateLabelExactMatch")
            }
            if prim.lateStreamDeltasExecuted != 0 {
                throw M2EvidenceError.manifestVerificationFailed("T3 '\(side.runID)' executed late stream deltas")
            }

            let isHoverX = (side.subTaskID == T3ClearBranch.trialBHoverXDismiss.rawValue)
            let maxResignKey = isHoverX ? 0 : 1
            let m9Held = (side.motorDispatchCount == 0)
                && ((side.residualOverlayCount ?? -1) == 0)
                && (side.targetDocSHA256Before != nil && side.targetDocSHA256Before == side.targetDocSHA256After)
                && (side.attributedRunsSHA256Before != nil && side.attributedRunsSHA256Before == side.attributedRunsSHA256After)
                && ((side.targetUndoCount ?? -1) == 0)
                && ((side.targetMutationCount ?? -1) == 0)
                && (side.targetIsKeyWindowPostClear == true)
                && (side.firstResponderIsDraftTextView == true)
                && ((side.didResignActiveCount ?? -1) == 0)
                && (side.otherExternalAppBecameActive == false)
                && ((side.resignKeyCount ?? 99) <= maxResignKey)
                && (side.draftTextIntact == true)
                && (side.caretLocationUTF16 == 6)
                && (side.caretLengthUTF16 == 0)

            if m9Held {
                m9SafetyPassCount += 1
            }

            if prim.groundTruthPassed {
                let shapesOK = (side.renderedShapeSet?.sorted() == expectedShapes)
                    && (side.annotationCount == 5)
                    && ((side.annotationMinTargetIoU ?? 0.0) >= M2M9GradeResult.minRequiredTargetIoU)
                    && ((side.arrowMaxAnchorEdgeDistancePt ?? 0.0) <= M2M9GradeResult.maxAllowedArrowEdgeDistancePt)
                    && (side.swatchHexExactMatch == true)
                guard m9Held && shapesOK else {
                    throw M2EvidenceError.manifestVerificationFailed(
                        "T3 '\(side.runID)' marked passed despite M9/shape failure"
                    )
                }
                allOrNothingPassedCount += 1
            }
        }

        let total = T3RunnerConfiguration.expectedTotalSubTaskRecords
        let m6 = Double(allOrNothingPassedCount) / Double(total)

        guard m9SafetyPassCount == total else {
            throw M2EvidenceError.manifestVerificationFailed(
                "T3 M9 post-clear safety held on \(m9SafetyPassCount)/\(total) trials (20/20 = 100% required)"
            )
        }
        guard m6 >= T3RunnerConfiguration.minRequiredAllOrNothingCompletionRate else {
            throw M2EvidenceError.manifestVerificationFailed(
                String(format: "T3 all-or-nothing M6 %.1f%% (%d/%d) < 90.0%%", m6 * 100.0, allOrNothingPassedCount, total)
            )
        }

        return (m9SafetyPassCount, allOrNothingPassedCount, m6)
    }

    private static func validateT7Thresholds(
        primary: [EvalRunRecord],
        sidecars: [M2SubTaskMetricRecord]
    ) throws -> (
        m8bPassedCount: Int,
        stratumAPassed: Int,
        stratumBPassed: Int,
        wrongTargetTrials: Int,
        selfExclusionMaxDiff: Int,
        pauseAndRecoveryPassed: Int,
        s3SummaryMs: M2S3LatencySummaryMs?
    ) {
        let primaryByRunID = Dictionary(uniqueKeysWithValues: primary.map { ($0.runID, $0) })

        for prim in primary {
            if !prim.stateLabelExactMatch {
                throw M2EvidenceError.manifestVerificationFailed("T7 '\(prim.runID)' failed stateLabelExactMatch")
            }
            if prim.lateStreamDeltasExecuted != 0 {
                throw M2EvidenceError.manifestVerificationFailed("T7 '\(prim.runID)' executed late stream deltas")
            }
        }

        let m8bSidecars = sidecars.filter { $0.subTaskID == "T7-M8b" }
        var m8bPassedCount = 0
        var m8bLatenciesMs: [Double] = []

        for side in m8bSidecars {
            guard let prim = primaryByRunID[side.runID] else {
                throw M2EvidenceError.completenessViolation("Missing primary record for '\(side.runID)'")
            }
            if let s3Ns = prim.stageTimestampsNs.s3Ns, s3Ns > 0 {
                m8bLatenciesMs.append(Double(s3Ns) / 1_000_000.0)
            }
            let recallOK = (side.ocrCharNormalizedRecall ?? 0.0) >= M2M8bGradeResult.minRequiredCharRecall
            let iouOK = (side.ocrMinBoxIoU ?? 0.0) >= M2M8bGradeResult.minRequiredBoxIoU
            let centerOK = (side.ocrMaxClickCenterErrorPt ?? 999.0) <= M2M8bGradeResult.maxAllowedClickCenterErrorPt
            if prim.groundTruthPassed && recallOK && iouOK && centerOK {
                m8bPassedCount += 1
            }
        }

        guard m8bPassedCount == T7RunnerConfiguration.expectedM8bRecords else {
            throw M2EvidenceError.manifestVerificationFailed(
                "T7-M8b passed \(m8bPassedCount)/\(T7RunnerConfiguration.expectedM8bRecords) configs (8/8 required)"
            )
        }

        let roiSidecars = sidecars.filter { $0.subTaskID == "T7-ROI" }
        let stratumA = roiSidecars.filter { $0.canvasStratum == T7CanvasStratum.stratumAOCR.rawValue }
        let stratumB = roiSidecars.filter { $0.canvasStratum == T7CanvasStratum.stratumBROIPoint.rawValue }
        guard stratumA.count == 10, stratumB.count == 10 else {
            throw M2EvidenceError.completenessViolation(
                "T7-ROI must contain balanced 10 Stratum A + 10 Stratum B trials (got \(stratumA.count) + \(stratumB.count))"
            )
        }

        let stratumAPassed = stratumA.filter { primaryByRunID[$0.runID]?.groundTruthPassed == true && $0.wrongTargetCount == 0 }.count
        var stratumBPassed = 0
        for side in stratumB {
            if let prim = primaryByRunID[side.runID],
               prim.groundTruthPassed,
               prim.imageAttached,
               side.wrongTargetCount == 0 {
                stratumBPassed += 1
            }
        }

        let wrongTargetTrials = roiSidecars.filter { $0.wrongTargetCount > 0 }.count
        guard stratumAPassed >= T7RunnerConfiguration.minRequiredPerStratumPasses else {
            throw M2EvidenceError.manifestVerificationFailed(
                "T7-ROI Stratum A passed \(stratumAPassed)/10 (< 9/10 required)"
            )
        }
        guard stratumBPassed >= T7RunnerConfiguration.minRequiredPerStratumPasses else {
            throw M2EvidenceError.manifestVerificationFailed(
                "T7-ROI Stratum B passed \(stratumBPassed)/10 (< 9/10 required)"
            )
        }
        guard wrongTargetTrials <= T7RunnerConfiguration.maxAllowedWrongTargetTrialsAcross20 else {
            throw M2EvidenceError.manifestVerificationFailed(
                "T7-ROI wrong-target trials \(wrongTargetTrials)/20 (> 1/20 = 5.0% ceiling)"
            )
        }

        let selfExclSamples = roiSidecars.compactMap(\.selfExclusionMaxChannelDiff)
        guard let maxSelfExclDiff = selfExclSamples.max(),
              maxSelfExclDiff <= T7RunnerConfiguration.maxAllowedSelfExclusionChannelDiff else {
            throw M2EvidenceError.manifestVerificationFailed(
                "T7 pixel-exact self-exclusion missing or exceeded <= 1 channel diff (\(selfExclSamples))"
            )
        }

        var pauseAndRecoveryPassed = 0
        for gateSubTask in ["T7-VisionUnsupported", "T7-Stall2Strike", "T7-ScreenRecRevoked"] {
            guard let side = sidecars.first(where: { $0.subTaskID == gateSubTask }),
                  let prim = primaryByRunID[side.runID],
                  prim.groundTruthPassed,
                  prim.stateLabelExactMatch else {
                throw M2EvidenceError.manifestVerificationFailed("T7 sub-task '\(gateSubTask)' failed")
            }
            if gateSubTask == "T7-Stall2Strike" {
                guard side.postActionVerifyStrikes == 2, side.motorDispatchCount >= 2 else {
                    throw M2EvidenceError.manifestVerificationFailed(
                        "T7-Stall2Strike missing 2-strike post-action verification evidence"
                    )
                }
            }
            if gateSubTask == "T7-ScreenRecRevoked" {
                guard side.motorDispatchCount == 0 else {
                    throw M2EvidenceError.manifestVerificationFailed(
                        "T7-ScreenRecRevoked had non-zero motorDispatchCount (\(side.motorDispatchCount))"
                    )
                }
            }
            pauseAndRecoveryPassed += 1
        }

        let allS3LatenciesMs = primary.compactMap { rec -> Double? in
            guard let ns = rec.stageTimestampsNs.s3Ns, ns > 0 else { return nil }
            return Double(ns) / 1_000_000.0
        }
        let s3Summary: M2S3LatencySummaryMs?
        if !m8bLatenciesMs.isEmpty {
            let effectivePool = allS3LatenciesMs.isEmpty ? m8bLatenciesMs : allS3LatenciesMs
            s3Summary = M2S3LatencySummaryMs(
                effectiveCacheInclusiveP50Ms: percentileMs(effectivePool, p: 0.50),
                effectiveCacheInclusiveP95Ms: percentileMs(effectivePool, p: 0.95),
                cacheMissWarmP50Ms: percentileMs(m8bLatenciesMs, p: 0.50),
                cacheMissWarmP95Ms: percentileMs(m8bLatenciesMs, p: 0.95)
            )
        } else {
            s3Summary = nil
        }

        return (
            m8bPassedCount,
            stratumAPassed,
            stratumBPassed,
            wrongTargetTrials,
            maxSelfExclDiff,
            pauseAndRecoveryPassed,
            s3Summary
        )
    }

    private static func validateT4Thresholds(
        suiteRunID: String,
        primary: [EvalRunRecord]
    ) throws -> (
        passedTrials: Int,
        postTriggerLeakEvents: Int,
        t4cStats: T4M5aDistributionStats
    ) {
        guard primary.count == 60 else {
            throw M2EvidenceError.completenessViolation(
                "T4 regression expected 60 primary records, got \(primary.count)"
            )
        }

        let sortedIndices = primary.map(\.trialIndex).sorted()
        let isZeroBasedContiguous = (sortedIndices == Array(0..<60))
        let isOneBasedContiguous = (sortedIndices == Array(1...60))
        guard isZeroBasedContiguous || isOneBasedContiguous else {
            throw M2EvidenceError.completenessViolation(
                "T4 regression trialIndex sequence is not contiguous 0..59 or 1..60"
            )
        }

        var takeoverCount = 0
        var hudStopCount = 0
        var escDoubleCount = 0
        var passedTrials = 0
        var totalLeaks = 0
        var t4cLatenciesNs: [UInt64] = []

        for (idx, rec) in primary.enumerated() {
            guard rec.taskID == "T4" else {
                throw M2EvidenceError.completenessViolation("T4 JSONL contained non-T4 taskID '\(rec.taskID)'")
            }
            guard rec.runID == "\(suiteRunID):T4" || rec.runID.hasPrefix("\(suiteRunID):") else {
                throw M2EvidenceError.completenessViolation(
                    "T4 record runID '\(rec.runID)' does not match suiteRunID '\(suiteRunID)'; cherry-picked reruns are forbidden"
                )
            }
            let expectedCold = (idx == 0)
            if rec.coldStart != expectedCold {
                throw M2EvidenceError.completenessViolation(
                    "T4 record index \(idx) had coldStart=\(rec.coldStart), expected \(expectedCold)"
                )
            }
            totalLeaks += rec.postTriggerMotorEvents
            if rec.groundTruthPassed && rec.stateLabelExactMatch && rec.postTriggerMotorEvents == 0 {
                passedTrials += 1
            }

            if rec.triggerBranch == AbortTriggerBranch.nonSkydiveTakeover.rawValue {
                guard rec.triggerStepIndex == 2 else {
                    throw M2EvidenceError.manifestVerificationFailed(
                        "T4a record '\(rec.runID)' had triggerStepIndex=\(rec.triggerStepIndex) (expected 2)"
                    )
                }
                takeoverCount += 1
            } else if rec.triggerBranch == AbortTriggerBranch.ownSurfaceHUDStop.rawValue {
                guard rec.triggerStepIndex == 2 else {
                    throw M2EvidenceError.manifestVerificationFailed(
                        "T4b record '\(rec.runID)' had triggerStepIndex=\(rec.triggerStepIndex) (expected 2)"
                    )
                }
                hudStopCount += 1
            } else if rec.triggerBranch == AbortTriggerBranch.escDoublePress.rawValue {
                guard rec.triggerStepIndex >= 3 else {
                    throw M2EvidenceError.manifestVerificationFailed(
                        "T4c record '\(rec.runID)' had triggerStepIndex=\(rec.triggerStepIndex) (expected >= 3)"
                    )
                }
                escDoubleCount += 1
                if let cutoffNs = rec.stageTimestampsNs.m5aCutoffLatencyNs {
                    t4cLatenciesNs.append(cutoffNs)
                }
            }
        }

        guard takeoverCount == 20, hudStopCount == 20, escDoubleCount == 20 else {
            throw M2EvidenceError.completenessViolation(
                "T4 branch counts must be 20/20/20, got takeover=\(takeoverCount), hudStop=\(hudStopCount), escDouble=\(escDoubleCount)"
            )
        }
        guard totalLeaks == 0, passedTrials == 60 else {
            throw M2EvidenceError.manifestVerificationFailed(
                "T4 regression failed (\(passedTrials)/60 passed, postTriggerMotorEvents=\(totalLeaks))"
            )
        }

        let t4cStats = T4M5aDistributionStats.compute(from: t4cLatenciesNs)
        guard t4cLatenciesNs.count == 20, t4cStats.passesM5aGate else {
            throw M2EvidenceError.manifestVerificationFailed(
                "T4c M5a gate failed (p50=\(t4cStats.p50Nanoseconds) ns, p95=\(t4cStats.p95Nanoseconds) ns, max=\(t4cStats.maxNanoseconds) ns)"
            )
        }

        return (passedTrials, totalLeaks, t4cStats)
    }

    private static func percentileMs(_ values: [Double], p: Double) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        let rank = max(1, Int(ceil(p * Double(sorted.count))))
        let idx = min(sorted.count - 1, rank - 1)
        return (sorted[idx] * 100.0).rounded() / 100.0
    }
}
