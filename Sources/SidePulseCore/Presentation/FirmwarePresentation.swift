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

/// Points out each Pro with firmware that is too old once, after its update check has an answer.
public struct OldFirmwareWarnings {
    private var shown: Set<String> = []

    public init() {}

    /// `checked` holds the firmware that `updates` is about; the device returned counts as warned about.
    public mutating func next(devices: [DeviceInfo], checked: [String: FirmwareInfo], updates: [String: FirmwareUpdateState],
                              wantsReadOnly: Bool) -> (device: DeviceInfo, text: String)? {
        for device in devices where device.connected && !shown.contains(device.id) {
            guard let info = device.firmware, checked[device.id] == info,
                  let text = FirmwarePresentation.readOnlyWarning(info, wantsReadOnly: wantsReadOnly) else { continue }
            switch updates[device.id] {
            case .available, .upToDate, .failed: break
            case .checking, .installing, .transferred, nil: continue
            }
            shown.insert(device.id)
            return (device, text)
        }
        return nil
    }
}

public enum FirmwarePresentation {
    public static let readOnlyCard = "Keep SidePulse Pro Read-Only"
    public static let readOnlyCardHelp = "macOS cannot write to the card, so sleep cannot leave it in a broken state. "
        + "LEDs and firmware upgrades still work. Turn this off to edit files on the card. A change applies once you "
        + "take the card out and put it back in."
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

    public static let updateNeededTitle = "Update your SidePulse Pro"
    public static let laterButton = "Later"
    public static let updateUnavailable = "SidePulse could not find the update just now. It will offer it in the menu under this "
        + "device once it can."

    /// Nil when the firmware does all that is asked of it, or is a Dot's.
    public static func readOnlyWarning(_ info: FirmwareInfo, wantsReadOnly: Bool) -> String? {
        guard info.model == .pro, !(wantsReadOnly ? info.supportsReadOnlyCard : info.supportsReadChannel) else { return nil }
        let name = info.version == FirmwareInfo.unknownVersion ? "Its firmware" : "Firmware \(info.version)"
        let problem = info.supportsReadChannel ? "cannot make the card read-only"
            : "is too old for read-only LED control, so the LEDs can stop updating after the Mac sleeps"
        return "\(name) \(problem). Update it to \(FirmwareInfo.readOnlyVersion) or newer."
    }

    public static func storageLabel(_ storage: StorageStatus) -> String {
        if storage.saved == storage.active { return storage.active == .readonly ? "Card is read-only" : "Card is writable" }
        return "Card becomes \(storage.saved == .readonly ? "read-only" : "writable") when reinserted"
    }

    public static func confirmTitle(device: String, version: String) -> String {
        "Upgrade \(device) to firmware \(version)?"
    }

    public static let confirmMessage = "Keep the device connected until it has restarted, which can take a few minutes. "
        + "Its LEDs pause meanwhile."

    public static func transferredMessage(version: String) -> String {
        "Firmware \(version) was sent. Leave the device connected for at least 10 seconds while it applies the update "
            + "and restarts. If its drive does not come back, reconnect it."
    }
}
