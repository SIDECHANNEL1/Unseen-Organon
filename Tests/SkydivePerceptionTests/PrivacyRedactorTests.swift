import CoreGraphics
import Foundation
import SkydiveCore
@testable import SkydivePerception
import XCTest

final class PrivacyRedactorTests: XCTestCase {
    private let redactor = PrivacyRedactor()
    private let defaultRect = CGRect(x: 40, y: 120, width: 260, height: 28)

    private func makeCandidate(
        id: String = "#e1",
        role: String = "AXTextField",
        subrole: String? = nil,
        title: String? = nil,
        descriptionText: String? = nil,
        valuePreview: String? = nil,
        enabled: Bool = true,
        focused: Bool = false,
        rect: CGRect? = nil
    ) -> CandidateElement {
        CandidateElement(
            id: id,
            snapshotEpoch: 42,
            pid: 5150,
            bundleID: "com.example.App",
            windowID: 901,
            role: role,
            subrole: subrole,
            title: title,
            descriptionText: descriptionText,
            valuePreview: valuePreview,
            enabled: enabled,
            focused: focused,
            screenRectPt: rect ?? defaultRect
        )
    }

    func testRedactionAuditSummaryEmptyAndCombination() {
        let empty = RedactionAuditSummary.empty
        XCTAssertEqual(empty.secureFieldCount, 0)
        XCTAssertEqual(empty.secretPatternCount, 0)
        XCTAssertFalse(empty.didRedact)

        let a = RedactionAuditSummary(secureFieldCount: 2, secretPatternCount: 1)
        let b = RedactionAuditSummary(secureFieldCount: 0, secretPatternCount: 3)
        XCTAssertTrue(a.didRedact)
        XCTAssertTrue(b.didRedact)
        XCTAssertEqual(a + b, RedactionAuditSummary(secureFieldCount: 2, secretPatternCount: 4))

        var acc = RedactionAuditSummary.empty
        acc += a
        acc += b
        XCTAssertEqual(acc, RedactionAuditSummary(secureFieldCount: 2, secretPatternCount: 4))
        XCTAssertEqual(RedactionAuditSummary(secureFieldCount: -1, secretPatternCount: -5), .empty)
    }

    func testAXSecureTextFieldByRoleAndSubrole() {
        let secret = "synth-secret-value-991"
        for (role, id, title, subrole, val, enabled, focused) in [
            ("AXSecureTextField", "#e10", "Login", String?.none, String?(secret), false, true),
            ("AXSecureTextField", "#e11", "Empty Secret", nil, nil, true, false),
            ("AXTextField", "#e12", "Vault Key", "AXSecureTextField", secret, true, false)
        ] {
            let candidate = makeCandidate(id: id, role: role, subrole: subrole, title: title, valuePreview: val, enabled: enabled, focused: focused)
            XCTAssertTrue(PrivacyRedactor.isSecureField(candidate))
            let (redacted, summary) = PrivacyRedactor.redact(candidate: candidate)
            XCTAssertEqual(redacted.valuePreview, PrivacyRedactor.securePlaceholder)
            XCTAssertEqual(summary, RedactionAuditSummary(secureFieldCount: 1, secretPatternCount: 0))
            XCTAssertTrue(summary.didRedact)
            XCTAssertEqual(redacted.id, candidate.id)
            XCTAssertEqual(redacted.role, candidate.role)
            XCTAssertEqual(redacted.subrole, candidate.subrole)
            XCTAssertEqual(redacted.title, candidate.title)
            XCTAssertEqual(redacted.screenRectPt, candidate.screenRectPt)
            XCTAssertEqual(redacted.enabled, candidate.enabled)
            XCTAssertEqual(redacted.focused, candidate.focused)
            XCTAssertFalse((redacted.valuePreview ?? "").contains(secret))
        }
    }

    func testEnglishSensitiveEditableFieldsRedacted() {
        let labels = [
            "Password", "Passcode", "PIN", "OTP", "One-Time Code",
            "2FA", "TOTP", "Secret", "API Key", "api_key", "apikey",
            "Token", "CVV", "CVC", "Security Code", "Card Number",
            "Credit Card", "SSN"
        ]
        let roles = ["AXTextField", "AXTextArea", "AXComboBox"]

        for (index, label) in labels.enumerated() {
            let role = roles[index % roles.count]
            let secret = "synth-en-\(index)-value"
            let byTitle = makeCandidate(id: "#e\(index)", role: role, title: label, valuePreview: secret)
            let byDesc = makeCandidate(id: "#e\(index + 100)", role: role, descriptionText: "Enter \(label)", valuePreview: secret)

            for candidate in [byTitle, byDesc] {
                XCTAssertTrue(redactor.isSecureField(candidate), "Expected secure for label '\(label)' role '\(role)'")
                let (out, summary) = redactor.redact(candidate: candidate)
                XCTAssertEqual(out.valuePreview, "⟦secure⟧")
                XCTAssertEqual(summary.secureFieldCount, 1)
                XCTAssertEqual(out.title, candidate.title)
                XCTAssertFalse((out.valuePreview ?? "").contains(secret))
            }
        }
    }

