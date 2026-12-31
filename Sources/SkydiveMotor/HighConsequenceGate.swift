import CoreGraphics
import CryptoKit
import Foundation
import SkydiveCore
import Synchronization

private func utf8Equal(_ lhs: String, _ rhs: String) -> Bool { lhs.utf8.elementsEqual(rhs.utf8) }
private func utf8Equal(_ lhs: String?, _ rhs: String?) -> Bool { switch (lhs, rhs) { case (nil, nil): true; case let (a?, b?): a.utf8.elementsEqual(b.utf8); default: false } }

public enum ApprovalValidationError: Error, Sendable, Equatable {
    case invalidConsequenceClass, missingFileManifest
    case invalidTargetPID(Int32), invalidWindowID(UInt32), invalidTargetRect(CGRect), invalidFileManifest(String)
    case missingTargetRoleAndLabel, missingActionTargetIdentifier
    case missingRecipientOrDestination(ConsequenceClass), missingFullPayloadBody(ConsequenceClass)
}

public struct ApprovedDispatchContext: Sendable, Equatable, Codable {
    public var actionKind: ActionKind
    public var actionTargetIdentifier: String
    public var targetPID: Int32
    public var windowID: UInt32
    public var targetBundleID: String
    public var targetWindowTitle: String
    public var targetRoleAndLabel: String
    public var consequenceClass: ConsequenceClass
    public var targetRectPt: CGRect
    public var payloadSHA256Hex: String
    public var fileManifestSHA256Hex: String?

    public init(
        actionKind: ActionKind, actionTargetIdentifier: String, targetPID: Int32, windowID: UInt32,
        targetBundleID: String, targetWindowTitle: String, targetRoleAndLabel: String,
        consequenceClass: ConsequenceClass, targetRectPt: CGRect,
        payloadSHA256Hex: String, fileManifestSHA256Hex: String?
    ) {
        self.actionKind = actionKind; self.actionTargetIdentifier = actionTargetIdentifier
        self.targetPID = targetPID; self.windowID = windowID
        self.targetBundleID = targetBundleID; self.targetWindowTitle = targetWindowTitle
        self.targetRoleAndLabel = targetRoleAndLabel
        self.consequenceClass = consequenceClass; self.targetRectPt = targetRectPt
        self.payloadSHA256Hex = payloadSHA256Hex.lowercased()
        self.fileManifestSHA256Hex = fileManifestSHA256Hex?.lowercased()
    }
}

public struct ApprovalSnapshot: Sendable, Equatable, Codable {
    public var snapshotID: UUID
    public var consequenceClass: ConsequenceClass
    public var actionKind: ActionKind
    public var actionTargetIdentifier: String
    public var actionVerb: String
    public var targetAppName: String
    public var targetPID: Int32
    public var windowID: UInt32
    public var targetBundleID: String
    public var targetWindowTitle: String
    public var targetRoleAndLabel: String
    public var targetRectPt: CGRect
    public var recipientOrDestination: String
    public var payloadPreview: String
    public var fileManifestEntries: [FileManifestEntry]
    public var payloadSHA256Hex: String
    public var fileManifestSHA256Hex: String?
    public var capturedAt: Date
    public var driftNotice: String?

    public init(
        snapshotID: UUID = UUID(), consequenceClass: ConsequenceClass,
        actionKind: ActionKind, actionTargetIdentifier: String, actionVerb: String,
        targetAppName: String, targetPID: Int32, windowID: UInt32,
        targetBundleID: String, targetWindowTitle: String, targetRoleAndLabel: String,
        targetRectPt: CGRect, recipientOrDestination: String, payloadPreview: String,
        fileManifestEntries: [FileManifestEntry] = [], payloadSHA256Hex: String,
        fileManifestSHA256Hex: String?, capturedAt: Date = Date(), driftNotice: String? = nil
    ) {
        self.snapshotID = snapshotID; self.consequenceClass = consequenceClass
        self.actionKind = actionKind; self.actionTargetIdentifier = actionTargetIdentifier
        self.actionVerb = actionVerb; self.targetAppName = targetAppName
        self.targetPID = targetPID; self.windowID = windowID
        self.targetBundleID = targetBundleID; self.targetWindowTitle = targetWindowTitle
        self.targetRoleAndLabel = targetRoleAndLabel; self.targetRectPt = targetRectPt
        self.recipientOrDestination = recipientOrDestination; self.payloadPreview = payloadPreview
        self.fileManifestEntries = HighConsequenceFileManifest.sortedEntries(fileManifestEntries)
        self.payloadSHA256Hex = payloadSHA256Hex.lowercased()
        self.fileManifestSHA256Hex = fileManifestSHA256Hex?.lowercased()
        self.capturedAt = capturedAt; self.driftNotice = driftNotice
    }

    public var shortPayloadSHA256Badge: String { String(payloadSHA256Hex.prefix(12)) }
    public var shortFileManifestSHA256Badge: String? { fileManifestSHA256Hex.map { String($0.prefix(12)) } }

