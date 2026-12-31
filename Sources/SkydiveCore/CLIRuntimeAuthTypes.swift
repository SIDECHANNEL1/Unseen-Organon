import Foundation

public enum CLIRuntimeKind: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case codexCLI
    case claudeCodeCLI

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .codexCLI:
            return "Codex CLI"
        case .claudeCodeCLI:
            return "Claude Code CLI"
        }
    }

    public var endpointPreset: EndpointPreset {
        switch self {
        case .codexCLI:
            return .codexCLI
        case .claudeCodeCLI:
            return .claudeCodeCLI
        }
    }

    public var defaultModelIdentifier: String {
        switch self {
        case .codexCLI:
            return "gpt-5.4"
        case .claudeCodeCLI:
            return "sonnet"
        }
    }

    public var isolatedDirectoryFolderName: String {
        switch self {
        case .codexCLI:
            return "codex-runtime-home"
        case .claudeCodeCLI:
            return "claude-runtime-config"
        }
    }

    public var environmentDirectoryVariableName: String {
        switch self {
        case .codexCLI:
            return "CODEX_HOME"
        case .claudeCodeCLI:
            return "CLAUDE_CONFIG_DIR"
        }
    }

    public var payerLabel: String {
        switch self {
        case .codexCLI:
            return "ChatGPT Subscription (Codex CLI)"
        case .claudeCodeCLI:
            return "Claude Subscription (Claude Code CLI)"
        }
    }
}

public struct CLIRuntimeBinaryVerification: Sendable, Equatable, Hashable, Codable {
    public var resolvedPath: String?
    public var teamIdentifier: String?
    public var signingIdentifier: String?
    public var isValidOfficialSignature: Bool
    public var diagnosticMessage: String?

    public init(
        resolvedPath: String? = nil,
        teamIdentifier: String? = nil,
        signingIdentifier: String? = nil,
        isValidOfficialSignature: Bool,
        diagnosticMessage: String? = nil
    ) {
        self.resolvedPath = resolvedPath
        self.teamIdentifier = teamIdentifier
        self.signingIdentifier = signingIdentifier
        self.isValidOfficialSignature = isValidOfficialSignature
        self.diagnosticMessage = diagnosticMessage
    }
}

public enum CLIRuntimeAuthPhase: Sendable, Equatable, Hashable, Codable {
    case unknown
    case checking
    case runtimeInvalid(reason: String)
    case signedOut
    case signingIn(verificationURL: String?, userCode: String?, instructions: String?)
    case signedIn(accountSummary: String?)
    case error(String)

    public var isSignedIn: Bool {
        if case .signedIn = self {
            return true
        }
        return false
    }

    public var isSigningIn: Bool {
        if case .signingIn = self {
            return true
        }
        return false
    }

    public var statusLabel: String {
        switch self {
        case .unknown:
            return "Not Checked"
        case .checking:
            return "Checking Status"
        case .runtimeInvalid:
            return "Runtime Invalid"
        case .signedOut:
            return "Signed Out"
        case .signingIn:
            return "Sign-In In Progress"
        case .signedIn:
            return "Signed In"
        case .error:
            return "Error"
        }
    }
}

public struct CLIRuntimeAuthSnapshot: Sendable, Equatable, Hashable, Codable {
    public var kind: CLIRuntimeKind
    public var phase: CLIRuntimeAuthPhase
    public var binaryVerification: CLIRuntimeBinaryVerification?
    public var isolatedRuntimeDirectoryPath: String
    public var lastCheckedAt: Date?

    public init(
        kind: CLIRuntimeKind,
        phase: CLIRuntimeAuthPhase = .unknown,
        binaryVerification: CLIRuntimeBinaryVerification? = nil,
        isolatedRuntimeDirectoryPath: String = "",
        lastCheckedAt: Date? = nil
    ) {
        self.kind = kind
        self.phase = phase
        self.binaryVerification = binaryVerification
        self.isolatedRuntimeDirectoryPath = isolatedRuntimeDirectoryPath
        self.lastCheckedAt = lastCheckedAt
    }
}

public protocol CLIRuntimeAuthControlling: Sendable {
    func snapshot(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot
    func refreshStatus(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot
    func startSignIn(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot
    func cancelSignIn(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot
    func signOut(for kind: CLIRuntimeKind) async -> CLIRuntimeAuthSnapshot
}