    func testJapaneseSensitiveEditableFieldsRedacted() {
        let labels = [
            "パスワード", "暗証番号", "認証コード", "ワンタイム", "セキュリティコード",
            "カード番号", "クレジットカード", "マイナンバー", "シークレット", "APIキー", "トークン"
        ]
        for (index, label) in labels.enumerated() {
            let secret = "秘密テスト値\(index)"
            let candidate = makeCandidate(id: "#j\(index)", role: "AXTextField", title: label, valuePreview: secret)
            XCTAssertTrue(redactor.isSecureField(candidate), "Expected secure for JA label '\(label)'")
            let (out, summary) = redactor.redact(candidate: candidate)
            XCTAssertEqual(out.valuePreview, "⟦secure⟧")
            XCTAssertEqual(out.title, label)
            XCTAssertEqual(summary.secureFieldCount, 1)
            XCTAssertFalse((out.valuePreview ?? "").contains(secret))
        }
    }

    func testNonSensitiveEditableFieldsAndNonEditableRolesPreserved() {
        let benignFields = [
            "Shipping Address", "Shopping List", "Pinned Notes",
            "Footpath", "Classname", "Search"
        ]
        for label in benignFields {
            let candidate = makeCandidate(role: "AXTextField", title: label, valuePreview: "hello world")
            XCTAssertFalse(redactor.isSecureField(candidate), "Unexpected secure match for '\(label)'")
            let (out, summary) = redactor.redact(candidate: candidate)
            XCTAssertEqual(out, candidate)
            XCTAssertEqual(summary, .empty)
        }

        let button = makeCandidate(id: "#e2", role: "AXButton", title: "Change Password", valuePreview: "action")
        let label = makeCandidate(id: "#e3", role: "AXStaticText", title: "Password", valuePreview: "visible hint")
        for candidate in [button, label] {
            XCTAssertFalse(redactor.isSecureField(candidate))
            let (out, summary) = redactor.redact(candidate: candidate)
            XCTAssertEqual(out, candidate)
            XCTAssertEqual(summary, .empty)
        }
    }

    func testSecureFieldDescriptionTextEchoClearingAndSecretRedaction() {
        let plainSecret = "hunter2-synthetic"
        let exactEcho = makeCandidate(role: "AXSecureTextField", title: "Password", descriptionText: plainSecret, valuePreview: plainSecret)
        let (exactOut, exactSummary) = redactor.redact(candidate: exactEcho)
        XCTAssertEqual(exactOut.valuePreview, "⟦secure⟧")
        XCTAssertNil(exactOut.descriptionText)
        XCTAssertEqual(exactSummary, RedactionAuditSummary(secureFieldCount: 1, secretPatternCount: 0))

        let substringEcho = makeCandidate(role: "AXTextField", title: "Passcode", descriptionText: "Current input is \(plainSecret)", valuePreview: plainSecret)
        let (subOut, _) = redactor.redact(candidate: substringEcho)
        XCTAssertNil(subOut.descriptionText)
        XCTAssertEqual(subOut.valuePreview, "⟦secure⟧")

        let labelOnly = makeCandidate(role: "AXTextField", title: "パスワード", descriptionText: "パスワード", valuePreview: plainSecret)
        let (labelOut, labelSummary) = redactor.redact(candidate: labelOnly)
        XCTAssertEqual(labelOut.descriptionText, "パスワード")
        XCTAssertEqual(labelOut.valuePreview, "⟦secure⟧")
        XCTAssertEqual(labelSummary, RedactionAuditSummary(secureFieldCount: 1, secretPatternCount: 0))

        let syntheticAnthropic = "sk-ant-" + "SYNTHETIC0000000000000001"
        let descWithSecret = makeCandidate(role: "AXTextField", title: "API Key", descriptionText: "Configured: \(syntheticAnthropic)", valuePreview: "stored-value")
        let (secretOut, secretSummary) = redactor.redact(candidate: descWithSecret)
        XCTAssertEqual(secretOut.valuePreview, "⟦secure⟧")
        XCTAssertEqual(secretOut.descriptionText, "Configured: ⟦redacted⟧")
        XCTAssertFalse((secretOut.descriptionText ?? "").contains(syntheticAnthropic))
        XCTAssertEqual(secretSummary, RedactionAuditSummary(secureFieldCount: 1, secretPatternCount: 1))

        let labelWithEcho = makeCandidate(role: "AXTextField", title: "Account", descriptionText: "Password: \(plainSecret)", valuePreview: plainSecret)
        let (echoLabelOut, echoLabelSummary) = redactor.redact(candidate: labelWithEcho)
        XCTAssertEqual(echoLabelOut.valuePreview, "⟦secure⟧")
        XCTAssertEqual(echoLabelOut.descriptionText, "Password: ⟦secure⟧")
        XCTAssertFalse((echoLabelOut.descriptionText ?? "").contains(plainSecret))
        XCTAssertEqual(echoLabelSummary, RedactionAuditSummary(secureFieldCount: 1, secretPatternCount: 0))
    }