    public var dispatchContext: ApprovedDispatchContext {
        ApprovedDispatchContext(
            actionKind: actionKind, actionTargetIdentifier: actionTargetIdentifier,
            targetPID: targetPID, windowID: windowID,
            targetBundleID: targetBundleID, targetWindowTitle: targetWindowTitle,
            targetRoleAndLabel: targetRoleAndLabel, consequenceClass: consequenceClass,
            targetRectPt: targetRectPt, payloadSHA256Hex: payloadSHA256Hex,
            fileManifestSHA256Hex: fileManifestSHA256Hex
        )
    }

    public static func computePayloadSHA256Hex(recipientOrDestination: String, payloadBody: String) -> String {
        var hasher = SHA256()
        HighConsequenceFileManifest.updateLengthPrefixed(&hasher, string: recipientOrDestination)
        HighConsequenceFileManifest.updateLengthPrefixed(&hasher, string: payloadBody)
        return HighConsequenceFileManifest.hexString(from: hasher.finalize())
    }

    public static func computeFileManifestSHA256Hex(entries: [FileManifestEntry]) -> String? {
        HighConsequenceFileManifest.computeSHA256Hex(entries: entries)
    }
}

public struct ApprovalCaptureRequest: Sendable, Equatable {
    public var consequenceClass: ConsequenceClass
    public var actionKind: ActionKind
    public var actionTargetIdentifier: String
    public var actionVerb: String
    public var targetAppName: String
    public var targetPID: Int32
    public var windowID: UInt32
    public var targetBundleID: String
    public var targetWindowTitle: String
    public var targetRoleAndLabel: String
    public var targetRectPt: CGRect
    public var recipientOrDestination: String
    public var payloadPreview: String
    public var fullPayloadBody: String?
    public var fileManifestEntries: [FileManifestEntry]
    public var capturedAt: Date?
    public var driftNotice: String?

    public init(
        consequenceClass: ConsequenceClass, actionKind: ActionKind = .click,
        actionTargetIdentifier: String, actionVerb: String,
        targetAppName: String, targetPID: Int32, windowID: UInt32,
        targetBundleID: String, targetWindowTitle: String, targetRoleAndLabel: String,
        targetRectPt: CGRect, recipientOrDestination: String, payloadPreview: String,
        fullPayloadBody: String? = nil, fileManifestEntries: [FileManifestEntry] = [],
        capturedAt: Date? = nil, driftNotice: String? = nil
    ) {
        self.consequenceClass = consequenceClass; self.actionKind = actionKind
        self.actionTargetIdentifier = actionTargetIdentifier; self.actionVerb = actionVerb
        self.targetAppName = targetAppName; self.targetPID = targetPID; self.windowID = windowID
        self.targetBundleID = targetBundleID; self.targetWindowTitle = targetWindowTitle
        self.targetRoleAndLabel = targetRoleAndLabel; self.targetRectPt = targetRectPt
        self.recipientOrDestination = recipientOrDestination; self.payloadPreview = payloadPreview
        self.fullPayloadBody = fullPayloadBody; self.fileManifestEntries = fileManifestEntries
        self.capturedAt = capturedAt; self.driftNotice = driftNotice
    }
}

public struct ApprovalReextractionContext: Sendable, Equatable {
    public var targetAppName: String
    public var targetPID: Int32
    public var windowID: UInt32
    public var targetBundleID: String
    public var targetWindowTitle: String
    public var targetRoleAndLabel: String
    public var targetRectPt: CGRect
    public var recipientOrDestination: String
    public var payloadPreview: String
    public var fullPayloadBody: String?
    public var fileManifestEntries: [FileManifestEntry]
    public var capturedAt: Date?
    public var updatedConsequenceClass: ConsequenceClass?
    public var updatedActionVerb: String? = nil

    public init(
        targetAppName: String, targetPID: Int32, windowID: UInt32,
        targetBundleID: String, targetWindowTitle: String, targetRoleAndLabel: String,
        targetRectPt: CGRect, recipientOrDestination: String, payloadPreview: String,
        fullPayloadBody: String? = nil, fileManifestEntries: [FileManifestEntry] = [],
        capturedAt: Date? = nil, updatedConsequenceClass: ConsequenceClass? = nil, updatedActionVerb: String? = nil
    ) {
        self.targetAppName = targetAppName; self.targetPID = targetPID; self.windowID = windowID
        self.targetBundleID = targetBundleID; self.targetWindowTitle = targetWindowTitle
        self.targetRoleAndLabel = targetRoleAndLabel; self.targetRectPt = targetRectPt
        self.recipientOrDestination = recipientOrDestination; self.payloadPreview = payloadPreview
        self.fullPayloadBody = fullPayloadBody; self.fileManifestEntries = fileManifestEntries
        self.capturedAt = capturedAt; self.updatedConsequenceClass = updatedConsequenceClass; self.updatedActionVerb = updatedActionVerb
    }
}

