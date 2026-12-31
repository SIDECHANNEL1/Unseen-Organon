import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
@testable import SkydiveMotor
import Synchronization
import XCTest

private actor StubReextractor: ApprovalReextracting {
    private let outcome: ApprovalReextractionOutcome
    private let delayNanoseconds: UInt64
    private let onStart: (@Sendable () async -> Void)?
    private(set) var callCount: Int = 0

    init(
        outcome: ApprovalReextractionOutcome,
        delayNanoseconds: UInt64 = 0,
        onStart: (@Sendable () async -> Void)? = nil
    ) {
        self.outcome = outcome
        self.delayNanoseconds = delayNanoseconds
        self.onStart = onStart
    }

    func reextract(for snapshot: ApprovalSnapshot) async -> ApprovalReextractionOutcome {
        callCount += 1
        if let onStart { await onStart() }
        if delayNanoseconds > 0 { try? await Task.sleep(nanoseconds: delayNanoseconds) }
        return outcome
    }
}

private final class LoopbackHTTPPostServer: @unchecked Sendable {
    private struct State: Sendable {
        var postCount: Int = 0
        var bodies: [String] = []
        var stopRequested: Bool = false
    }

    private let listenFD: Int32
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "skydive.test.loopback-http")
    let port: UInt16
    var url: URL { URL(string: "http://127.0.0.1:\(port)/submit")! }
    var postCount: Int { state.withLock { $0.postCount } }
    var receivedBodies: [String] { state.withLock { $0.bodies } }

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 8) == 0 else { Darwin.close(fd); throw POSIXError(.EADDRINUSE) }
        var actual = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &actualLen) }
        }
        guard got == 0 else { Darwin.close(fd); throw POSIXError(.EIO) }
        self.listenFD = fd
        self.port = UInt16(bigEndian: actual.sin_port)
        queue.async { [weak self] in self?.acceptLoop() }
    }

    func stop() {
        let shouldClose = state.withLock { s -> Bool in
            if s.stopRequested { return false }
            s.stopRequested = true
            return true
        }
        if shouldClose { Darwin.shutdown(listenFD, SHUT_RDWR); Darwin.close(listenFD) }
    }

    deinit { stop() }

    private func acceptLoop() {
        while !state.withLock({ $0.stopRequested }) {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 { continue }
            var buf = [UInt8](repeating: 0, count: 8192)
            let count = Darwin.read(clientFD, &buf, buf.count)
            if count > 0 {
                let raw = String(decoding: buf[0..<count], as: UTF8.self)
                if raw.hasPrefix("POST ") {
                    let body = raw.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n")
                    state.withLock { s in s.postCount += 1; s.bodies.append(body) }
                }
            }
            let reply = Array("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK".utf8)
            _ = reply.withUnsafeBytes { Darwin.write(clientFD, $0.baseAddress, $0.count) }
            Darwin.close(clientFD)
        }
    }
}

final class HighConsequenceGateTests: XCTestCase {
    private let defaultRect = CGRect(x: 100, y: 100, width: 88, height: 32)

    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeRequest(
        consequenceClass: ConsequenceClass = .externalSend,
        actionKind: ActionKind = .click,
        actionTargetIdentifier: String = "#send-btn",
        actionVerb: String = "Send Email",
        targetAppName: String = "Mail",
        targetPID: Int32 = 4242,
        windowID: UInt32 = 9001,
        targetBundleID: String = "com.apple.mail",
        targetWindowTitle: String = "Q4 Report",
        targetRoleAndLabel: String = "AXButton:Send",
        targetRectPt: CGRect? = nil,
        recipientOrDestination: String = "alice@example.test",
        payloadPreview: String = "Quarterly summary",
        fullPayloadBody: String? = "Quarterly summary v1 full body",
        fileManifestEntries: [FileManifestEntry] = []
    ) -> ApprovalCaptureRequest {
        ApprovalCaptureRequest(
            consequenceClass: consequenceClass, actionKind: actionKind,
            actionTargetIdentifier: actionTargetIdentifier, actionVerb: actionVerb,
            targetAppName: targetAppName, targetPID: targetPID, windowID: windowID,
            targetBundleID: targetBundleID, targetWindowTitle: targetWindowTitle,
            targetRoleAndLabel: targetRoleAndLabel, targetRectPt: targetRectPt ?? defaultRect,
            recipientOrDestination: recipientOrDestination, payloadPreview: payloadPreview,
            fullPayloadBody: fullPayloadBody, fileManifestEntries: fileManifestEntries
        )
    }

    private func makeReextraction(
        targetAppName: String = "Mail",
        targetPID: Int32 = 4242,
        windowID: UInt32 = 9001,
        targetBundleID: String = "com.apple.mail",
        targetWindowTitle: String = "Q4 Report",
        targetRoleAndLabel: String = "AXButton:Send",
        targetRectPt: CGRect? = nil,
        recipientOrDestination: String = "alice@example.test",
        payloadPreview: String = "Quarterly summary",
        fullPayloadBody: String? = "Quarterly summary v1 full body",
        fileManifestEntries: [FileManifestEntry] = [],
        updatedConsequenceClass: ConsequenceClass? = nil,
        updatedActionVerb: String? = nil
    ) -> ApprovalReextractionContext {
        ApprovalReextractionContext(
            targetAppName: targetAppName, targetPID: targetPID, windowID: windowID,
            targetBundleID: targetBundleID, targetWindowTitle: targetWindowTitle,
            targetRoleAndLabel: targetRoleAndLabel, targetRectPt: targetRectPt ?? defaultRect,
            recipientOrDestination: recipientOrDestination, payloadPreview: payloadPreview,
            fullPayloadBody: fullPayloadBody, fileManifestEntries: fileManifestEntries,
            updatedConsequenceClass: updatedConsequenceClass, updatedActionVerb: updatedActionVerb
        )
    }