    func testSecretTokenFamiliesRedacted() {
        let skOpenAI = "sk-" + "SYNTHETICOPENAI1234567890"
        let skProj = "sk-proj-" + "SYNTHETICPROJ1234567890"
        let skAnt = "sk-ant-" + "SYNTHETICANT1234567890"
        let googleKey = "AIza" + "SYNTHETICGOOGLEKEY00001"
        let ghClassic = "ghp_" + "SYNTHETICGITHUB1234567890"
        let ghOAuth = "gho_" + "SYNTHETICOAUTH12345678901"
        let ghServer = "ghs_" + "SYNTHETICSERVER1234567890"
        let slackBot = "xoxb-" + "000000-000000-SYNTHETIC"
        let slackUser = "xoxp-" + "111111-111111-SYNTHETIC"
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJzeW50aGV0aWMtMSJ9.syntheticSignatureValue"
        let bearerRaw = "Bearer " + "SYNTHETIC_BEARER_TOKEN_0001"
        let bearerJWT = "Bearer \(jwt)"
        let pemRSA = """
        -----BEGIN RSA PRIVATE KEY-----
        SYNTHETICNOTAREALKEYDATA0123456789
        -----END RSA PRIVATE KEY-----
        """
        let pemGeneric = """
        -----BEGIN PRIVATE KEY-----
        SYNTHETICGENERICKEYDATA0123456789
        -----END PRIVATE KEY-----
        """

        let fixtures: [(String, String)] = [
            ("openai", skOpenAI), ("openai-proj", skProj), ("anthropic", skAnt),
            ("google", googleKey), ("ghp", ghClassic), ("gho", ghOAuth), ("ghs", ghServer),
            ("xoxb", slackBot), ("xoxp", slackUser), ("bearer-raw", bearerRaw),
            ("bearer-jwt", bearerJWT), ("jwt", jwt), ("pem-rsa", pemRSA), ("pem-generic", pemGeneric)
        ]

        for (label, secret) in fixtures {
            let input = "prefix \(secret) suffix"
            let (out, matches) = PrivacyRedactor.redactText(input)
            XCTAssertEqual(matches, 1, "Expected 1 match for \(label)")
            XCTAssertEqual(out, "prefix ⟦redacted⟧ suffix", "Unexpected output for \(label)")
            XCTAssertFalse(out.contains(secret), "Secret leaked for \(label)")
        }

        let combined = "keys: \(skAnt) \(ghClassic) \(jwt)"
        let (combinedOut, combinedMatches) = redactor.redactText(combined)
        XCTAssertEqual(combinedMatches, 3)
        XCTAssertEqual(combinedOut, "keys: ⟦redacted⟧ ⟦redacted⟧ ⟦redacted⟧")

        let benign = ["mask-overlay-background", "task-1234567890abcdef1234", "Bearer of news", "sk-short", ""]
        for text in benign {
            let (out, matches) = redactor.redactText(text)
            XCTAssertEqual(matches, 0, "False positive for '\(text)'")
            XCTAssertEqual(out, text)
        }
    }

    func testLuhnPaymentCardRedactionAndNonLuhnPreservation() {
        let validCards = [
            "4111111111111111", "4111 1111 1111 1111", "4242-4242-4242-4242",
            "3782 822463 10005", "4000000000006", "4000000000000000006"
        ]
        for card in validCards {
            let (out, matches) = redactor.redactText("Card: \(card).")
            XCTAssertEqual(matches, 1, "Expected Luhn card match for '\(card)'")
            XCTAssertEqual(out, "Card: ⟦redacted⟧.")
            XCTAssertFalse(out.contains(card))
        }

        let preserved = [
            "Order #1234567890123456", "2026-12-23 20:59", "100%", "Save", "保存",
            "090-1234-5678", "0000 0000 0000 0000", "2026-12-23 20-59-01"
        ]
        for text in preserved {
            let (out, matches) = redactor.redactText(text)
            XCTAssertEqual(matches, 0, "Unexpected redaction for '\(text)'")
            XCTAssertEqual(out, text)
        }
    }

