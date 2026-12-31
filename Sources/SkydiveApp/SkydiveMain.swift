import AppKit
import Darwin
import Foundation

@main
enum SkydiveMain {
    @MainActor
    static func main() {
        let rawArguments = Array(CommandLine.arguments.dropFirst())
        let launchMode: SkydiveLaunchMode
        do {
            launchMode = try SkydiveLaunchParser.parse(arguments: rawArguments)
        } catch {
            let message = "SkydiveApp argument error: \(error.localizedDescription)\n\(SkydiveLaunchParser.usageText)\n"
            FileHandle.standardError.write(Data(message.utf8))
            Darwin.exit(64)
        }

        if launchMode == .help {
            FileHandle.standardOutput.write(Data((SkydiveLaunchParser.usageText + "\n").utf8))
            Darwin.exit(0)
        }

        let app = NSApplication.shared
        // Keep Skydive HUD non-activating during opt-in CLI eval submodes so target fixtures retain frontmost focus,
        // while running as a regular Dock/menu macOS app on normal interactive launches.
        switch launchMode {
        case .normalApp:
            app.setActivationPolicy(.regular)
        case .evalT4,
             .evalLiveClick,
             .evalT1,
             .evalT3,
             .evalT7,
             .evalT1Voice,
             .evalT2,
             .evalT3Voice,
             .evalT9,
             .simulateScreenRecordingRevoked,
             .sealM2Manifest,
             .sealM3Manifest,
             .help:
            app.setActivationPolicy(.accessory)
        }

        let environment = AppEnvironment(launchMode: launchMode)
        let delegate = SkydiveAppDelegate(environment: environment)
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}