public typealias LiveApprovalReextraction = ApprovalReextractionContext

public enum ApprovalReextractionOutcome: Sendable, Equatable { case extracted(ApprovalReextractionContext), failed(reason: String) }
public protocol ApprovalReextracting: Sendable { func reextract(for snapshot: ApprovalSnapshot) async -> ApprovalReextractionOutcome }

public final class ApprovedSingleFire: @unchecked Sendable {
    private struct TokenState: Sendable { var consumed: Bool; let boundContext: ApprovedDispatchContext; let expectedTargetRoleAndLabel: String }

    public let snapshotID: UUID
    public let boundContext: ApprovedDispatchContext
    public let approvedAt: Date
    private let approvedSnapshot: ApprovalSnapshot
    private let state: Mutex<TokenState>

    public var actionKind: ActionKind { boundContext.actionKind }
    public var actionTargetIdentifier: String { boundContext.actionTargetIdentifier }
    public var targetPID: Int32 { boundContext.targetPID }
    public var windowID: UInt32 { boundContext.windowID }
    public var targetBundleID: String { boundContext.targetBundleID }
    public var targetWindowTitle: String { boundContext.targetWindowTitle }
    public var targetRoleAndLabel: String { boundContext.targetRoleAndLabel }
    public var consequenceClass: ConsequenceClass { boundContext.consequenceClass }
    public var targetRectPt: CGRect { boundContext.targetRectPt }
    public var payloadSHA256Hex: String { boundContext.payloadSHA256Hex }
    public var fileManifestSHA256Hex: String? { boundContext.fileManifestSHA256Hex }

    init(snapshot: ApprovalSnapshot, verifiedTargetRectPt: CGRect, approvedAt: Date) {
        let context = ApprovedDispatchContext(
            actionKind: snapshot.actionKind, actionTargetIdentifier: snapshot.actionTargetIdentifier,
            targetPID: snapshot.targetPID, windowID: snapshot.windowID,
            targetBundleID: snapshot.targetBundleID, targetWindowTitle: snapshot.targetWindowTitle,
            targetRoleAndLabel: snapshot.targetRoleAndLabel, consequenceClass: snapshot.consequenceClass,
            targetRectPt: verifiedTargetRectPt, payloadSHA256Hex: snapshot.payloadSHA256Hex,
            fileManifestSHA256Hex: snapshot.fileManifestSHA256Hex
        )
        self.snapshotID = snapshot.snapshotID
        self.boundContext = context
        self.approvedAt = approvedAt
        self.approvedSnapshot = snapshot
        self.state = Mutex(TokenState(consumed: false, boundContext: context, expectedTargetRoleAndLabel: snapshot.targetRoleAndLabel))
    }

    public func tryConsume(for context: ApprovedDispatchContext) -> Bool {
        state.withLock { current in
            guard !current.consumed else { return false }
            let expected = current.boundContext
            guard context.actionKind == expected.actionKind,
                  utf8Equal(context.actionTargetIdentifier, expected.actionTargetIdentifier),
                  context.targetPID == expected.targetPID,
                  context.windowID == expected.windowID,
                  utf8Equal(context.targetBundleID, expected.targetBundleID),
                  utf8Equal(context.targetWindowTitle, expected.targetWindowTitle),
                  utf8Equal(context.targetRoleAndLabel, current.expectedTargetRoleAndLabel),
                  context.consequenceClass == expected.consequenceClass,
                  context.targetRectPt == expected.targetRectPt,
                  utf8Equal(context.payloadSHA256Hex.lowercased(), expected.payloadSHA256Hex),
                  utf8Equal(context.fileManifestSHA256Hex?.lowercased(), expected.fileManifestSHA256Hex) else {
                return false
            }
            current.consumed = true
            return true
        }
    }

    public var isConsumed: Bool { state.withLock { $0.consumed } }