    func testObservationSnapshotRedactionPreservesMetadataAndReportsExactCounts() {
        let roiCrop = CropTransform(
            cropID: "roi_current",
            originPt: CGPoint(x: 10, y: 20),
            sizePt: CGSize(width: 800, height: 600),
            imageSizePx: CGSize(width: 1600, height: 1200)
        )
        let pngData = Data([0x89, 0x50, 0x4e, 0x47])
        let windowBounds = CGRect(x: 10, y: 20, width: 1000, height: 700)

        let cleanSnapshot = ObservationSnapshot(
            epoch: 7,
            capturedAtContinuousTicks: 12_345,
            frontmostPID: 4000,
            frontmostBundleID: "com.apple.Notes",
            frontmostAppName: "Notes",
            windowID: 55,
            windowTitle: "Daily Checklist",
            isPartialSnapshot: true,
            candidates: [
                makeCandidate(id: "#e1", role: "AXButton", title: "Save", valuePreview: "保存"),
                makeCandidate(id: "#o1", role: "AXStaticText", title: "Order #1234567890123456")
            ],
            roiCrop: roiCrop,
            windowBoundsQuartzPt: windowBounds,
            roiImagePNG: pngData,
            lumaGridHash64x36: 0x1234_5678_abcd_ef01,
            ocrMergedIntoAXCount: 2,
            ocrStandaloneCount: 1,
            visionRecognitionErrorDescription: nil,
            requiresVisualCanvasGrounding: true
        )
        let (cleanOut, cleanSummary) = PrivacyRedactor.redact(snapshot: cleanSnapshot)
        XCTAssertEqual(cleanOut, cleanSnapshot)
        XCTAssertEqual(cleanSummary, .empty)
        XCTAssertFalse(cleanSummary.didRedact)

        let syntheticToken = "ghp_" + "SYNTHETICSNAPSHOT12345678"
        let syntheticKey = "sk-" + "SYNTHETICSNAPSHOT00000001"
        let dirtySnapshot = ObservationSnapshot(
            epoch: 8,
            capturedAtContinuousTicks: 67_890,
            frontmostPID: 4001,
            frontmostBundleID: "com.example.Browser",
            frontmostAppName: "Browser",
            windowID: 77,
            windowTitle: "Token \(syntheticToken)",
            isPartialSnapshot: true,
            candidates: [
                makeCandidate(id: "#e1", role: "AXSecureTextField", title: "Password", valuePreview: "top-secret", focused: true),
                makeCandidate(id: "#e2", role: "AXTextField", title: "暗証番号", valuePreview: "9876"),
                makeCandidate(id: "#e3", role: "AXTextArea", title: "Notes", descriptionText: "Key \(syntheticKey)", valuePreview: "Card 4111 1111 1111 1111"),
                makeCandidate(id: "#e4", role: "AXButton", title: "保存", enabled: false, rect: CGRect(x: 90, y: 200, width: 80, height: 32))
            ],
            roiCrop: roiCrop,
            windowBoundsQuartzPt: windowBounds,
            roiImagePNG: pngData,
            lumaGridHash64x36: 0xdead_beef_cafe_babe,
            ocrMergedIntoAXCount: 3,
            ocrStandaloneCount: 4,
            visionRecognitionErrorDescription: "timeout",
            requiresVisualCanvasGrounding: false
        )

        let (redacted, summary) = redactor.redact(snapshot: dirtySnapshot)
        XCTAssertEqual(redacted.windowTitle, "Token ⟦redacted⟧")
        XCTAssertEqual(summary, RedactionAuditSummary(secureFieldCount: 2, secretPatternCount: 3))
        XCTAssertTrue(summary.didRedact)

        XCTAssertEqual(redacted.epoch, dirtySnapshot.epoch)
        XCTAssertEqual(redacted.capturedAtContinuousTicks, dirtySnapshot.capturedAtContinuousTicks)
        XCTAssertEqual(redacted.frontmostPID, dirtySnapshot.frontmostPID)
        XCTAssertEqual(redacted.frontmostBundleID, dirtySnapshot.frontmostBundleID)
        XCTAssertEqual(redacted.frontmostAppName, dirtySnapshot.frontmostAppName)
        XCTAssertEqual(redacted.windowID, dirtySnapshot.windowID)
        XCTAssertEqual(redacted.isPartialSnapshot, dirtySnapshot.isPartialSnapshot)
        XCTAssertEqual(redacted.roiCrop, dirtySnapshot.roiCrop)
        XCTAssertEqual(redacted.windowBoundsQuartzPt, dirtySnapshot.windowBoundsQuartzPt)
        XCTAssertEqual(redacted.roiImagePNG, dirtySnapshot.roiImagePNG)
        XCTAssertEqual(redacted.lumaGridHash64x36, dirtySnapshot.lumaGridHash64x36)
        XCTAssertEqual(redacted.ocrMergedIntoAXCount, dirtySnapshot.ocrMergedIntoAXCount)
        XCTAssertEqual(redacted.ocrStandaloneCount, dirtySnapshot.ocrStandaloneCount)
        XCTAssertEqual(redacted.visionRecognitionErrorDescription, dirtySnapshot.visionRecognitionErrorDescription)
        XCTAssertEqual(redacted.requiresVisualCanvasGrounding, dirtySnapshot.requiresVisualCanvasGrounding)

        XCTAssertEqual(redacted.candidates.map(\.id), dirtySnapshot.candidates.map(\.id))
        XCTAssertEqual(redacted.candidates.map(\.role), dirtySnapshot.candidates.map(\.role))
        XCTAssertEqual(redacted.candidates.map(\.screenRectPt), dirtySnapshot.candidates.map(\.screenRectPt))
        XCTAssertEqual(redacted.candidates.map(\.enabled), dirtySnapshot.candidates.map(\.enabled))
        XCTAssertEqual(redacted.candidates.map(\.focused), dirtySnapshot.candidates.map(\.focused))

        XCTAssertEqual(redacted.candidate(withID: "#e1")?.valuePreview, "⟦secure⟧")
        XCTAssertEqual(redacted.candidate(withID: "#e2")?.valuePreview, "⟦secure⟧")
        XCTAssertEqual(redacted.candidate(withID: "#e3")?.descriptionText, "Key ⟦redacted⟧")
        XCTAssertEqual(redacted.candidate(withID: "#e3")?.valuePreview, "Card ⟦redacted⟧")
        XCTAssertEqual(redacted.candidate(withID: "#e4"), dirtySnapshot.candidate(withID: "#e4"))

        // Idempotency
        let (twice, twiceSummary) = redactor.redact(snapshot: redacted)
        XCTAssertEqual(twice, redacted)
        XCTAssertEqual(twiceSummary, .empty)
    }

