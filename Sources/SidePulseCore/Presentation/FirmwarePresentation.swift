import Foundation

/// What the app knows about a connected device's firmware updates.
public enum FirmwareUpdateState: Sendable, Equatable {
    case checking
    case upToDate
    case available(version: String)
    case installing(version: String)
    /// The image was sent; the device restarts by itself to apply it.
    case transferred(version: String)
    case failed(message: String)
}

public enum FirmwarePresentation {
    public static let checksUnavailable = "Firmware update check unavailable"
    public static let upgradeButton = "Upgrade"
    public static let cancelButton = "Cancel"

    public static func name(model: DeviceModel, boardRevision: Int?) -> String {
        guard model == .dot else { return model.productName }
        return model.productName + (boardRevision.map { " rev\($0)" } ?? " (revision unknown)")
    }

    public static func versionLabel(_ info: FirmwareInfo) -> String {
        let revision = info.boardRevision.map { " · Dot rev\($0)" } ?? ""
        return "Firmware \(info.version)\(revision)"
    }

    public static func upgradeTitle(version: String) -> String { "Upgrade to \(version)..." }

    /// Nil when there is nothing to say; an available update is a button instead (`upgradeTitle`).
    public static func label(_ state: FirmwareUpdateState) -> String? {
        switch state {
        case .checking, .available: return nil
        case .upToDate: return "Firmware up to date"
        case .installing(let version): return "Installing firmware \(version)..."
        case .transferred(let version): return "Firmware \(version) sent; the device is restarting"
        case .failed: return checksUnavailable
        }
    }

    public static func confirmTitle(device: String, version: String) -> String {
        "Upgrade \(device) to firmware \(version)?"
    }

    public static let confirmMessage = "Keep the device connected until it has restarted. Its LEDs pause meanwhile."

    public static func transferredMessage(version: String) -> String {
        "Firmware \(version) was sent. Leave the device connected for at least 10 seconds while it applies the update "
            + "and restarts. If its drive does not come back, reconnect it."
    }
}