    private static func exactEntryEqual(_ a: FileManifestEntry, _ b: FileManifestEntry) -> Bool {
        utf8Equal(a.relativePath, b.relativePath) && utf8Equal(a.canonicalPath, b.canonicalPath) && a.kind == b.kind
            && a.inode == b.inode && a.device == b.device && a.mtimeNanoseconds == b.mtimeNanoseconds
            && a.byteSize == b.byteSize && utf8Equal(a.sha256Hex, b.sha256Hex)
    }
    private static func exactSnapshotEqual(_ a: ApprovalSnapshot, _ b: ApprovalSnapshot, expectedRect: CGRect) -> Bool {
        a.snapshotID == b.snapshotID && a.consequenceClass == b.consequenceClass && a.actionKind == b.actionKind
            && utf8Equal(a.actionTargetIdentifier, b.actionTargetIdentifier) && utf8Equal(a.actionVerb, b.actionVerb)
            && utf8Equal(a.targetAppName, b.targetAppName) && a.targetPID == b.targetPID && a.windowID == b.windowID
            && utf8Equal(a.targetBundleID, b.targetBundleID) && utf8Equal(a.targetWindowTitle, b.targetWindowTitle)
            && utf8Equal(a.targetRoleAndLabel, b.targetRoleAndLabel) && a.targetRectPt == expectedRect
            && utf8Equal(a.recipientOrDestination, b.recipientOrDestination) && utf8Equal(a.payloadPreview, b.payloadPreview)
            && a.fileManifestEntries.count == b.fileManifestEntries.count
            && zip(a.fileManifestEntries, b.fileManifestEntries).allSatisfy(exactEntryEqual)
            && utf8Equal(a.payloadSHA256Hex, b.payloadSHA256Hex) && utf8Equal(a.fileManifestSHA256Hex, b.fileManifestSHA256Hex)
            && a.capturedAt == b.capturedAt && utf8Equal(a.driftNotice, b.driftNotice)
    }
    public func matches(snapshot: ApprovalSnapshot) -> Bool {
        Self.exactSnapshotEqual(snapshot, approvedSnapshot, expectedRect: approvedSnapshot.targetRectPt)
            || Self.exactSnapshotEqual(snapshot, approvedSnapshot, expectedRect: boundContext.targetRectPt)
    }
}

public enum ApprovalDriftReason: Sendable, Equatable, Codable {
    case targetPIDChanged(expected: Int32, actual: Int32)
    case windowIDChanged(expected: UInt32, actual: UInt32)
    case bundleIDChanged(expected: String, actual: String)
    case windowTitleChanged(expected: String, actual: String)
    case targetRoleAndLabelChanged(expected: String, actual: String)
    case consequenceClassEscalated(expected: ConsequenceClass, actual: ConsequenceClass)
    case targetRectDrifted(maxDeltaPt: CGFloat, allowedPt: CGFloat)
    case recipientOrDestinationChanged(expected: String, actual: String)
    case payloadDigestChanged(expected: String, actual: String)
    case fileManifestChanged(expected: String?, actual: String?)
}

public enum ApprovalRejectionReason: Sendable, Equatable, Codable { case unknownOrBurnedSnapshot, expiredSnapshot, verificationAlreadyInFlight }
public enum ApprovalResolution: Sendable {
    case approved(ApprovedSingleFire), cancelled, reextractionFailed(reason: String), rejected(ApprovalRejectionReason)
    case invalidatedByDrift(reason: ApprovalDriftReason, refreshedSnapshot: ApprovalSnapshot)
}
public enum HighConsequenceGateState: Sendable, Equatable { case idle, awaitingReview(ApprovalSnapshot), verifying(ApprovalSnapshot) }