    func testPRIV_B1_UnifiedSecureFieldTitleAndDescriptionSanitization() {
        let case1 = makeCandidate(role: "AXTextField", title: "Password: hunter2", valuePreview: "hunter2")
        let (out1, sum1) = redactor.redact(candidate: case1)
        XCTAssertEqual(out1.title, "Password: ⟦secure⟧")
        XCTAssertEqual(out1.valuePreview, "⟦secure⟧")
        XCTAssertFalse((out1.title ?? "").contains("hunter2"))
        XCTAssertEqual(sum1, RedactionAuditSummary(secureFieldCount: 1, secretPatternCount: 0))

        let case2 = makeCandidate(role: "AXSecureTextField", title: "hunter2", descriptionText: "hunter2", valuePreview: "hunter2")
        let (out2, _) = redactor.redact(candidate: case2)
        XCTAssertEqual(out2.valuePreview, "⟦secure⟧")
        XCTAssertFalse((out2.title ?? "").contains("hunter2"))
        XCTAssertFalse((out2.descriptionText ?? "").contains("hunter2"))
        XCTAssertFalse((out2.valuePreview ?? "").contains("hunter2"))

        let case3 = makeCandidate(role: "AXTextField", title: "PIN", descriptionText: "PIN: 42", valuePreview: "42")
        let (out3, _) = redactor.redact(candidate: case3)
        XCTAssertEqual(out3.descriptionText, "PIN: ⟦secure⟧")
        XCTAssertFalse((out3.descriptionText ?? "").contains("42"))

        let case4 = makeCandidate(role: "AXTextField", title: "Account", descriptionText: "Password: mysecret", valuePreview: "mysecret")
        let (out4, _) = redactor.redact(candidate: case4)
        XCTAssertEqual(out4.descriptionText, "Password: ⟦secure⟧")
        XCTAssertFalse((out4.descriptionText ?? "").contains("mysecret"))

        let case5 = makeCandidate(role: "AXTextField", title: "OTP", descriptionText: "OTP: 123456", valuePreview: nil)
        let (out5, _) = redactor.redact(candidate: case5)
        XCTAssertEqual(out5.descriptionText, "OTP: ⟦secure⟧")
        XCTAssertEqual(out5.valuePreview, "⟦secure⟧")
        XCTAssertFalse((out5.descriptionText ?? "").contains("123456"))

        let equalLabel = makeCandidate(role: "AXTextField", title: "Password", valuePreview: "Password")
        let (outEq, _) = redactor.redact(candidate: equalLabel)
        XCTAssertEqual(outEq.title, "⟦secure⟧")
        XCTAssertFalse((outEq.title ?? "").contains("Password"))

        let fullwidthDelim = makeCandidate(role: "AXTextField", title: "暗証番号", descriptionText: "暗証番号：1234", valuePreview: nil)
        let (outFW, _) = redactor.redact(candidate: fullwidthDelim)
        XCTAssertEqual(outFW.descriptionText, "暗証番号：⟦secure⟧")

        let equalsDelim = makeCandidate(role: "AXTextField", title: "PIN", descriptionText: "PIN=9999", valuePreview: nil)
        let (outEquals, _) = redactor.redact(candidate: equalsDelim)
        XCTAssertEqual(outEquals.descriptionText, "PIN=⟦secure⟧")

        let unlabeled = makeCandidate(role: "AXSecureTextField", title: "Login", descriptionText: "unlabeled leaked value", valuePreview: nil)
        let (outUnlabeled, _) = redactor.redact(candidate: unlabeled)
        XCTAssertNil(outUnlabeled.descriptionText)
    }

    func testPRIV_B2_And_A1_NFKCFullwidthHalfwidthLabelsAndWordBoundaries() {
        let sensitiveLabels = [
            "ＰＡＳＳＷＯＲＤ", "ＰＩＮ", "ＡＰＩキー", "ﾊﾟｽﾜｰﾄﾞ",
            "Verification Code", "Authentication Code", "Passphrase",
            "確認コード", "認証番号", "パスコード"
        ]
        for label in sensitiveLabels {
            let candidate = makeCandidate(role: "AXTextField", title: label, valuePreview: "synth-val")
            XCTAssertTrue(redactor.isSecureField(candidate), "Expected secure for '\(label)'")
            let (out, summary) = redactor.redact(candidate: candidate)
            XCTAssertEqual(out.title, label, "Display title must not be mutated for '\(label)'")
            XCTAssertEqual(out.valuePreview, "⟦secure⟧")
            XCTAssertEqual(summary, RedactionAuditSummary(secureFieldCount: 1, secretPatternCount: 0))
        }

        for benign in ["Secretary Name", "Tokenizer Settings"] {
            let candidate = makeCandidate(role: "AXTextField", title: benign, valuePreview: "visible text")
            XCTAssertFalse(redactor.isSecureField(candidate), "False positive for '\(benign)'")
            let (out, summary) = redactor.redact(candidate: candidate)
            XCTAssertEqual(out, candidate)
            XCTAssertEqual(summary, .empty)
        }
    }

