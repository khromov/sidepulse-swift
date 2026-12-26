import Foundation

public struct StreamDeckPluginSummary: Sendable, Equatable {
    public var status: String
    public var detail: String
    /// Nil when there is nothing to install.
    public var installTitle: String?
    public var canUninstall: Bool

    public init(status: String, detail: String, installTitle: String? = nil, canUninstall: Bool = false) {
        self.status = status; self.detail = detail; self.installTitle = installTitle; self.canUninstall = canUninstall
    }
}

/// What happened to the Stream Deck app after its plugin folder changed.
public enum StreamDeckRestart: Sendable, Equatable {
    case restarted
    case notRunning
    case failed
}

public enum StreamDeckPluginPresentation {
    public static let sectionTitle = "Stream Deck"
    public static let title = "Stream Deck plugin"
    public static let actionName = "Agent Status"
    public static let installHelp = "Adds the plugin and restarts the Stream Deck app."
    public static let uninstallHelp = "Removes the plugin and restarts the Stream Deck app."

    public static func summary(_ state: StreamDeckPluginState, home: URL) -> StreamDeckPluginSummary {
        let install = HookAction.install.label
        switch state {
        case .installed:
            return StreamDeckPluginSummary(
                status: "Installed", detail: "Drag \(actionName) from the SidePulse category onto a key.",
                canUninstall: true)
        case .notInstalled:
            return StreamDeckPluginSummary(
                status: "Not installed", detail: "Shows agent status on a key. Install restarts the Stream Deck app.",
                installTitle: install)
        case .outdated:
            return StreamDeckPluginSummary(
                status: "Needs an update", detail: "Another copy of SidePulse wrote it. Update restarts the Stream Deck app.",
                installTitle: "Update", canUninstall: true)
        case .foreign(let target?):
            return StreamDeckPluginSummary(
                status: "Another copy",
                detail: "Links to \(CLILinkPresentation.tilde(target, home: home)). Install replaces the link.",
                installTitle: install)
        case .foreign(nil):
            return StreamDeckPluginSummary(
                status: "Another copy", detail: "SidePulse did not write this copy. Install replaces it.",
                installTitle: install)
        case .streamDeckMissing:
            return StreamDeckPluginSummary(
                status: "Unavailable", detail: "Stream Deck was not found. Install and open the Stream Deck app first.")
        case .unavailable(let reason):
            return StreamDeckPluginSummary(status: "Unavailable", detail: reason)
        }
    }

    public static func resultMessage(_ action: HookAction, restart: StreamDeckRestart) -> String {
        let done = action == .install ? "Installed the Stream Deck plugin" : "Removed the Stream Deck plugin"
        switch restart {
        case .restarted: return "\(done) and restarted Stream Deck."
        case .notRunning: return "\(done)."
        case .failed: return "\(done). Quit and reopen Stream Deck to finish."
        }
    }

    public static func failureMessage(_ action: HookAction, error: Error) -> String {
        "Could not \(action == .install ? "install" : "remove") the Stream Deck plugin: \(ErrorText.describe(error))"
    }
}