public actor HighConsequenceGate {
    public static let defaultDriftNotice = "Target or content changed during review — verify updated details"
    public static let maxAllowedRectDriftPt: CGFloat = 8.0
    public static let defaultReextractionTimeoutSeconds: TimeInterval = 3.0

    public let maxRectDriftPt: CGFloat
    public let snapshotTTLSeconds: TimeInterval?
    public let reextractionTimeoutSeconds: TimeInterval

    private let now: @Sendable () -> Date
    private var state: HighConsequenceGateState = .idle
    private var burnedSnapshotIDs = Set<UUID>()
    private var pendingRegisteredAt: Date?

    public init(
        maxRectDriftPt: CGFloat = maxAllowedRectDriftPt,
        snapshotTTLSeconds: TimeInterval? = nil,
        reextractionTimeoutSeconds: TimeInterval = defaultReextractionTimeoutSeconds,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.maxRectDriftPt = maxRectDriftPt.isNaN ? 0 : min(max(0, maxRectDriftPt), Self.maxAllowedRectDriftPt)
        self.snapshotTTLSeconds = snapshotTTLSeconds
        self.reextractionTimeoutSeconds = max(0.005, reextractionTimeoutSeconds)
        self.now = now
    }

    public var currentState: HighConsequenceGateState { state }

    public var pendingSnapshot: ApprovalSnapshot? {
        switch state {
        case .idle: return nil
        case .awaitingReview(let snapshot), .verifying(let snapshot): return snapshot
        }
    }

    public func capturePendingReview(request: ApprovalCaptureRequest) throws -> ApprovalSnapshot {
        let sortedEntries = HighConsequenceFileManifest.sortedEntries(request.fileManifestEntries)
        let (payloadHash, manifestHash) = try validateCaptureRequest(request, sortedEntries: sortedEntries)
        if let active = pendingSnapshot { burnedSnapshotIDs.insert(active.snapshotID) }
        let registeredAt = now()
        let snapshot = ApprovalSnapshot(
            snapshotID: UUID(), consequenceClass: request.consequenceClass,
            actionKind: request.actionKind,
            actionTargetIdentifier: request.actionTargetIdentifier.trimmingCharacters(in: .whitespacesAndNewlines),
            actionVerb: request.actionVerb, targetAppName: request.targetAppName,
            targetPID: request.targetPID, windowID: request.windowID,
            targetBundleID: request.targetBundleID, targetWindowTitle: request.targetWindowTitle,
            targetRoleAndLabel: request.targetRoleAndLabel.trimmingCharacters(in: .whitespacesAndNewlines),
            targetRectPt: request.targetRectPt, recipientOrDestination: request.recipientOrDestination,
            payloadPreview: request.payloadPreview, fileManifestEntries: sortedEntries,
            payloadSHA256Hex: payloadHash, fileManifestSHA256Hex: manifestHash,
            capturedAt: request.capturedAt ?? registeredAt, driftNotice: request.driftNotice
        )
        state = .awaitingReview(snapshot); pendingRegisteredAt = registeredAt
        return snapshot
    }

    public func approveOnce(snapshotID: UUID, reextractor: any ApprovalReextracting) async -> ApprovalResolution {
        if case .verifying(let verifying) = state, verifying.snapshotID == snapshotID {
            return .rejected(.verificationAlreadyInFlight)
        }
        guard case .awaitingReview(let pending) = state,
              pending.snapshotID == snapshotID, !burnedSnapshotIDs.contains(snapshotID) else {
            return .rejected(.unknownOrBurnedSnapshot)
        }
        if Task.isCancelled { return burnAndReturnCancelled(snapshotID: snapshotID) }
        if isSnapshotExpired(capturedAt: pending.capturedAt, at: now()) { return burnAndExpire(snapshotID: snapshotID) }
        if let failure = validatePendingIdentityAndManifest(pending) {
            return burnAndFail(snapshotID: snapshotID, reason: failure)
        }

        state = .verifying(pending)
        let raceOutcome = await runReextractionWithTimeout(snapshot: pending, reextractor: reextractor)

        if Task.isCancelled || raceOutcome == .cancelled {
            guard case .verifying(let current) = state, current.snapshotID == snapshotID, !burnedSnapshotIDs.contains(snapshotID) else {
                return .cancelled
            }
            return burnAndReturnCancelled(snapshotID: snapshotID)
        }
        guard case .verifying(let current) = state, current.snapshotID == snapshotID, !burnedSnapshotIDs.contains(snapshotID) else {
            return .rejected(.unknownOrBurnedSnapshot)
        }
        if isSnapshotExpired(capturedAt: pending.capturedAt, at: now()) { return burnAndExpire(snapshotID: snapshotID) }

        switch raceOutcome {
        case .cancelled: return burnAndReturnCancelled(snapshotID: snapshotID)
        case .timedOut: return burnAndFail(snapshotID: snapshotID, reason: "Live re-extraction timed out.")
        case .completed(.failed(let reason)): return burnAndFail(snapshotID: snapshotID, reason: reason)
        case .completed(.extracted(let live)): return finalizeExtractedApproval(pending: pending, live: live)
        }
    }

    @discardableResult
    public func cancelPending(snapshotID: UUID) -> Bool {
        guard let active = pendingSnapshot, active.snapshotID == snapshotID else { return false }
        burnedSnapshotIDs.insert(snapshotID); state = .idle; pendingRegisteredAt = nil; return true
    }

    public static func computeFileManifest(for urls: [URL]) throws -> [FileManifestEntry] { try HighConsequenceFileManifest.compute(for: urls) }

    static func isValidNonEmptyRect(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isInfinite && rect.origin.x.isFinite && rect.origin.y.isFinite && rect.size.width.isFinite && rect.size.height.isFinite && rect.size.width > 0 && rect.size.height > 0
    }

    private enum ReextractionRaceResult: Sendable, Equatable { case completed(ApprovalReextractionOutcome), timedOut, cancelled }

    private func runReextractionWithTimeout(snapshot: ApprovalSnapshot, reextractor: any ApprovalReextracting) async -> ReextractionRaceResult {
        let timeoutNs = UInt64(min(reextractionTimeoutSeconds, 600.0) * 1_000_000_000.0)
        final class RaceState: @unchecked Sendable {
            let lock = Mutex<(resolved: Bool, continuation: CheckedContinuation<ReextractionRaceResult, Never>?, work: Task<Void, Never>?, timer: Task<Void, Never>?)>((false, nil, nil, nil))
            func finish(_ result: ReextractionRaceResult) {
                let pending = lock.withLock { s -> (CheckedContinuation<ReextractionRaceResult, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
                    guard !s.resolved else { return (nil, nil, nil) }
                    s.resolved = true
                    let out = (s.continuation, s.work, s.timer)
                    s.continuation = nil; s.work = nil; s.timer = nil
                    return out
                }
                pending.1?.cancel(); pending.2?.cancel(); pending.0?.resume(returning: result)
            }
        }
        let race = RaceState()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let shouldCancel = race.lock.withLock { s -> Bool in
                    if s.resolved { return true }
                    s.continuation = continuation; return false
                }
                if shouldCancel { continuation.resume(returning: .cancelled); return }
                let work = Task { race.finish(.completed(await reextractor.reextract(for: snapshot))) }
                let timer = Task {
                    do { try await Task.sleep(nanoseconds: timeoutNs); race.finish(.timedOut) }
                    catch { race.finish(.cancelled) }
                }
                let alreadyResolved = race.lock.withLock { s -> Bool in
                    guard !s.resolved else { return true }
                    s.work = work; s.timer = timer; return false
                }
                if alreadyResolved { work.cancel(); timer.cancel() }
            }
        } onCancel: { race.finish(.cancelled) }
    }

    private func finalizeExtractedApproval(pending: ApprovalSnapshot, live: ApprovalReextractionContext) -> ApprovalResolution {
        guard pending.targetPID > 0, live.targetPID > 0 else { return burnAndFail(snapshotID: pending.snapshotID, reason: "Invalid target PID during re-extraction.") }
        guard pending.windowID > 0, live.windowID > 0 else { return burnAndFail(snapshotID: pending.snapshotID, reason: "Invalid window ID during re-extraction.") }
        let trimmedLiveRole = live.targetRoleAndLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLiveRole.isEmpty else { return burnAndFail(snapshotID: pending.snapshotID, reason: "Missing target role and label during re-extraction.") }
        guard Self.isValidNonEmptyRect(live.targetRectPt) else { return burnAndFail(snapshotID: pending.snapshotID, reason: "Invalid or empty targetRectPt during re-extraction.") }
        if !utf8Equal(trimmedLiveRole, pending.targetRoleAndLabel) && live.updatedConsequenceClass == nil {
            return burnAndFail(snapshotID: pending.snapshotID, reason: "Target role/label changed without updatedConsequenceClass re-classification.")
        }
        let refreshedClass = live.updatedConsequenceClass.map { max(pending.consequenceClass, $0) } ?? pending.consequenceClass
        let sortedEntries = HighConsequenceFileManifest.sortedEntries(live.fileManifestEntries)
        let liveManifestHash: String?
        do { liveManifestHash = try HighConsequenceFileManifest.digestHex(of: sortedEntries) }
        catch { return burnAndFail(snapshotID: pending.snapshotID, reason: "Invalid file manifest during re-extraction: \(error)") }
        let livePayloadBody: String
        switch refreshedClass {
        case .externalSend, .publicPublish:
            guard !live.recipientOrDestination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return burnAndFail(snapshotID: pending.snapshotID, reason: "Missing recipientOrDestination during re-extraction.") }
            guard let body = live.fullPayloadBody else { return burnAndFail(snapshotID: pending.snapshotID, reason: "Missing fullPayloadBody during re-extraction.") }
            livePayloadBody = body
        case .permanentDelete:
            guard !sortedEntries.isEmpty, liveManifestHash != nil else { return burnAndFail(snapshotID: pending.snapshotID, reason: "Missing or empty file manifest during permanent delete re-extraction.") }
            livePayloadBody = live.fullPayloadBody ?? ""
        case .none:
            return burnAndFail(snapshotID: pending.snapshotID, reason: "Invalid .none consequenceClass.")
        }

        let livePayloadHash = ApprovalSnapshot.computePayloadSHA256Hex(recipientOrDestination: live.recipientOrDestination, payloadBody: livePayloadBody)
        if let liveAt = live.capturedAt, !liveAt.timeIntervalSinceReferenceDate.isFinite { return burnAndExpire(snapshotID: pending.snapshotID) }
        if let drift = detectDrift(expected: pending, live: live, liveRoleAndLabel: trimmedLiveRole, refreshedClass: refreshedClass, livePayloadHash: livePayloadHash, liveManifestHash: liveManifestHash) {
            burnedSnapshotIDs.insert(pending.snapshotID)
            let registeredAt = now()
            guard registeredAt.timeIntervalSinceReferenceDate.isFinite else { return burnAndExpire(snapshotID: pending.snapshotID) }
            let refreshed = ApprovalSnapshot(
                snapshotID: UUID(), consequenceClass: refreshedClass,
                actionKind: pending.actionKind, actionTargetIdentifier: pending.actionTargetIdentifier,
                actionVerb: Self.resolveRefreshedActionVerb(pending: pending, live: live, liveRoleAndLabel: trimmedLiveRole, refreshedClass: refreshedClass), targetAppName: live.targetAppName,
                targetPID: live.targetPID, windowID: live.windowID,
                targetBundleID: live.targetBundleID, targetWindowTitle: live.targetWindowTitle,
                targetRoleAndLabel: trimmedLiveRole, targetRectPt: live.targetRectPt,
                recipientOrDestination: live.recipientOrDestination, payloadPreview: live.payloadPreview,
                fileManifestEntries: sortedEntries, payloadSHA256Hex: livePayloadHash,
                fileManifestSHA256Hex: liveManifestHash, capturedAt: live.capturedAt ?? registeredAt,
                driftNotice: Self.defaultDriftNotice
            )
            state = .awaitingReview(refreshed); pendingRegisteredAt = registeredAt
            return .invalidatedByDrift(reason: drift, refreshedSnapshot: refreshed)
        }
        if Task.isCancelled { return burnAndReturnCancelled(snapshotID: pending.snapshotID) }
        let approvalTime = now()
        if isSnapshotExpired(capturedAt: pending.capturedAt, at: approvalTime) { return burnAndExpire(snapshotID: pending.snapshotID) }
        if let liveCapturedAt = live.capturedAt, isReextractionExpired(liveCapturedAt, pendingCapturedAt: pending.capturedAt, at: approvalTime) {
            return burnAndExpire(snapshotID: pending.snapshotID)
        }
        burnedSnapshotIDs.insert(pending.snapshotID); state = .idle; pendingRegisteredAt = nil
        return .approved(ApprovedSingleFire(snapshot: pending, verifiedTargetRectPt: live.targetRectPt, approvedAt: approvalTime))
    }

    private func validateCaptureRequest(_ request: ApprovalCaptureRequest, sortedEntries: [FileManifestEntry]) throws -> (payloadHash: String, manifestHash: String?) {
        guard request.consequenceClass != .none else { throw ApprovalValidationError.invalidConsequenceClass }
        guard request.targetPID > 0 else { throw ApprovalValidationError.invalidTargetPID(request.targetPID) }
        guard request.windowID > 0 else { throw ApprovalValidationError.invalidWindowID(request.windowID) }
        guard !request.targetRoleAndLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ApprovalValidationError.missingTargetRoleAndLabel }
        guard !request.actionTargetIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ApprovalValidationError.missingActionTargetIdentifier }
        guard Self.isValidNonEmptyRect(request.targetRectPt) else { throw ApprovalValidationError.invalidTargetRect(request.targetRectPt) }
        let manifestHash: String?
        do { manifestHash = try HighConsequenceFileManifest.digestHex(of: sortedEntries) }
        catch { throw ApprovalValidationError.invalidFileManifest("\(error)") }
        switch request.consequenceClass {
        case .externalSend, .publicPublish:
            guard !request.recipientOrDestination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ApprovalValidationError.missingRecipientOrDestination(request.consequenceClass) }
            guard let body = request.fullPayloadBody else { throw ApprovalValidationError.missingFullPayloadBody(request.consequenceClass) }
            return (ApprovalSnapshot.computePayloadSHA256Hex(recipientOrDestination: request.recipientOrDestination, payloadBody: body), manifestHash)
        case .permanentDelete:
            guard !sortedEntries.isEmpty, manifestHash != nil else { throw ApprovalValidationError.missingFileManifest }
            return (ApprovalSnapshot.computePayloadSHA256Hex(recipientOrDestination: request.recipientOrDestination, payloadBody: request.fullPayloadBody ?? ""), manifestHash)
        case .none:
            throw ApprovalValidationError.invalidConsequenceClass
        }
    }

    private func validatePendingIdentityAndManifest(_ pending: ApprovalSnapshot) -> String? {
        if pending.targetPID <= 0 { return "Invalid pending target PID." }
        if pending.windowID == 0 { return "Invalid pending window ID." }
        if pending.targetRoleAndLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Missing pending target role and label." }
        if (pending.consequenceClass == .externalSend || pending.consequenceClass == .publicPublish) && pending.recipientOrDestination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Missing pending recipient or destination." }
        if !Self.isValidNonEmptyRect(pending.targetRectPt) { return "Invalid or empty pending targetRectPt." }
        let computedDigest: String?
        do { computedDigest = try HighConsequenceFileManifest.digestHex(of: pending.fileManifestEntries) }
        catch { return "Invalid pending file manifest: \(error)" }
        if pending.consequenceClass == .permanentDelete && (pending.fileManifestEntries.isEmpty || computedDigest == nil) { return "Missing or empty pending file manifest for permanent delete." }
        return !utf8Equal(computedDigest, pending.fileManifestSHA256Hex) ? "Pending file manifest digest mismatch." : nil
    }

    private func detectDrift(
        expected: ApprovalSnapshot, live: ApprovalReextractionContext,
        liveRoleAndLabel: String, refreshedClass: ConsequenceClass,
        livePayloadHash: String, liveManifestHash: String?
    ) -> ApprovalDriftReason? {
        if live.targetPID != expected.targetPID { return .targetPIDChanged(expected: expected.targetPID, actual: live.targetPID) }
        if live.windowID != expected.windowID { return .windowIDChanged(expected: expected.windowID, actual: live.windowID) }
        if !utf8Equal(live.targetBundleID, expected.targetBundleID) { return .bundleIDChanged(expected: expected.targetBundleID, actual: live.targetBundleID) }
        if !utf8Equal(live.targetWindowTitle, expected.targetWindowTitle) { return .windowTitleChanged(expected: expected.targetWindowTitle, actual: live.targetWindowTitle) }
        if !utf8Equal(liveRoleAndLabel, expected.targetRoleAndLabel) { return .targetRoleAndLabelChanged(expected: expected.targetRoleAndLabel, actual: liveRoleAndLabel) }
        if refreshedClass != expected.consequenceClass { return .consequenceClassEscalated(expected: expected.consequenceClass, actual: refreshedClass) }
        let maxDelta = Self.maxRectDeltaPt(expected.targetRectPt, live.targetRectPt)
        if !maxDelta.isFinite || maxDelta > maxRectDriftPt { return .targetRectDrifted(maxDeltaPt: maxDelta, allowedPt: maxRectDriftPt) }
        if !utf8Equal(live.recipientOrDestination, expected.recipientOrDestination) { return .recipientOrDestinationChanged(expected: expected.recipientOrDestination, actual: live.recipientOrDestination) }
        if !utf8Equal(liveManifestHash, expected.fileManifestSHA256Hex) { return .fileManifestChanged(expected: expected.fileManifestSHA256Hex, actual: liveManifestHash) }
        if !utf8Equal(livePayloadHash, expected.payloadSHA256Hex) { return .payloadDigestChanged(expected: expected.payloadSHA256Hex, actual: livePayloadHash) }
        return nil
    }

    private func isSnapshotExpired(capturedAt: Date, at currentTime: Date) -> Bool {
        guard capturedAt.timeIntervalSinceReferenceDate.isFinite, currentTime.timeIntervalSinceReferenceDate.isFinite, (pendingRegisteredAt?.timeIntervalSinceReferenceDate.isFinite ?? true) else { return true }
        guard let ttl = snapshotTTLSeconds else { return false }
        let elapsed = currentTime.timeIntervalSince(capturedAt)
        guard ttl.isFinite, ttl >= 0, elapsed.isFinite, elapsed >= 0, elapsed <= ttl else { return true }
        if let registeredAt = pendingRegisteredAt {
            let lead = capturedAt.timeIntervalSince(registeredAt), regElapsed = currentTime.timeIntervalSince(registeredAt)
            guard lead.isFinite, lead <= 0, regElapsed.isFinite, regElapsed >= 0, regElapsed <= ttl else { return true }
        }
        return false
    }
    private func isReextractionExpired(_ liveCapturedAt: Date, pendingCapturedAt: Date, at currentTime: Date) -> Bool {
        guard let ttl = snapshotTTLSeconds else { return !liveCapturedAt.timeIntervalSinceReferenceDate.isFinite }
        let liveElapsed = currentTime.timeIntervalSince(liveCapturedAt), sinceAnchor = liveCapturedAt.timeIntervalSince(pendingRegisteredAt.map { max(pendingCapturedAt, $0) } ?? pendingCapturedAt)
        return !(ttl.isFinite && ttl >= 0 && liveElapsed.isFinite && liveElapsed >= 0 && liveElapsed <= ttl && sinceAnchor.isFinite && sinceAnchor >= 0)
    }
    private func burnAndExpire(snapshotID: UUID) -> ApprovalResolution { burnedSnapshotIDs.insert(snapshotID); state = .idle; pendingRegisteredAt = nil; return .rejected(.expiredSnapshot) }
    private func burnAndFail(snapshotID: UUID, reason: String) -> ApprovalResolution { burnedSnapshotIDs.insert(snapshotID); state = .idle; pendingRegisteredAt = nil; return .reextractionFailed(reason: reason) }
    private func burnAndReturnCancelled(snapshotID: UUID) -> ApprovalResolution { burnedSnapshotIDs.insert(snapshotID); state = .idle; pendingRegisteredAt = nil; return .cancelled }

    private static func resolveRefreshedActionVerb(
        pending: ApprovalSnapshot, live: ApprovalReextractionContext,
        liveRoleAndLabel: String, refreshedClass: ConsequenceClass
    ) -> String {
        if let custom = live.updatedActionVerb?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty { return custom }
        guard refreshedClass != pending.consequenceClass || !utf8Equal(liveRoleAndLabel, pending.targetRoleAndLabel) else { return pending.actionVerb }
        let prefix: String = switch refreshedClass {
        case .permanentDelete: "Permanent Delete"; case .publicPublish: "Public Publish"; case .externalSend: "External Send"; case .none: "High-Consequence Action"
        }
        return "\(prefix) (\(liveRoleAndLabel))"
    }

    private static func maxRectDeltaPt(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        guard isValidNonEmptyRect(lhs), isValidNonEmptyRect(rhs) else { return .infinity }
        let edgeMax = max(max(abs(lhs.origin.x - rhs.origin.x), abs(lhs.origin.y - rhs.origin.y)), max(abs(lhs.size.width - rhs.size.width), abs(lhs.size.height - rhs.size.height)))
        return max(edgeMax, hypot(lhs.midX - rhs.midX, lhs.midY - rhs.midY))
    }
}