    func testPRIV_B3_StripeKeysFlexibleJWTAndShortBearer() {
        let skLive = "sk_live_" + "SYNTHETIC0123456789"
        let skTest = "sk_test_" + "SYNTHETIC0123456789"
        let flexJWT = "eyJhbGciOiJIUzI1NiJ9.e30.ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopq"
        for (label, secret) in [("sk_live", skLive), ("sk_test", skTest), ("flex-jwt", flexJWT)] {
            let (out, matches) = redactor.redactText("val \(secret) end")
            XCTAssertEqual(matches, 1, "Expected 1 match for \(label)")
            XCTAssertEqual(out, "val ⟦redacted⟧ end")
            XCTAssertFalse(out.contains(secret))
        }

        let badJWT = "eyJNOTVALIDJSON.e30.ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopq"
        let (badJWTOut, badJWTMatches) = redactor.redactText(badJWT)
        XCTAssertEqual(badJWTMatches, 0)
        XCTAssertEqual(badJWTOut, badJWT)

        for authInput in ["Authorization: Bearer short", "Authorization: Bearer x"] {
            let (out, matches) = redactor.redactText(authInput)
            XCTAssertEqual(matches, 1)
            XCTAssertEqual(out, "Authorization: ⟦redacted⟧")
        }

        let (shortBearerOut, shortBearerMatches) = redactor.redactText("Bearer abc123xyz")
        XCTAssertEqual(shortBearerMatches, 1)
        XCTAssertEqual(shortBearerOut, "⟦redacted⟧")
        XCTAssertFalse(shortBearerOut.contains("abc123xyz"))

        for benign in ["Bearer of news", "Bearer certificate", "Bearer certificate."] {
            let (out, matches) = redactor.redactText(benign)
            XCTAssertEqual(matches, 0, "False positive for '\(benign)'")
            XCTAssertEqual(out, benign)
        }
    }

    func testPRIV_B4_UnicodeLuhnCardScanner() {
        let cases: [(String, String)] = [
            ("1 4111 1111 1111 1111", "1 ⟦redacted⟧"),
            ("4111111111111111 1", "⟦redacted⟧ 1"),
            ("4111-1111 1111-1111", "⟦redacted⟧"),
            ("４１１１１１１１１１１１１１１１", "⟦redacted⟧"),
            ("４１１１\u{3000}１１１１\u{00A0}１１１１\u{FF0D}１１１１", "⟦redacted⟧")
        ]
        for (input, expected) in cases {
            let (out, matches) = redactor.redactText(input)
            XCTAssertEqual(matches, 1, "Expected 1 match for '\(input)'")
            XCTAssertEqual(out, expected, "Unexpected output for '\(input)'")
        }

        let preserved = [
            "Order #1234567890123456", "0000 0000 0000 0000",
            "2026-12-23", "2026-12-23 20:59:01", "2026-12-23 20-59-01", "20261223-205901"
        ]
        for text in preserved {
            let (out, matches) = redactor.redactText(text)
            XCTAssertEqual(matches, 0, "Unexpected redaction for '\(text)'")
            XCTAssertEqual(out, text)
        }
    }

    func testPRIV_B5_And_A3_ComposedCharacterSequencesAndLinearBulkPerformance() {
        let (combOut, combMatches) = redactor.redactText("🔐 sk-ABCDEFGHIJKLMNOP\u{0301}")
        XCTAssertEqual(combMatches, 1)
        XCTAssertEqual(combOut, "🔐 ⟦redacted⟧")
        XCTAssertFalse(combOut.contains("sk-"))

        let (vsOut, vsMatches) = redactor.redactText("4111111111111111\u{FE0F}")
        XCTAssertEqual(vsMatches, 1)
        XCTAssertEqual(vsOut, "⟦redacted⟧")
        XCTAssertFalse(vsOut.contains("4111"))

        let bulk = String(repeating: "sk-ABCDEFGHIJKLMNOP ", count: 50_000)
        let start = Date()
        let (bulkOut, bulkMatches) = redactor.redactText(bulk)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(bulkMatches, 50_000)
        XCTAssertFalse(bulkOut.contains("sk-"))
        XCTAssertLessThan(elapsed, 1.0, "Bulk 50k token redaction too slow: \(elapsed)s")
    }

    func testPRIV_B6_LinearPEMScannerTruncatedAndAdversarial() {
        let truncated = "-----BEGIN PRIVATE KEY-----\nSYNTHETICPRIVATEKEYDATA"
        let (truncOut, truncMatches) = redactor.redactText(truncated)
        XCTAssertEqual(truncMatches, 1)
        XCTAssertEqual(truncOut, "⟦redacted⟧")
        XCTAssertFalse(truncOut.contains("SYNTHETICPRIVATEKEYDATA"))

        let adversarial = String(repeating: "-----BEGIN PRIVATE KEY-----\n", count: 10_000)
        let start = Date()
        let (advOut, advMatches) = redactor.redactText(adversarial)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(advMatches, 1)
        XCTAssertEqual(advOut, "⟦redacted⟧")
        XCTAssertFalse(advOut.contains("BEGIN PRIVATE KEY"))
        XCTAssertLessThan(elapsed, 0.5, "Adversarial PEM input too slow: \(elapsed)s")
    }

