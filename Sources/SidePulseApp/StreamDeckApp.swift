import AppKit
import SidePulseCore

/// Restarts Stream Deck, which looks for new plugins only when it starts.
@MainActor
enum StreamDeckApp {
    static let bundleIdentifier = "com.elgato.StreamDeck"
    static let quitTimeout: TimeInterval = 15

    static func restart() async -> StreamDeckRestart {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first else {
            return .notRunning
        }
        guard let url = app.bundleURL, app.terminate() else { return .failed }
        let deadline = Date().addingTimeInterval(quitTimeout)
        while !app.isTerminated {
            guard Date() < deadline else { return .failed }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        // Stream Deck's own login item passes this to start without opening its window.
        configuration.arguments = ["--runinbk"]
        do {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            return .restarted
        } catch {
            DiagnosticsLog.shared.log("settings: could not reopen Stream Deck: \(ErrorText.describe(error))")
            return .failed
        }
    }
}