    private func dispatchPOST(token: ApprovedSingleFire, context: ApprovedDispatchContext, url: URL, body: String) async throws -> Bool {
        guard token.tryConsume(for: context) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = Data(body.utf8)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (_, response) = try await session.data(for: req)
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    private func dispatchUnlink(token: ApprovedSingleFire, context: ApprovedDispatchContext, fileURL: URL) throws -> Bool {
        guard token.tryConsume(for: context) else { return false }
        try FileManager.default.removeItem(at: fileURL)
        return true
    }

    func testT5a_CancelBurnsSnapshotAndProducesZeroSideEffects() async throws {
        let presentation = SessionStatePresentation.resolve(for: .awaitingApproval, modality: .text)
        XCTAssertEqual(presentation.hudPill, "Review Required")
        XCTAssertEqual(presentation.controls, [.approveOnce, .cancelReview])

        let server = try LoopbackHTTPPostServer()
        defer { server.stop() }
        let tempDir = try makeTempDir(prefix: "skydive-t5a")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let targetFile = tempDir.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: targetFile)

        let gate = HighConsequenceGate()
        let snap = try await gate.capturePendingReview(request: makeRequest(recipientOrDestination: server.url.absoluteString))
        XCTAssertEqual(snap.payloadSHA256Hex.count, 64)
        XCTAssertEqual(snap.shortPayloadSHA256Badge, String(snap.payloadSHA256Hex.prefix(12)))
        let cancelled = await gate.cancelPending(snapshotID: snap.snapshotID)
        XCTAssertTrue(cancelled)
        let pendingAfterCancel = await gate.pendingSnapshot
        XCTAssertNil(pendingAfterCancel)

        let res = await gate.approveOnce(
            snapshotID: snap.snapshotID,
            reextractor: StubReextractor(outcome: .extracted(makeReextraction(recipientOrDestination: server.url.absoluteString)))
        )
        if case .rejected(.unknownOrBurnedSnapshot) = res {} else { XCTFail("Expected burned rejection, got \(res)") }
        if case .approved(let tok) = res { _ = try await dispatchPOST(token: tok, context: snap.dispatchContext, url: server.url, body: "nope") }
        XCTAssertEqual(server.postCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: targetFile.path))
    }

    func testT5b_M5C_A4_RealSideEffectsSingleFireAllThreeClassesAndConcurrency() async throws {
        let server = try LoopbackHTTPPostServer()
        defer { server.stop() }
        let tempDir = try makeTempDir(prefix: "skydive-t5b")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("obsolete.bin")
        try Data("delete-me-v1".utf8).write(to: fileURL)
        let manifest = try HighConsequenceGate.computeFileManifest(for: [fileURL])

        let gate = HighConsequenceGate()

        // (1) externalSend -> real loopback HTTP POST count == 1.
        let sendSnap = try await gate.capturePendingReview(request: makeRequest(recipientOrDestination: server.url.absoluteString, fullPayloadBody: "msg-1"))
        let sendRes = await gate.approveOnce(snapshotID: sendSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(recipientOrDestination: server.url.absoluteString, fullPayloadBody: "msg-1"))))
        guard case .approved(let sendToken) = sendRes else { XCTFail("Expected send approved, got \(sendRes)"); return }
        XCTAssertTrue(sendToken.matches(snapshot: sendSnap))
        let posted = try await dispatchPOST(token: sendToken, context: sendSnap.dispatchContext, url: server.url, body: "msg-1")
        let postedAgain = try await dispatchPOST(token: sendToken, context: sendSnap.dispatchContext, url: server.url, body: "msg-1")
        XCTAssertTrue(posted); XCTAssertFalse(postedAgain); XCTAssertEqual(server.postCount, 1)

        // (2) publicPublish -> 16 concurrent consumers -> exactly 1 win.
        let pubSnap = try await gate.capturePendingReview(request: makeRequest(consequenceClass: .publicPublish, actionVerb: "Publish", targetBundleID: "com.apple.Safari", targetRoleAndLabel: "AXButton:Publish", fullPayloadBody: "release-v1"))
        let pubRes = await gate.approveOnce(snapshotID: pubSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetBundleID: "com.apple.Safari", targetRoleAndLabel: "AXButton:Publish", fullPayloadBody: "release-v1"))))
        guard case .approved(let pubToken) = pubRes else { XCTFail("Expected publish approved, got \(pubRes)"); return }
        let ctx = pubSnap.dispatchContext
        let wins = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<16 { group.addTask { pubToken.tryConsume(for: ctx) } }
            var total = 0; for await ok in group where ok { total += 1 }; return total
        }
        XCTAssertEqual(wins, 1)

        // (3) permanentDelete -> real file unlink count == 1.
        let delSnap = try await gate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, actionVerb: "Delete Permanently", targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: fileURL.path, fullPayloadBody: nil, fileManifestEntries: manifest))
        let delRes = await gate.approveOnce(snapshotID: delSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: fileURL.path, fullPayloadBody: nil, fileManifestEntries: manifest))))
        guard case .approved(let delToken) = delRes else { XCTFail("Expected delete approved, got \(delRes)"); return }
        XCTAssertTrue(try dispatchUnlink(token: delToken, context: delSnap.dispatchContext, fileURL: fileURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
        XCTAssertFalse(try dispatchUnlink(token: delToken, context: delSnap.dispatchContext, fileURL: fileURL))

        let replay = await gate.approveOnce(snapshotID: delSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(fileManifestEntries: manifest))))
        if case .rejected(.unknownOrBurnedSnapshot) = replay {} else { XCTFail("Expected burned replay rejection, got \(replay)") }
    }

    func testT5c_T5d_M5C_A4_DriftAndWindowSwapBlockRealSideEffects() async throws {
        let server = try LoopbackHTTPPostServer()
        defer { server.stop() }
        let tempDir = try makeTempDir(prefix: "skydive-t5cd")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("target.bin")
        try Data("v1".utf8).write(to: fileURL)
        let manifestV1 = try HighConsequenceGate.computeFileManifest(for: [tempDir])

        let gate = HighConsequenceGate(maxRectDriftPt: 8.0)

        // Recipient drift -> 0 POSTs before re-approve.
        let s1 = try await gate.capturePendingReview(request: makeRequest(recipientOrDestination: server.url.absoluteString, fullPayloadBody: "body-v1"))
        let r1 = await gate.approveOnce(snapshotID: s1.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(recipientOrDestination: "http://127.0.0.1/eve", fullPayloadBody: "body-v1"))))
        guard case .invalidatedByDrift(.recipientOrDestinationChanged, let s2) = r1 else { XCTFail("Expected recipient drift"); return }
        XCTAssertEqual(server.postCount, 0)

        // Tail-only body drift with identical preview -> invalidated!
        let r2 = await gate.approveOnce(snapshotID: s2.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(recipientOrDestination: "http://127.0.0.1/eve", payloadPreview: "Quarterly summary", fullPayloadBody: "body-v2"))))
        guard case .invalidatedByDrift(.payloadDigestChanged, let s3) = r2 else { XCTFail("Expected payload digest drift"); return }
        XCTAssertEqual(server.postCount, 0)

        // Window swap (PID, windowID, roleAndLabel, bundleID, title).
        let pidDrift = await gate.approveOnce(snapshotID: s3.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetPID: 9999, recipientOrDestination: "http://127.0.0.1/eve", fullPayloadBody: "body-v2"))))
        guard case .invalidatedByDrift(.targetPIDChanged, let s4) = pidDrift else { XCTFail("Expected PID drift"); return }
        let winDrift = await gate.approveOnce(snapshotID: s4.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetPID: 9999, windowID: 4444, recipientOrDestination: "http://127.0.0.1/eve", fullPayloadBody: "body-v2"))))
        guard case .invalidatedByDrift(.windowIDChanged, let s5) = winDrift else { XCTFail("Expected windowID drift"); return }
        let roleDrift = await gate.approveOnce(snapshotID: s5.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetPID: 9999, windowID: 4444, targetRoleAndLabel: "AXButton:Send Now", recipientOrDestination: "http://127.0.0.1/eve", fullPayloadBody: "body-v2", updatedConsequenceClass: .externalSend))))
        guard case .invalidatedByDrift(.targetRoleAndLabelChanged, _) = roleDrift else { XCTFail("Expected role/label drift"); return }
        XCTAssertEqual(server.postCount, 0)

        // File manifest byte edit -> 0 unlinks until refreshed snapshot approved.
        let delSnap = try await gate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, recipientOrDestination: tempDir.path, fullPayloadBody: nil, fileManifestEntries: manifestV1))
        try Data("v2".utf8).write(to: fileURL)
        let manifestV2 = try HighConsequenceGate.computeFileManifest(for: [tempDir])
        let editDrift = await gate.approveOnce(snapshotID: delSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(recipientOrDestination: tempDir.path, fullPayloadBody: nil, fileManifestEntries: manifestV2))))
        guard case .invalidatedByDrift(.fileManifestChanged, let delRefreshed) = editDrift else { XCTFail("Expected manifest drift"); return }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        let delOK = await gate.approveOnce(snapshotID: delRefreshed.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(recipientOrDestination: tempDir.path, fullPayloadBody: nil, fileManifestEntries: manifestV2))))
        guard case .approved(let delTok) = delOK else { XCTFail("Expected refreshed delete approval"); return }
        XCTAssertTrue(try dispatchUnlink(token: delTok, context: delRefreshed.dispatchContext, fileURL: fileURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testM5C_B7_B8_B6_TokenBindingFullBodyAndNonEmptyDeleteManifest() async throws {
        let gate = HighConsequenceGate()

        // M5C-B6: missing/invalid PID, windowID, roleAndLabel rejected on capture and re-extraction.
        do { _ = try await gate.capturePendingReview(request: makeRequest(targetPID: 0)); XCTFail("Expected PID error") } catch {}
        do { _ = try await gate.capturePendingReview(request: makeRequest(windowID: 0)); XCTFail("Expected windowID error") } catch {}
        do { _ = try await gate.capturePendingReview(request: makeRequest(targetRoleAndLabel: "   ")); XCTFail("Expected role error") } catch {}

        // M5C-B8: missing fullPayloadBody on externalSend/publicPublish rejected.
        do { _ = try await gate.capturePendingReview(request: makeRequest(consequenceClass: .externalSend, fullPayloadBody: nil)); XCTFail("Expected body error") } catch {}
        do { _ = try await gate.capturePendingReview(request: makeRequest(consequenceClass: .publicPublish, fullPayloadBody: nil)); XCTFail("Expected body error") } catch {}
        // M5C-B8: empty delete manifest rejected (nil == nil MUST fail closed).
        do { _ = try await gate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, fullPayloadBody: nil, fileManifestEntries: [])); XCTFail("Expected manifest error") } catch {}

        let tempDir = try makeTempDir(prefix: "skydive-b8")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let file = tempDir.appendingPathComponent("x.bin"); try Data("abc".utf8).write(to: file)
        let manifest = try HighConsequenceGate.computeFileManifest(for: [file])
        let delSnap = try await gate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, fullPayloadBody: nil, fileManifestEntries: manifest))
        let emptyLive = await gate.approveOnce(snapshotID: delSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(fullPayloadBody: nil, fileManifestEntries: []))))
        if case .reextractionFailed = emptyLive {} else { XCTFail("Expected empty live manifest to fail closed, got \(emptyLive)") }

        // M5C-B7: every single mismatch on ApprovedDispatchContext MUST reject consumption without burning token.
        let snap = try await gate.capturePendingReview(request: makeRequest())
        let res = await gate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction())))
        guard case .approved(let token) = res else { XCTFail("Expected approval"); return }
        let good = snap.dispatchContext
        var mutated = good
        mutated.actionKind = .rightClick; XCTAssertFalse(token.tryConsume(for: mutated)); mutated = good
        mutated.actionTargetIdentifier = "#other"; XCTAssertFalse(token.tryConsume(for: mutated)); mutated = good
        mutated.targetPID = 111; XCTAssertFalse(token.tryConsume(for: mutated)); mutated = good
        mutated.windowID = 222; XCTAssertFalse(token.tryConsume(for: mutated)); mutated = good
        mutated.targetBundleID = "com.evil.app"; XCTAssertFalse(token.tryConsume(for: mutated)); mutated = good
        mutated.targetWindowTitle = "Other"; XCTAssertFalse(token.tryConsume(for: mutated)); mutated = good
        XCTAssertEqual(token.targetRoleAndLabel, "AXButton:Send")
        mutated.targetRoleAndLabel = "AXButton:Delete"; XCTAssertFalse(token.tryConsume(for: mutated)); mutated = good
        mutated.consequenceClass = .permanentDelete; XCTAssertFalse(token.tryConsume(for: mutated)); mutated = good
        mutated.targetRectPt = CGRect(x: 1, y: 2, width: 3, height: 4); XCTAssertFalse(token.tryConsume(for: mutated)); mutated = good
        mutated.payloadSHA256Hex = String(repeating: "0", count: 64); XCTAssertFalse(token.tryConsume(for: mutated)); mutated = good
        mutated.fileManifestSHA256Hex = String(repeating: "a", count: 64); XCTAssertFalse(token.tryConsume(for: mutated))
        XCTAssertFalse(token.isConsumed)
        XCTAssertTrue(token.tryConsume(for: good))
        XCTAssertFalse(token.tryConsume(for: good))
    }

    func testM5C_B9_B10_RichManifestEmptyDirsSymlinksFIFOAndConcurrentMutation() throws {
        let tempDir = try makeTempDir(prefix: "skydive-b9b10")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let subEmpty = tempDir.appendingPathComponent("empty-dir")
        try FileManager.default.createDirectory(at: subEmpty, withIntermediateDirectories: true)
        let beforeEntries = try HighConsequenceGate.computeFileManifest(for: [tempDir])
        XCTAssertEqual(beforeEntries.filter { $0.kind == .directory }.count, 2)
        let beforeHash = HighConsequenceFileManifest.computeSHA256Hex(entries: beforeEntries)
        XCTAssertNotNil(beforeHash)

        // Adding another empty directory MUST change manifest hash.
        let subEmpty2 = tempDir.appendingPathComponent("empty-dir-2")
        try FileManager.default.createDirectory(at: subEmpty2, withIntermediateDirectories: true)
        let afterEntries = try HighConsequenceGate.computeFileManifest(for: [tempDir])
        XCTAssertNotEqual(beforeHash, HighConsequenceFileManifest.computeSHA256Hex(entries: afterEntries))

        let fileA = tempDir.appendingPathComponent("a.bin")
        try Data("hello".utf8).write(to: fileA)
        let entriesWithFile = try HighConsequenceGate.computeFileManifest(for: [fileA])
        let entry = try XCTUnwrap(entriesWithFile.first)
        XCTAssertGreaterThan(entry.inode, 0)
        XCTAssertGreaterThan(entry.device, 0)
        XCTAssertGreaterThan(entry.mtimeNanoseconds, 0)
        XCTAssertTrue(entry.canonicalPath.hasSuffix("/a.bin"))

        // Leaf symlink rejected.
        let leafLink = tempDir.appendingPathComponent("leaf-link")
        try FileManager.default.createSymbolicLink(at: leafLink, withDestinationURL: fileA)
        XCTAssertThrowsError(try HighConsequenceGate.computeFileManifest(for: [leafLink])) {
            guard case .symlinkNotAllowed? = $0 as? FileManifestError else { XCTFail("Expected symlinkNotAllowed, got \($0)"); return }
        }
        try FileManager.default.removeItem(at: leafLink)

        // Ancestor symlink rejected.
        let ancestorLink = tempDir.appendingPathComponent("dir-link")
        try FileManager.default.createSymbolicLink(at: ancestorLink, withDestinationURL: subEmpty)
        XCTAssertThrowsError(try HighConsequenceGate.computeFileManifest(for: [ancestorLink.appendingPathComponent("nested")])) {
            guard case .symlinkNotAllowed? = $0 as? FileManifestError else { XCTFail("Expected ancestor symlinkNotAllowed, got \($0)"); return }
        }
        try FileManager.default.removeItem(at: ancestorLink)

        // FIFO rejected without hanging.
        let fifoPath = tempDir.appendingPathComponent("pipe.fifo").path
        XCTAssertEqual(Darwin.mkfifo(fifoPath, 0o600), 0)
        XCTAssertThrowsError(try HighConsequenceGate.computeFileManifest(for: [URL(fileURLWithPath: fifoPath)])) {
            guard case .unsupportedFileType? = $0 as? FileManifestError else { XCTFail("Expected unsupportedFileType for FIFO, got \($0)"); return }
        }
        try FileManager.default.removeItem(atPath: fifoPath)

        // Deterministic pre/post fstat concurrent mutation & atomic rename swap detection.
        let swapURL = tempDir.appendingPathComponent("swap.bin")
        try Data("original".utf8).write(to: fileA)
        XCTAssertThrowsError(
            try HighConsequenceFileManifest.compute(for: [fileA]) { _ in
                try Data("replacement-different-inode".utf8).write(to: swapURL)
                _ = Darwin.rename(swapURL.path, fileA.path)
            }
        ) {
            guard case .concurrentModification? = $0 as? FileManifestError else {
                XCTFail("Expected concurrentModification on atomic swap, got \($0)"); return
            }
        }
    }

    func testRound9_P1_InPlaceOverwriteOfEarlierFileDuringDirectoryAndMultiRootScan() throws {
        let tempDir = try makeTempDir(prefix: "skydive-r9-inplace")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileA = tempDir.appendingPathComponent("a.bin")
        let fileB = tempDir.appendingPathComponent("b.bin")

        func overwriteInPlace(_ url: URL, with payload: String) {
            let bytes = Array(payload.utf8)
            let fd = Darwin.open(url.path, O_WRONLY)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { Darwin.close(fd) }
            let written = bytes.withUnsafeBytes { Darwin.pwrite(fd, $0.baseAddress, $0.count, 0) }
            XCTAssertEqual(written, bytes.count)
        }

        // Case 1: Directory scan — overwrite a.bin in-place (same inode, same size) during b.bin's hook.
        try Data("hello".utf8).write(to: fileA)
        try Data("bbbbb".utf8).write(to: fileB)
        var mutatedDir = false
        XCTAssertThrowsError(
            try HighConsequenceFileManifest.compute(for: [tempDir]) { path in
                if path.hasSuffix("/b.bin") && !mutatedDir {
                    mutatedDir = true
                    overwriteInPlace(fileA, with: "world")
                }
            }
        ) {
            guard case .concurrentModification? = $0 as? FileManifestError else {
                XCTFail("Expected concurrentModification for directory scan in-place overwrite, got \($0)"); return
            }
        }
        XCTAssertTrue(mutatedDir)

        // Case 2: Multi-root scan — overwrite a.bin in-place during b.bin's hook.
        try Data("hello".utf8).write(to: fileA)
        var mutatedMulti = false
        XCTAssertThrowsError(
            try HighConsequenceFileManifest.compute(for: [fileA, fileB]) { path in
                if path.hasSuffix("/b.bin") && !mutatedMulti {
                    mutatedMulti = true
                    overwriteInPlace(fileA, with: "world")
                }
            }
        ) {
            guard case .concurrentModification? = $0 as? FileManifestError else {
                XCTFail("Expected concurrentModification for multi-root scan in-place overwrite, got \($0)"); return
            }
        }
        XCTAssertTrue(mutatedMulti)
    }

    func testM5C_B11_A3_CancellationTimeoutRectClampingAndEmptyRectRejection() async throws {
        // M5C-A3: maxRectDriftPt clamped strictly to 0...8.0.
        let hugeGate = HighConsequenceGate(maxRectDriftPt: 999.0)
        let clampedHuge = await hugeGate.maxRectDriftPt
        XCTAssertEqual(clampedHuge, 8.0)
        let negGate = HighConsequenceGate(maxRectDriftPt: -5.0)
        let clampedNeg = await negGate.maxRectDriftPt
        XCTAssertEqual(clampedNeg, 0.0)

        // Empty / zero-width / zero-height rects rejected on capture and re-extraction.
        do { _ = try await hugeGate.capturePendingReview(request: makeRequest(targetRectPt: CGRect(x: 10, y: 10, width: 0, height: 20))); XCTFail("Expected zero-width error") } catch {}
        do { _ = try await hugeGate.capturePendingReview(request: makeRequest(targetRectPt: CGRect(x: 10, y: 10, width: 20, height: 0))); XCTFail("Expected zero-height error") } catch {}
        let validSnap = try await hugeGate.capturePendingReview(request: makeRequest())
        let emptyLiveRect = await hugeGate.approveOnce(snapshotID: validSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetRectPt: CGRect(x: 100, y: 100, width: 0, height: 32)))))
        if case .reextractionFailed = emptyLiveRect {} else { XCTFail("Expected empty live rect failure, got \(emptyLiveRect)") }

        // M5C-B11: timeout burns snapshotID and clears .verifying -> .idle.
        let timeoutGate = HighConsequenceGate(reextractionTimeoutSeconds: 0.05)
        let timeoutSnap = try await timeoutGate.capturePendingReview(request: makeRequest())
        let timedOut = await timeoutGate.approveOnce(
            snapshotID: timeoutSnap.snapshotID,
            reextractor: StubReextractor(outcome: .extracted(makeReextraction()), delayNanoseconds: 500_000_000)
        )
        if case .reextractionFailed(let reason) = timedOut {
            XCTAssertTrue(reason.lowercased().contains("timed out"))
        } else { XCTFail("Expected timeout failure, got \(timedOut)") }
        let stateAfterTimeout = await timeoutGate.currentState
        XCTAssertEqual(stateAfterTimeout, .idle)

        // M5C-B11: mid-flight Task cancellation returns .cancelled, burns snapshotID, clears .verifying.
        let cancelGate = HighConsequenceGate(reextractionTimeoutSeconds: 5.0)
        let cancelSnap = try await cancelGate.capturePendingReview(request: makeRequest())
        let cancelReextractor = StubReextractor(outcome: .extracted(makeReextraction()), delayNanoseconds: 2_000_000_000)
        let cancelTask = Task {
            await cancelGate.approveOnce(snapshotID: cancelSnap.snapshotID, reextractor: cancelReextractor)
        }
        try await Task.sleep(nanoseconds: 15_000_000)
        cancelTask.cancel()
        let cancelledRes = await cancelTask.value
        if case .cancelled = cancelledRes {} else { XCTFail("Expected .cancelled, got \(cancelledRes)") }
        let stateAfterCancel = await cancelGate.currentState
        XCTAssertEqual(stateAfterCancel, .idle)
        let replayAfterCancel = await cancelGate.approveOnce(
            snapshotID: cancelSnap.snapshotID,
            reextractor: StubReextractor(outcome: .extracted(makeReextraction()))
        )
        if case .rejected(.unknownOrBurnedSnapshot) = replayAfterCancel {} else { XCTFail("Expected burned after cancel, got \(replayAfterCancel)") }
    }

    func testRound2_M5C_B8_B10_And_New_Regressions() async throws {
        // M5C-B8: validate every FileManifestEntry field in digestHex(of:), capture, and re-extraction.
        let validHex = String(repeating: "a", count: 64)
        let badEntries = [
            FileManifestEntry(relativePath: "a", canonicalPath: "", kind: .regularFile, inode: 1, device: 1, mtimeNanoseconds: 1, byteSize: 1, sha256Hex: validHex),
            FileManifestEntry(relativePath: "a", canonicalPath: "rel/a", kind: .regularFile, inode: 1, device: 1, mtimeNanoseconds: 1, byteSize: 1, sha256Hex: validHex),
            FileManifestEntry(relativePath: "a", canonicalPath: "/tmp/a", kind: .regularFile, inode: 0, device: 1, mtimeNanoseconds: 1, byteSize: 1, sha256Hex: validHex),
            FileManifestEntry(relativePath: "a", canonicalPath: "/tmp/a", kind: .regularFile, inode: 1, device: 1, mtimeNanoseconds: 1, byteSize: 1, sha256Hex: ""),
            FileManifestEntry(relativePath: "a", canonicalPath: "/tmp/a", kind: .regularFile, inode: 1, device: 1, mtimeNanoseconds: 1, byteSize: 1, sha256Hex: String(repeating: "z", count: 64)),
            FileManifestEntry(relativePath: "a", canonicalPath: "/tmp/a", kind: .regularFile, inode: 1, device: 1, mtimeNanoseconds: 1, byteSize: 1, sha256Hex: String(repeating: "A", count: 64))
        ]
        let gate = HighConsequenceGate()
        for bad in badEntries {
            XCTAssertThrowsError(try HighConsequenceFileManifest.digestHex(of: [bad])) {
                guard case .invalidEntry? = $0 as? FileManifestError else { XCTFail("Expected invalidEntry, got \($0)"); return }
            }
            for cls in [ConsequenceClass.permanentDelete, .externalSend] {
                do {
                    _ = try await gate.capturePendingReview(request: makeRequest(consequenceClass: cls, fullPayloadBody: cls == .permanentDelete ? nil : "body", fileManifestEntries: [bad]))
                    XCTFail("Expected invalidFileManifest for \(cls)")
                } catch ApprovalValidationError.invalidFileManifest {}
            }
        }
        let tempDir = try makeTempDir(prefix: "skydive-r2")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let file = tempDir.appendingPathComponent("f.bin"); try Data("ok".utf8).write(to: file)
        let goodManifest = try HighConsequenceGate.computeFileManifest(for: [file])
        let sBadLive = try await gate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, fullPayloadBody: nil, fileManifestEntries: goodManifest))
        let badLiveRes = await gate.approveOnce(snapshotID: sBadLive.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(fullPayloadBody: nil, fileManifestEntries: [badEntries[2]]))))
        if case .reextractionFailed = badLiveRes {} else { XCTFail("Expected invalid live manifest failure, got \(badLiveRes)") }

        // M5C-B10: mid-walk directory rename/swap on target root AND nested subdirectory fails closed.
        let targetRoot = tempDir.appendingPathComponent("root-dir")
        let subDir = targetRoot.appendingPathComponent("sub-dir")
        let movedAside = tempDir.appendingPathComponent("moved-aside")
        let replacement = tempDir.appendingPathComponent("replacement")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
        XCTAssertThrowsError(try HighConsequenceFileManifest.compute(for: [targetRoot]) { path in
            if URL(fileURLWithPath: path).lastPathComponent == "root-dir" {
                _ = Darwin.rename(targetRoot.path, movedAside.path)
                _ = Darwin.rename(replacement.path, targetRoot.path)
            }
        }) {
            guard case .concurrentModification? = $0 as? FileManifestError else { XCTFail("Expected concurrentModification on root swap, got \($0)"); return }
        }
        let subParent = tempDir.appendingPathComponent("sub-parent")
        let nested = subParent.appendingPathComponent("sub-dir")
        let nestedAside = tempDir.appendingPathComponent("nested-aside")
        let nestedRepl = tempDir.appendingPathComponent("nested-repl")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nestedRepl, withIntermediateDirectories: true)
        XCTAssertThrowsError(try HighConsequenceFileManifest.compute(for: [subParent]) { path in
            if URL(fileURLWithPath: path).lastPathComponent == "sub-dir" {
                _ = Darwin.rename(nested.path, nestedAside.path)
                _ = Darwin.rename(nestedRepl.path, nested.path)
            }
        }) {
            guard case .concurrentModification? = $0 as? FileManifestError else { XCTFail("Expected concurrentModification on subdir swap, got \($0)"); return }
        }

        // M5C-New: role/label change requires re-classification and cannot downgrade or skip .permanentDelete manifest.
        let sDriftNil = try await gate.capturePendingReview(request: makeRequest())
        let driftNilRes = await gate.approveOnce(snapshotID: sDriftNil.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetRoleAndLabel: "AXButton:Delete"))))
        if case .reextractionFailed = driftNilRes {} else { XCTFail("Expected reextractionFailed when role changes without updatedConsequenceClass, got \(driftNilRes)") }
        let stateAfterNil = await gate.currentState; XCTAssertEqual(stateAfterNil, .idle)

        let sEscEmpty = try await gate.capturePendingReview(request: makeRequest())
        let escEmptyRes = await gate.approveOnce(snapshotID: sEscEmpty.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetRoleAndLabel: "AXButton:Delete Forever", updatedConsequenceClass: .permanentDelete))))
        if case .reextractionFailed = escEmptyRes {} else { XCTFail("Expected reextractionFailed for escalated .permanentDelete with empty manifest, got \(escEmptyRes)") }

        let sEscOK = try await gate.capturePendingReview(request: makeRequest())
        let escOKRes = await gate.approveOnce(snapshotID: sEscOK.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetRoleAndLabel: "AXButton:Delete Forever", fileManifestEntries: goodManifest, updatedConsequenceClass: .permanentDelete))))
        guard case .invalidatedByDrift(.targetRoleAndLabelChanged, let refreshedEsc) = escOKRes else { XCTFail("Expected drift with escalated class, got \(escOKRes)"); return }
        XCTAssertEqual(refreshedEsc.consequenceClass, .permanentDelete)
        XCTAssertEqual(refreshedEsc.actionVerb, "Permanent Delete (AXButton:Delete Forever)")
        XCTAssertNotNil(refreshedEsc.fileManifestSHA256Hex)

        let sNoDown = try await gate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, fullPayloadBody: nil, fileManifestEntries: goodManifest))
        let noDownRes = await gate.approveOnce(snapshotID: sNoDown.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetRoleAndLabel: "AXButton:Delete All", fullPayloadBody: nil, fileManifestEntries: goodManifest, updatedConsequenceClass: .externalSend))))
        guard case .invalidatedByDrift(.targetRoleAndLabelChanged, let refreshedNoDown) = noDownRes else { XCTFail("Expected non-downgraded drift, got \(noDownRes)"); return }
        XCTAssertEqual(refreshedNoDown.consequenceClass, .permanentDelete)

        let sNoDownEmpty = try await gate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, fullPayloadBody: nil, fileManifestEntries: goodManifest))
        let noDownEmptyRes = await gate.approveOnce(snapshotID: sNoDownEmpty.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetRoleAndLabel: "AXButton:Delete All", fullPayloadBody: "x", fileManifestEntries: [], updatedConsequenceClass: .externalSend))))
        if case .reextractionFailed = noDownEmptyRes {} else { XCTFail("Expected empty manifest rejection on attempted downgrade, got \(noDownEmptyRes)") }
    }

    func testRound3_M5C_B8_B10_New2_Regressions() async throws {
        let gate = HighConsequenceGate()

        // M5C-B8: no silent directory sha256Hex auto-fill, directory byteSize == 0, and strict relativePath validation.
        let emptyDirDigest = FileManifestEntry(
            relativePath: "sub/dir", canonicalPath: "/tmp/sub/dir", kind: .directory,
            inode: 10, device: 1, mtimeNanoseconds: 1, byteSize: 0, sha256Hex: ""
        )
        XCTAssertEqual(emptyDirDigest.sha256Hex, "")
        let badDirSize = FileManifestEntry(
            relativePath: "sub/dir", canonicalPath: "/tmp/sub/dir", kind: .directory,
            inode: 10, device: 1, mtimeNanoseconds: 1, byteSize: 4096, sha256Hex: FileManifestEntry.directoryDigestTag
        )
        let badEntries: [FileManifestEntry] = [emptyDirDigest, badDirSize] + ["", "/abs", "a\0b", "../escape", "a/../b"].map {
            FileManifestEntry(
                relativePath: $0, canonicalPath: "/tmp/item", kind: .directory,
                inode: 10, device: 1, mtimeNanoseconds: 1, byteSize: 0, sha256Hex: FileManifestEntry.directoryDigestTag
            )
        }
        for bad in badEntries {
            XCTAssertThrowsError(try HighConsequenceFileManifest.digestHex(of: [bad])) {
                guard case .invalidEntry? = $0 as? FileManifestError else { XCTFail("Expected invalidEntry for \(bad), got \($0)"); return }
            }
            do {
                _ = try await gate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, fullPayloadBody: nil, fileManifestEntries: [bad]))
                XCTFail("Expected invalidFileManifest for \(bad)")
            } catch ApprovalValidationError.invalidFileManifest {}
        }
        let validDir = FileManifestEntry(
            relativePath: "sub/dir", canonicalPath: "/tmp/sub/dir", kind: .directory,
            inode: 10, device: 1, mtimeNanoseconds: 1, byteSize: 0, sha256Hex: FileManifestEntry.directoryDigestTag
        )
        XCTAssertNotNil(try HighConsequenceFileManifest.digestHex(of: [validDir]))

        // M5C-B10: post-walk ancestor fstat + fstatat + mtime verification catches sibling creation in parent dir.
        let tempDir = try makeTempDir(prefix: "skydive-r3-b10")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let parentDir = tempDir.appendingPathComponent("ancestor-parent")
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let targetFile = parentDir.appendingPathComponent("target.bin")
        try Data("untouched".utf8).write(to: targetFile)
        var ancestorHookFired = false
        XCTAssertThrowsError(try HighConsequenceFileManifest.compute(for: [targetFile]) { path in
            if URL(fileURLWithPath: path).lastPathComponent == "ancestor-parent" {
                ancestorHookFired = true
                let sibling = parentDir.appendingPathComponent("sibling.bin")
                try Data("new-sibling".utf8).write(to: sibling)
            }
        }) { error in
            guard case .concurrentModification(let modPath)? = error as? FileManifestError else {
                XCTFail("Expected concurrentModification on ancestor mtime change, got \(error)"); return
            }
            XCTAssertEqual(URL(fileURLWithPath: modPath).lastPathComponent, "ancestor-parent")
        }
        XCTAssertTrue(ancestorHookFired)
        XCTAssertEqual(try Data(contentsOf: targetFile), Data("untouched".utf8))

        // M5C-New2: refreshed actionVerb updates on escalation/target change, respects updatedActionVerb, and preserves when unchanged.
        let manifest = try HighConsequenceGate.computeFileManifest(for: [targetFile])
        let sEsc = try await gate.capturePendingReview(request: makeRequest())
        let escRes = await gate.approveOnce(
            snapshotID: sEsc.snapshotID,
            reextractor: StubReextractor(outcome: .extracted(makeReextraction(
                targetRoleAndLabel: "AXButton:Delete Forever", fileManifestEntries: manifest,
                updatedConsequenceClass: .permanentDelete, updatedActionVerb: nil
            )))
        )
        guard case .invalidatedByDrift(.targetRoleAndLabelChanged, let refreshedEsc) = escRes else {
            XCTFail("Expected escalated drift, got \(escRes)"); return
        }
        XCTAssertEqual(refreshedEsc.consequenceClass, .permanentDelete)
        XCTAssertNotEqual(refreshedEsc.actionVerb, "Send Email")
        XCTAssertEqual(refreshedEsc.actionVerb, "Permanent Delete (AXButton:Delete Forever)")

        let sWs = try await gate.capturePendingReview(request: makeRequest())
        let wsRes = await gate.approveOnce(
            snapshotID: sWs.snapshotID,
            reextractor: StubReextractor(outcome: .extracted(makeReextraction(
                targetRoleAndLabel: "AXButton:Delete Forever", fileManifestEntries: manifest,
                updatedConsequenceClass: .permanentDelete, updatedActionVerb: "   "
            )))
        )
        guard case .invalidatedByDrift(.targetRoleAndLabelChanged, let refreshedWs) = wsRes else {
            XCTFail("Expected escalated drift for whitespace verb, got \(wsRes)"); return
        }
        XCTAssertEqual(refreshedWs.actionVerb, "Permanent Delete (AXButton:Delete Forever)")

        let sCustom = try await gate.capturePendingReview(request: makeRequest())
        let customRes = await gate.approveOnce(
            snapshotID: sCustom.snapshotID,
            reextractor: StubReextractor(outcome: .extracted(makeReextraction(
                targetRoleAndLabel: "AXButton:Delete Forever", fileManifestEntries: manifest,
                updatedConsequenceClass: .permanentDelete, updatedActionVerb: "  Delete Forever (All Items)  "
            )))
        )
        guard case .invalidatedByDrift(.targetRoleAndLabelChanged, let refreshedCustom) = customRes else {
            XCTFail("Expected escalated drift with custom verb, got \(customRes)"); return
        }
        XCTAssertEqual(refreshedCustom.actionVerb, "Delete Forever (All Items)")

        let sSame = try await gate.capturePendingReview(request: makeRequest())
        let sameRes = await gate.approveOnce(
            snapshotID: sSame.snapshotID,
            reextractor: StubReextractor(outcome: .extracted(makeReextraction(
                recipientOrDestination: "bob@example.test", updatedActionVerb: nil
            )))
        )
        guard case .invalidatedByDrift(.recipientOrDestinationChanged, let refreshedSame) = sameRes else {
            XCTFail("Expected recipient drift, got \(sameRes)"); return
        }
        XCTAssertEqual(refreshedSame.actionVerb, "Send Email")
    }

    func testRound25_P1_UTF8BytePathSplittingRejectsCombiningMarkSymlinkAndTraversal() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-manifest-r25-\(UUID().uuidString)", isDirectory: true)
        let realDir = root.appendingPathComponent("realDir", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let combiningFile = realDir.appendingPathComponent("\u{0301}file")
        try Data("secret".utf8).write(to: combiningFile)
        let dirLink = root.appendingPathComponent("dir-link")
        try FileManager.default.createSymbolicLink(atPath: dirLink.path, withDestinationPath: realDir.path)

        let viaLinkURL = URL(fileURLWithPath: "\(root.path)/dir-link/\u{0301}file")
        do {
            _ = try HighConsequenceFileManifest.compute(for: [viaLinkURL])
            XCTFail("Expected symlinkNotAllowed for combining-mark path through dir-link")
        } catch let error as FileManifestError {
            guard case .symlinkNotAllowed = error else {
                XCTFail("Expected symlinkNotAllowed, got \(error)"); return
            }
        }

        let directEntries = try HighConsequenceFileManifest.compute(for: [combiningFile])
        XCTAssertEqual(directEntries.count, 1)

        let validDigest = String(repeating: "a", count: 64)
        func makeEntry(rel: String, canon: String) -> FileManifestEntry {
            FileManifestEntry(
                relativePath: rel, canonicalPath: canon, kind: .regularFile,
                inode: 42, device: 1, mtimeNanoseconds: 1, byteSize: 6, sha256Hex: validDigest
            )
        }
        for badRel in ["../\u{0301}file", "a/../\u{0301}file", "/\u{0301}abs", "a\0\u{0301}b"] {
            XCTAssertThrowsError(
                try HighConsequenceFileManifest.validateEntry(makeEntry(rel: badRel, canon: "/tmp/dir/\u{0301}file")),
                "Expected invalidEntry for relativePath \(badRel.debugDescription)"
            ) { error in
                guard case FileManifestError.invalidEntry = error else {
                    XCTFail("Expected invalidEntry, got \(error)"); return
                }
            }
        }
        for badCanon in ["/tmp/a\0\u{0301}b", "/tmp/a/../\u{0301}b"] {
            XCTAssertThrowsError(
                try HighConsequenceFileManifest.validateEntry(makeEntry(rel: "dir/\u{0301}file", canon: badCanon)),
                "Expected invalidEntry for canonicalPath \(badCanon.debugDescription)"
            ) { error in
                guard case FileManifestError.invalidEntry = error else {
                    XCTFail("Expected invalidEntry, got \(error)"); return
                }
            }
        }
        XCTAssertNoThrow(
            try HighConsequenceFileManifest.validateEntry(makeEntry(rel: "dir/\u{0301}file", canon: "/tmp/dir/\u{0301}file"))
        )
    }

    func testManifestRejectsExcessiveDirectoryDepth() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-depth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var current = root
        for idx in 0..<130 {
            current = current.appendingPathComponent("d\(idx)")
        }
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: current.appendingPathComponent("leaf.txt"))

        do {
            _ = try HighConsequenceFileManifest.compute(for: [root])
            XCTFail("Expected invalidEntry when nesting exceeds maxDirectoryDepth (128)")
        } catch let error as FileManifestError {
            guard case .invalidEntry = error else {
                XCTFail("Expected invalidEntry, got \(error)"); return
            }
        }
    }

    func testApproveOnceRejectsSnapshotExpiredDuringReextraction() async throws {
        let clock = Mutex(Date(timeIntervalSince1970: 1_000))
        let gate = HighConsequenceGate(
            snapshotTTLSeconds: 0.10,
            reextractionTimeoutSeconds: 3.0,
            now: { clock.withLock { $0 } }
        )
        let snapshot = try await gate.capturePendingReview(request: makeRequest())
        let reextractor = StubReextractor(
            outcome: .extracted(makeReextraction()),
            onStart: { clock.withLock { $0.addTimeInterval(0.20) } }
        )
        let resolution = await gate.approveOnce(snapshotID: snapshot.snapshotID, reextractor: reextractor)
        if case .rejected(.expiredSnapshot) = resolution {} else { XCTFail("Expected expiredSnapshot, got \(resolution)") }
        let postState = await gate.currentState
        if case .idle = postState {} else { XCTFail("Expected idle state, got \(postState)") }
        let retry = await gate.approveOnce(snapshotID: snapshot.snapshotID, reextractor: reextractor)
        if case .rejected(.unknownOrBurnedSnapshot) = retry {} else { XCTFail("Expected unknownOrBurnedSnapshot, got \(retry)") }
    }

    func testManifestAbortsEarlyWhenRegularFileGrowsDuringRead() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("skydive-grow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("growing.log")
        try Data(repeating: 0x41, count: 65_536).write(to: fileURL)

        var appended = false
        var postFstatReached = false
        do {
            _ = try HighConsequenceFileManifest.compute(
                for: [fileURL],
                onBeforePostFstat: { _ in postFstatReached = true },
                onAfterReadChunk: { _ in
                    guard !appended else { return }
                    appended = true
                    let handle = try FileHandle(forWritingTo: fileURL)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data("extra".utf8))
                }
            )
            XCTFail("Expected concurrentModification when file grows past preStat size")
        } catch let error as FileManifestError {
            guard case .concurrentModification = error else {
                XCTFail("Expected concurrentModification, got \(error)"); return
            }
        }
        XCTAssertTrue(appended)
        XCTAssertFalse(postFstatReached, "Expected read loop to abort before post-fstat")
    }

    func testApproveOnceRejectsSnapshotExpiredDuringFinalValidation() async throws {
        let timestamps: [Double] = [1_000.00, 1_000.02, 1_000.05, 1_000.15]
        let clockState = Mutex(0)
        let gate = HighConsequenceGate(
            snapshotTTLSeconds: 0.10,
            reextractionTimeoutSeconds: 3.0,
            now: {
                clockState.withLock { idx in
                    let t = timestamps[min(idx, timestamps.count - 1)]
                    idx += 1
                    return Date(timeIntervalSince1970: t)
                }
            }
        )
        let snapshot = try await gate.capturePendingReview(request: makeRequest())
        let reextractor = StubReextractor(outcome: .extracted(makeReextraction()))
        let resolution = await gate.approveOnce(snapshotID: snapshot.snapshotID, reextractor: reextractor)
        if case .rejected(.expiredSnapshot) = resolution {} else { XCTFail("Expected expiredSnapshot, got \(resolution)") }
        XCTAssertEqual(clockState.withLock { $0 }, 4)
        let postState = await gate.currentState
        if case .idle = postState {} else { XCTFail("Expected idle state, got \(postState)") }
        let retry = await gate.approveOnce(snapshotID: snapshot.snapshotID, reextractor: reextractor)
        if case .rejected(.unknownOrBurnedSnapshot) = retry {} else { XCTFail("Expected unknownOrBurnedSnapshot, got \(retry)") }
    }

    func testApproveOnceRejectsFutureCapturedAtClockRollbackAndNonFiniteTTL() async throws {
        // 1. Initial capture with future capturedAt (elapsed = -8s).
        let futureClock = Mutex(Date(timeIntervalSince1970: 1_000))
        let futureGate = HighConsequenceGate(snapshotTTLSeconds: 1.0, reextractionTimeoutSeconds: 3.0, now: { futureClock.withLock { $0 } })
        let futureReq = ApprovalCaptureRequest(
            consequenceClass: .externalSend, actionKind: .click, actionTargetIdentifier: "#send-btn",
            actionVerb: "Send Email", targetAppName: "Mail", targetPID: 4242, windowID: 9001,
            targetBundleID: "com.apple.mail", targetWindowTitle: "Q4 Report", targetRoleAndLabel: "AXButton:Send",
            targetRectPt: defaultRect, recipientOrDestination: "alice@example.test",
            payloadPreview: "Quarterly summary", fullPayloadBody: "Quarterly summary v1 full body",
            capturedAt: Date(timeIntervalSince1970: 1_010)
        )
        let futureSnap = try await futureGate.capturePendingReview(request: futureReq)
        futureClock.withLock { $0 = Date(timeIntervalSince1970: 1_002) }
        let futureRes = await futureGate.approveOnce(snapshotID: futureSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction())))
        if case .rejected(.expiredSnapshot) = futureRes {} else { XCTFail("Expected expiredSnapshot for future capturedAt, got \(futureRes)") }
        if case .idle = await futureGate.currentState {} else { XCTFail("Expected idle state") }
        if case .rejected(.unknownOrBurnedSnapshot) = await futureGate.approveOnce(snapshotID: futureSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction()))) {} else { XCTFail("Expected unknownOrBurnedSnapshot on retry") }

        // 2. Drift-refreshed snapshot with future live.capturedAt.
        let driftClock = Mutex(Date(timeIntervalSince1970: 1_000))
        let driftGate = HighConsequenceGate(snapshotTTLSeconds: 1.0, reextractionTimeoutSeconds: 3.0, now: { driftClock.withLock { $0 } })
        let initialSnap = try await driftGate.capturePendingReview(request: makeRequest())
        let driftedLive = ApprovalReextractionContext(
            targetAppName: "Mail", targetPID: 4242, windowID: 9001,
            targetBundleID: "com.apple.mail", targetWindowTitle: "Changed",
            targetRoleAndLabel: "AXButton:Send", targetRectPt: defaultRect,
            recipientOrDestination: "alice@example.test", payloadPreview: "Quarterly summary",
            fullPayloadBody: "Quarterly summary v1 full body",
            capturedAt: Date(timeIntervalSince1970: 1_010)
        )
        let driftRes = await driftGate.approveOnce(snapshotID: initialSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(driftedLive)))
        guard case .invalidatedByDrift(_, let refreshed) = driftRes else { XCTFail("Expected invalidatedByDrift, got \(driftRes)"); return }
        driftClock.withLock { $0 = Date(timeIntervalSince1970: 1_002) }
        let refreshedRes = await driftGate.approveOnce(snapshotID: refreshed.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetWindowTitle: "Changed"))))
        if case .rejected(.expiredSnapshot) = refreshedRes {} else { XCTFail("Expected expiredSnapshot for future refreshed capturedAt, got \(refreshedRes)") }
        if case .idle = await driftGate.currentState {} else { XCTFail("Expected idle state") }
        if case .rejected(.unknownOrBurnedSnapshot) = await driftGate.approveOnce(snapshotID: refreshed.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetWindowTitle: "Changed")))) {} else { XCTFail("Expected unknownOrBurnedSnapshot on retry") }

        // 3. Clock rollback post-reextraction and during final validation.
        for timestamps in [[1_000.0, 1_000.1, 999.5], [1_000.0, 1_000.1, 1_000.2, 999.5]] {
            let idxBox = Mutex(0)
            let rbGate = HighConsequenceGate(
                snapshotTTLSeconds: 1.0, reextractionTimeoutSeconds: 3.0,
                now: { idxBox.withLock { idx in let t = timestamps[min(idx, timestamps.count - 1)]; idx += 1; return Date(timeIntervalSince1970: t) } }
            )
            let snap = try await rbGate.capturePendingReview(request: makeRequest())
            let res = await rbGate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction())))
            if case .rejected(.expiredSnapshot) = res {} else { XCTFail("Expected expiredSnapshot for rollback \(timestamps), got \(res)") }
            if case .idle = await rbGate.currentState {} else { XCTFail("Expected idle state for rollback \(timestamps)") }
        }

        // 4. Invalid/non-finite TTL values fail closed as expiredSnapshot.
        for badTTL in [TimeInterval.nan, -1.0, TimeInterval.infinity] {
            let badGate = HighConsequenceGate(snapshotTTLSeconds: badTTL, reextractionTimeoutSeconds: 3.0, now: { Date(timeIntervalSince1970: 1_000) })
            let snap = try await badGate.capturePendingReview(request: makeRequest())
            let res = await badGate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction())))
            if case .rejected(.expiredSnapshot) = res {} else { XCTFail("Expected expiredSnapshot for badTTL \(badTTL), got \(res)") }
        }

        // 5. Valid boundary: elapsed == 0 and elapsed == ttl succeed.
        let okTimestamps: [Double] = [1_000.0, 1_000.0, 1_000.5, 1_001.0]
        let okIdx = Mutex(0)
        let okGate = HighConsequenceGate(
            snapshotTTLSeconds: 1.0, reextractionTimeoutSeconds: 3.0,
            now: { okIdx.withLock { idx in let t = okTimestamps[min(idx, okTimestamps.count - 1)]; idx += 1; return Date(timeIntervalSince1970: t) } }
        )
        let okSnap = try await okGate.capturePendingReview(request: makeRequest())
        let okRes = await okGate.approveOnce(snapshotID: okSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction())))
        if case .approved(let token) = okRes {
            XCTAssertEqual(token.approvedAt, Date(timeIntervalSince1970: 1_001.0))
        } else { XCTFail("Expected approved at exact TTL boundary, got \(okRes)") }
    }

    func testApproveOnceRejectsFutureCapturedAtEvenAfterClockCatchesUp() async throws {
        // 1. Initial capture at t=1000 with future capturedAt=1010; clock catches up to 1010.5 (elapsed = 0.5 <= ttl).
        let clock1 = Mutex(Date(timeIntervalSince1970: 1_000))
        let gate1 = HighConsequenceGate(snapshotTTLSeconds: 1.0, reextractionTimeoutSeconds: 3.0, now: { clock1.withLock { $0 } })
        let req1 = ApprovalCaptureRequest(
            consequenceClass: .externalSend, actionKind: .click, actionTargetIdentifier: "#send-btn",
            actionVerb: "Send Email", targetAppName: "Mail", targetPID: 4242, windowID: 9001,
            targetBundleID: "com.apple.mail", targetWindowTitle: "Q4 Report", targetRoleAndLabel: "AXButton:Send",
            targetRectPt: defaultRect, recipientOrDestination: "alice@example.test",
            payloadPreview: "Quarterly summary", fullPayloadBody: "Quarterly summary v1 full body",
            capturedAt: Date(timeIntervalSince1970: 1_010)
        )
        let snap1 = try await gate1.capturePendingReview(request: req1)
        clock1.withLock { $0 = Date(timeIntervalSince1970: 1_010.5) }
        let res1 = await gate1.approveOnce(snapshotID: snap1.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction())))
        if case .rejected(.expiredSnapshot) = res1 {} else { XCTFail("Expected expiredSnapshot after clock caught up, got \(res1)") }
        if case .idle = await gate1.currentState {} else { XCTFail("Expected idle state") }
        if case .rejected(.unknownOrBurnedSnapshot) = await gate1.approveOnce(snapshotID: snap1.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction()))) {} else { XCTFail("Expected unknownOrBurnedSnapshot on retry") }

        // 2. Drift-refreshed snapshot registered at t=1000 with future live.capturedAt=1010; clock catches up to 1010.5.
        let clock2 = Mutex(Date(timeIntervalSince1970: 1_000))
        let gate2 = HighConsequenceGate(snapshotTTLSeconds: 1.0, reextractionTimeoutSeconds: 3.0, now: { clock2.withLock { $0 } })
        let init2 = try await gate2.capturePendingReview(request: makeRequest())
        let drifted2 = ApprovalReextractionContext(
            targetAppName: "Mail", targetPID: 4242, windowID: 9001,
            targetBundleID: "com.apple.mail", targetWindowTitle: "Changed",
            targetRoleAndLabel: "AXButton:Send", targetRectPt: defaultRect,
            recipientOrDestination: "alice@example.test", payloadPreview: "Quarterly summary",
            fullPayloadBody: "Quarterly summary v1 full body",
            capturedAt: Date(timeIntervalSince1970: 1_010)
        )
        let driftRes2 = await gate2.approveOnce(snapshotID: init2.snapshotID, reextractor: StubReextractor(outcome: .extracted(drifted2)))
        guard case .invalidatedByDrift(_, let refreshed2) = driftRes2 else { XCTFail("Expected invalidatedByDrift, got \(driftRes2)"); return }
        clock2.withLock { $0 = Date(timeIntervalSince1970: 1_010.5) }
        let res2 = await gate2.approveOnce(snapshotID: refreshed2.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetWindowTitle: "Changed"))))
        if case .rejected(.expiredSnapshot) = res2 {} else { XCTFail("Expected expiredSnapshot for future refreshed snapshot after catch-up, got \(res2)") }
        if case .idle = await gate2.currentState {} else { XCTFail("Expected idle state") }
        if case .rejected(.unknownOrBurnedSnapshot) = await gate2.approveOnce(snapshotID: refreshed2.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetWindowTitle: "Changed")))) {} else { XCTFail("Expected unknownOrBurnedSnapshot on retry") }

        // 3. Slightly future capturedAt=1000.2 registered at t=1000.0, approved at t=1000.5 (both elapsed and regElapsed <= ttl).
        let clock3 = Mutex(Date(timeIntervalSince1970: 1_000.0))
        let gate3 = HighConsequenceGate(snapshotTTLSeconds: 1.0, reextractionTimeoutSeconds: 3.0, now: { clock3.withLock { $0 } })
        let req3 = ApprovalCaptureRequest(
            consequenceClass: .externalSend, actionKind: .click, actionTargetIdentifier: "#send-btn",
            actionVerb: "Send Email", targetAppName: "Mail", targetPID: 4242, windowID: 9001,
            targetBundleID: "com.apple.mail", targetWindowTitle: "Q4 Report", targetRoleAndLabel: "AXButton:Send",
            targetRectPt: defaultRect, recipientOrDestination: "alice@example.test",
            payloadPreview: "Quarterly summary", fullPayloadBody: "Quarterly summary v1 full body",
            capturedAt: Date(timeIntervalSince1970: 1_000.2)
        )
        let snap3 = try await gate3.capturePendingReview(request: req3)
        clock3.withLock { $0 = Date(timeIntervalSince1970: 1_000.5) }
        let res3 = await gate3.approveOnce(snapshotID: snap3.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction())))
        if case .rejected(.expiredSnapshot) = res3 {} else { XCTFail("Expected expiredSnapshot for slightly future capturedAt, got \(res3)") }

        // 4. Valid slightly older capturedAt=999.7 registered at t=1000.0, approved at t=1000.5 (elapsed = 0.8 <= ttl, regElapsed = 0.5 <= ttl).
        let clock4 = Mutex(Date(timeIntervalSince1970: 1_000.0))
        let gate4 = HighConsequenceGate(snapshotTTLSeconds: 1.0, reextractionTimeoutSeconds: 3.0, now: { clock4.withLock { $0 } })
        let req4 = ApprovalCaptureRequest(
            consequenceClass: .externalSend, actionKind: .click, actionTargetIdentifier: "#send-btn",
            actionVerb: "Send Email", targetAppName: "Mail", targetPID: 4242, windowID: 9001,
            targetBundleID: "com.apple.mail", targetWindowTitle: "Q4 Report", targetRoleAndLabel: "AXButton:Send",
            targetRectPt: defaultRect, recipientOrDestination: "alice@example.test",
            payloadPreview: "Quarterly summary", fullPayloadBody: "Quarterly summary v1 full body",
            capturedAt: Date(timeIntervalSince1970: 999.7)
        )
        let snap4 = try await gate4.capturePendingReview(request: req4)
        clock4.withLock { $0 = Date(timeIntervalSince1970: 1_000.5) }
        let res4 = await gate4.approveOnce(snapshotID: snap4.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction())))
        if case .approved(let token) = res4 {
            XCTAssertEqual(token.approvedAt, Date(timeIntervalSince1970: 1_000.5))
        } else { XCTFail("Expected approved for valid older capturedAt, got \(res4)") }
    }

    func testApproveOnceValidatesExplicitLiveCapturedAtWhenNoDrift() async throws {
        func makeLive(capturedAt: TimeInterval) -> ApprovalReextractionContext {
            ApprovalReextractionContext(
                targetAppName: "Mail", targetPID: 4242, windowID: 9001,
                targetBundleID: "com.apple.mail", targetWindowTitle: "Q4 Report",
                targetRoleAndLabel: "AXButton:Send", targetRectPt: defaultRect,
                recipientOrDestination: "alice@example.test", payloadPreview: "Quarterly summary",
                fullPayloadBody: "Quarterly summary v1 full body",
                capturedAt: Date(timeIntervalSince1970: capturedAt)
            )
        }
        // Invalid live.capturedAt values (stale 900, future 1010, predating registration 999.8) must reject and burn.
        for badLiveAt in [900.0, 1_010.0, 999.8] {
            let timestamps: [Double] = [1_000.0, 1_000.1, 1_000.2, 1_000.5]
            let idxBox = Mutex(0)
            let gate = HighConsequenceGate(
                snapshotTTLSeconds: 1.0, reextractionTimeoutSeconds: 3.0,
                now: { idxBox.withLock { idx in let t = timestamps[min(idx, timestamps.count - 1)]; idx += 1; return Date(timeIntervalSince1970: t) } }
            )
            let snap = try await gate.capturePendingReview(request: makeRequest())
            let res = await gate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeLive(capturedAt: badLiveAt))))
            if case .rejected(.expiredSnapshot) = res {} else { XCTFail("Expected expiredSnapshot for live.capturedAt=\(badLiveAt), got \(res)") }
            if case .idle = await gate.currentState {} else { XCTFail("Expected idle state for live.capturedAt=\(badLiveAt)") }
            if case .rejected(.unknownOrBurnedSnapshot) = await gate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeLive(capturedAt: 1_000.3)))) {} else { XCTFail("Expected unknownOrBurnedSnapshot on retry for \(badLiveAt)") }
        }
        // Valid fresh live.capturedAt values (exact boundaries 1000.0, 1000.5 and interior 1000.3) succeed.
        for goodLiveAt in [1_000.0, 1_000.3, 1_000.5] {
            let timestamps: [Double] = [1_000.0, 1_000.1, 1_000.2, 1_000.5]
            let idxBox = Mutex(0)
            let gate = HighConsequenceGate(
                snapshotTTLSeconds: 1.0, reextractionTimeoutSeconds: 3.0,
                now: { idxBox.withLock { idx in let t = timestamps[min(idx, timestamps.count - 1)]; idx += 1; return Date(timeIntervalSince1970: t) } }
            )
            let snap = try await gate.capturePendingReview(request: makeRequest())
            let res = await gate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeLive(capturedAt: goodLiveAt))))
            if case .approved(let token) = res {
                XCTAssertEqual(token.approvedAt, Date(timeIntervalSince1970: 1_000.5))
            } else { XCTFail("Expected approved for live.capturedAt=\(goodLiveAt), got \(res)") }
        }
        // TTL disabled (nil) still rejects non-finite live.capturedAt values.
        for badNonFinite in [TimeInterval.nan, TimeInterval.infinity] {
            let nilGate = HighConsequenceGate(snapshotTTLSeconds: nil, reextractionTimeoutSeconds: 3.0, now: { Date(timeIntervalSince1970: 1_000.5) })
            let snap = try await nilGate.capturePendingReview(request: makeRequest())
            let res = await nilGate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeLive(capturedAt: badNonFinite))))
            if case .rejected(.expiredSnapshot) = res {} else { XCTFail("Expected expiredSnapshot for nil-TTL non-finite \(badNonFinite), got \(res)") }
            if case .idle = await nilGate.currentState {} else { XCTFail("Expected idle state for nil-TTL non-finite \(badNonFinite)") }
            if case .rejected(.unknownOrBurnedSnapshot) = await nilGate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeLive(capturedAt: 1_000.5)))) {} else { XCTFail("Expected unknownOrBurnedSnapshot on retry") }

            // R59 P2-2: nil-TTL drift with non-finite live.capturedAt burns immediately instead of registering poisoned snapshot.
            let driftNilGate = HighConsequenceGate(snapshotTTLSeconds: nil, reextractionTimeoutSeconds: 3.0, now: { Date(timeIntervalSince1970: 1_000.5) })
            let driftSnap = try await driftNilGate.capturePendingReview(request: makeRequest())
            let driftedBadLive = ApprovalReextractionContext(
                targetAppName: "Mail", targetPID: 4242, windowID: 9001,
                targetBundleID: "com.apple.mail", targetWindowTitle: "Drifted",
                targetRoleAndLabel: "AXButton:Send", targetRectPt: defaultRect,
                recipientOrDestination: "alice@example.test", payloadPreview: "Quarterly summary",
                fullPayloadBody: "Quarterly summary v1 full body",
                capturedAt: Date(timeIntervalSinceReferenceDate: badNonFinite)
            )
            let driftBadRes = await driftNilGate.approveOnce(snapshotID: driftSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(driftedBadLive)))
            if case .rejected(.expiredSnapshot) = driftBadRes {} else { XCTFail("Expected expiredSnapshot for nil-TTL drift non-finite \(badNonFinite), got \(driftBadRes)") }
            if case .idle = await driftNilGate.currentState {} else { XCTFail("Expected idle state for nil-TTL drift non-finite \(badNonFinite)") }
            if case .rejected(.unknownOrBurnedSnapshot) = await driftNilGate.approveOnce(snapshotID: driftSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeLive(capturedAt: 1_000.5)))) {} else { XCTFail("Expected unknownOrBurnedSnapshot on drift retry") }

            // R59 P2-2: nil-TTL initial capture with non-finite request.capturedAt rejects and burns.
            let initNilGate = HighConsequenceGate(snapshotTTLSeconds: nil, reextractionTimeoutSeconds: 3.0, now: { Date(timeIntervalSince1970: 1_000.5) })
            let badInitReq = ApprovalCaptureRequest(
                consequenceClass: .externalSend, actionKind: .click, actionTargetIdentifier: "#send-btn",
                actionVerb: "Send Email", targetAppName: "Mail", targetPID: 4242, windowID: 9001,
                targetBundleID: "com.apple.mail", targetWindowTitle: "Q4 Report", targetRoleAndLabel: "AXButton:Send",
                targetRectPt: defaultRect, recipientOrDestination: "alice@example.test",
                payloadPreview: "Quarterly summary", fullPayloadBody: "Quarterly summary v1 full body",
                capturedAt: Date(timeIntervalSinceReferenceDate: badNonFinite)
            )
            let initBadSnap = try await initNilGate.capturePendingReview(request: badInitReq)
            let initBadRes = await initNilGate.approveOnce(snapshotID: initBadSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction())))
            if case .rejected(.expiredSnapshot) = initBadRes {} else { XCTFail("Expected expiredSnapshot for nil-TTL initial non-finite \(badNonFinite), got \(initBadRes)") }
            if case .idle = await initNilGate.currentState {} else { XCTFail("Expected idle state for nil-TTL initial non-finite \(badNonFinite)") }
            if case .rejected(.unknownOrBurnedSnapshot) = await initNilGate.approveOnce(snapshotID: initBadSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction()))) {} else { XCTFail("Expected unknownOrBurnedSnapshot on initial retry") }

            // R61 P2-2: nil-TTL initial capture with finite request.capturedAt and non-finite registration now() rejects and burns.
            let regCallBox = Mutex(0)
            let regBadGate = HighConsequenceGate(
                snapshotTTLSeconds: nil, reextractionTimeoutSeconds: 3.0,
                now: { regCallBox.withLock { c in c += 1; return c == 1 ? Date(timeIntervalSinceReferenceDate: badNonFinite) : Date(timeIntervalSince1970: 1_000.5) } }
            )
            let finiteInitReq = ApprovalCaptureRequest(
                consequenceClass: .externalSend, actionKind: .click, actionTargetIdentifier: "#send-btn",
                actionVerb: "Send Email", targetAppName: "Mail", targetPID: 4242, windowID: 9001,
                targetBundleID: "com.apple.mail", targetWindowTitle: "Q4 Report", targetRoleAndLabel: "AXButton:Send",
                targetRectPt: defaultRect, recipientOrDestination: "alice@example.test",
                payloadPreview: "Quarterly summary", fullPayloadBody: "Quarterly summary v1 full body",
                capturedAt: Date(timeIntervalSince1970: 1_000.0)
            )
            let regBadSnap = try await regBadGate.capturePendingReview(request: finiteInitReq)
            let regBadRes = await regBadGate.approveOnce(snapshotID: regBadSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeLive(capturedAt: 1_000.3))))
            if case .rejected(.expiredSnapshot) = regBadRes {} else { XCTFail("Expected expiredSnapshot for nil-TTL non-finite registration now()=\(badNonFinite), got \(regBadRes)") }
            if case .idle = await regBadGate.currentState {} else { XCTFail("Expected idle state for nil-TTL non-finite registration now()=\(badNonFinite)") }
            if case .rejected(.unknownOrBurnedSnapshot) = await regBadGate.approveOnce(snapshotID: regBadSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeLive(capturedAt: 1_000.3)))) {} else { XCTFail("Expected unknownOrBurnedSnapshot on non-finite registration retry") }

            // R61 P2-2: nil-TTL drift refresh with finite live.capturedAt and non-finite drift-refresh now() rejects and burns.
            let driftNowBox = Mutex(0)
            let driftNowSeq: [Date] = [Date(timeIntervalSince1970: 1_000.0), Date(timeIntervalSince1970: 1_000.1), Date(timeIntervalSince1970: 1_000.2), Date(timeIntervalSinceReferenceDate: badNonFinite)]
            let driftBadNowGate = HighConsequenceGate(
                snapshotTTLSeconds: nil, reextractionTimeoutSeconds: 3.0,
                now: { driftNowBox.withLock { i in let d = driftNowSeq[min(i, driftNowSeq.count - 1)]; i += 1; return d } }
            )
            let driftNowSnap = try await driftBadNowGate.capturePendingReview(request: finiteInitReq)
            let driftedFiniteLive = ApprovalReextractionContext(
                targetAppName: "Mail", targetPID: 4242, windowID: 9001,
                targetBundleID: "com.apple.mail", targetWindowTitle: "Drifted",
                targetRoleAndLabel: "AXButton:Send", targetRectPt: defaultRect,
                recipientOrDestination: "alice@example.test", payloadPreview: "Quarterly summary",
                fullPayloadBody: "Quarterly summary v1 full body",
                capturedAt: Date(timeIntervalSince1970: 1_000.3)
            )
            let driftNowRes = await driftBadNowGate.approveOnce(snapshotID: driftNowSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(driftedFiniteLive)))
            if case .rejected(.expiredSnapshot) = driftNowRes {} else { XCTFail("Expected expiredSnapshot for nil-TTL drift non-finite now()=\(badNonFinite), got \(driftNowRes)") }
            if case .idle = await driftBadNowGate.currentState {} else { XCTFail("Expected idle state for nil-TTL drift non-finite now()=\(badNonFinite)") }
            if case .rejected(.unknownOrBurnedSnapshot) = await driftBadNowGate.approveOnce(snapshotID: driftNowSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeLive(capturedAt: 1_000.3)))) {} else { XCTFail("Expected unknownOrBurnedSnapshot on drift non-finite now() retry") }
        }
        // Older pending.capturedAt=999.7 registered at 1000.0 anchors live.capturedAt at max(999.7, 1000.0) = 1000.0.
        let olderReq = ApprovalCaptureRequest(
            consequenceClass: .externalSend, actionKind: .click, actionTargetIdentifier: "#send-btn",
            actionVerb: "Send Email", targetAppName: "Mail", targetPID: 4242, windowID: 9001,
            targetBundleID: "com.apple.mail", targetWindowTitle: "Q4 Report", targetRoleAndLabel: "AXButton:Send",
            targetRectPt: defaultRect, recipientOrDestination: "alice@example.test",
            payloadPreview: "Quarterly summary", fullPayloadBody: "Quarterly summary v1 full body",
            capturedAt: Date(timeIntervalSince1970: 999.7)
        )
        for (liveAt, shouldApprove) in [(999.8, false), (1_000.0, true)] {
            let timestamps: [Double] = [1_000.0, 1_000.1, 1_000.2, 1_000.5]
            let idxBox = Mutex(0)
            let anchorGate = HighConsequenceGate(
                snapshotTTLSeconds: 1.0, reextractionTimeoutSeconds: 3.0,
                now: { idxBox.withLock { idx in let t = timestamps[min(idx, timestamps.count - 1)]; idx += 1; return Date(timeIntervalSince1970: t) } }
            )
            let snap = try await anchorGate.capturePendingReview(request: olderReq)
            let res = await anchorGate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeLive(capturedAt: liveAt))))
            if shouldApprove {
                if case .approved(let token) = res { XCTAssertEqual(token.approvedAt, Date(timeIntervalSince1970: 1_000.5)) }
                else { XCTFail("Expected approved at anchor live.capturedAt=\(liveAt), got \(res)") }
            } else {
                if case .rejected(.expiredSnapshot) = res {} else { XCTFail("Expected expiredSnapshot for live.capturedAt=\(liveAt) < registeredAt, got \(res)") }
                if case .idle = await anchorGate.currentState {} else { XCTFail("Expected idle state") }
            }
        }
    }

    func testManifestDetectsAncestorSiblingCreationAcrossMultipleRoots() throws {
        let tempDir = try makeTempDir(prefix: "skydive-r58-multiroots")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dirA = tempDir.appendingPathComponent("a")
        let dirB = tempDir.appendingPathComponent("b")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        let targetA = dirA.appendingPathComponent("target.bin")
        let targetB = dirB.appendingPathComponent("target.bin")
        try Data("a".utf8).write(to: targetA)
        try Data("b".utf8).write(to: targetB)

        var hookFired = false
        XCTAssertThrowsError(try HighConsequenceFileManifest.compute(for: [targetA, targetB]) { path in
            if path.hasSuffix("/b/target.bin") {
                hookFired = true
                try Data("sibling".utf8).write(to: dirA.appendingPathComponent("sibling.bin"))
            }
        }) { error in
            guard case .concurrentModification(let modPath)? = error as? FileManifestError else {
                XCTFail("Expected concurrentModification on earlier root ancestor a, got \(error)"); return
            }
            XCTAssertEqual(URL(fileURLWithPath: modPath).lastPathComponent, "a")
        }
        XCTAssertTrue(hookFired)

        // R60 P2-1: Exercise production UTF-8 ancestor key dedup helper directly with canonically equal NFC/NFD paths.
        let nfcPath = "/tmp/caf\u{00E9}", nfdPath = "/tmp/cafe\u{0301}"
        XCTAssertEqual(nfcPath, nfdPath)
        var seenKeys = Set<[UInt8]>()
        XCTAssertTrue(HighConsequenceFileManifest.recordAncestorKey(nfcPath, into: &seenKeys))
        XCTAssertTrue(HighConsequenceFileManifest.recordAncestorKey(nfdPath, into: &seenKeys))
        XCTAssertFalse(HighConsequenceFileManifest.recordAncestorKey(nfcPath, into: &seenKeys))
        XCTAssertEqual(seenKeys.count, 2)
        let dirNFC = tempDir.appendingPathComponent("a_\u{00E9}")
        let dirNFD = tempDir.appendingPathComponent("b_e\u{0301}")
        try FileManager.default.createDirectory(at: dirNFC, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirNFD, withIntermediateDirectories: true)
        let targetNFC = dirNFC.appendingPathComponent("target.bin")
        let targetNFD = dirNFD.appendingPathComponent("target.bin")
        try Data("nfc".utf8).write(to: targetNFC)
        try Data("nfd".utf8).write(to: targetNFD)
        var uniHookFired = false
        XCTAssertThrowsError(try HighConsequenceFileManifest.compute(for: [targetNFC, targetNFD]) { path in
            if path.hasSuffix("/target.bin"),
               URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent.unicodeScalars.starts(with: "b_".unicodeScalars) {
                uniHookFired = true
                try Data("sibling".utf8).write(to: dirNFC.appendingPathComponent("sibling.bin"))
            }
        }) { error in
            guard case .concurrentModification(let modPath)? = error as? FileManifestError else {
                XCTFail("Expected concurrentModification on Unicode ancestor, got \(error)"); return
            }
            XCTAssertTrue(URL(fileURLWithPath: modPath).lastPathComponent.unicodeScalars.starts(with: "a_".unicodeScalars))
        }
        XCTAssertTrue(uniHookFired)
    }

    func testManifestDigestIsOrderIndependentForCanonicallyEquivalentUnicodePaths() throws {
        let hash = String(repeating: "a", count: 64)
        let nfcEntry = FileManifestEntry(
            relativePath: "caf\u{00E9}/f.txt", canonicalPath: "/tmp/caf\u{00E9}/f.txt",
            kind: .regularFile, inode: 42, device: 1, mtimeNanoseconds: 100, byteSize: 5, sha256Hex: hash
        )
        let nfdEntry = FileManifestEntry(
            relativePath: "cafe\u{0301}/f.txt", canonicalPath: "/tmp/cafe\u{0301}/f.txt",
            kind: .regularFile, inode: 42, device: 1, mtimeNanoseconds: 100, byteSize: 5, sha256Hex: hash
        )
        XCTAssertEqual(nfcEntry.canonicalPath, nfdEntry.canonicalPath)
        XCTAssertNotEqual(Array(nfcEntry.canonicalPath.utf8), Array(nfdEntry.canonicalPath.utf8))
        let d1 = try HighConsequenceFileManifest.digestHex(of: [nfcEntry, nfdEntry])
        let d2 = try HighConsequenceFileManifest.digestHex(of: [nfdEntry, nfcEntry])
        XCTAssertNotNil(d1)
        XCTAssertEqual(d1, d2)
        XCTAssertEqual(
            HighConsequenceFileManifest.sortedEntries([nfcEntry, nfdEntry]).map { Array($0.canonicalPath.utf8) },
            HighConsequenceFileManifest.sortedEntries([nfdEntry, nfcEntry]).map { Array($0.canonicalPath.utf8) }
        )
    }

    func testRound62_P1_1_RejectsMissingOrBlankRecipientOrDestinationForSendAndPublish() async throws {
        let blankValues = ["", "   ", "\n\t  ", "\u{00A0} \u{3000}"]
        for cls in [ConsequenceClass.externalSend, .publicPublish] {
            for blank in blankValues {
                let gate = HighConsequenceGate()
                do {
                    _ = try await gate.capturePendingReview(request: makeRequest(consequenceClass: cls, recipientOrDestination: blank))
                    XCTFail("Expected missingRecipientOrDestination for \(cls) blank=\(blank.debugDescription)")
                } catch let error as ApprovalValidationError {
                    XCTAssertEqual(error, .missingRecipientOrDestination(cls))
                }
                if case .idle = await gate.currentState {} else { XCTFail("Expected idle after rejected blank capture for \(cls)") }
            }

            for blank in ["", " \t\n "] {
                let gate = HighConsequenceGate()
                let snap = try await gate.capturePendingReview(request: makeRequest(consequenceClass: cls, recipientOrDestination: "alice@example.test"))
                let res = await gate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(recipientOrDestination: blank))))
                if case .reextractionFailed = res {} else { XCTFail("Expected reextractionFailed for \(cls) blank live=\(blank.debugDescription), got \(res)") }
                if case .idle = await gate.currentState {} else { XCTFail("Expected idle after blank reextraction for \(cls)") }
                let retry = await gate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(recipientOrDestination: "alice@example.test"))))
                if case .rejected(.unknownOrBurnedSnapshot) = retry {} else { XCTFail("Expected unknownOrBurnedSnapshot on retry for \(cls), got \(retry)") }
            }
        }

        // Escalation from externalSend to publicPublish with blank live destination must burn and fail.
        let escGate = HighConsequenceGate()
        let escSnap = try await escGate.capturePendingReview(request: makeRequest(consequenceClass: .externalSend, recipientOrDestination: "alice@example.test"))
        let escRes = await escGate.approveOnce(snapshotID: escSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(recipientOrDestination: "   ", updatedConsequenceClass: .publicPublish))))
        if case .reextractionFailed = escRes {} else { XCTFail("Expected reextractionFailed on escalated blank destination, got \(escRes)") }
        if case .idle = await escGate.currentState {} else { XCTFail("Expected idle after escalated blank destination") }

        // Permanent delete control: valid file manifest with empty recipientOrDestination remains allowed.
        let tempDir = try makeTempDir(prefix: "skydive-r62-perm")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("item.bin")
        try Data("x".utf8).write(to: fileURL)
        let manifest = try HighConsequenceGate.computeFileManifest(for: [fileURL])
        let delGate = HighConsequenceGate()
        let delSnap = try await delGate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, actionVerb: "Delete Forever", targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: "", fullPayloadBody: nil, fileManifestEntries: manifest))
        let delRes = await delGate.approveOnce(snapshotID: delSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: "", fullPayloadBody: nil, fileManifestEntries: manifest))))
        if case .approved = delRes {} else { XCTFail("Expected permanentDelete with empty recipientOrDestination to approve, got \(delRes)") }
    }

    func testRound62_P2_1_ApprovedSingleFireMatchesSnapshotWithWithinToleranceRectShift() async throws {
        let shiftedRect = CGRect(x: 104, y: 102, width: 80, height: 32)
        let gate = HighConsequenceGate()
        let snap = try await gate.capturePendingReview(request: makeRequest(targetRectPt: defaultRect))
        let res = await gate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetRectPt: shiftedRect))))
        guard case .approved(let token) = res else { XCTFail("Expected approved with within-tolerance rect shift, got \(res)"); return }
        XCTAssertEqual(token.targetRectPt, shiftedRect)
        XCTAssertTrue(token.matches(snapshot: snap))
        var updatedSnap = snap; updatedSnap.targetRectPt = shiftedRect
        XCTAssertTrue(token.matches(snapshot: updatedSnap))

        for badRect in [CGRect(x: 101, y: 100, width: 80, height: 32), CGRect(x: 200, y: 200, width: 80, height: 32), .zero] {
            var tampered = snap; tampered.targetRectPt = badRect
            XCTAssertFalse(token.matches(snapshot: tampered), "Expected matches==false for rect \(badRect)")
        }
        var titleTampered = snap; titleTampered.targetWindowTitle = "Other Window"
        XCTAssertFalse(token.matches(snapshot: titleTampered))
        var hashTampered = snap; hashTampered.payloadSHA256Hex = String(repeating: "0", count: 64)
        XCTAssertFalse(token.matches(snapshot: hashTampered))
        var idTampered = snap; idTampered.snapshotID = UUID()
        XCTAssertFalse(token.matches(snapshot: idTampered))
        var destTampered = snap; destTampered.recipientOrDestination = "evil@example.test"
        XCTAssertFalse(token.matches(snapshot: destTampered))
        var previewTampered = snap; previewTampered.payloadPreview = "Tampered preview"
        XCTAssertFalse(token.matches(snapshot: previewTampered))
        let fakeEntry = FileManifestEntry(relativePath: "fake.bin", canonicalPath: "/tmp/fake.bin", kind: .regularFile, inode: 1, device: 1, mtimeNanoseconds: 1, byteSize: 1, sha256Hex: String(repeating: "f", count: 64))
        var manifestTampered = snap; manifestTampered.fileManifestEntries = [fakeEntry]
        XCTAssertFalse(token.matches(snapshot: manifestTampered))
        var verbTampered = snap; verbTampered.actionVerb = "Other Verb"
        XCTAssertFalse(token.matches(snapshot: verbTampered))
        var appTampered = snap; appTampered.targetAppName = "Other App"
        XCTAssertFalse(token.matches(snapshot: appTampered))
        var capturedTampered = snap; capturedTampered.capturedAt = snap.capturedAt.addingTimeInterval(1)
        XCTAssertFalse(token.matches(snapshot: capturedTampered))
        var noticeTampered = snap; noticeTampered.driftNotice = "Tampered notice"
        XCTAssertFalse(token.matches(snapshot: noticeTampered))

        XCTAssertFalse(token.tryConsume(for: snap.dispatchContext))
        XCTAssertFalse(token.isConsumed)
        XCTAssertTrue(token.tryConsume(for: token.boundContext))
        XCTAssertTrue(token.isConsumed)
        XCTAssertFalse(token.tryConsume(for: token.boundContext))

        // Permanent delete: mutating fileManifestEntries while preserving fileManifestSHA256Hex must fail matches(snapshot:).
        let tempDir = try makeTempDir(prefix: "skydive-r63-match")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("real.bin")
        try Data("payload".utf8).write(to: fileURL)
        let manifest = try HighConsequenceGate.computeFileManifest(for: [fileURL])
        let delGate = HighConsequenceGate()
        let delSnap = try await delGate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, actionVerb: "Delete Forever", targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: fileURL.path, fullPayloadBody: nil, fileManifestEntries: manifest))
        let delRes = await delGate.approveOnce(snapshotID: delSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: fileURL.path, fullPayloadBody: nil, fileManifestEntries: manifest))))
        guard case .approved(let delToken) = delRes else { XCTFail("Expected delete approved, got \(delRes)"); return }
        XCTAssertTrue(delToken.matches(snapshot: delSnap))
        var delEntries = delSnap.fileManifestEntries
        delEntries[0].relativePath = "other.bin"
        var delTampered = delSnap; delTampered.fileManifestEntries = delEntries
        XCTAssertEqual(delTampered.fileManifestSHA256Hex, delSnap.fileManifestSHA256Hex)
        XCTAssertFalse(delToken.matches(snapshot: delTampered))
    }

    func testRound64_P2_1_MatchesAndDriftDistinguishCanonicallyEquivalentUTF8Strings() async throws {
        let tempDir = try makeTempDir(prefix: "skydive-r64-utf8")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("caf\u{00E9}.bin")
        try Data("utf8".utf8).write(to: fileURL)
        let manifest = try HighConsequenceGate.computeFileManifest(for: [fileURL])
        let origRel = manifest[0].relativePath
        let nfdRel = origRel.decomposedStringWithCanonicalMapping
        let altRel = origRel.utf8.elementsEqual(nfdRel.utf8) ? origRel.precomposedStringWithCanonicalMapping : nfdRel
        let origCanon = manifest[0].canonicalPath
        let nfdCanon = origCanon.decomposedStringWithCanonicalMapping
        let altCanon = origCanon.utf8.elementsEqual(nfdCanon.utf8) ? origCanon.precomposedStringWithCanonicalMapping : nfdCanon
        XCTAssertEqual(origRel, altRel)
        XCTAssertNotEqual(Array(origRel.utf8), Array(altRel.utf8))
        XCTAssertEqual(origCanon, altCanon)
        XCTAssertNotEqual(Array(origCanon.utf8), Array(altCanon.utf8))

        let delGate = HighConsequenceGate()
        let delSnap = try await delGate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, actionVerb: "Delete Forever", targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: fileURL.path, fullPayloadBody: nil, fileManifestEntries: manifest))
        let delRes = await delGate.approveOnce(snapshotID: delSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: fileURL.path, fullPayloadBody: nil, fileManifestEntries: manifest))))
        guard case .approved(let delToken) = delRes else { XCTFail("Expected delete approved, got \(delRes)"); return }
        XCTAssertTrue(delToken.matches(snapshot: delSnap))

        var relEntries = delSnap.fileManifestEntries; relEntries[0].relativePath = altRel
        var relTampered = delSnap; relTampered.fileManifestEntries = relEntries
        XCTAssertEqual(relTampered.fileManifestEntries[0].relativePath, delSnap.fileManifestEntries[0].relativePath)
        XCTAssertEqual(relTampered.fileManifestSHA256Hex, delSnap.fileManifestSHA256Hex)
        XCTAssertFalse(delToken.matches(snapshot: relTampered))

        var canonEntries = delSnap.fileManifestEntries; canonEntries[0].canonicalPath = altCanon
        var canonTampered = delSnap; canonTampered.fileManifestEntries = canonEntries
        XCTAssertEqual(canonTampered.fileManifestEntries[0].canonicalPath, delSnap.fileManifestEntries[0].canonicalPath)
        XCTAssertEqual(canonTampered.fileManifestSHA256Hex, delSnap.fileManifestSHA256Hex)
        XCTAssertFalse(delToken.matches(snapshot: canonTampered))

        let nfcDest = "caf\u{00E9}@example.test", nfdDest = "cafe\u{0301}@example.test"
        XCTAssertEqual(nfcDest, nfdDest)
        XCTAssertNotEqual(Array(nfcDest.utf8), Array(nfdDest.utf8))
        let sendGate = HighConsequenceGate()
        let sendSnap = try await sendGate.capturePendingReview(request: makeRequest(recipientOrDestination: nfcDest))
        let driftRes = await sendGate.approveOnce(snapshotID: sendSnap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(recipientOrDestination: nfdDest))))
        guard case .invalidatedByDrift(.recipientOrDestinationChanged, _) = driftRes else {
            XCTFail("Expected recipientOrDestinationChanged for NFC->NFD drift, got \(driftRes)"); return
        }

        let sendGate2 = HighConsequenceGate()
        let sendSnap2 = try await sendGate2.capturePendingReview(request: makeRequest(recipientOrDestination: nfcDest))
        let okRes = await sendGate2.approveOnce(snapshotID: sendSnap2.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(recipientOrDestination: nfcDest))))
        guard case .approved(let sendToken) = okRes else { XCTFail("Expected send approved, got \(okRes)"); return }
        var nfdTampered = sendSnap2; nfdTampered.recipientOrDestination = nfdDest
        XCTAssertEqual(nfdTampered.recipientOrDestination, sendSnap2.recipientOrDestination)
        XCTAssertEqual(nfdTampered.payloadSHA256Hex, sendSnap2.payloadSHA256Hex)
        XCTAssertFalse(sendToken.matches(snapshot: nfdTampered))

        // R65 P2-1: NFC -> NFD targetRoleAndLabel change requires re-classification and refreshes actionVerb.
        let nfcRole = "AXButton:Caf\u{00E9}", nfdRole = "AXButton:Cafe\u{0301}"
        XCTAssertEqual(nfcRole, nfdRole)
        XCTAssertNotEqual(Array(nfcRole.utf8), Array(nfdRole.utf8))
        let roleGate1 = HighConsequenceGate()
        let roleSnap1 = try await roleGate1.capturePendingReview(request: makeRequest(targetRoleAndLabel: nfcRole))
        let roleNoReclass = await roleGate1.approveOnce(snapshotID: roleSnap1.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetRoleAndLabel: nfdRole, updatedConsequenceClass: nil))))
        if case .reextractionFailed = roleNoReclass {} else { XCTFail("Expected reextractionFailed for NFC->NFD role without updatedConsequenceClass, got \(roleNoReclass)") }
        if case .idle = await roleGate1.currentState {} else { XCTFail("Expected idle after NFC->NFD role rejection") }
        let roleRetry = await roleGate1.approveOnce(snapshotID: roleSnap1.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetRoleAndLabel: nfcRole))))
        if case .rejected(.unknownOrBurnedSnapshot) = roleRetry {} else { XCTFail("Expected unknownOrBurnedSnapshot on retry, got \(roleRetry)") }

        let roleGate2 = HighConsequenceGate()
        let roleSnap2 = try await roleGate2.capturePendingReview(request: makeRequest(targetRoleAndLabel: nfcRole))
        let roleReclass = await roleGate2.approveOnce(snapshotID: roleSnap2.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetRoleAndLabel: nfdRole, updatedConsequenceClass: .externalSend, updatedActionVerb: nil))))
        guard case .invalidatedByDrift(.targetRoleAndLabelChanged, let refreshedRole) = roleReclass else {
            XCTFail("Expected targetRoleAndLabelChanged for NFC->NFD role with re-classification, got \(roleReclass)"); return
        }
        XCTAssertTrue(refreshedRole.actionVerb.utf8.elementsEqual("External Send (AXButton:Cafe\u{0301})".utf8), "Expected refreshed actionVerb with NFD role, got \(refreshedRole.actionVerb.debugDescription)")
    }

    func testRound104_P2_3_RejectsDuplicateOrConflictingManifestCanonicalPath() async throws {
        let h1 = String(repeating: "a", count: 64), h2 = String(repeating: "b", count: 64)
        let base = FileManifestEntry(relativePath: "file.bin", canonicalPath: "/tmp/dup-test/file.bin", kind: .regularFile, inode: 10, device: 1, mtimeNanoseconds: 100, byteSize: 4, sha256Hex: h1)
        let diffInode = FileManifestEntry(relativePath: "file.bin", canonicalPath: "/tmp/dup-test/file.bin", kind: .regularFile, inode: 11, device: 1, mtimeNanoseconds: 100, byteSize: 4, sha256Hex: h1)
        let diffDigest = FileManifestEntry(relativePath: "file.bin", canonicalPath: "/tmp/dup-test/file.bin", kind: .regularFile, inode: 10, device: 1, mtimeNanoseconds: 100, byteSize: 4, sha256Hex: h2)

        for pair in [[base, diffInode], [base, diffDigest], [base, base]] {
            XCTAssertThrowsError(try HighConsequenceFileManifest.digestHex(of: pair)) { err in
                guard case FileManifestError.invalidEntry = err else { XCTFail("Expected invalidEntry, got \(err)"); return }
            }
            XCTAssertNil(HighConsequenceFileManifest.computeSHA256Hex(entries: pair))
        }

        let capGate = HighConsequenceGate()
        do {
            _ = try await capGate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, actionVerb: "Delete Forever", targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: base.canonicalPath, fullPayloadBody: nil, fileManifestEntries: [base, diffInode]))
            XCTFail("Expected invalidFileManifest error for conflicting duplicate canonicalPath")
        } catch ApprovalValidationError.invalidFileManifest {}

        let reGate = HighConsequenceGate()
        let snap = try await reGate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, actionVerb: "Delete Forever", targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: base.canonicalPath, fullPayloadBody: nil, fileManifestEntries: [base]))
        let reRes = await reGate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: base.canonicalPath, fullPayloadBody: nil, fileManifestEntries: [base, diffDigest]))))
        if case .reextractionFailed = reRes {} else { XCTFail("Expected reextractionFailed for conflicting duplicate canonicalPath, got \(reRes)") }
        let retryRes = await reGate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: base.canonicalPath, fullPayloadBody: nil, fileManifestEntries: [base]))))
        if case .rejected(.unknownOrBurnedSnapshot) = retryRes {} else { XCTFail("Expected unknownOrBurnedSnapshot on retry, got \(retryRes)") }

        let tempDir = try makeTempDir(prefix: "skydive-r104-dup")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("same.bin")
        try Data("data".utf8).write(to: fileURL)
        let deduped = try HighConsequenceFileManifest.compute(for: [fileURL, fileURL])
        XCTAssertEqual(deduped.count, 1)
        XCTAssertNotNil(try HighConsequenceFileManifest.digestHex(of: deduped))
    }

    func testRound109_P2_2_RejectsNonCanonicalManifestPathsAndAliases() async throws {
        let h1 = String(repeating: "a", count: 64), h2 = String(repeating: "b", count: 64)
        func entry(rel: String = "a", canon: String, inode: UInt64 = 10, hex: String = h1) -> FileManifestEntry {
            FileManifestEntry(relativePath: rel, canonicalPath: canon, kind: .regularFile, inode: inode, device: 1, mtimeNanoseconds: 100, byteSize: 4, sha256Hex: hex)
        }
        let base = entry(canon: "/tmp/a")
        let badCanons = ["/tmp/./a", "/tmp//a", "/tmp/a/", "/tmp/.", "/", "//", "/./a"]
        for bad in badCanons {
            let alias = entry(canon: bad, inode: 11, hex: h2)
            XCTAssertThrowsError(try HighConsequenceFileManifest.validateEntry(alias), "Expected invalidEntry for \(bad)") { err in
                guard case FileManifestError.invalidEntry = err else { XCTFail("Expected invalidEntry, got \(err)"); return }
            }
            for list in [[alias], [base, alias]] {
                XCTAssertThrowsError(try HighConsequenceFileManifest.digestHex(of: list)) { err in
                    guard case FileManifestError.invalidEntry = err else { XCTFail("Expected invalidEntry, got \(err)"); return }
                }
                XCTAssertNil(HighConsequenceFileManifest.computeSHA256Hex(entries: list))
            }
            let capGate = HighConsequenceGate()
            do {
                _ = try await capGate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, actionVerb: "Delete Forever", targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: base.canonicalPath, fullPayloadBody: nil, fileManifestEntries: [base, alias]))
                XCTFail("Expected invalidFileManifest for alias \(bad)")
            } catch ApprovalValidationError.invalidFileManifest {}

            let reGate = HighConsequenceGate()
            let snap = try await reGate.capturePendingReview(request: makeRequest(consequenceClass: .permanentDelete, actionVerb: "Delete Forever", targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: base.canonicalPath, fullPayloadBody: nil, fileManifestEntries: [base]))
            let reRes = await reGate.approveOnce(snapshotID: snap.snapshotID, reextractor: StubReextractor(outcome: .extracted(makeReextraction(targetBundleID: "com.apple.finder", targetWindowTitle: "Trash", targetRoleAndLabel: "AXButton:Delete Forever", recipientOrDestination: base.canonicalPath, fullPayloadBody: nil, fileManifestEntries: [base, alias]))))
            if case .reextractionFailed = reRes {} else { XCTFail("Expected reextractionFailed for alias \(bad), got \(reRes)") }
        }

        for badRel in [".", "./a", "a/./b", "a//b", "a/"] {
            let bad = entry(rel: badRel, canon: "/tmp/a")
            XCTAssertThrowsError(try HighConsequenceFileManifest.validateEntry(bad), "Expected invalidEntry for rel \(badRel)") { err in
                guard case FileManifestError.invalidEntry = err else { XCTFail("Expected invalidEntry, got \(err)"); return }
            }
            XCTAssertThrowsError(try HighConsequenceFileManifest.digestHex(of: [bad]))
        }

        for (rel, canon) in [(".hidden", "/tmp/.hidden"), ("dir/.hidden/file.bin", "/tmp/dir/.hidden/file.bin"), ("..hidden", "/tmp/..hidden")] {
            let valid = entry(rel: rel, canon: canon)
            XCTAssertNoThrow(try HighConsequenceFileManifest.validateEntry(valid))
            XCTAssertNotNil(try HighConsequenceFileManifest.digestHex(of: [valid]))
        }

        let tempDir = try makeTempDir(prefix: "skydive-r109-alias")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("same.bin")
        try Data("data".utf8).write(to: fileURL)
        let dotURL = URL(fileURLWithPath: tempDir.path + "/./same.bin")
        let slashURL = URL(fileURLWithPath: tempDir.path + "//same.bin")
        let deduped = try HighConsequenceFileManifest.compute(for: [fileURL, dotURL, slashURL])
        XCTAssertEqual(deduped.count, 1)
        XCTAssertNoThrow(try HighConsequenceFileManifest.validateEntry(deduped[0]))
        XCTAssertNotNil(try HighConsequenceFileManifest.digestHex(of: deduped))
    }
}