    func testPRIV_B7_IdempotencyPlaceholderImmunityAndBoundaryRecheck() {
        let immunity = makeCandidate(
            role: "AXTextField",
            title: "Password",
            descriptionText: "Password: red sk-ABCDEFGHIJKLMNOP",
            valuePreview: "red"
        )
        let (immOut, immSum) = redactor.redact(candidate: immunity)
        XCTAssertEqual(immOut.descriptionText, "Password: ⟦secure⟧ ⟦redacted⟧")
        XCTAssertEqual(immOut.valuePreview, "⟦secure⟧")
        XCTAssertFalse((immOut.descriptionText ?? "").contains("⟦⟦secure⟧acted⟧"))
        XCTAssertEqual(immSum, RedactionAuditSummary(secureFieldCount: 1, secretPatternCount: 1))
        let (immTwice, immTwiceSum) = redactor.redact(candidate: immOut)
        XCTAssertEqual(immTwice, immOut)
        XCTAssertEqual(immTwiceSum, .empty)

        let boundary = makeCandidate(
            role: "AXTextField",
            title: "Password",
            descriptionText: "Password: abc4111111111111111",
            valuePreview: "abc"
        )
        let (bndOut, bndSum) = redactor.redact(candidate: boundary)
        XCTAssertEqual(bndOut.descriptionText, "Password: ⟦secure⟧⟦redacted⟧")
        XCTAssertEqual(bndOut.valuePreview, "⟦secure⟧")
        XCTAssertEqual(bndSum, RedactionAuditSummary(secureFieldCount: 1, secretPatternCount: 1))
        let (bndTwice, bndTwiceSum) = redactor.redact(candidate: bndOut)
        XCTAssertEqual(bndTwice, bndOut)
        XCTAssertEqual(bndTwiceSum, .empty)
    }

    func testPRIV_A2_StaticDetectorRegexesCompileFailClosed() {
        XCTAssertEqual(PrivacyRedactor.compiledDetectorRegexCount, 9)
    }

    func testPRIV_A4_ObservationSnapshotVisionErrorRedaction() {
        let snapshot = ObservationSnapshot(
            epoch: 9,
            capturedAtContinuousTicks: 99_999,
            visionRecognitionErrorDescription: "Vision failed: Bearer ABCDEFGHIJKLMNOP"
        )
        let (out, summary) = redactor.redact(snapshot: snapshot)
        XCTAssertEqual(out.visionRecognitionErrorDescription, "Vision failed: ⟦redacted⟧")
        XCTAssertFalse((out.visionRecognitionErrorDescription ?? "").contains("ABCDEFGHIJKLMNOP"))
        XCTAssertEqual(summary, RedactionAuditSummary(secureFieldCount: 0, secretPatternCount: 1))
        let (twice, twiceSummary) = redactor.redact(snapshot: out)
        XCTAssertEqual(twice, out)
        XCTAssertEqual(twiceSummary, .empty)
    }

    func testRound2_PRIV_B1_B3_B4_B7_Regressions() {
        // PRIV-B1: AXSecureTextField with nil valuePreview must fail closed on unsafe title text.
        for unsafeTitle in ["hunter2", "Password hunter2"] {
            let candidate = makeCandidate(role: "AXSecureTextField", title: unsafeTitle, valuePreview: nil)
            let (out, sum) = redactor.redact(candidate: candidate)
            XCTAssertEqual(out.title, "⟦secure⟧", "Unsafe title should redact: \(unsafeTitle)")
            XCTAssertEqual(out.valuePreview, "⟦secure⟧")
            XCTAssertFalse((out.title ?? "").contains("hunter2"))
            XCTAssertEqual(sum, RedactionAuditSummary(secureFieldCount: 1, secretPatternCount: 0))
            let (twice, twiceSum) = redactor.redact(candidate: out)
            XCTAssertEqual(twice, out)
            XCTAssertEqual(twiceSum, .empty)
        }

        // PRIV-B3: JWT whose JSON header contains whitespace (e.g. { "alg":"HS256"}).
        let spacedJWT = "eyAiYWxnIjoiSFMyNTYifQ.e30.ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopq"
        let (jwtOut, jwtCount) = redactor.redactText("Token: \(spacedJWT)")
        XCTAssertEqual(jwtOut, "Token: ⟦redacted⟧")
        XCTAssertEqual(jwtCount, 1)

        // PRIV-B4: Long contiguous digit run must complete linearly without CoW O(N^2) slowdown.
        let start = Date()
        let (digitsOut, digitsCount) = redactor.redactText(String(repeating: "4", count: 50_000))
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        XCTAssertEqual(digitsCount, 0)
        XCTAssertEqual(digitsOut.utf8.count, 50_000)

        // PRIV-B7: Secret redaction exposing a sensitive label must trigger secure-field redaction on pass 1.
        let exposed = makeCandidate(role: "AXTextField", title: "ＰＩＮsk-ABCDEFGHIJKLMNOP", valuePreview: "hunter2")
        let (expOut, expSum) = redactor.redact(candidate: exposed)
        XCTAssertEqual(expOut.title, "ＰＩＮ⟦redacted⟧")
        XCTAssertEqual(expOut.valuePreview, "⟦secure⟧")
        XCTAssertEqual(expSum, RedactionAuditSummary(secureFieldCount: 1, secretPatternCount: 1))
        let (expTwice, expTwiceSum) = redactor.redact(candidate: expOut)
        XCTAssertEqual(expTwice, expOut)
        XCTAssertEqual(expTwiceSum, .empty)
    }

    func testRound3_PRIV_B3_LeadingWhitespaceJWT_And_PRIV_B7_MultiStageFixpoint() {
        // PRIV-B3: JWT header with leading ASCII spaces ("   {\"alg\":\"HS256\"}").
        let leadingWSJWT = "ICAgeyJhbGciOiJIUzI1NiJ9.e30.ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopq"
        let (jwtOut, jwtCount) = redactor.redactText("Header: \(leadingWSJWT)")
        XCTAssertEqual(jwtOut, "Header: ⟦redacted⟧")
        XCTAssertEqual(jwtCount, 1)

        // PRIV-B3: Sliding-triple dot scan catches JWTs embedded after dotted prefixes or double dots.
        let (dottedOut, dottedCount) = redactor.redactText("com.apple.\(leadingWSJWT)")
        XCTAssertEqual(dottedOut, "com.apple.⟦redacted⟧")
        XCTAssertEqual(dottedCount, 1)

        let (doubleDotOut, doubleDotCount) = redactor.redactText("foo..\(leadingWSJWT).bar")
        XCTAssertEqual(doubleDotOut, "foo..⟦redacted⟧.bar")
        XCTAssertEqual(doubleDotCount, 1)

        // PRIV-B3: Overlapping valid-header prefix must merge all matches instead of skipping k += 3.
        let (overlapOut, overlapCount) = redactor.redactText("e30.aa.\(leadingWSJWT)")
        XCTAssertEqual(overlapOut, "⟦redacted⟧")
        XCTAssertEqual(overlapCount, 1)

        // Trailing dot stays preserved outside the redacted JWT.
        let (trailingDotOut, trailingDotCount) = redactor.redactText("\(leadingWSJWT).")
        XCTAssertEqual(trailingDotOut, "⟦redacted⟧.")
        XCTAssertEqual(trailingDotCount, 1)

        // UTF-16 surrogate pair boundary.
        let (surrogateOut, surrogateCount) = redactor.redactText("🔐\(leadingWSJWT)🔐")
        XCTAssertEqual(surrogateOut, "🔐⟦redacted⟧🔐")
        XCTAssertEqual(surrogateCount, 1)

        // Adjacent JWTs (space-separated and dot-separated).
        let (spaceAdjOut, spaceAdjCount) = redactor.redactText("\(leadingWSJWT) \(leadingWSJWT)")
        XCTAssertEqual(spaceAdjOut, "⟦redacted⟧ ⟦redacted⟧")
        XCTAssertEqual(spaceAdjCount, 2)

        let (dotAdjOut, dotAdjCount) = redactor.redactText("\(leadingWSJWT).\(leadingWSJWT)")
        XCTAssertEqual(dotAdjOut, "⟦redacted⟧")
        XCTAssertEqual(dotAdjCount, 1)
        XCTAssertFalse(dotAdjOut.contains("ICAgey"))

        // Long dotted non-JWT chain runs in linear time with zero false positives.
        let longDotted = String(repeating: "abc.", count: 10_000)
        let dotStart = Date()
        let (longDottedOut, longDottedCount) = redactor.redactText(longDotted)
        XCTAssertLessThan(Date().timeIntervalSince(dotStart), 0.5)
        XCTAssertEqual(longDottedCount, 0)
        XCTAssertEqual(longDottedOut, longDotted)

        // PRIV-B3 (R6): Overlapping Bearer / Authorization prefixes must not hide downstream tokens.
        let (b2Out, b2Count) = redactor.redactText("Bearer Bearer abc123xyz")
        XCTAssertEqual(b2Out, "⟦redacted⟧")
        XCTAssertEqual(b2Count, 1)

        let (bLowerOut, bLowerCount) = redactor.redactText("Bearer bearer abc123xyz")
        XCTAssertEqual(bLowerOut, "Bearer ⟦redacted⟧")
        XCTAssertEqual(bLowerCount, 1)

        let (b3Out, b3Count) = redactor.redactText("Bearer Bearer Bearer abc123xyz")
        XCTAssertEqual(b3Out, "⟦redacted⟧")
        XCTAssertEqual(b3Count, 1)

        let (authDoubleOut, authDoubleCount) = redactor.redactText("Authorization: Bearer Bearer abc123xyz")
        XCTAssertEqual(authDoubleOut, "Authorization: ⟦redacted⟧")
        XCTAssertEqual(authDoubleCount, 1)

        let (authNestOut, _) = redactor.redactText("Authorization: Bearer Authorization: Bearer abc12")
        XCTAssertFalse(authNestOut.contains("abc12"))
        XCTAssertTrue(authNestOut.contains("⟦redacted⟧"))

        let bearerRepeat = String(repeating: "Bearer ", count: 5_000)
        let bearerStart = Date()
        _ = redactor.redactText(bearerRepeat)
        XCTAssertLessThan(Date().timeIntervalSince(bearerStart), 0.5)

        // Normal dotted identifiers stay untouched.
        let (bundleOut, bundleCount) = redactor.redactText("com.apple.TextEdit")
        XCTAssertEqual(bundleOut, "com.apple.TextEdit")
        XCTAssertEqual(bundleCount, 0)

        // PRIV-B7: Multi-stage exposure (API key -> card number -> PIN label -> valuePreview) resolves on pass 1.
        let multiStage = makeCandidate(
            role: "AXTextField",
            title: "ＰＩＮ４１１１ １１１１ １１１１ １１１１sk-ABCDEFGHIJKLMNOP",
            valuePreview: "hunter2"
        )
        let (out, sum) = redactor.redact(candidate: multiStage)
        XCTAssertEqual(out.title, "ＰＩＮ⟦redacted⟧⟦redacted⟧")
        XCTAssertEqual(out.valuePreview, "⟦secure⟧")
        XCTAssertEqual(sum, RedactionAuditSummary(secureFieldCount: 1, secretPatternCount: 2))
        let (twice, twiceSum) = redactor.redact(candidate: out)
        XCTAssertEqual(twice, out)
        XCTAssertEqual(twiceSum, .empty)
    }
}
